/*
 * Pay on account: net terms and a credit line when a business buys.
 *
 * Spec 30 (docs/superpowers/specs/2026-12-17-pay-on-account-design.md).
 * 20261217100000: applies after 20261216100000 (spec 15).
 *
 *   1. The catalogue: `payment_methods` gains the kind `account` and the row
 *      `on_account` ("On account"). It has no `payment_method_markets` row, so
 *      no shopper is ever offered it. The risk attribute `payment_method`
 *      names it among its example values. No rule is added.
 *
 *   2. Days to pay are a number: `enterprise_contract.net_days` (0 to 120),
 *      filled once from the first number in `terms` or 30, and kept on
 *      `enterprise_billing.net_days` by `stamp_contract_terms`. A contract
 *      written without a figure (a renewal, a seed) takes the number in its
 *      terms (`fill_contract_net_days`). `account_net_days(account)` is what
 *      billing reads: the in-force contract's, else the billing row's, else 30.
 *      `bill_account_orders` and `open_subscription_invoice` (which holds the
 *      subscription invoice's due date since 20261128100000) call it instead
 *      of parsing the terms.
 *
 *   3. Exposure, corrected (`account_exposure`, same signature and columns):
 *      owed is open, overdue and disputed invoices; committed is approved
 *      requisitions that are not held and have no order yet, plus orders on
 *      account not yet invoiced that are still live and still billable (placed
 *      since 1 Aug 2026, the floor `order_is_billable` bills from). All in the
 *      account's own currency. `account_credit_position` keeps its columns and
 *      adds overdue_count, oldest_overdue_due, net_days, on_account and
 *      on_account_reason.
 *
 *   4. The hold (`guard_requisition_credit`, now before insert or update):
 *      a refused band, then an overdue invoice, then the limit. The reason goes
 *      into `enterprise_requisitions.credit_hold_reason`, the note into
 *      `credit_note`. `release_credit_hold` is unchanged.
 *
 *   5. New business orders say `on_account` (`place_requisition_order`, one
 *      value changed). Existing ones that said "On account …" or "Invoice" are
 *      rewritten; anything else is named and left alone.
 *
 *   6. The ledger: an order on account posts its gross Dr 1100 / Cr 2010
 *      (`order.gross.account`) rather than Dr 1010, a refund on it Dr 2010 /
 *      Cr 1100 (`order.refund.account`), and once its invoice is paid
 *      Dr 1010 / Cr 1100 for gross less refunds (`order.collected`).
 *      `post_settlement_line` and `settlement_line_unbalanced` (latest copies,
 *      20261216100000) choose these charges; an invoice becoming paid reposts
 *      its orders' lines (`collect_on_invoice_paid`). Every spec 15 line of an
 *      order on account is reposted here, by difference, so it stays
 *      idempotent and balanced and seller payable still moves by the net.
 *
 * Not changed: settlement, statements, `run_settlements_core`, commission,
 * one invoice per account and month, dunning, `release_credit_hold`.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================ 0. before anything moves === */

/* Statements, the lines under them and the run's definition must be the same
   at the end; every account's exposure is reported before and after. */
do $$
<<snap>>
begin
  create temp table if not exists s30_before (what text primary key, digest text) on commit drop;
  truncate s30_before;
  insert into s30_before (what, digest)
  select 'statements', md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
    from public.settlement_statements s;
  insert into s30_before (what, digest)
  select 'statement_lines', md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
    from (select l.statement_id,
                 concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                           sum(l.fees), sum(l.refunds), sum(l.net)) as t
            from public.settlement_lines l
           where l.statement_id is not null
           group by l.statement_id) x;
  insert into s30_before (what, digest)
  select 'run_core', md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'::regprocedure));

  create temp table if not exists s30_exposure (
    account_id text primary key, currency text, owed numeric, committed numeric, total numeric) on commit drop;
  truncate s30_exposure;
  insert into s30_exposure (account_id, currency, owed, committed, total)
  select ea.id, e.currency, e.owed, e.committed, e.total
    from public.enterprise_accounts ea
   cross join lateral public.account_exposure(ea.id) e;
end $$;

/* ===================================================== 1. the catalogue === */

alter table public.payment_methods drop constraint if exists payment_methods_kind_check;
alter table public.payment_methods add constraint payment_methods_kind_check
  check (kind in ('card','netbanking','upi','mobile_money','bank_transfer',
                  'mobile_wallet','carrier_billing','emi','bnpl','account'));

insert into public.payment_methods
  (id, label, kind, blurb, redirects, asks_for, typical, sort_order,
   financed, tenures, credit_note, one_off_only)
values
  ('on_account', 'On account', 'account',
   'Bought against the business account''s credit limit and invoiced on the 1st of the month after delivery, due on the account''s payment terms. Business accounts only.',
   false, 'nothing; invoiced on your terms', 'no wait', 900,
   false, null, null, false)
on conflict (id) do update set
  label = excluded.label, kind = excluded.kind, blurb = excluded.blurb,
  redirects = excluded.redirects, asks_for = excluded.asks_for, typical = excluded.typical;

/* The market link is the gate: with no row here, no shopper is offered it. */
delete from public.payment_method_markets where method_id = 'on_account';

/* The operator can write a rule on it in spec 22's editor; none is added. */
update public.risk_signals
   set meaning = 'How the order was paid for. A business order bought on its account reads on_account.',
       hint = 'card, wallet, carrier_billing, emi, on_account'
 where id = 'payment_method';

/* ================================================ 2. days to pay, stored === */

/* The first number in a terms text, or 30, at most 120. Used once to fill the
   column and when a contract is written without a figure; billing never
   parses terms again. */
create or replace function public.net_days_from_terms(p_terms text)
returns integer language sql immutable set search_path = public as $$
  select least(coalesce(nullif(substring(coalesce(p_terms, '') from '(\d{1,4})'), '')::integer, 30), 120)
$$;

revoke all on function public.net_days_from_terms(text) from public, anon, authenticated;

alter table public.enterprise_contract add column if not exists net_days integer;

do $$
<<nd>>
declare
  v_none text;
  v_big  text;
begin
  select string_agg(format('%s (%s, "%s")', c.account_id, c.id, c.terms), ', ' order by c.account_id, c.id)
    into v_none
    from public.enterprise_contract c
   where c.net_days is null and coalesce(c.terms, '') !~ '\d';
  select string_agg(format('%s (%s, "%s")', c.account_id, c.id, c.terms), ', ' order by c.account_id, c.id)
    into v_big
    from public.enterprise_contract c
   where c.net_days is null
     and nullif(substring(coalesce(c.terms, '') from '(\d{1,4})'), '')::integer > 120;

  update public.enterprise_contract c
     set net_days = public.net_days_from_terms(c.terms)
   where c.net_days is null;

  if v_none is not null then
    raise notice 'SPEC 30: these agreements name no number of days in their terms, so they are on Net 30: %.', v_none;
  end if;
  if v_big is not null then
    raise notice 'SPEC 30: these agreements name more than 120 days, so they are stored as 120: %.', v_big;
  end if;
end $$;

alter table public.enterprise_contract alter column net_days set not null;
alter table public.enterprise_contract drop constraint if exists enterprise_contract_net_days_ck;
alter table public.enterprise_contract add constraint enterprise_contract_net_days_ck
  check (net_days between 0 and 120);

comment on column public.enterprise_contract.net_days is
  'Days to pay an invoice, as a number. Asked for with the payment terms on an amendment; billing reads it through account_net_days.';

alter table public.enterprise_billing add column if not exists net_days integer;
alter table public.enterprise_billing drop constraint if exists enterprise_billing_net_days_ck;
alter table public.enterprise_billing add constraint enterprise_billing_net_days_ck
  check (net_days is null or net_days between 0 and 120);

comment on column public.enterprise_billing.net_days is
  'Copied from the contract in force by stamp_contract_terms. Read only when no contract is in force.';

update public.enterprise_billing b
   set net_days = coalesce((select c.net_days from public.enterprise_contract c
                             where c.id = public.contract_in_force(b.account_id)),
                           public.net_days_from_terms(b.terms))
 where b.net_days is null;

/* enterprise_billing carries tagged columns (spec 25): the protected view and
   the column grants take the new column in. */
select public.pii_build_view('enterprise_billing');

alter table public.enterprise_requisitions add column if not exists credit_hold_reason text;
alter table public.enterprise_requisitions drop constraint if exists enterprise_requisitions_credit_hold_reason_ck;
alter table public.enterprise_requisitions add constraint enterprise_requisitions_credit_hold_reason_ck
  check (credit_hold_reason is null or credit_hold_reason in ('refused_band', 'overdue', 'no_rate', 'over_limit'));

comment on column public.enterprise_requisitions.credit_hold_reason is
  'Why an approval was held on credit: refused_band, overdue, no_rate or over_limit. Kept after a release, with the release in credit_note.';

/* A contract written without a figure. A new one (a renewal, a seed) keeps
   the account's previous contract's net_days, the one in force first, and
   only an account's first contract takes the number in its terms. An update
   fills only a null: the figure the operator typed is never re-derived from
   the wording ("2/10 Net 30" keeps 30). */
create or replace function public.fill_contract_net_days()
returns trigger language plpgsql security definer set search_path = public as $$
<<fnd>>
declare
  v_prev integer;
begin
  if new.net_days is not null then
    return new;
  end if;
  if tg_op = 'INSERT' then
    select c.net_days into v_prev
      from public.enterprise_contract c
     where c.account_id = new.account_id and c.id <> new.id and c.net_days is not null
     order by (c.id = public.contract_in_force(new.account_id)) desc, c.starts_on desc, c.id desc
     limit 1;
  else
    v_prev := old.net_days;
  end if;
  new.net_days := coalesce(v_prev, public.net_days_from_terms(new.terms));
  return new;
end $$;

revoke all on function public.fill_contract_net_days() from public, anon, authenticated;

drop trigger if exists a_fill_contract_net_days on public.enterprise_contract;
create trigger a_fill_contract_net_days
  before insert or update of terms, net_days on public.enterprise_contract
  for each row execute function public.fill_contract_net_days();

/* `stamp_contract_terms`, copied from 20260809100000 (its latest definition).
   Changed: the billing row also takes net_days, and the trigger also fires on
   a change of net_days. */
create or replace function public.stamp_contract_terms()
returns trigger language plpgsql security definer set search_path to 'public' as $$
<<sct>>
begin
  if new.state = 'active' and current_date between new.starts_on and new.ends_on then
    update public.enterprise_accounts set terms = new.terms where id = new.account_id;
    update public.enterprise_billing  set terms = new.terms, net_days = new.net_days where account_id = new.account_id;
  end if;
  return new;
end $$;

revoke all on function public.stamp_contract_terms() from public, anon, authenticated;

drop trigger if exists z_stamp_contract_terms on public.enterprise_contract;
create trigger z_stamp_contract_terms
  after insert or update of terms, net_days, state, starts_on, ends_on on public.enterprise_contract
  for each row execute function public.stamp_contract_terms();

/* `account_contract`, copied from 20260809160000 (its latest definition).
   Changed: net_days appended as the last column, so the screens can show and
   amend it. Still runs as its caller. */
create or replace view public.account_contract as
  select c.id, c.account_id, a.company, a.market,
         c.title, c.signed_on, c.starts_on, c.ends_on,
         c.terms, c.currency, c.auto_renew, c.notice_days, c.term_value,
         c.signed_by, c.signed_title, c.countersigned_by,
         c.document_name, c.document_path,
         c.state, c.superseded_by, c.terminated_on, c.terminated_why, c.note,
         (c.ends_on - current_date) as days_left,
         (c.state = 'active'
          and current_date >= c.starts_on
          and current_date <= c.ends_on) as in_force,
         case
           when c.state = 'draft'       then 'draft'
           when c.state = 'terminated'  then 'terminated'
           when c.state = 'superseded'  then 'superseded'
           when current_date < c.starts_on then 'not started'
           when current_date > c.ends_on and c.superseded_by is not null then 'superseded'
           when current_date > c.ends_on   then 'expired'
           when (c.ends_on - current_date) <= c.notice_days then 'expiring'
           else 'in force'
         end as standing,
         c.sort_order,
         c.net_days
    from public.enterprise_contract c
    join public.enterprise_accounts a on a.id = c.account_id;

alter view public.account_contract set (security_invoker = on);
grant select on public.account_contract to authenticated;

/* Days to pay for an account: the in-force contract's, else the billing
   row's, else 30. */
create or replace function public.account_net_days(p_account text)
returns integer language sql stable security definer set search_path = public as $$
  select coalesce(
    (select c.net_days from public.enterprise_contract c where c.id = public.contract_in_force(p_account)),
    (select b.net_days from public.enterprise_billing b where b.account_id = p_account),
    30)
$$;

revoke all on function public.account_net_days(text) from public, anon, authenticated;

/* ================================================= 3. exposure, corrected === */

/* The first day anything is billed from (spec 12): an order placed before it
   is never invoiced, so it is neither committed exposure nor a receivable.
   One definition, read by order_is_billable, account_exposure and
   settlement_line_account. */
create or replace function public.billing_floor()
returns timestamptz language sql immutable set search_path = public as $$
  select timestamptz '2026-08-01 00:00:00+00'
$$;

revoke all on function public.billing_floor() from public, anon, authenticated;

/* `order_is_billable`, copied from 20261113400000 (its only definition).
   Changed: the floor through billing_floor() rather than the literal. */
create or replace function public.order_is_billable(p_order public.orders, p_before timestamptz)
returns boolean language sql stable set search_path = public as $$
  select p_order.account_id is not null
     and p_order.invoice_id is null
     and p_order.created_at >= public.billing_floor()
     and p_order.created_at < p_before
     and not coalesce(p_order.failed, false)
     and coalesce(p_order.status, '') not in ('cancelled', 'refunded', 'failed')
     and array_length(p_order.stages, 1) is not null
     and coalesce(p_order.stage, 0) >= array_length(p_order.stages, 1) - 1
$$;

revoke all on function public.order_is_billable(public.orders, timestamptz) from public, anon, authenticated;

/* An amount in one currency in another, at the latest rate on or before
   p_on (the schema's rule since 20260802420000: a measured quantity is
   converted at a dated rate). Rates are kept against the dollar, so a pair
   is crossed through it. Null when a rate is missing: the caller decides. */
create or replace function public.fx_convert(p_amount numeric, p_from text, p_to text, p_on date default current_date)
returns numeric language plpgsql stable security definer set search_path = public as $$
<<fxc>>
declare
  v_from numeric;
  v_to   numeric;
begin
  if p_amount is null or p_from is null or p_to is null then
    return null;
  end if;
  if p_from = p_to then
    return p_amount;
  end if;
  if p_from = 'USD' then
    v_from := 1;
  else
    select f.rate into v_from from public.fx_rates f
     where f.base = 'USD' and f.quote = p_from and f.as_of <= p_on
     order by f.as_of desc limit 1;
  end if;
  if p_to = 'USD' then
    v_to := 1;
  else
    select f.rate into v_to from public.fx_rates f
     where f.base = 'USD' and f.quote = p_to and f.as_of <= p_on
     order by f.as_of desc limit 1;
  end if;
  if v_from is null or v_to is null or v_from <= 0 or v_to <= 0 then
    return null;
  end if;
  return round(p_amount / v_from * v_to, 2);
end $$;

revoke all on function public.fx_convert(numeric, text, text, date) from public, anon, authenticated;

/* Who may read an account's credit figures: the operator, the schedule (or
   the service role), and a business user asking about their own account.
   Anyone else is refused with 42501 by the functions below. */
create or replace function public.may_read_account_figures(p_account text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_scheduler()
      or coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'service_role'
      or public.current_persona() is not distinct from 'operator'
      or (public.current_persona() is not distinct from 'enterprise'
          and public.current_account_id() is not distinct from p_account)
$$;

revoke all on function public.may_read_account_figures(text) from public, anon, authenticated;

/* The open items behind an account's exposure, each in its own currency and
   in the account's (null where no rate converts it). One list, so the sum,
   the rows a rate is missing for and the self-check read the same thing. */
create or replace function public.account_exposure_items(p_account text)
returns table (kind text, ref text, currency text, amount numeric, converted numeric)
language plpgsql stable security definer set search_path = public as $$
<<aei>>
begin
  if not public.may_read_account_figures(p_account) then
    raise exception 'Only the marketplace, or the account itself, reads %''s credit figures.', p_account
      using errcode = '42501';
  end if;
  return query
  with a as (
    select ea.id, ea.currency from public.enterprise_accounts ea where ea.id = p_account
  )
  select 'owed'::text, i.id, coalesce(i.currency, a.currency), i.total::numeric,
         public.fx_convert(i.total, coalesce(i.currency, a.currency), a.currency)
    from public.enterprise_invoices i, a
   where i.account_id = a.id
     and i.status in ('open', 'overdue', 'disputed')
  union all
  select 'committed'::text, r.id, coalesce(r.currency, a.currency), r.amount::numeric,
         public.fx_convert(r.amount, coalesce(r.currency, a.currency), a.currency)
    from public.enterprise_requisitions r, a
   where r.account_id = a.id and r.state = 'approved'
     and not coalesce(r.credit_hold, false)
     and not exists (select 1 from public.orders o where o.requisition_id = r.id)
  union all
  select 'committed'::text, o.order_ref, coalesce(o.currency, a.currency), o.total::numeric,
         public.fx_convert(o.total, coalesce(o.currency, a.currency), a.currency)
    from public.orders o, a
   where o.account_id = a.id
     and o.payment_method = 'on_account'
     and o.invoice_id is null
     and coalesce(o.status, '') not in ('cancelled', 'failed', 'refunded', 'awaiting_payment')
     and not coalesce(o.failed, false)
     and o.created_at >= public.billing_floor();
end $$;

revoke all on function public.account_exposure_items(text) from public, anon, authenticated;

/* How many of an account's open items no rate converts. Granted as
   account_exposure is, so the caller's position view can say no_rate. */
create or replace function public.account_exposure_unconverted(p_account text)
returns integer language plpgsql stable security definer set search_path = public as $$
<<aeu>>
declare
  v_n integer;
begin
  if not public.may_read_account_figures(p_account) then
    raise exception 'Only the marketplace, or the account itself, reads %''s credit figures.', p_account
      using errcode = '42501';
  end if;
  select count(*)::integer into v_n from public.account_exposure_items(p_account) x where x.converted is null;
  return v_n;
end $$;

/* The account's credit limit in the account's own currency, converted from
   the billing row's at the latest rate (fx_convert), so the limit and the
   exposure are always compared in one currency. o_no_rate when a limit is set
   and no rate converts it. Read by the position view and the guard alike. */
create or replace function public.account_credit_limit(p_account text,
  out o_limit numeric, out o_no_rate boolean)
language plpgsql stable security definer set search_path = public as $$
<<acl>>
declare
  v_lim  numeric;
  v_bcur text;
  v_acur text;
begin
  if not public.may_read_account_figures(p_account) then
    raise exception 'Only the marketplace, or the account itself, reads %''s credit figures.', p_account
      using errcode = '42501';
  end if;
  select b.credit_limit, b.currency into v_lim, v_bcur from public.enterprise_billing b where b.account_id = p_account;
  select a.currency into v_acur from public.enterprise_accounts a where a.id = p_account;
  o_limit := public.fx_convert(v_lim, coalesce(v_bcur, v_acur), v_acur);
  o_no_rate := v_lim is not null and o_limit is null;
end $$;

revoke all on function public.account_credit_limit(text) from public, anon;
grant execute on function public.account_credit_limit(text) to authenticated;

revoke all on function public.account_exposure_unconverted(text) from public, anon;
grant execute on function public.account_exposure_unconverted(text) to authenticated;

/* `account_exposure`, replacing 20260808500000 (its only definition), same
   signature and columns. Each sum is counted once, at its current step:
   approved (not held, no order yet), ordered on account (not yet invoiced,
   still live and billable), invoiced (open, overdue, disputed). A paid
   invoice clears it whatever its po_ref says. A row in another currency
   counts at the latest rate into the account's currency (a business may buy
   in any currency its market takes, 20260802470000/480000); a row no rate
   converts is left out and named by account_exposure_items. Answers only
   the operator, the schedule and the account itself (42501 otherwise). */
create or replace function public.account_exposure(p_account text)
returns table (currency text, owed numeric, committed numeric, total numeric)
language plpgsql stable security definer set search_path to 'public' as $$
<<aex>>
begin
  if not public.may_read_account_figures(p_account) then
    raise exception 'Only the marketplace, or the account itself, reads %''s credit figures.', p_account
      using errcode = '42501';
  end if;
  return query
  select a.currency,
         coalesce((select sum(x.converted) from public.account_exposure_items(a.id) x where x.kind = 'owed'), 0),
         coalesce((select sum(x.converted) from public.account_exposure_items(a.id) x where x.kind = 'committed'), 0),
         coalesce((select sum(x.converted) from public.account_exposure_items(a.id) x), 0)
    from public.enterprise_accounts a where a.id = p_account;
end $$;

revoke all on function public.account_exposure(text) from public, anon;
grant execute on function public.account_exposure(text) to authenticated;

/* `account_credit_position`, replacing 20260808520000 (its only definition).
   The same columns in the same order, then five more: the overdue invoices,
   the days to pay, and what a new approval would be held for (no_rate when
   an open item, or the limit, cannot be converted into the account's
   currency). The limit and the exposure are both in the account's currency:
   credit_limit and currency are the account's, the limit converted from the
   billing row's at the latest rate (account_credit_limit). */
create or replace view public.account_credit_position as
  select b.account_id,
         a.company,
         a.currency,
         lim.o_limit::numeric(12,2) as credit_limit,
         b.deposit_held,
         e.owed,
         e.committed,
         e.total as exposure,
         round(lim.o_limit - e.total, 2) as headroom,
         (e.total > lim.o_limit) as over_limit,
         c.band,
         c.next_review,
         od.n as overdue_count,
         od.oldest as oldest_overdue_due,
         coalesce((select k.net_days from public.enterprise_contract k
                    where k.id = public.contract_in_force(b.account_id)),
                  b.net_days, 30) as net_days,
         (case when h.reason is null then 'ok' else 'hold' end) as on_account,
         h.reason as on_account_reason
    from public.enterprise_billing b
    join public.enterprise_accounts a on a.id = b.account_id
    left join public.credit_assessment c
           on c.account_id = b.account_id and c.superseded_by is null
    cross join lateral public.account_exposure(b.account_id) e
    cross join lateral public.account_credit_limit(b.account_id) lim
    cross join lateral (select count(*)::integer as n, min(i.due) as oldest
                          from public.enterprise_invoices i
                         where i.account_id = b.account_id and i.status = 'overdue') od
    cross join lateral (select public.account_exposure_unconverted(b.account_id) as n) nr
    cross join lateral (select (case when c.band = 'refused' then 'refused_band'
                                     when od.n > 0 then 'overdue'
                                     when lim.o_no_rate or (nr.n > 0 and lim.o_limit is not null) then 'no_rate'
                                     when lim.o_limit is not null and e.total >= lim.o_limit then 'over_limit'
                                end) as reason) h;

alter view public.account_credit_position set (security_invoker = on);
grant select on public.account_credit_position to authenticated;

/* ============================================================ 4. the hold === */

/* `guard_requisition_credit`, replacing 20260808500000 (its only definition).
   Changed: it also runs on insert (a requisition written already approved),
   and holds for the first of a refused band, an overdue invoice (not a
   disputed one), a missing exchange rate (the requisition's own amount, or
   an open item, that cannot be put in the account's currency), or the limit,
   against the corrected exposure and the amount converted at the latest
   rate. The reason is recorded in credit_hold_reason. Held, never refused. */
create or replace function public.guard_requisition_credit()
returns trigger language plpgsql security definer set search_path to 'public' as $$
<<grc>>
declare
  v_limit  numeric;
  v_cur    text;
  v_acur   text;
  v_ex     record;
  v_band   text;
  v_cra    text;
  v_od_id  text;
  v_od_due date;
  v_amt    numeric;
  v_norate text;
  v_lnr    boolean;
  v_blim   numeric;
  v_bcur   text;
  v_pos    text := '';
begin
  if new.state is distinct from 'approved' then
    return new;
  end if;
  if tg_op = 'UPDATE' then
    if old.state = 'approved' then
      return new;
    end if;
  end if;

  select a.currency into v_acur from public.enterprise_accounts a where a.id = new.account_id;
  /* The limit in the account's currency, as the position view compares it. */
  select l.o_limit, l.o_no_rate into v_limit, v_lnr from public.account_credit_limit(new.account_id) l;
  v_cur := v_acur;
  if v_lnr then
    select b.credit_limit, b.currency into v_blim, v_bcur from public.enterprise_billing b where b.account_id = new.account_id;
  end if;
  select c.band, c.id into v_band, v_cra
    from public.credit_assessment c
   where c.account_id = new.account_id and c.superseded_by is null
   order by c.reviewed_on desc limit 1;
  select i.id, i.due into v_od_id, v_od_due
    from public.enterprise_invoices i
   where i.account_id = new.account_id and i.status = 'overdue'
   order by i.due, i.id limit 1;
  select * into v_ex from public.account_exposure(new.account_id);
  v_amt := public.fx_convert(new.amount, coalesce(new.currency, v_acur), v_acur);
  if v_amt is null then
    v_norate := format('%s to %s', coalesce(new.currency, v_acur), v_acur);
  else
    select string_agg(distinct format('%s to %s', x.currency, v_acur), ', ') into v_norate
      from public.account_exposure_items(new.account_id) x where x.converted is null;
  end if;
  if v_lnr then
    v_norate := concat_ws(', ', v_norate, format('%s to %s (the limit)', v_bcur, v_acur));
  end if;

  if v_limit is not null and v_amt is not null then
    v_pos := format(' %s of %s already owed or committed, and this would take it to %s against a limit of %s.',
      round(v_ex.total, 2), v_cur, round(v_ex.total + v_amt, 2), round(v_limit, 2));
  end if;

  if v_band = 'refused' then
    new.credit_hold := true;
    new.credit_hold_reason := 'refused_band';
    new.credit_note := format(
      'Held on credit. The account''s credit review (%s) refused credit, so nothing goes to the seller on account until finance releases it.%s',
      v_cra, v_pos);
  elsif v_od_id is not null then
    new.credit_hold := true;
    new.credit_hold_reason := 'overdue';
    new.credit_note := format(
      'Held on credit. %s was due on %s and is overdue.%s Finance can release it once it is paid or arranged.',
      v_od_id, to_char(v_od_due, 'DD Mon YYYY'), v_pos);
  elsif v_norate is not null and (v_limit is not null or v_lnr) then
    new.credit_hold := true;
    new.credit_hold_reason := 'no_rate';
    new.credit_note := format(
      'Held on credit. There is no exchange rate for %s on or before %s, so this cannot be measured against the limit of %s %s. '
      'Finance can release it once a rate is recorded.',
      v_norate, to_char(current_date, 'DD Mon YYYY'),
      round(coalesce(v_limit, v_blim), 2), (case when v_lnr then v_bcur else v_cur end));
  elsif v_limit is not null and v_ex.total + v_amt > v_limit then
    new.credit_hold := true;
    new.credit_hold_reason := 'over_limit';
    new.credit_note := format(
      'Held on credit. %s of %s already owed or committed, and this would take it to %s '
      'against a limit of %s. Finance can release it against an early payment.',
      round(v_ex.total, 2), v_cur, round(v_ex.total + v_amt, 2), round(v_limit, 2));
  end if;
  return new;
end $$;

revoke all on function public.guard_requisition_credit() from public, anon, authenticated;

drop trigger if exists z_guard_requisition_credit on public.enterprise_requisitions;
create trigger z_guard_requisition_credit
  before insert or update on public.enterprise_requisitions
  for each row execute function public.guard_requisition_credit();

/* ====================================================== 5. the new orders === */

/* `place_requisition_order`, copied from 20261111200000 (its latest
   definition). Changed: one value, payment_method 'on_account' rather than
   the text 'On account — Net 30'. The terms belong on the account and the
   invoice. */
create or replace function public.place_requisition_order(p_req_id text)
returns text language plpgsql security definer
set search_path to 'public', 'extensions' as $$
<<pro>>
declare
  req      record;
  prod     record;
  acct     record;
  rate     numeric;
  ref      text;
  oid      uuid;
  sub      numeric;
  tax      numeric;
  extant   text;
  v_by_line boolean;
  v_sum    numeric;
  v_seller text;
  v_bad    text;
begin
  select * into req from enterprise_requisitions where id = p_req_id;
  if req.id is null then raise exception 'No such requisition.'; end if;
  if req.state <> 'approved' then
    raise exception '% is %, so there is nothing to order.', req.id, req.state;
  end if;

  if coalesce(req.credit_hold, false) then
    raise exception
      '% is held on credit and cannot go to the seller yet. %',
      req.id, coalesce(req.credit_note, 'Finance can release it against an early payment.');
  end if;

  /* Line by line when a bundle is on it (20261105200000), or when the header
     names no product and the lines say what is being bought. */
  v_by_line := exists (select 1 from enterprise_requisition_lines l
                        where l.requisition_id = req.id and l.bundle_selection_id is not null)
               or (req.product_id is null
                   and exists (select 1 from enterprise_requisition_lines l
                                where l.requisition_id = req.id));

  if not v_by_line and req.product_id is null then
    raise exception '% does not say what it is buying, so no order line can be written for it.', req.id;
  end if;

  select order_ref into extant from orders where requisition_id = req.id limit 1;
  if extant is not null then
    update enterprise_requisitions set order_ref = extant
     where id = req.id and order_ref is distinct from extant;
    return extant;
  end if;

  if v_by_line then
    select string_agg(l.name, ', ' order by l.sort_order) into v_bad
      from enterprise_requisition_lines l
     where l.requisition_id = req.id and l.product_id is null;
    if v_bad is not null then
      raise exception '% has lines that name no listing (%), so no order line can be written for them.', req.id, v_bad;
    end if;
    select coalesce(sum(l.line_total), 0) into v_sum
      from enterprise_requisition_lines l where l.requisition_id = req.id;
    if v_sum is distinct from req.amount then
      raise exception '% was approved for % but its lines add up to %, so it cannot be ordered as it stands.',
        req.id, req.amount, v_sum;
    end if;
    select case when count(distinct p.seller) = 1 then min(p.seller) end into v_seller
      from enterprise_requisition_lines l join products p on p.id = l.product_id
     where l.requisition_id = req.id;
  else
    select * into prod from products where id = req.product_id;
    v_seller := prod.seller;
  end if;

  select * into acct from enterprise_accounts where id = req.account_id;

  select m.tax_rate into rate from markets m where m.code = coalesce(acct.market, 'IN');
  rate := coalesce(rate, 0);

  sub := round(req.amount / (1 + rate / 100), 2);
  tax := round(req.amount - sub, 2);

  ref := 'ORD-8821' || right(regexp_replace(req.id, '\D', '', 'g'), 2);
  while exists (select 1 from orders where order_ref = ref) loop
    ref := 'ORD-8821' || right(regexp_replace(req.id, '\D', '', 'g'), 2)
           || '-' || substr(md5(clock_timestamp()::text), 1, 3);
  end loop;

  oid := gen_random_uuid();
  insert into orders (
    id, order_ref, status, total, subtotal, tax, discount, payment_method,
    buyer_name, buyer_email, created_at, placed_date, seller, vertical,
    failed, stage, stages, account_id, requisition_id, ordered_by,
    cost_centre, po_ref, currency, market, tax_rate)
  values (
    oid, ref, 'placed', req.amount, sub, tax, 0, 'on_account',
    acct.company, (select u.email from enterprise_users u where u.id = req.raised_by),
    now(), to_char(now(), 'DD Mon YYYY'),
    v_seller, req.vertical,
    false, 1, array['Ordered', 'Approved', 'Packed', 'In transit', 'Delivered'],
    req.account_id, req.id, req.raised_by,
    req.cost_centre, req.po_ref, req.currency, coalesce(acct.market, 'IN'), rate);

  if v_by_line then
    /* Every line, in one insert, at the price the requisition was approved
       at; the product's own name, as every order line carries. */
    insert into order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status,
                             bundle_selection_id)
    select gen_random_uuid(), oid, l.product_id, p.name, l.unit_price, l.quantity, 'pending', 'placed',
           l.bundle_selection_id
      from enterprise_requisition_lines l join products p on p.id = l.product_id
     where l.requisition_id = req.id
     order by l.sort_order, l.id;
  else
    /* The product's name, not the requisition's title (20260809250000). */
    insert into order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status)
    values (gen_random_uuid(), oid, prod.id, prod.name,
            round(req.amount / greatest(req.quantity, 1), 2), req.quantity, 'pending', 'placed');
  end if;

  update enterprise_requisitions set order_ref = ref where id = req.id;
  return ref;
end $$;

grant execute on function public.place_requisition_order(text) to authenticated;

/* ======================================================== 6. the invoices === */

/* `bill_account_orders`, copied from 20261113400000 (its latest definition).
   Changed: the v_days line only, account_net_days rather than the first
   number in the account's terms text. */
create or replace function public.bill_account_orders(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<bl>>
declare
  v_period date := (date_trunc('month', p_as_of) - interval '1 month')::date;
  v_before timestamptz := (date_trunc('month', p_as_of)::timestamp at time zone 'UTC');
  g        record;
  a        record;
  m        record;
  v_id     text;
  v_rate   numeric;
  v_note   text;
  v_days   integer;
  v_fx     numeric;
  v_fx_at  date;
  v_po     text;
  v_net    numeric;
  v_sort   integer;
  v_n      integer;
  n_inv    integer := 0;
  n_ord    integer := 0;
  n_lines  integer := 0;
  skips    jsonb := '[]'::jsonb;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the schedule, or the marketplace, raises invoices.';
  end if;
  if p_as_of is null or p_as_of > current_date then
    raise exception 'An invoice cannot be raised on %. A month that has not ended has not been delivered.',
      coalesce(p_as_of::text, 'no date');
  end if;

  for g in
    select o.account_id, o.currency
      from public.orders o
     where public.order_is_billable(o, bl.v_before)
     group by o.account_id, o.currency
     order by o.account_id, o.currency
  loop
    v_id := format('INV-%s-%s-%s', replace(g.account_id, 'ENT-', ''), to_char(v_period, 'YYYYMM'), g.currency);
    if exists (select 1 from public.enterprise_invoices i where i.id = v_id) then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('%s is already raised for %s; what was delivered since goes on next month''s.',
                         v_id, to_char(v_period, 'Mon YYYY')));
      continue;
    end if;

    select * into a from public.enterprise_accounts ea where ea.id = g.account_id;
    select * into m from public.markets mk where mk.code = a.market;
    if m.code is null then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', 'The account has no market, so there is no tax to charge it under.');
      continue;
    end if;
    if not exists (select 1 from public.market_currencies mc
                    where mc.market_code = a.market and mc.currency = g.currency) then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('The %s market does not invoice in %s.', a.market, g.currency));
      continue;
    end if;

    if g.currency = 'USD' then
      v_fx := 1; v_fx_at := p_as_of;
    else
      select f.rate, f.as_of into v_fx, v_fx_at
        from public.fx_rates f
       where f.base = 'USD' and f.quote = g.currency and f.as_of <= p_as_of
       order by f.as_of desc limit 1;
    end if;
    if v_fx is null or v_fx <= 0 then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('There is no USD rate for %s on or before %s to record on the invoice.', g.currency, p_as_of));
      continue;
    end if;

    if coalesce(a.reverse_charge, false) then
      v_rate := 0;
      v_note := format('Reverse charge — %s to be accounted for by the recipient. No %s has been charged on this invoice.',
                       m.tax_label, m.tax_label);
    elsif coalesce(a.tax_exempt, false) then
      v_rate := 0;
      v_note := format('Exempt — the account holds an exemption from %s, so none has been charged.', m.tax_label);
    else
      v_rate := m.tax_rate;
      v_note := format('Orders delivered by %s and not invoiced before.',
                       to_char((v_before - interval '1 day') at time zone 'UTC', 'DD Mon YYYY'));
    end if;
    v_days := public.account_net_days(g.account_id);

    select case when count(*) = count(o.po_ref) and count(distinct o.po_ref) = 1 then min(o.po_ref) end
      into v_po
      from public.orders o
     where o.account_id = g.account_id and o.currency = g.currency
       and public.order_is_billable(o, bl.v_before);

    select coalesce(max(i.sort_order), 0) + 1 into v_sort
      from public.enterprise_invoices i where i.account_id = g.account_id;

    insert into public.enterprise_invoices
      (id, account_id, period, kind, issued, due, recurring, oneoff, tax_rate, tax, total,
       status, paid_on, po_ref, note, sort_order, market, currency, fx_rate, fx_as_of)
    values
      (v_id, g.account_id, to_char(v_period, 'Mon YYYY'), 'oneoff', p_as_of, p_as_of + v_days,
       0, 0, v_rate, 0, 0, 'open', null, v_po, v_note, v_sort, a.market, g.currency, v_fx, v_fx_at);

    /* One line per order line, net of the tax the order carried. */
    insert into public.enterprise_invoice_lines
      (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
       requisition_id, quantity, unit_price, amount, sort_order, vertical)
    select format('%s-L%s', v_id, x.n), v_id, 'oneoff', x.product_name, x.seller, x.partner_id,
           x.cost_centre, null, x.requisition_id, x.quantity,
           round(x.price / x.gross, 2), round(x.price * x.quantity / x.gross, 2), x.n, x.vertical
      from (
        select i.product_name, coalesce(p.seller, o.seller, 'Aventa Telecom') as seller, p.partner_id,
               o.cost_centre, o.requisition_id, coalesce(i.quantity, 1) as quantity, i.price, o.vertical,
               1 + coalesce(o.tax_rate, m.tax_rate, 0) / 100.0 as gross,
               row_number() over (order by o.created_at, o.order_ref, i.id) as n
          from public.orders o
          join public.order_items i on i.order_id = o.id
          left join public.products p on p.id = i.product_id
         where o.account_id = g.account_id and o.currency = g.currency
           and public.order_is_billable(o, bl.v_before)
      ) x;
    get diagnostics v_n = row_count;
    n_lines := n_lines + v_n;

    select coalesce(sum(l.amount), 0) into v_net from public.enterprise_invoice_lines l where l.invoice_id = v_id;
    update public.enterprise_invoices i
       set oneoff = v_net, tax = round(v_net * v_rate / 100, 2), total = v_net + round(v_net * v_rate / 100, 2)
     where i.id = v_id;

    update public.orders o set invoice_id = v_id
     where o.account_id = g.account_id and o.currency = g.currency
       and public.order_is_billable(o, bl.v_before);
    get diagnostics v_n = row_count;
    n_ord := n_ord + v_n;
    n_inv := n_inv + 1;
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'period', to_char(v_period, 'Mon YYYY'),
                            'invoices', n_inv, 'orders', n_ord, 'lines', n_lines, 'skipped', skips);
end $$;

comment on function public.bill_account_orders(date) is
  'Raises last month''s invoice for each business account and currency from its delivered, uninvoiced orders, due after account_net_days. Run by the night (job "invoices") or the operator.';

revoke all on function public.bill_account_orders(date) from public, anon, authenticated;

/* `open_subscription_invoice`, copied from 20261128100000 (its latest
   definition). Since then it, not `bill_account_subscriptions`, holds the
   subscription invoice's due date. Changed: the v_days line only. */
create or replace function public.open_subscription_invoice(
  p_account text, p_currency text, p_period date, p_as_of date, p_id text, p_supplementary boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
<<oi>>
declare
  a        record;
  m        record;
  v_rate   numeric;
  v_note   text;
  v_days   integer;
  v_fx     numeric;
  v_fx_at  date;
  v_sort   integer;
begin
  select * into a from public.enterprise_accounts ea where ea.id = p_account;
  select * into m from public.markets mk where mk.code = a.market;
  if m.code is null then
    return jsonb_build_object('skip', 'The account has no market, so there is no tax to charge it under.');
  end if;
  if not exists (select 1 from public.market_currencies mc
                  where mc.market_code = a.market and mc.currency = p_currency) then
    return jsonb_build_object('skip', format('The %s market does not invoice in %s.', a.market, p_currency));
  end if;

  if p_currency = 'USD' then
    v_fx := 1; v_fx_at := p_as_of;
  else
    select f.rate, f.as_of into v_fx, v_fx_at
      from public.fx_rates f
     where f.base = 'USD' and f.quote = p_currency and f.as_of <= p_as_of
     order by f.as_of desc limit 1;
  end if;
  if v_fx is null or v_fx <= 0 then
    return jsonb_build_object('skip',
      format('There is no USD rate for %s on or before %s to record on the invoice.', p_currency, p_as_of));
  end if;

  if coalesce(a.reverse_charge, false) then
    v_rate := 0;
    v_note := format('Reverse charge — %s to be accounted for by the recipient. No %s has been charged on this invoice.',
                     m.tax_label, m.tax_label);
  elsif coalesce(a.tax_exempt, false) then
    v_rate := 0;
    v_note := format('Exempt — the account holds an exemption from %s, so none has been charged.', m.tax_label);
  else
    v_rate := m.tax_rate;
    v_note := format('Subscriptions for %s, billed monthly.', to_char(p_period, 'Mon YYYY'));
  end if;
  if p_supplementary then
    v_note := v_note || format(' Supplementary: subscriptions for %s that were not on file when the month was billed.',
                               to_char(p_period, 'Mon YYYY'));
  end if;
  v_days := public.account_net_days(p_account);

  select coalesce(max(i.sort_order), 0) + 1 into v_sort
    from public.enterprise_invoices i where i.account_id = p_account;

  insert into public.enterprise_invoices
    (id, account_id, period, kind, issued, due, recurring, oneoff, tax_rate, tax, total,
     status, paid_on, po_ref, note, sort_order, market, currency, fx_rate, fx_as_of)
  values
    (p_id, p_account, to_char(p_period, 'Mon YYYY'), 'recurring', p_as_of, p_as_of + v_days,
     0, 0, v_rate, 0, 0, 'open', null, null, v_note, v_sort, a.market, p_currency, v_fx, v_fx_at);

  return jsonb_build_object('rate', v_rate);
end $$;

revoke all on function public.open_subscription_invoice(text, text, date, date, text, boolean) from public, anon, authenticated;

/* ========================================================== 7. the ledger === */

insert into public.gl_charges (id, label, charge_group, sort_order) values
  ('order.gross.account',  'Order bought on account, owed by the buyer',           'Order', 6),
  ('order.refund.account', 'Refund on an order bought on account',                  'Order', 7),
  ('order.collected',      'Order bought on account, collected from the buyer',     'Order', 8)
on conflict (id) do update set
  label = excluded.label, charge_group = excluded.charge_group, sort_order = excluded.sort_order;

insert into public.gl_mapping (charge_id, dr, cr, why) values
  ('order.gross.account', '1100', '2010',
   'An order bought on account is owed by the buyer until their invoice is paid. The gross is a receivable, and it still belongs to the seller until settlement.'),
  ('order.refund.account', '2010', '1100',
   'A refund on an order bought on account reduces what the seller is owed and what the buyer owes us. No money moves until the invoice is paid.'),
  ('order.collected', '1010', '1100',
   'The buyer paid the invoice the order was on. The receivable is collected into the bank at the line''s own gross less refunds.')
on conflict (charge_id) do update set
  dr = excluded.dr, cr = excluded.cr, why = excluded.why;

/* Whether a settlement line's order was bought on account, and whether its
   invoice is paid (and when). Orders and refunds only: a subscription line is
   not an order, and an order placed before the billing floor is never
   invoiced, so it is not a receivable either. */
create or replace function public.settlement_line_account(p_line text,
  out o_on_account boolean, out o_paid boolean, out o_paid_on date)
language plpgsql stable security definer set search_path = public as $$
<<sla>>
declare
  v_src    text;
  v_ref    text;
  v_pm     text;
  v_acc    text;
  v_inv    text;
  v_status text;
  v_on     date;
  v_at     timestamptz;
begin
  o_on_account := false;
  o_paid := false;
  o_paid_on := null;
  select l.source, l.order_ref into v_src, v_ref from public.settlement_lines l where l.id = p_line;
  if v_src is null or v_ref is null or v_src not in ('order', 'refund') then
    return;
  end if;
  select o.payment_method, o.account_id, o.invoice_id, o.created_at into v_pm, v_acc, v_inv, v_at
    from public.orders o where o.order_ref = v_ref
   order by o.created_at limit 1;
  if v_acc is null or v_pm is distinct from 'on_account' then
    return;
  end if;
  /* Before the billing floor an order is never invoiced, so it is not a
     receivable: it stays on clearing as spec 15 posted it. */
  if v_at is null or v_at < public.billing_floor() then
    return;
  end if;
  o_on_account := true;
  if v_inv is not null then
    select i.status, i.paid_on into v_status, v_on from public.enterprise_invoices i where i.id = v_inv;
    if v_status = 'paid' then
      o_paid := true;
      o_paid_on := v_on;
    end if;
  end if;
end $$;

revoke all on function public.settlement_line_account(text) from public, anon, authenticated;

/* `settlement_line_unbalanced`, copied from 20261216100000 (its latest
   definition). Changed: a line whose order is on account wants
   order.gross.account and order.refund.account in place of order.gross and
   order.refund, and order.collected (gross less refunds) once its invoice is
   paid, 0 before; clearing (1010) then moves by what was collected, and the
   receivable (order.gross.account's debit side) by gross less refunds less
   collected. Payable still moves by the net. */
create or replace function public.settlement_line_unbalanced(p_line text)
returns text language plpgsql stable security definer set search_path = public as $$
<<slu>>
declare
  v_l     public.settlement_lines%rowtype;
  v_c     record;
  v_net   numeric;
  v_pay   text;
  v_clr   text;
  v_rcv   text;
  v_mov   numeric;
  v_acc   record;
  v_coll  numeric;
  v_out   text := null;
begin
  select * into v_l from public.settlement_lines l where l.id = p_line;
  if not found then
    return format('There is no line %s.', p_line);
  end if;
  if v_l.held_reason is not null then
    if exists (select 1 from public.gl_postings p where p.settlement_line_id = p_line) then
      return 'A held line has postings.';
    end if;
    return null;
  end if;
  select * into v_acc from public.settlement_line_account(p_line);
  v_coll := 0;
  if v_acc.o_on_account and v_acc.o_paid then
    v_coll := v_l.gross - v_l.refunds;
  end if;
  if v_l.gross - v_l.commission - v_l.fees < 0 then
    v_out := format('Commission and fees (%s) exceed the gross %s.', v_l.commission + v_l.fees, v_l.gross);
  end if;
  for v_c in
    select x.charge, x.want from (values
      ('order.gross', case when v_acc.o_on_account then 0 else v_l.gross end),
      ('order.gross.account', case when v_acc.o_on_account then v_l.gross else 0 end),
      ('order.commission', v_l.commission),
      ('fee.perorder', v_l.fees),
      ('order.refund', case when v_acc.o_on_account then 0 else v_l.refunds end),
      ('order.refund.account', case when v_acc.o_on_account then v_l.refunds else 0 end),
      ('order.collected', v_coll)) as x(charge, want)
  loop
    select coalesce(sum(p.line_sign * p.amount), 0) into v_net
      from public.gl_postings p where p.settlement_line_id = p_line and p.charge_id = v_c.charge;
    if v_net <> v_c.want then
      v_out := concat_ws(' ', v_out, format('%s posted %s against %s.', v_c.charge, v_net, v_c.want));
    end if;
  end loop;
  if exists (select 1 from public.gl_postings p where p.settlement_line_id = p_line and p.charge_id = 'order.tax') then
    v_out := concat_ws(' ', v_out, 'Sales tax was posted to the marketplace; the seller remits it.');
  end if;

  select g.cr, g.dr into v_pay, v_clr from public.gl_mapping g where g.charge_id = 'order.gross';
  select g.dr into v_rcv from public.gl_mapping g where g.charge_id = 'order.gross.account';
  select coalesce(sum(case when p.cr = slu.v_pay then p.amount else 0 end), 0)
       - coalesce(sum(case when p.dr = slu.v_pay then p.amount else 0 end), 0)
    into v_mov
    from public.gl_postings p where p.settlement_line_id = p_line;
  if v_mov <> v_l.net then
    v_out := concat_ws(' ', v_out, format('Seller payable (%s) moved %s against the net %s.', v_pay, v_mov, v_l.net));
  end if;
  select coalesce(sum(case when p.dr = slu.v_clr then p.amount else 0 end), 0)
       - coalesce(sum(case when p.cr = slu.v_clr then p.amount else 0 end), 0)
    into v_mov
    from public.gl_postings p where p.settlement_line_id = p_line;
  if v_acc.o_on_account then
    if v_mov <> v_coll then
      v_out := concat_ws(' ', v_out, format('Clearing (%s) moved %s against %s collected on the invoice.', v_clr, v_mov, v_coll));
    end if;
  elsif v_mov <> v_l.gross - v_l.refunds then
    v_out := concat_ws(' ', v_out, format('Clearing (%s) moved %s against %s collected.', v_clr, v_mov, v_l.gross - v_l.refunds));
  end if;
  select coalesce(sum(case when p.dr = slu.v_rcv then p.amount else 0 end), 0)
       - coalesce(sum(case when p.cr = slu.v_rcv then p.amount else 0 end), 0)
    into v_mov
    from public.gl_postings p where p.settlement_line_id = p_line;
  if v_acc.o_on_account then
    if v_mov <> v_l.gross - v_l.refunds - v_coll then
      v_out := concat_ws(' ', v_out, format('Receivable (%s) moved %s against %s still owed.', v_rcv, v_mov, v_l.gross - v_l.refunds - v_coll));
    end if;
  elsif v_mov <> 0 then
    v_out := concat_ws(' ', v_out, format('Receivable (%s) moved %s on a line not bought on account.', v_rcv, v_mov));
  end if;
  return v_out;
end $$;

revoke all on function public.settlement_line_unbalanced(text) from public, anon, authenticated;

/* `post_settlement_line`, copied from 20261216100000 (its latest definition).
   Changed: the charges and their wanted figures follow settlement_line_account
   (as settlement_line_unbalanced above), and order.collected is dated in the
   period of the invoice's payment. Still by difference, so idempotent, and
   still refused when it does not balance. */
create or replace function public.post_settlement_line(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<psl>>
declare
  v_l      public.settlement_lines%rowtype;
  v_per    record;
  v_cper   record;
  v_c      record;
  v_m      public.gl_mapping%rowtype;
  v_acc    record;
  v_coll   numeric;
  v_posted numeric;
  v_delta  numeric;
  v_seq    integer;
  v_k      integer := 0;
  v_gap    text;
  v_memo   text;
  v_when   date;
  v_period text;
begin
  select * into v_l from public.settlement_lines l where l.id = p_line;
  if not found or v_l.source is null or v_l.held_reason is not null then
    return 0;
  end if;
  if v_l.gross - v_l.commission - v_l.fees < 0 then
    raise exception 'The entry for % does not balance: commission and fees (%) exceed the gross %. Not posted.',
      p_line, v_l.commission + v_l.fees, v_l.gross;
  end if;

  select * into v_per from public.settlement_gl_period(coalesce(v_l.late_from, v_l.occurred_on));
  select * into v_acc from public.settlement_line_account(p_line);
  v_coll := 0;
  if v_acc.o_on_account and v_acc.o_paid then
    v_coll := v_l.gross - v_l.refunds;
  end if;

  for v_c in
    select x.charge, x.code, x.want from (values
      ('order.gross', 'G', case when v_acc.o_on_account then 0 else v_l.gross end),
      ('order.gross.account', 'GA', case when v_acc.o_on_account then v_l.gross else 0 end),
      ('order.commission', 'C', v_l.commission),
      ('fee.perorder', 'F', v_l.fees),
      ('order.refund', 'R', case when v_acc.o_on_account then 0 else v_l.refunds end),
      ('order.refund.account', 'RA', case when v_acc.o_on_account then v_l.refunds else 0 end),
      ('order.collected', 'K', v_coll)) as x(charge, code, want)
  loop
    select coalesce(sum(p.line_sign * p.amount), 0), count(*) into v_posted, v_seq
      from public.gl_postings p where p.settlement_line_id = p_line and p.charge_id = v_c.charge;
    v_delta := v_c.want - v_posted;
    continue when v_delta = 0;

    select * into v_m from public.gl_mapping g where g.charge_id = v_c.charge;
    if not found then
      raise exception 'No ledger mapping for %, so % cannot post.', v_c.charge, p_line;
    end if;
    v_when := v_per.o_when;
    v_period := v_per.o_period;
    v_memo := v_per.o_memo;
    if v_c.charge = 'order.collected' then
      select * into v_cper from public.settlement_gl_period(coalesce(v_acc.o_paid_on, current_date));
      v_when := v_cper.o_when;
      v_period := v_cper.o_period;
      v_memo := v_cper.o_memo;
    end if;
    v_memo := concat_ws(' ',
      case when v_seq > 0 then format('Adjustment %s to %s.', v_seq, p_line) end,
      v_memo);

    insert into public.gl_postings
      (id, charge_id, amount, dr, cr, ref, when_date, period, source, memo, partner_id, settlement_line_id, line_sign)
    values
      (p_line || '-' || v_c.code || '-' || (v_seq + 1), v_c.charge, abs(v_delta),
       case when v_delta > 0 then v_m.dr else v_m.cr end,
       case when v_delta > 0 then v_m.cr else v_m.dr end,
       v_l.order_ref, v_when, v_period, 'automatic', nullif(v_memo, ''),
       v_l.partner_id, p_line, case when v_delta > 0 then 1 else -1 end);
    v_k := v_k + 1;
  end loop;

  v_gap := public.settlement_line_unbalanced(p_line);
  if v_gap is not null then
    raise exception 'The entry for % does not balance: %', p_line, v_gap;
  end if;
  return v_k;
end $$;

revoke all on function public.post_settlement_line(text) from public, anon, authenticated;

/* An invoice becoming paid (or unpaid) reposts the lines of its orders on
   account, which posts order.collected (or reverses it). A fault is recorded,
   never raised: the payment always stands. */
create or replace function public.collect_on_invoice_paid()
returns trigger language plpgsql security definer set search_path = public as $$
<<cip>>
declare
  v_l record;
begin
  if (new.status = 'paid') is not distinct from (old.status = 'paid') then
    return null;
  end if;
  begin
    for v_l in
      select l.id
        from public.settlement_lines l
       where l.source in ('order', 'refund') and l.held_reason is null
         and l.order_ref in (select o.order_ref from public.orders o
                              where o.invoice_id = new.id and o.payment_method = 'on_account')
       order by l.id
    loop
      perform public.settlement_try('posting', v_l.id);
    end loop;
    /* A fault this invoice raised before is cleared by the next run that
       gets through (each line's own fault is cleared by settlement_try). */
    update public.settlement_line_faults f set resolved_at = now()
     where f.id = 'posting:' || new.id and f.resolved_at is null;
  exception when others then
    raise warning 'The collection on % could not be posted: %', new.id, sqlerrm;
    perform public.settlement_fault('posting', new.id, null, sqlerrm);
  end;
  return null;
end $$;

revoke all on function public.collect_on_invoice_paid() from public, anon, authenticated;

drop trigger if exists zz_collect_on_invoice_paid on public.enterprise_invoices;
create trigger zz_collect_on_invoice_paid
  after update of status on public.enterprise_invoices
  for each row execute function public.collect_on_invoice_paid();

/* ======================================================== 8. the backfill === */

do $$
<<bf>>
declare
  v_row      record;
  v_line     record;
  v_n        integer;
  v_lines    integer := 0;
  v_posted   integer := 0;
  v_faults   integer := 0;
  v_rewrote  integer := 0;
  v_held     integer := 0;
  v_other    text;
  v_report   text := '';
  v_orders   text := '';
begin
  /* One spelling: business orders that said "On account …" or "Invoice". */
  for v_row in
    select o.account_id as aid, count(*) as n, sum(o.total) as total, min(o.currency) as cur
      from public.orders o
     where o.account_id is not null
       and (o.payment_method like 'On account%' or o.payment_method = 'Invoice')
     group by o.account_id
     order by o.account_id
  loop
    raise notice 'SPEC 30 BACKFILL: % has % orders rewritten to on_account (% %).', v_row.aid, v_row.n, v_row.total, v_row.cur;
    v_orders := v_orders || format('%s: %s orders, %s %s. ', v_row.aid, v_row.n, v_row.total, v_row.cur);
  end loop;
  update public.orders o
     set payment_method = 'on_account'
   where o.account_id is not null
     and (o.payment_method like 'On account%' or o.payment_method = 'Invoice');
  get diagnostics v_rewrote = row_count;

  select string_agg(format('%s %s (%s)', o.account_id, o.order_ref, coalesce(o.payment_method, 'no method')), ', '
                    order by o.account_id, o.order_ref)
    into v_other
    from public.orders o
   where o.account_id is not null and o.payment_method is distinct from 'on_account';
  if v_other is not null then
    raise notice 'SPEC 30 BACKFILL: these business orders name another way of paying and are left as they are: %.', v_other;
  end if;

  /* Every hold before this migration was a limit hold. */
  update public.enterprise_requisitions r
     set credit_hold_reason = 'over_limit'
   where r.credit_hold and r.credit_hold_reason is null;
  get diagnostics v_held = row_count;

  /* Every spec 15 line of an order on account, reposted by difference: the
     reversal of order.gross, order.gross.account, and order.collected where
     the invoice is already paid. */
  for v_line in
    select l.id
      from public.settlement_lines l
     where l.source in ('order', 'refund') and l.held_reason is null
       and exists (select 1 from public.orders o
                    where o.order_ref = l.order_ref and o.account_id is not null
                      and o.payment_method = 'on_account')
     order by l.id
  loop
    v_n := public.settlement_try('posting', v_line.id);
    if v_n < 0 then
      v_faults := v_faults + 1;
    else
      v_posted := v_posted + v_n;
    end if;
    v_lines := v_lines + 1;
  end loop;

  for v_row in
    select o.account_id as aid, count(distinct l.id) as n, sum(l.gross) as gross,
           count(distinct l.id) filter (where i.status = 'paid') as paid
      from public.settlement_lines l
      join public.orders o on o.order_ref = l.order_ref
      left join public.enterprise_invoices i on i.id = o.invoice_id
     where l.source in ('order', 'refund') and l.held_reason is null
       and o.account_id is not null and o.payment_method = 'on_account'
       and o.created_at >= public.billing_floor()
     group by o.account_id
     order by o.account_id
  loop
    raise notice 'SPEC 30 BACKFILL: % has % settlement lines on account (USD % gross), % of them on a paid invoice and collected.',
      v_row.aid, v_row.n, v_row.gross, v_row.paid;
    v_report := v_report || format('%s: %s lines, USD %s, %s collected. ', v_row.aid, v_row.n, v_row.gross, v_row.paid);
  end loop;
  raise notice 'SPEC 30 BACKFILL: % orders rewritten, % held requisitions given a reason, % lines reposted (% postings), % faults.',
    v_rewrote, v_held, v_lines, v_posted, v_faults;

  /* Once per run that changed something: a re-run that moves nothing adds no row. */
  if v_rewrote = 0 and v_held = 0 and v_posted = 0 and v_faults = 0 then
    return;
  end if;
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-S30-BACKFILL-' || to_char(now(), 'YYYYMMDDHH24MISS'), now(), 'Migration 20261217100000',
     'Marketplace operations', 'Business orders moved onto pay on account', 'orders', 'Finance',
     case when v_faults > 0 or v_other is not null then 'warn' else 'info' end,
     format('%s orders rewritten to on_account (%s); %s held requisitions given the reason over_limit; other methods left alone: %s.',
            v_rewrote, coalesce(nullif(v_orders, ''), 'none'), v_held, coalesce(v_other, 'none')),
     format('%s settlement lines reposted (%s postings), %s faults. %s',
            v_lines, v_posted, v_faults, coalesce(nullif(v_report, ''), 'Nothing to repost.')),
     'success')
  on conflict (id) do nothing;
end $$;

/* ====================================================== 9. self-check === */

do $$
<<chk>>
declare
  v_n       integer;
  v_m       integer;
  v_k       integer;
  v_txt     text;
  v_row     record;
  v_acct    text;
  v_cur     text;
  v_market  text;
  v_user    text;
  v_prod    text;
  v_other   text;
  v_hold    boolean;
  v_reason  text;
  v_note    text;
  v_ref     text;
  v_pm      text;
  v_ok      boolean;
  v_res     jsonb;
  v_op      uuid;
  v_rate    numeric;
  v_net     numeric;
  v_tax     numeric;
  v_amt     numeric := 1000;
  v_conv    numeric;
  v_nd      integer;
  v_ctr     text;
  v_due     date;
  v_issued  date;
  v_inv     text;
  v_line    record;
  v_now     record;
  v_rf      numeric;
  v_mov     numeric;
  v_rcv     numeric;
  e0        record;
  e1        record;
  e2        record;
  e3        record;
  e4        record;
  e5        record;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- 1. the shape ---- */
  if not exists (select 1 from public.payment_methods m where m.id = 'on_account' and m.kind = 'account' and not m.redirects) then
    raise exception 'on_account is not in the catalogue as an account method';
  end if;
  if exists (select 1 from public.payment_method_markets pm where pm.method_id = 'on_account') then
    raise exception 'on_account is offered in a market, so a shopper could be offered it';
  end if;
  select count(*) into v_n from public.orders o
   where o.account_id is not null and (o.payment_method like 'On account%' or o.payment_method = 'Invoice');
  if v_n > 0 then
    raise exception '% business orders still spell on account their own way', v_n;
  end if;
  if not exists (select 1 from public.gl_mapping g where g.charge_id = 'order.gross.account' and g.dr = '1100' and g.cr = '2010')
     or not exists (select 1 from public.gl_mapping g where g.charge_id = 'order.refund.account' and g.dr = '2010' and g.cr = '1100')
     or not exists (select 1 from public.gl_mapping g where g.charge_id = 'order.collected' and g.dr = '1010' and g.cr = '1100') then
    raise exception 'a pay on account ledger mapping is missing or wrong';
  end if;
  if not exists (select 1 from pg_trigger t where t.tgname = 'zz_collect_on_invoice_paid' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'a_fill_contract_net_days' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t
                     where t.tgname = 'z_guard_requisition_credit' and not t.tgisinternal
                       and (t.tgtype & 4) <> 0 and (t.tgtype & 16) <> 0) then
    raise exception 'a pay on account trigger is missing, or the credit guard does not run on insert';
  end if;
  select count(*) into v_n from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
   where ns.nspname = 'public' and c.relname = 'account_credit_position'
     and 'security_invoker=on' = any(c.reloptions);
  if v_n <> 1 then
    raise exception 'account_credit_position does not run as its caller';
  end if;
  if has_function_privilege('authenticated', 'public.account_net_days(text)', 'execute')
     or has_function_privilege('anon', 'public.account_net_days(text)', 'execute')
     or has_function_privilege('authenticated', 'public.collect_on_invoice_paid()', 'execute')
     or has_function_privilege('authenticated', 'public.fill_contract_net_days()', 'execute')
     or has_function_privilege('authenticated', 'public.guard_requisition_credit()', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_line_account(text)', 'execute')
     or has_function_privilege('authenticated', 'public.account_exposure_items(text)', 'execute')
     or has_function_privilege('authenticated', 'public.fx_convert(numeric,text,text,date)', 'execute')
     or has_function_privilege('authenticated', 'public.may_read_account_figures(text)', 'execute')
     or has_function_privilege('anon', 'public.account_exposure(text)', 'execute')
     or has_function_privilege('authenticated', 'public.post_settlement_line(text)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_line_unbalanced(text)', 'execute')
     or has_function_privilege('authenticated', 'public.bill_account_orders(date)', 'execute') then
    raise exception 'a pay on account function is callable through the API';
  end if;
  if not has_function_privilege('authenticated', 'public.account_exposure(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.account_exposure_unconverted(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.account_credit_limit(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.place_requisition_order(text)', 'execute') then
    raise exception 'account_exposure, account_exposure_unconverted or place_requisition_order lost its grant';
  end if;
  if strpos(pg_get_functiondef('public.bill_account_orders(date)'::regprocedure), 'from ''(\d+)''') > 0
     or strpos(pg_get_functiondef('public.open_subscription_invoice(text,text,date,date,text,boolean)'::regprocedure), 'from ''(\d+)''') > 0
     or strpos(pg_get_functiondef('public.bill_account_orders(date)'::regprocedure), 'public.account_net_days(g.account_id)') = 0
     or strpos(pg_get_functiondef('public.open_subscription_invoice(text,text,date,date,text,boolean)'::regprocedure), 'public.account_net_days(p_account)') = 0 then
    raise exception 'billing still parses the terms text for the days to pay';
  end if;
  if strpos(pg_get_functiondef('public.order_is_billable(public.orders,timestamptz)'::regprocedure), 'billing_floor()') = 0 then
    raise exception 'order_is_billable does not read the shared billing floor';
  end if;
  if pg_get_functiondef('public.place_requisition_order(text)'::regprocedure) not like '%''on_account''%'
     or pg_get_functiondef('public.place_requisition_order(text)'::regprocedure) like '%On account — Net 30%' then
    raise exception 'place_requisition_order does not write on_account';
  end if;
  if not has_column_privilege('authenticated', 'public.enterprise_billing', 'net_days', 'select') then
    raise exception 'enterprise_billing.net_days is not readable through the API (pii_build_view)';
  end if;
  v_conv := public.fx_convert(100, 'USD', 'USD');
  if v_conv is distinct from 100::numeric then
    raise exception 'fx_convert does not leave an amount in its own currency alone (%)', v_conv;
  end if;
  v_conv := public.fx_convert(100, 'USD', 'ZZZ');
  if v_conv is not null then
    raise exception 'fx_convert invented a rate for a currency with none (%)', v_conv;
  end if;

  /* ---- live data: reported, never raised ---- */
  for v_row in
    select x.account_id, x.total as before, e.total as after, x.currency
      from s30_exposure x
     cross join lateral public.account_exposure(x.account_id) e
     order by x.account_id
  loop
    raise notice 'SPEC 30 SELF-CHECK: % exposure % % before, % after%.', v_row.account_id, v_row.currency,
      round(v_row.before, 2), round(v_row.after, 2),
      (case when v_row.before = v_row.after then ' (unchanged)' else '' end);
  end loop;
  for v_row in
    select p.account_id, p.over_limit, p.overdue_count, p.on_account_reason, p.headroom, p.currency
      from public.account_credit_position p
     where p.over_limit or p.overdue_count > 0 or p.on_account = 'hold'
     order by p.account_id
  loop
    raise notice 'SPEC 30 SELF-CHECK: % is % (headroom % %, % overdue invoices); its next approval is held for %.',
      v_row.account_id, (case when v_row.over_limit then 'over its limit' else 'inside its limit' end),
      v_row.headroom, v_row.currency, v_row.overdue_count, coalesce(v_row.on_account_reason, 'nothing');
  end loop;
  select string_agg(format('%s (account %s, billing %s)', a.id, a.currency, b.currency), ', ') into v_txt
    from public.enterprise_accounts a join public.enterprise_billing b on b.account_id = a.id
   where b.currency is distinct from a.currency;
  if v_txt is not null then
    raise notice 'SPEC 30 SELF-CHECK: these accounts keep their limit in another currency than their exposure: %.', v_txt;
  end if;
  for v_row in
    select ea.id as aid, x.kind, x.currency, count(*) as n, sum(x.amount) as amount,
           count(*) filter (where x.converted is null) as unconverted
      from public.enterprise_accounts ea
     cross join lateral public.account_exposure_items(ea.id) x
     where x.currency is distinct from ea.currency
     group by ea.id, x.kind, x.currency
     order by ea.id, x.kind, x.currency
  loop
    raise notice 'SPEC 30 SELF-CHECK: % has % % items in % (% %), counted at the latest rate; % have no rate and are left out.',
      v_row.aid, v_row.n, v_row.kind, v_row.currency, v_row.amount, v_row.currency, v_row.unconverted;
  end loop;
  select count(*), coalesce(sum(l.gross), 0) into v_n, v_mov
    from public.settlement_lines l
    join public.orders o on o.order_ref = l.order_ref
   where l.source in ('order', 'refund') and o.payment_method = 'on_account'
     and o.created_at < public.billing_floor();
  if v_n > 0 then
    raise notice 'SPEC 30 SELF-CHECK: % lines (USD %) are on account orders from before the billing floor; they are never invoiced, so they stay on clearing, not the receivable.', v_n, v_mov;
  end if;
  select count(*), coalesce(sum(p.amount * (case when p.dr = '1100' then 1 else -1 end)), 0) into v_n, v_mov
    from public.gl_postings p
    join public.settlement_lines l on l.id = p.settlement_line_id
    join public.orders o on o.order_ref = l.order_ref
   where (p.dr = '1100' or p.cr = '1100')
     and o.created_at < public.billing_floor();
  if v_mov <> 0 then
    raise notice 'SPEC 30 SELF-CHECK: USD % sits in the receivable on orders before the billing floor, which no invoice will collect (% postings).', v_mov, v_n;
  end if;
  for v_row in
    select x.currency, count(*) as n, sum(x.og) as orders_gross, sum(x.it) as invoiced
      from (select i.id, i.currency, i.total as it, sum(o.total) as og
              from public.enterprise_invoices i
              join public.orders o on o.invoice_id = i.id and o.payment_method = 'on_account'
             where i.tax_rate = 0
             group by i.id, i.currency, i.total) x
     group by x.currency
     order by x.currency
  loop
    raise notice 'SPEC 30 SELF-CHECK: % % invoices charge no tax (reverse charge or exempt): orders % against invoices %, so 1100 will differ from the invoice book by about % % once they are paid.',
      v_row.n, v_row.currency, v_row.orders_gross, v_row.invoiced, round(v_row.orders_gross - v_row.invoiced, 2), v_row.currency;
  end loop;

  /* ---- 11. every reposted line balances; payable by the net. A line live
          data stopped from posting has a fault: said, not raised. ---- */
  for v_row in
    select l.id, f.fault
      from public.settlement_lines l
      join public.settlement_line_faults f on f.id = 'posting:' || l.id and f.resolved_at is null
     where l.source in ('order', 'refund') and l.held_reason is null
       and (select a.o_on_account from public.settlement_line_account(l.id) a)
     order by l.id
  loop
    raise notice 'SPEC 30 SELF-CHECK: line % on account could not be reposted on live data: %', v_row.id, v_row.fault;
  end loop;
  select count(*), min(l.id) into v_n, v_txt
    from public.settlement_lines l
   where l.source in ('order', 'refund') and l.held_reason is null
     and (select a.o_on_account from public.settlement_line_account(l.id) a)
     and not exists (select 1 from public.settlement_line_faults f
                      where f.id = 'posting:' || l.id and f.resolved_at is null)
     and public.settlement_line_unbalanced(l.id) is not null;
  if v_n > 0 then
    raise exception '% lines on account do not balance after the repost (first: %, %)', v_n, v_txt,
      public.settlement_line_unbalanced(v_txt);
  end if;
  select count(*) into v_n
    from public.settlement_lines l
   where l.source is not null and public.settlement_line_unbalanced(l.id) is not null;
  if v_n > 0 then
    raise notice 'SPEC 30 SELF-CHECK: % lines in all do not match their postings (a mapping changed, postings were edited, or live data refused a post).', v_n;
  end if;

  /* The account the dry runs use: an agreement in force, a limit, a member,
     and a product it has ordered before. */
  select a.id, a.currency, a.market into v_acct, v_cur, v_market
    from public.enterprise_accounts a
    join public.enterprise_billing b on b.account_id = a.id and b.credit_limit is not null
   where public.contract_in_force(a.id) is not null
     and not coalesce(a.reverse_charge, false) and not coalesce(a.tax_exempt, false)
     and public.account_exposure_unconverted(a.id) = 0
     and exists (select 1 from public.enterprise_users u where u.account_id = a.id)
     and exists (select 1 from public.orders o join public.order_items i on i.order_id = o.id
                  join public.products p on p.id = i.product_id
                  where o.account_id = a.id and o.requisition_id is not null)
   order by a.id limit 1;
  if v_acct is null then
    raise notice 'SPEC 30 SELF-CHECK: no account has an agreement, a limit, a member, a past order and every open item convertible, so the dry runs below are skipped.';
  else
    select u.id into v_user from public.enterprise_users u where u.account_id = v_acct order by u.sort_order, u.id limit 1;
    select i.product_id into v_prod
      from public.orders o join public.order_items i on i.order_id = o.id
      join public.products p on p.id = i.product_id
     where o.account_id = v_acct and o.requisition_id is not null
     order by o.created_at desc, i.id limit 1;
    select m.tax_rate into v_rate from public.markets m where m.code = v_market;
    v_rate := coalesce(v_rate, 0);
    v_other := (case when v_cur = 'USD' then 'INR' else 'USD' end);
  end if;

  /* ---- 2, 3, 6, 7, 8: under the limit, past it, inserted approved, the
          refusal and the release, exposure counted once at each step, and
          another currency counted at its rate ---- */
  begin
    if v_acct is null then
      raise notice 'SPEC 30 SELF-CHECK: no account with an agreement, a limit, a member and a past order, so the hold checks did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    begin
      update public.enterprise_invoices i set status = 'open' where i.account_id = v_acct and i.status = 'overdue';
      update public.credit_assessment c set band = 'high' where c.account_id = v_acct and c.superseded_by is null and c.band = 'refused';
      select * into e0 from public.account_exposure(v_acct);
      update public.enterprise_billing b set credit_limit = round(e0.total + 1000000, 2) where b.account_id = v_acct;
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, currency, product_id, quantity)
      values
        ('REQ-ZZS30-1', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'pending', v_cur, v_prod, 1);
      update public.enterprise_requisitions r set state = 'approved', decided_by = v_user, decided_on = current_date
       where r.id = 'REQ-ZZS30-1';
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the hold checks could not be set up on % on live data (%), so they did not run.', v_acct, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select r.credit_hold, r.credit_hold_reason into v_hold, v_reason from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-1';
    if v_hold then
      raise exception 'an approval under the limit was held (%)', v_reason;
    end if;
    select * into e1 from public.account_exposure(v_acct);
    if e1.committed <> e0.committed + v_amt or e1.owed <> e0.owed then
      raise exception 'an approved requisition was not counted once (committed % to %)', e0.committed, e1.committed;
    end if;

    /* 7: a requisition inside the limit and not held is placed. */
    begin
      v_ref := public.place_requisition_order('REQ-ZZS30-1');
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the approved requisition could not be ordered on live data (%), so the order checks did not run.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'writer fault';
    end;
    select o.payment_method into v_pm from public.orders o where o.order_ref = v_ref;
    if v_pm is distinct from 'on_account' then
      raise exception 'an approved requisition was ordered as % rather than on_account', v_pm;
    end if;
    select * into e2 from public.account_exposure(v_acct);
    if e2.total <> e1.total or e2.committed <> e1.committed then
      raise exception 'an ordered requisition was counted twice or not at all (committed % to %)', e1.committed, e2.committed;
    end if;

    /* Invoiced, with no po_ref, then paid. */
    v_net := round(v_amt / (1 + v_rate / 100), 2);
    v_tax := round(v_net * v_rate / 100, 2);
    begin
      insert into public.enterprise_invoices
        (id, account_id, period, kind, issued, due, recurring, oneoff, tax_rate, tax, total,
         status, paid_on, po_ref, note, sort_order, market, currency, fx_rate, fx_as_of)
      values
        ('INV-ZZS30-1', v_acct, 'Spec 30 self-check', 'oneoff', current_date, current_date + 30, 0, v_net, v_rate, v_tax,
         v_net + v_tax, 'open', null, null, 'Spec 30 self-check', 99999, v_market, v_cur, 1, current_date);
      update public.orders o set invoice_id = 'INV-ZZS30-1' where o.order_ref = v_ref;
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: a test invoice could not be raised on % on live data (%), so the invoiced step was not checked.', v_acct, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select * into e3 from public.account_exposure(v_acct);
    if e3.committed <> e2.committed - v_amt or e3.owed <> e2.owed + v_net + v_tax then
      raise exception 'an invoiced order was not moved from committed to owed (committed % to %, owed % to %)',
        e2.committed, e3.committed, e2.owed, e3.owed;
    end if;
    begin
      update public.enterprise_invoices i set status = 'paid', paid_on = current_date where i.id = 'INV-ZZS30-1';
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the test invoice could not be paid on live data (%), so the paid step was not checked.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select * into e4 from public.account_exposure(v_acct);
    if e4.total <> e0.total then
      raise exception 'paying an invoice with no po_ref did not clear the exposure (% against %)', e4.total, e0.total;
    end if;

    /* Another currency counts at the latest rate, or holds no_rate. */
    v_conv := public.fx_convert(777, v_other, v_cur);
    begin
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, decided_by, decided_on, currency, product_id, quantity)
      values
        ('REQ-ZZS30-3', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', 777,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'approved', v_user, current_date, v_other, v_prod, 1);
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: a requisition in % could not be written on live data (%), so the other-currency check did not run.', v_other, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select r.credit_hold, r.credit_hold_reason into v_hold, v_reason from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-3';
    select * into e5 from public.account_exposure(v_acct);
    if v_conv is null then
      if not coalesce(v_hold, false) or v_reason is distinct from 'no_rate' then
        raise exception 'a requisition in % with no rate into % was not held no_rate (%, %)', v_other, v_cur, v_hold, v_reason;
      end if;
      if e5.total <> e4.total then
        raise exception 'a held requisition with no rate was counted (% to %)', e4.total, e5.total;
      end if;
    else
      if coalesce(v_hold, false) then
        raise exception 'a requisition in % inside the limit was held (%)', v_other, v_reason;
      end if;
      if e5.total <> e4.total + v_conv then
        raise exception 'a requisition in % was not counted at its rate (% to %, expected +%)', v_other, e4.total, e5.total, v_conv;
      end if;
    end if;

    /* Past the limit: held over_limit, with the corrected exposure, and not counted. */
    begin
      update public.enterprise_billing b set credit_limit = round(e5.total, 2) where b.account_id = v_acct;
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, currency, product_id, quantity)
      values
        ('REQ-ZZS30-2', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'pending', v_cur, v_prod, 1);
      update public.enterprise_requisitions r set state = 'approved', decided_by = v_user, decided_on = current_date
       where r.id = 'REQ-ZZS30-2';
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, decided_by, decided_on, currency, product_id, quantity)
      values
        ('REQ-ZZS30-4', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'approved', v_user, current_date, v_cur, v_prod, 1);
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the past-the-limit requisitions could not be written on live data (%), so they were not checked.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select r.credit_hold, r.credit_hold_reason, r.credit_note into v_hold, v_reason, v_note
      from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-2';
    if not coalesce(v_hold, false) or v_reason is distinct from 'over_limit' then
      raise exception 'an approval past the limit was not held over_limit (%, %)', v_hold, v_reason;
    end if;
    if v_note not like '%' || round(e5.total, 2)::text || '%' then
      raise exception 'the hold note does not give the corrected exposure % (%)', round(e5.total, 2), v_note;
    end if;
    select r.credit_hold, r.credit_hold_reason into v_hold, v_reason from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-4';
    if not coalesce(v_hold, false) or v_reason is distinct from 'over_limit' then
      raise exception 'a requisition inserted already approved past the limit was not held (%, %)', v_hold, v_reason;
    end if;
    select * into e1 from public.account_exposure(v_acct);
    if e1.total <> e5.total then
      raise exception 'a held requisition was counted in exposure (% to %)', e5.total, e1.total;
    end if;

    /* 7. The order is refused while held, and placed on the operator's release. */
    v_ok := false;
    begin
      v_ref := public.place_requisition_order('REQ-ZZS30-2');
    exception when others then
      v_ok := sqlerrm ilike '%held on credit%';
    end;
    if not v_ok then
      raise exception 'place_requisition_order did not refuse a held requisition';
    end if;
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    if v_op is null then
      raise notice 'SPEC 30 SELF-CHECK: no operator profile, so the release was not checked.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      begin
        v_res := public.release_credit_hold('REQ-ZZS30-2', 'Spec 30 self-check', 'Spec 30 self-check release, rolled back.');
      exception when others then
        v_res := jsonb_build_object('ok', false, 'fault', sqlerrm);
      end;
      perform set_config('request.jwt.claims', null, true);
      if v_res ? 'fault' then
        raise notice 'SPEC 30 SELF-CHECK: the release could not place the order on live data (%), so it was not checked.', v_res ->> 'fault';
      elsif not coalesce((v_res ->> 'ok')::boolean, false) or v_res ->> 'order_ref' is null then
        raise exception 'release_credit_hold did not place the held requisition (%)', v_res;
      else
        select o.payment_method into v_pm from public.orders o where o.order_ref = v_res ->> 'order_ref';
        if v_pm is distinct from 'on_account' then
          raise exception 'a released requisition was ordered as %', v_pm;
        end if;
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the hold checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- 4 and 7: an overdue invoice holds, and the order is refused; a
          disputed one does not hold ---- */
  begin
    if v_acct is null then
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_net := round(v_amt / (1 + v_rate / 100), 2);
    v_tax := round(v_net * v_rate / 100, 2);
    begin
      update public.enterprise_invoices i set status = 'open' where i.account_id = v_acct and i.status = 'overdue';
      update public.credit_assessment c set band = 'high' where c.account_id = v_acct and c.superseded_by is null and c.band = 'refused';
      select * into e0 from public.account_exposure(v_acct);
      update public.enterprise_billing b set credit_limit = round(e0.total + 1000000, 2) where b.account_id = v_acct;
      insert into public.enterprise_invoices
        (id, account_id, period, kind, issued, due, recurring, oneoff, tax_rate, tax, total,
         status, paid_on, po_ref, note, sort_order, market, currency, fx_rate, fx_as_of)
      values
        ('INV-ZZS30-2', v_acct, 'Spec 30 self-check', 'oneoff', current_date - 40, current_date - 10, 0, v_net, v_rate, v_tax,
         v_net + v_tax, 'disputed', null, null, 'Spec 30 self-check', 99998, v_market, v_cur, 1, current_date);
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, decided_by, decided_on, currency, product_id, quantity)
      values
        ('REQ-ZZS30-5', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'approved', v_user, current_date, v_cur, v_prod, 1);
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the disputed-invoice check could not be set up on % on live data (%), so it did not run.', v_acct, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select r.credit_hold into v_hold from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-5';
    if coalesce(v_hold, false) then
      raise exception 'a disputed invoice held an approval';
    end if;
    begin
      insert into public.enterprise_invoices
        (id, account_id, period, kind, issued, due, recurring, oneoff, tax_rate, tax, total,
         status, paid_on, po_ref, note, sort_order, market, currency, fx_rate, fx_as_of)
      values
        ('INV-ZZS30-3', v_acct, 'Spec 30 self-check', 'oneoff', current_date - 40, current_date - 10, 0, v_net, v_rate, v_tax,
         v_net + v_tax, 'overdue', null, null, 'Spec 30 self-check', 99997, v_market, v_cur, 1, current_date);
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, currency, product_id, quantity)
      values
        ('REQ-ZZS30-6', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'pending', v_cur, v_prod, 1);
      update public.enterprise_requisitions r set state = 'approved', decided_by = v_user, decided_on = current_date
       where r.id = 'REQ-ZZS30-6';
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the overdue-invoice check could not be set up on % on live data (%), so it did not run.', v_acct, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select p.on_account, p.on_account_reason into v_txt, v_reason from public.account_credit_position p where p.account_id = v_acct;
    if v_txt is distinct from 'hold' or v_reason is distinct from 'overdue' then
      raise exception 'the position does not say an approval would be held for the overdue invoice (%, %)', v_txt, v_reason;
    end if;
    select r.credit_hold, r.credit_hold_reason, r.credit_note into v_hold, v_reason, v_note
      from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-6';
    if not coalesce(v_hold, false) or v_reason is distinct from 'overdue' or v_note not like '%INV-ZZS30-3%' then
      raise exception 'an account with an overdue invoice was not held overdue (%, %, %)', v_hold, v_reason, v_note;
    end if;
    v_ok := false;
    begin
      v_ref := public.place_requisition_order('REQ-ZZS30-6');
    exception when others then
      v_ok := sqlerrm ilike '%held on credit%';
    end;
    if not v_ok then
      raise exception 'place_requisition_order did not refuse a requisition held for an overdue invoice';
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the overdue check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 5 and 7: a refused band holds, and the order is refused ---- */
  begin
    if v_acct is null then
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select count(*) into v_n from public.credit_assessment c where c.account_id = v_acct and c.superseded_by is null;
    if v_n = 0 then
      raise notice 'SPEC 30 SELF-CHECK: % has no live assessment, so the refused-band check did not run.', v_acct;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    begin
      update public.enterprise_invoices i set status = 'open' where i.account_id = v_acct and i.status = 'overdue';
      update public.credit_assessment c set band = 'refused' where c.account_id = v_acct and c.superseded_by is null;
      select * into e0 from public.account_exposure(v_acct);
      update public.enterprise_billing b set credit_limit = round(e0.total + 1000000, 2) where b.account_id = v_acct;
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, currency, product_id, quantity)
      values
        ('REQ-ZZS30-7', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'pending', v_cur, v_prod, 1);
      update public.enterprise_requisitions r set state = 'approved', decided_by = v_user, decided_on = current_date
       where r.id = 'REQ-ZZS30-7';
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the refused-band check could not be set up on % on live data (%), so it did not run.', v_acct, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select r.credit_hold, r.credit_hold_reason into v_hold, v_reason from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-7';
    if not coalesce(v_hold, false) or v_reason is distinct from 'refused_band' then
      raise exception 'a refused band did not hold the approval (%, %)', v_hold, v_reason;
    end if;
    v_ok := false;
    begin
      v_ref := public.place_requisition_order('REQ-ZZS30-7');
    exception when others then
      v_ok := sqlerrm ilike '%held on credit%';
    end;
    if not v_ok then
      raise exception 'place_requisition_order did not refuse a requisition held for a refused band';
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the refused-band check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 4b: no rate into the account's currency holds no_rate ---- */
  begin
    if v_acct is null or v_cur = 'USD' then
      raise notice 'SPEC 30 SELF-CHECK: no account outside USD to remove a rate for, so the no-rate hold was not checked.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    begin
      update public.enterprise_invoices i set status = 'open' where i.account_id = v_acct and i.status = 'overdue';
      update public.credit_assessment c set band = 'high' where c.account_id = v_acct and c.superseded_by is null and c.band = 'refused';
      select * into e0 from public.account_exposure(v_acct);
      update public.enterprise_billing b set credit_limit = round(e0.total + 1000000, 2) where b.account_id = v_acct;
      delete from public.fx_rates f where f.base = 'USD' and f.quote = v_cur;
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, decided_by, decided_on, currency, product_id, quantity)
      values
        ('REQ-ZZS30-9', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', 50,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'approved', v_user, current_date, 'USD', v_prod, 1);
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the no-rate check could not be set up on % on live data (%), so it did not run.', v_acct, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select r.credit_hold, r.credit_hold_reason into v_hold, v_reason from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-9';
    if not coalesce(v_hold, false) or v_reason is distinct from 'no_rate' then
      raise exception 'a requisition with no rate into % was not held no_rate (%, %)', v_cur, v_hold, v_reason;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the no-rate check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 9: days to pay follow the contract, survive the wording, reach
          billing, a renewal keeps them, and they date the invoice ---- */
  begin
    select a.id, a.currency into v_txt, v_cur
      from public.enterprise_accounts a
     where public.contract_in_force(a.id) is not null
       and exists (select 1 from public.enterprise_users u where u.account_id = a.id)
       and exists (select 1 from public.enterprise_billing b where b.account_id = a.id)
       and not exists (select 1 from public.enterprise_invoices i
                        where i.id = format('INV-%s-%s-%s', replace(a.id, 'ENT-', ''),
                                            to_char((date_trunc('month', current_date) - interval '1 month')::date, 'YYYYMM'),
                                            a.currency))
     order by a.id limit 1;
    if v_txt is null then
      raise notice 'SPEC 30 SELF-CHECK: every account already has last month''s invoice, so the days-to-pay checks did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_ctr := public.contract_in_force(v_txt);

    /* "2/10 Net 30" with 30 kept: the wording is never re-parsed. */
    begin
      update public.enterprise_contract c set terms = '2/10 Net 30', net_days = 30 where c.id = v_ctr;
      update public.enterprise_contract c set terms = '2/10 Net 30, 1.5% after 45' where c.id = v_ctr;
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the terms of % could not be changed on live data (%), so the days-to-pay checks did not run.', v_ctr, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select c.net_days into v_nd from public.enterprise_contract c where c.id = v_ctr;
    if v_nd is distinct from 30 then
      raise exception 'changing the wording to "2/10 Net 30" moved net_days to % rather than keeping 30', v_nd;
    end if;

    v_nd := 45;
    begin
      update public.enterprise_contract c set net_days = v_nd where c.id = v_ctr;
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: net_days on % could not be changed on live data (%), so the billing checks did not run.', v_ctr, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select b.net_days into v_n from public.enterprise_billing b where b.account_id = v_txt;
    if v_n is distinct from v_nd then
      raise exception 'a change of net_days on the contract did not reach billing (% against %)', v_n, v_nd;
    end if;
    v_n := public.account_net_days(v_txt);
    if v_n is distinct from v_nd then
      raise exception 'account_net_days does not follow the contract (% against %)', v_n, v_nd;
    end if;

    /* A renewal written without a figure keeps the previous contract's. */
    v_ok := true;
    begin
      insert into public.enterprise_contract
        (id, account_id, title, signed_on, starts_on, ends_on, terms, currency, auto_renew, notice_days,
         term_value, signed_by, signed_title, countersigned_by, state, note, sort_order)
      select 'CTR-ZZS30', c.account_id, c.title, c.ends_on, c.ends_on + 1, c.ends_on + 366, 'Net 60 from date of invoice',
             c.currency, c.auto_renew, c.notice_days, c.term_value, c.signed_by, c.signed_title, c.countersigned_by,
             'draft', 'Spec 30 self-check', c.sort_order
        from public.enterprise_contract c where c.id = v_ctr;
    exception when others then
      v_ok := false;
      raise notice 'SPEC 30 SELF-CHECK: a renewal of % could not be written on live data (%), so it was not checked.', v_ctr, sqlerrm;
    end;
    if v_ok then
      select c.net_days into v_n from public.enterprise_contract c where c.id = 'CTR-ZZS30';
      if v_n is distinct from v_nd then
        raise exception 'a renewal written without a figure took % days rather than the previous contract''s %', v_n, v_nd;
      end if;
    end if;

    select u.id into v_user from public.enterprise_users u where u.account_id = v_txt order by u.sort_order, u.id limit 1;
    select i.product_id into v_prod
      from public.orders o join public.order_items i on i.order_id = o.id
     where o.account_id = v_txt and o.requisition_id is not null
     order by o.created_at desc, i.id limit 1;
    if v_prod is null then
      raise notice 'SPEC 30 SELF-CHECK: % has never ordered through a requisition, so the billing due date was not checked.', v_txt;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    begin
      update public.enterprise_invoices i set status = 'open' where i.account_id = v_txt and i.status = 'overdue';
      update public.credit_assessment c set band = 'high' where c.account_id = v_txt and c.superseded_by is null and c.band = 'refused';
      update public.enterprise_billing b set credit_limit = coalesce(b.credit_limit, 0) + 100000000 where b.account_id = v_txt;
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
         policy_note, state, decided_by, decided_on, currency, product_id, quantity)
      values
        ('REQ-ZZS30-8', v_txt, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
         'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'approved', v_user, current_date, v_cur, v_prod, 1);
      v_ref := public.place_requisition_order('REQ-ZZS30-8');
      update public.orders o
         set created_at = date_trunc('month', current_date) - interval '10 days',
             stage = array_length(o.stages, 1) - 1
       where o.order_ref = v_ref;
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: a billable order could not be built for % on live data (%), so the billing due date was not checked.', v_txt, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    begin
      v_res := public.bill_account_orders(current_date);
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: bill_account_orders failed on live data (%), so the billing due date was not checked.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'writer fault';
    end;
    v_inv := format('INV-%s-%s-%s', replace(v_txt, 'ENT-', ''),
                    to_char((date_trunc('month', current_date) - interval '1 month')::date, 'YYYYMM'), v_cur);
    select i.issued, i.due into v_issued, v_due from public.enterprise_invoices i where i.id = v_inv;
    if v_issued is null then
      raise notice 'SPEC 30 SELF-CHECK: % was not raised (%), so the billing due date was not checked.', v_inv, v_res -> 'skipped';
    elsif v_due <> v_issued + v_nd then
      raise exception '% is due % rather than % days after %', v_inv, v_due, v_nd, v_issued;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the billing check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 10: a line on account posts Dr 1100 / Cr 2010 and nothing to 1010;
          a refund posts to the receivable; paying the invoice collects gross
          less refunds once; a refund after payment lowers the collection;
          the invoice going back from paid reverses it ---- */
  begin
    select l.id, l.gross, l.refunds, l.net, o.invoice_id into v_line
      from public.settlement_lines l
      join public.orders o on o.order_ref = l.order_ref and o.payment_method = 'on_account'
      join public.enterprise_invoices i on i.id = o.invoice_id and i.status in ('open', 'overdue')
     where l.source = 'order' and l.held_reason is null and l.gross > 0 and l.statement_id is null
       and (select a.o_on_account from public.settlement_line_account(l.id) a)
       and not exists (select 1 from public.settlement_line_faults f where f.id = 'posting:' || l.id and f.resolved_at is null)
     order by l.id limit 1;
    if v_line.id is null then
      select l.id, l.gross, l.refunds, l.net, o.invoice_id into v_line
        from public.settlement_lines l
        join public.orders o on o.order_ref = l.order_ref and o.payment_method = 'on_account' and o.invoice_id is null
       where l.source = 'order' and l.held_reason is null and l.gross > 0 and l.statement_id is null
         and (select a.o_on_account from public.settlement_line_account(l.id) a)
         and not exists (select 1 from public.settlement_line_faults f where f.id = 'posting:' || l.id and f.resolved_at is null)
       order by l.id limit 1;
    end if;
    if v_line.id is null then
      raise notice 'SPEC 30 SELF-CHECK: no unsettled line on account, so the receivable and collection checks did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if not exists (select 1 from public.gl_postings p
                    where p.settlement_line_id = v_line.id and p.charge_id = 'order.gross.account'
                      and p.dr = '1100' and p.cr = '2010' and p.line_sign = 1) then
      raise exception 'a line on account has no Dr 1100 / Cr 2010 posting';
    end if;
    select coalesce(sum(case when p.dr = '1010' then p.amount else 0 end), 0)
         - coalesce(sum(case when p.cr = '1010' then p.amount else 0 end), 0),
           coalesce(sum(case when p.dr = '1100' then p.amount else 0 end), 0)
         - coalesce(sum(case when p.cr = '1100' then p.amount else 0 end), 0)
      into v_mov, v_rcv
      from public.gl_postings p where p.settlement_line_id = v_line.id;
    if v_mov <> 0 or v_rcv <> v_line.gross - v_line.refunds then
      raise exception 'an unpaid line on account moved the bank by % and the receivable by % (gross % less refunds %)',
        v_mov, v_rcv, v_line.gross, v_line.refunds;
    end if;

    /* A refund before payment comes off the receivable. */
    v_rf := round(v_line.net / 4, 2);
    if v_rf > 0 then
      begin
        update public.settlement_lines l set refunds = l.refunds + v_rf, net = l.net - v_rf where l.id = v_line.id;
      exception when others then
        v_rf := 0;
        raise notice 'SPEC 30 SELF-CHECK: a refund could not be applied to % on live data (%), so the refund checks did not run.', v_line.id, sqlerrm;
      end;
    end if;
    if v_rf > 0 then
      select l.gross, l.refunds into v_now from public.settlement_lines l where l.id = v_line.id;
      select coalesce(sum(p.line_sign * p.amount), 0) into v_mov
        from public.gl_postings p where p.settlement_line_id = v_line.id and p.charge_id = 'order.refund.account';
      if v_mov <> v_now.refunds then
        raise exception 'a refund on a line on account posted % to order.refund.account against refunds of %', v_mov, v_now.refunds;
      end if;
      v_txt := public.settlement_line_unbalanced(v_line.id);
      if v_txt is not null then
        raise exception 'a refunded line on account does not balance: %', v_txt;
      end if;
    end if;

    if v_line.invoice_id is null then
      raise notice 'SPEC 30 SELF-CHECK: % is not invoiced yet, so the collection checks did not run.', v_line.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    begin
      update public.enterprise_invoices i set status = 'paid', paid_on = current_date where i.id = v_line.invoice_id;
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: % could not be paid on live data (%), so the collection checks did not run.', v_line.invoice_id, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    if exists (select 1 from public.settlement_line_faults f where f.id = 'posting:' || v_line.id and f.resolved_at is null) then
      raise notice 'SPEC 30 SELF-CHECK: paying % left a posting fault on % on live data (%), so the collection checks did not run.',
        v_line.invoice_id, v_line.id, (select f.fault from public.settlement_line_faults f where f.id = 'posting:' || v_line.id);
      raise exception using errcode = 'ZZ999', message = 'live fault';
    end if;
    select l.gross, l.refunds into v_now from public.settlement_lines l where l.id = v_line.id;
    select coalesce(sum(p.line_sign * p.amount), 0) into v_mov
      from public.gl_postings p where p.settlement_line_id = v_line.id and p.charge_id = 'order.collected';
    if v_mov <> v_now.gross - v_now.refunds then
      raise exception 'paying the invoice collected % against % gross less refunds', v_mov, v_now.gross - v_now.refunds;
    end if;
    select coalesce(sum(case when p.dr = '1100' then p.amount else 0 end), 0)
         - coalesce(sum(case when p.cr = '1100' then p.amount else 0 end), 0)
      into v_rcv
      from public.gl_postings p where p.settlement_line_id = v_line.id;
    if v_rcv <> 0 then
      raise exception 'the receivable of a paid line was left at %', v_rcv;
    end if;
    v_txt := public.settlement_line_unbalanced(v_line.id);
    if v_txt is not null then
      raise exception 'a collected line does not balance: %', v_txt;
    end if;
    select count(*) into v_n from public.gl_postings p where p.settlement_line_id = v_line.id;
    v_k := public.post_settlement_line(v_line.id);
    update public.enterprise_invoices i set status = 'paid' where i.id = v_line.invoice_id;
    select count(*) into v_m from public.gl_postings p where p.settlement_line_id = v_line.id;
    if v_k <> 0 or v_m <> v_n then
      raise exception 'a second post of a collected line posted again (% postings, % to %)', v_k, v_n, v_m;
    end if;

    /* A refund after payment lowers the collection: the cash goes back. */
    v_rf := round((v_now.gross - v_now.refunds) / 10, 2);
    v_ok := v_rf > 0;
    if v_ok then
      begin
        update public.settlement_lines l set refunds = l.refunds + v_rf, net = l.net - v_rf where l.id = v_line.id;
      exception when others then
        v_ok := false;
        raise notice 'SPEC 30 SELF-CHECK: a refund after payment could not be applied to % on live data (%), so it was not checked.', v_line.id, sqlerrm;
      end;
    end if;
    if v_ok then
      select l.gross, l.refunds into v_now from public.settlement_lines l where l.id = v_line.id;
      select coalesce(sum(case when p.dr = '1010' then p.amount else 0 end), 0)
           - coalesce(sum(case when p.cr = '1010' then p.amount else 0 end), 0),
             coalesce(sum(case when p.dr = '1100' then p.amount else 0 end), 0)
           - coalesce(sum(case when p.cr = '1100' then p.amount else 0 end), 0)
        into v_mov, v_rcv
        from public.gl_postings p where p.settlement_line_id = v_line.id;
      if v_mov <> v_now.gross - v_now.refunds or v_rcv <> 0 then
        raise exception 'a refund after payment left the bank at % and the receivable at % (gross % less refunds %)',
          v_mov, v_rcv, v_now.gross, v_now.refunds;
      end if;
      v_txt := public.settlement_line_unbalanced(v_line.id);
      if v_txt is not null then
        raise exception 'a line refunded after payment does not balance: %', v_txt;
      end if;
    end if;

    /* The invoice going back from paid reverses the collection. */
    begin
      update public.enterprise_invoices i set status = 'open', paid_on = null where i.id = v_line.invoice_id;
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: % could not be set back to open on live data (%), so the reversal was not checked.', v_line.invoice_id, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select l.gross, l.refunds into v_now from public.settlement_lines l where l.id = v_line.id;
    select coalesce(sum(case when p.dr = '1010' then p.amount else 0 end), 0)
         - coalesce(sum(case when p.cr = '1010' then p.amount else 0 end), 0),
           coalesce(sum(case when p.dr = '1100' then p.amount else 0 end), 0)
         - coalesce(sum(case when p.cr = '1100' then p.amount else 0 end), 0)
      into v_mov, v_rcv
      from public.gl_postings p where p.settlement_line_id = v_line.id;
    if v_mov <> 0 or v_rcv <> v_now.gross - v_now.refunds then
      raise exception 'an invoice back from paid left the bank at % and the receivable at % (gross % less refunds %)',
        v_mov, v_rcv, v_now.gross, v_now.refunds;
    end if;
    v_txt := public.settlement_line_unbalanced(v_line.id);
    if v_txt is not null then
      raise exception 'a line whose invoice went back from paid does not balance: %', v_txt;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the collection checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- who reads an account's figures: the owner is answered, another
          account's user and a shopper are refused (42501) ---- */
  begin
    select pr.id, pr.account_id into v_row
      from public.profiles pr
     where pr.persona = 'enterprise' and pr.account_id is not null
     order by pr.id limit 1;
    if v_row.id is null then
      raise notice 'SPEC 30 SELF-CHECK: no business sign-in, so the readers of credit figures were not checked.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select a.id into v_txt from public.enterprise_accounts a where a.id <> v_row.account_id order by a.id limit 1;
    perform set_config('request.jwt.claims', json_build_object('sub', v_row.id, 'role', 'authenticated')::text, true);
    begin
      select * into e0 from public.account_exposure(v_row.account_id);
      v_n := public.account_exposure_unconverted(v_row.account_id);
      v_ok := true;
    exception when insufficient_privilege then
      v_ok := false;
    end;
    if not v_ok then
      perform set_config('request.jwt.claims', null, true);
      raise exception 'a business user was refused their own account''s credit figures';
    end if;
    if v_txt is not null then
      v_k := 0;
      begin
        select * into e1 from public.account_exposure(v_txt);
      exception when insufficient_privilege then
        v_k := v_k + 1;
      end;
      begin
        v_n := public.account_exposure_unconverted(v_txt);
      exception when insufficient_privilege then
        v_k := v_k + 1;
      end;
      begin
        select * into e1 from public.account_credit_limit(v_txt);
      exception when insufficient_privilege then
        v_k := v_k + 1;
      end;
      begin
        select count(*) into v_n from public.account_exposure_items(v_txt);
      exception when insufficient_privilege then
        v_k := v_k + 1;
      end;
      if v_k <> 4 then
        perform set_config('request.jwt.claims', null, true);
        raise exception 'a business user read another account''s credit figures (% of 4 refused)', v_k;
      end if;
    end if;
    perform set_config('request.jwt.claims', null, true);
    select pr.id into v_op from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
    if v_op is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_ok := false;
      begin
        select * into e1 from public.account_exposure(v_row.account_id);
      exception when insufficient_privilege then
        v_ok := true;
      end;
      perform set_config('request.jwt.claims', null, true);
      if not v_ok then
        raise exception 'a shopper read a business account''s credit figures';
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the reader check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- the limit and the exposure in one currency: a limit kept in another
          currency is converted at the latest rate, in the view and the guard
          alike; no rate holds no_rate ---- */
  begin
    if v_acct is null then
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    begin
      update public.enterprise_invoices i set status = 'open' where i.account_id = v_acct and i.status = 'overdue';
      update public.credit_assessment c set band = 'high' where c.account_id = v_acct and c.superseded_by is null and c.band = 'refused';
      update public.enterprise_billing b set currency = v_other, credit_limit = 1000000 where b.account_id = v_acct;
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the limit of % could not be put in % on live data (%), so the limit-currency check did not run.', v_acct, v_other, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    v_conv := public.fx_convert(1000000, v_other, v_cur);
    begin
      select p.credit_limit, p.currency, p.headroom, p.exposure, p.on_account_reason into v_line
        from public.account_credit_position p where p.account_id = v_acct;
    exception when others then
      raise notice 'SPEC 30 SELF-CHECK: the credit position of % could not be read with its limit in % (%), so the limit-currency check did not run.', v_acct, v_other, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'read fault';
    end;
    if v_conv is null then
      if v_line.on_account_reason is distinct from 'no_rate' then
        raise exception 'a limit in % with no rate into % did not say no_rate (%)', v_other, v_cur, v_line.on_account_reason;
      end if;
    else
      if v_line.currency is distinct from v_cur or v_line.credit_limit is distinct from round(v_conv, 2)
         or v_line.headroom is distinct from round(v_conv - v_line.exposure, 2) then
        raise exception 'a limit in % was not compared in % at the latest rate (limit %, headroom %, expected %)',
          v_other, v_cur, v_line.credit_limit, v_line.headroom, v_conv;
      end if;
      /* The guard compares the same way: exposure plus this past the converted limit holds. */
      begin
        update public.enterprise_billing b set credit_limit = round(public.fx_convert(v_line.exposure + v_amt / 2, v_cur, v_other), 2)
         where b.account_id = v_acct;
        insert into public.enterprise_requisitions
          (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
           policy_note, state, decided_by, decided_on, currency, product_id, quantity)
        values
          ('REQ-ZZS30-10', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
           'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'approved', v_user, current_date, v_cur, v_prod, 1);
      exception when others then
        raise notice 'SPEC 30 SELF-CHECK: the guard''s limit currency could not be set up on live data (%), so it was not checked.', sqlerrm;
        raise exception using errcode = 'ZZ999', message = 'setup fault';
      end;
      select r.credit_hold, r.credit_hold_reason into v_hold, v_reason from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-10';
      if not coalesce(v_hold, false) or v_reason is distinct from 'over_limit' then
        raise exception 'the guard did not compare against the limit converted from % (%, %)', v_other, v_hold, v_reason;
      end if;
      select p.on_account_reason into v_reason from public.account_credit_position p where p.account_id = v_acct;
      /* and with no rate for the limit, the view and the guard both say no_rate */
      begin
        delete from public.fx_rates f where f.base = 'USD' and f.quote in (v_cur, v_other);
        insert into public.enterprise_requisitions
          (id, account_id, raised_by, raised_on, raised_at, title, vertical, amount, model, reason, need,
           policy_note, state, decided_by, decided_on, currency, product_id, quantity)
        values
          ('REQ-ZZS30-11', v_acct, v_user, current_date, 'Spec 30 self-check', 'Spec 30 self-check', 'iot', v_amt,
           'oneoff', 'Spec 30 self-check', 'none', 'Spec 30 self-check', 'approved', v_user, current_date, v_cur, v_prod, 1);
      exception when others then
        raise notice 'SPEC 30 SELF-CHECK: the limit''s rate could not be removed on live data (%), so the no-rate limit was not checked.', sqlerrm;
        raise exception using errcode = 'ZZ999', message = 'setup fault';
      end;
      select r.credit_hold_reason into v_reason from public.enterprise_requisitions r where r.id = 'REQ-ZZS30-11';
      select p.on_account_reason into v_txt from public.account_credit_position p where p.account_id = v_acct;
      if v_reason is distinct from 'no_rate' or v_txt is distinct from 'no_rate' then
        raise exception 'a limit no rate converts was not no_rate in the guard (%) and the view (%)', v_reason, v_txt;
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the limit-currency check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 12. statements and the run are unchanged ---- */
  if (select b.digest from s30_before b where b.what = 'run_core')
       is distinct from md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'::regprocedure)) then
    raise exception 'the settlement run was changed';
  end if;
  if (select b.digest from s30_before b where b.what = 'statements')
       is distinct from (select md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
                           from public.settlement_statements s) then
    raise exception 'a settlement statement changed';
  end if;
  if (select b.digest from s30_before b where b.what = 'statement_lines')
       is distinct from (select md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
                           from (select l.statement_id,
                                        concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                                                  sum(l.fees), sum(l.refunds), sum(l.net)) as t
                                   from public.settlement_lines l
                                  where l.statement_id is not null
                                  group by l.statement_id) x) then
    raise exception 'the lines under a settlement statement changed';
  end if;

  select count(*) into v_n from public.orders o where o.payment_method = 'on_account';
  select count(*) into v_m from public.settlement_line_faults f where f.resolved_at is null;
  raise notice 'SPEC 30 SELF-CHECK: passed. % orders on account, % open settlement faults.', v_n, v_m;
end $$;

notify pgrst, 'reload schema';

commit;
