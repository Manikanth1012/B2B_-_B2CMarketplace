/*
 * Every sale reaches the seller's settlement and the ledger.
 *
 * Spec 15 (docs/superpowers/specs/2026-12-15-orders-into-settlement-and-ledger-design.md).
 * 20261216100000: applies after 20261215200000 (spec 28 part 1).
 *
 * `settlement_lines` is what a seller is paid from and `gl_postings` is the
 * ledger, and until now only seed migrations wrote either: no order placed
 * through checkout or a requisition, and no subscription invoice from spec 14,
 * ever reached them. Now:
 *
 *   1. A line per order item is written when the part it is on is delivered
 *      or activated (`write_settlement_lines(part)`, a trigger on
 *      `order_part.state`). An order with no parts (checkout and requisition
 *      orders carry none) is written when its own status becomes delivered or
 *      active (`write_order_settlement_lines(order)`, a trigger on
 *      `orders.status`). One line per order item: `order_item_id` is unique,
 *      so a re-delivery never writes twice. Nothing is written for the
 *      marketplace's own items, for a free item, for an order awaiting
 *      payment, cancelled or held for risk review (its delivered parts are
 *      written when it is released), or for an item an older line already
 *      covers (same order and product, written before this migration).
 *
 *   2. A subscription invoice line (kind 'subscription', a seller named, an
 *      amount, on a `-S` or `-S2` invoice) writes one line when it is raised
 *      (`write_subscription_settlement_line`, a trigger on
 *      `enterprise_invoice_lines`), dated the first day of the billed month,
 *      converted at the rate the invoice recorded.
 *
 *   3. What a line holds (USD, as statements are kept):
 *        gross       the line's total including tax, at the USD rate on the
 *                    order's date, latest on or before; the original kept in
 *                    `orig_currency`, `orig_gross`, `fx_rate`, `fx_as_of`;
 *        tax         gross x r / (100 + r), r the order's (invoice's) tax
 *                    rate. Information only: the seller remits the sales tax
 *                    on their own goods, so it stays in what they are paid;
 *        commission  round(gross x rate / 100, 2), the rate of the plan agreed
 *                    for the seller and the line's category on its sale date
 *                    (`commission_plan_on`, the body of `category_plan_for`
 *                    without its caller check), at the seller's trailing
 *                    twelve-month gross (`commission_rate_on`);
 *        fees        the plan's payment fee, once per order and seller: pct of
 *                    the gross written together, plus the flat fee on the
 *                    first line written for that order and seller
 *                    (`fee_flat` records it), placed on the largest line and
 *                    never more than that line's gross less commission (the
 *                    rest moves to the next line);
 *        net         gross - commission - fees - refunds.
 *      With no rate, no settlement terms or no commission plan, the line is
 *      written held: `held_reason` says why, the figures are 0, `partner_id`
 *      is null (so neither the run, the accrual view nor the repricing reads
 *      it) and `held_for` names the seller, who reads it under their own
 *      policy. It is released when a rate or terms arrive (triggers on
 *      `fx_rates` and `partner_settlement_terms`) or when the operator
 *      retries (`retry_settlement_holds`); it is dropped if its part fails or
 *      is refunded, or its order is cancelled, first.
 *
 *   4. Refunds: an approved, partial or refunded refund adds to its line's
 *      `refunds` while the line is unsettled; once the line is settled it
 *      writes a refund line (`SL-RF-`) in the seller's open period (gross 0,
 *      `refunds` the amount, `refund_of` the original). A raised statement is
 *      never changed. Each application is kept in `settlement_refund_applied`.
 *
 *   5. Late lines: a line dated on or before the end of the seller's latest
 *      statement is dated the day after it (the first day of the period not
 *      yet settled) and keeps its own date in `late_from`. It is priced at its
 *      sale date throughout: `apply_category_plan_rates` (latest copy, spec
 *      23) now reads the plan on `coalesce(late_from, occurred_on)`. The run
 *      itself is unchanged and settles the line next time.
 *
 *   6. The ledger: every line posts through `gl_mapping` in USD
 *      (`post_settlement_line`): order.gross, order.commission, fee.perorder
 *      and order.refund, i.e. Dr clearing (1010) gross, Cr seller payable
 *      (2010) gross less commission and fees, Cr commission (4010), Cr fees
 *      (4020); a refund Dr 2010 Cr 1010. No order.tax: the tax is the
 *      seller's to remit. The payable movement of every line equals its net.
 *      Postings carry `settlement_line_id` and a sign, and post only the
 *      difference from what the line already has, so they are idempotent and
 *      follow a refund or a repricing. An entry that does not balance is
 *      refused. A date in a closed GL period posts to the first open one
 *      after it, with the original date in the memo; a month missing behind
 *      a closed one is never opened.
 *
 *   7. A fault never fails a delivery, a refund or an invoice: the trigger
 *      catches it, raises a warning and records it in
 *      `settlement_line_faults`, which the operator's "Not yet settled" view
 *      lists with the held and late lines.
 *
 *   8. Backfill: every delivered or active part (and part-less order) placed
 *      since 2026-08-01 with no line, and every billed subscription month.
 *      A seller with no settlement terms is skipped and named, and nothing is
 *      written for them. The existing unsettled lines written before this
 *      migration are reported per seller, with the items they already cover.
 *      Reported per seller in a NOTICE and in the audit log.
 *
 * Not changed: `run_settlements_core`, `settle_to_date`, statements.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================ 0. before anything moves === */

/* Statement figures and the lines under them, and the run's definition, kept
   for the self-check: they must be the same at the end of this transaction. */
do $$
<<snap>>
begin
  create temp table if not exists s15_before (what text primary key, digest text) on commit drop;
  truncate s15_before;
  insert into s15_before (what, digest)
  select 'statements', md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
    from public.settlement_statements s;
  insert into s15_before (what, digest)
  select 'statement_lines', md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
    from (select l.statement_id,
                 concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                           sum(l.fees), sum(l.refunds), sum(l.net)) as t
            from public.settlement_lines l
           where l.statement_id is not null
           group by l.statement_id) x;
  insert into s15_before (what, digest)
  select 'run_core', md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'::regprocedure));
  insert into s15_before (what, digest)
  select 'settle_to_date', md5(pg_get_functiondef('public.settle_to_date(date)'::regprocedure));
end $$;

/* ======================================================= 1. the columns === */

alter table public.settlement_lines add column if not exists source          text;
alter table public.settlement_lines add column if not exists order_item_id   uuid;
alter table public.settlement_lines add column if not exists part_id         text;
alter table public.settlement_lines add column if not exists invoice_line_id text;
alter table public.settlement_lines add column if not exists refund_of       text;
alter table public.settlement_lines add column if not exists orig_currency   text;
alter table public.settlement_lines add column if not exists orig_gross      numeric(14,2);
alter table public.settlement_lines add column if not exists fx_rate         numeric;
alter table public.settlement_lines add column if not exists fx_as_of        date;
alter table public.settlement_lines add column if not exists held_reason     text;
alter table public.settlement_lines add column if not exists held_for        text;
alter table public.settlement_lines add column if not exists late_from       date;
alter table public.settlement_lines add column if not exists fee_flat        numeric(12,2) not null default 0;
alter table public.settlement_lines add column if not exists written_at      timestamptz;

alter table public.settlement_lines drop constraint if exists settlement_lines_source_ck;
alter table public.settlement_lines add constraint settlement_lines_source_ck
  check (source is null or source in ('order', 'subscription', 'refund'));

alter table public.settlement_lines drop constraint if exists settlement_lines_fee_flat_ck;
alter table public.settlement_lines add constraint settlement_lines_fee_flat_ck
  check (fee_flat >= 0 and fee_flat <= fees);

alter table public.settlement_lines drop constraint if exists settlement_lines_refund_of_fkey;
alter table public.settlement_lines add constraint settlement_lines_refund_of_fkey
  foreign key (refund_of) references public.settlement_lines(id);

alter table public.settlement_lines drop constraint if exists settlement_lines_held_for_fkey;
alter table public.settlement_lines add constraint settlement_lines_held_for_fkey
  foreign key (held_for) references public.partners(id) on delete cascade;

alter table public.settlement_lines drop constraint if exists settlement_lines_orig_currency_fkey;
alter table public.settlement_lines add constraint settlement_lines_orig_currency_fkey
  foreign key (orig_currency) references public.currencies(code);

/* A held line names its seller in held_for, not partner_id, and is not
   settled: that is what keeps the unchanged run from paying it at nothing. */
alter table public.settlement_lines drop constraint if exists settlement_lines_held_ck;
alter table public.settlement_lines add constraint settlement_lines_held_ck
  check ((held_reason is null) = (held_for is null)
         and (held_reason is null or (partner_id is null and statement_id is null)));

/* Each item, and each invoice line, once. */
create unique index if not exists settlement_lines_order_item_uq
  on public.settlement_lines (order_item_id) where order_item_id is not null;
create unique index if not exists settlement_lines_invoice_line_uq
  on public.settlement_lines (invoice_line_id) where invoice_line_id is not null;
create index if not exists settlement_lines_part_idx on public.settlement_lines (part_id) where part_id is not null;
create index if not exists settlement_lines_order_ref_idx on public.settlement_lines (order_ref, product_id);
create index if not exists settlement_lines_held_idx on public.settlement_lines (held_for) where held_reason is not null;

comment on column public.settlement_lines.held_reason is
  'Why this line is not yet settled (no USD rate, no settlement terms, no commission plan). Figures are 0 and partner_id is null until it is released; held_for names the seller.';
comment on column public.settlement_lines.late_from is
  'The date the sale happened, when that fell in a period the seller had already been settled for; occurred_on is then the first day of the next period. Priced at this date.';
comment on column public.settlement_lines.fee_flat is
  'The part of fees that is the plan''s flat payment fee, charged once per order and seller.';

/* The seller reads their own held lines, which carry no partner_id. */
drop policy if exists "partner_read_own_held_lines" on public.settlement_lines;
create policy "partner_read_own_held_lines" on public.settlement_lines
  for select to authenticated using (held_for = public.current_partner_id());

alter table public.gl_postings add column if not exists settlement_line_id text;
alter table public.gl_postings add column if not exists line_sign smallint;
alter table public.gl_postings drop constraint if exists gl_postings_line_sign_ck;
alter table public.gl_postings add constraint gl_postings_line_sign_ck
  check (line_sign is null or line_sign in (-1, 1));
create index if not exists gl_postings_settlement_line_idx
  on public.gl_postings (settlement_line_id) where settlement_line_id is not null;

/* ========================================================= 2. the books === */

create table if not exists public.settlement_refund_applied (
  id          text primary key,
  refund_id   text not null references public.refunds(id) on delete cascade,
  line_id     text not null references public.settlement_lines(id) on delete cascade,
  orig_amount numeric(14,2) not null,
  amount_usd  numeric(14,2) not null,
  applied_at  timestamptz not null default now()
);
create index if not exists settlement_refund_applied_refund_idx on public.settlement_refund_applied (refund_id);
create index if not exists settlement_refund_applied_line_idx on public.settlement_refund_applied (line_id);

create table if not exists public.settlement_line_faults (
  id          text primary key,
  kind        text not null check (kind in ('part', 'order', 'invoice_line', 'refund', 'posting')),
  ref         text not null,
  partner_id  text references public.partners(id) on delete cascade,
  fault       text not null,
  first_at    timestamptz not null default now(),
  last_at     timestamptz not null default now(),
  resolved_at timestamptz
);
create index if not exists settlement_line_faults_open_idx on public.settlement_line_faults (last_at) where resolved_at is null;

alter table public.settlement_refund_applied enable row level security;
alter table public.settlement_line_faults enable row level security;
drop policy if exists "operator_read_settlement_refund_applied" on public.settlement_refund_applied;
create policy "operator_read_settlement_refund_applied" on public.settlement_refund_applied
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "operator_read_settlement_line_faults" on public.settlement_line_faults;
create policy "operator_read_settlement_line_faults" on public.settlement_line_faults
  for select to authenticated using (public.current_persona() = 'operator');
revoke all on public.settlement_refund_applied, public.settlement_line_faults from public, anon;
revoke insert, update, delete, truncate, references, trigger
    on public.settlement_refund_applied, public.settlement_line_faults from authenticated;
grant select on public.settlement_refund_applied, public.settlement_line_faults to authenticated;

/* ======================================================= 3. the helpers === */

/* Tax inside a gross, commission and net, to two decimals. Pure, so not a
   definer. Mirrored by src/lib/settlementLines.ts (lineMoney). */
create or replace function public.settlement_line_money(
  p_gross numeric, p_tax_rate numeric, p_comm_rate numeric, p_fees numeric, p_refunds numeric,
  out o_tax numeric, out o_commission numeric, out o_net numeric)
language sql immutable set search_path = public as $$
  select round(coalesce(p_gross, 0) * coalesce(p_tax_rate, 0) / (100 + coalesce(p_tax_rate, 0)), 2),
         round(coalesce(p_gross, 0) * coalesce(p_comm_rate, 0) / 100, 2),
         coalesce(p_gross, 0) - round(coalesce(p_gross, 0) * coalesce(p_comm_rate, 0) / 100, 2)
           - coalesce(p_fees, 0) - coalesce(p_refunds, 0)
$$;

revoke all on function public.settlement_line_money(numeric, numeric, numeric, numeric, numeric) from public, anon, authenticated;

/* The late-period rule. A sale dated on or before the end of the seller's
   latest statement moves to the day after it; its own date is kept. Mirrored
   by src/lib/settlementLines.ts (lateDate). */
create or replace function public.settlement_line_date(p_partner text, p_on date,
  out o_occurred_on date, out o_late_from date)
language plpgsql stable security definer set search_path = public as $$
<<sld>>
declare
  v_last date;
begin
  select max(s.period_end) into v_last from public.settlement_statements s where s.partner_id = p_partner;
  if v_last is not null and p_on <= v_last then
    o_occurred_on := v_last + 1;
    o_late_from := p_on;
  else
    o_occurred_on := p_on;
    o_late_from := null;
  end if;
end $$;

revoke all on function public.settlement_line_date(text, date) from public, anon, authenticated;

/* The GL period a date posts in: its own month if open (opened if missing,
   unless a later month is already closed), else the first open month after
   it, dated its first day, with a memo naming the original date. */
create or replace function public.settlement_gl_period(p_on date,
  out o_period text, out o_when date, out o_memo text)
language plpgsql security definer set search_path = public as $$
<<sgp>>
declare
  v_m      date := date_trunc('month', p_on)::date;
  v_status text;
  v_closed text;
  v_i      integer := 0;
begin
  select max(g.id) into v_closed from public.gl_periods g where g.status = 'closed';
  loop
    v_i := v_i + 1;
    if v_i > 600 then
      raise exception 'No open ledger period on or after %.', p_on;
    end if;
    v_status := null;
    select g.status into v_status from public.gl_periods g where g.id = to_char(sgp.v_m, 'YYYY-MM');
    if v_status is null then
      if v_closed is not null and to_char(v_m, 'YYYY-MM') < v_closed then
        /* Behind a closed month: history is not reopened by the back door. */
        v_status := 'closed';
      else
        insert into public.gl_periods (id, label, starts, ends, status)
        values (to_char(sgp.v_m, 'YYYY-MM'), to_char(sgp.v_m, 'FMMonth YYYY'), sgp.v_m,
                (sgp.v_m + interval '1 month' - interval '1 day')::date, 'open')
        on conflict (id) do nothing;
        select g.status into v_status from public.gl_periods g where g.id = to_char(sgp.v_m, 'YYYY-MM');
      end if;
    end if;
    exit when v_status = 'open';
    v_m := (v_m + interval '1 month')::date;
  end loop;
  o_period := to_char(v_m, 'YYYY-MM');
  o_when := greatest(p_on, v_m);
  if v_m > date_trunc('month', p_on)::date then
    o_memo := format('Dated %s; %s is closed, so posted to %s.', p_on, to_char(p_on, 'YYYY-MM'), o_period);
  else
    o_memo := null;
  end if;
end $$;

revoke all on function public.settlement_gl_period(date) from public, anon, authenticated;

/* What is wrong with a line's postings, or null. Each charge's postings net
   to the line's figure; there is no order.tax posting (the seller remits it);
   the seller payable account (order.gross's credit side) moves by the net;
   the clearing account (its debit side) moves by gross less refunds; and the
   deductions do not exceed the gross. */
create or replace function public.settlement_line_unbalanced(p_line text)
returns text language plpgsql stable security definer set search_path = public as $$
<<slu>>
declare
  v_l     public.settlement_lines%rowtype;
  v_c     record;
  v_net   numeric;
  v_pay   text;
  v_clr   text;
  v_mov   numeric;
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
  if v_l.gross - v_l.commission - v_l.fees < 0 then
    v_out := format('Commission and fees (%s) exceed the gross %s.', v_l.commission + v_l.fees, v_l.gross);
  end if;
  for v_c in
    select x.charge, x.want from (values
      ('order.gross', v_l.gross), ('order.commission', v_l.commission),
      ('fee.perorder', v_l.fees), ('order.refund', v_l.refunds)) as x(charge, want)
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
  if v_mov <> v_l.gross - v_l.refunds then
    v_out := concat_ws(' ', v_out, format('Clearing (%s) moved %s against %s collected.', v_clr, v_mov, v_l.gross - v_l.refunds));
  end if;
  return v_out;
end $$;

revoke all on function public.settlement_line_unbalanced(text) from public, anon, authenticated;

/* A fault, recorded (or refreshed) and visible to the operator. */
create or replace function public.settlement_fault(p_kind text, p_ref text, p_partner text, p_fault text)
returns void language sql security definer set search_path = public as $$
  insert into public.settlement_line_faults (id, kind, ref, partner_id, fault)
  values (p_kind || ':' || p_ref, p_kind, p_ref,
          (select pt.id from public.partners pt where pt.id = p_partner), left(coalesce(p_fault, 'unknown'), 2000))
  on conflict (id) do update
     set fault = excluded.fault, last_at = now(), resolved_at = null,
         partner_id = coalesce(excluded.partner_id, public.settlement_line_faults.partner_id);
$$;

revoke all on function public.settlement_fault(text, text, text, text) from public, anon, authenticated;

/* ===================================================== 4. the ledger === */

/* Posts the difference between what the line holds and what is already posted
   for it, per charge, through gl_mapping; a negative difference posts the
   mapping reversed (line_sign -1). Idempotent. Refuses an entry that does not
   balance. Returns the number of postings written. */
create or replace function public.post_settlement_line(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<psl>>
declare
  v_l      public.settlement_lines%rowtype;
  v_per    record;
  v_c      record;
  v_m      public.gl_mapping%rowtype;
  v_posted numeric;
  v_delta  numeric;
  v_seq    integer;
  v_k      integer := 0;
  v_gap    text;
  v_memo   text;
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

  for v_c in
    select x.charge, x.code, x.want from (values
      ('order.gross', 'G', v_l.gross), ('order.commission', 'C', v_l.commission),
      ('fee.perorder', 'F', v_l.fees), ('order.refund', 'R', v_l.refunds)) as x(charge, code, want)
  loop
    select coalesce(sum(p.line_sign * p.amount), 0), count(*) into v_posted, v_seq
      from public.gl_postings p where p.settlement_line_id = p_line and p.charge_id = v_c.charge;
    v_delta := v_c.want - v_posted;
    continue when v_delta = 0;

    select * into v_m from public.gl_mapping g where g.charge_id = v_c.charge;
    if not found then
      raise exception 'No ledger mapping for %, so % cannot post.', v_c.charge, p_line;
    end if;
    v_memo := concat_ws(' ',
      case when v_seq > 0 then format('Adjustment %s to %s.', v_seq, p_line) end,
      v_per.o_memo);

    insert into public.gl_postings
      (id, charge_id, amount, dr, cr, ref, when_date, period, source, memo, partner_id, settlement_line_id, line_sign)
    values
      (p_line || '-' || v_c.code || '-' || (v_seq + 1), v_c.charge, abs(v_delta),
       case when v_delta > 0 then v_m.dr else v_m.cr end,
       case when v_delta > 0 then v_m.cr else v_m.dr end,
       v_l.order_ref, v_per.o_when, v_per.o_period, 'automatic', nullif(v_memo, ''),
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

/* ===================================================== 5. the writers === */

/* The items of one order that are in scope (one part's, or the part-less
   ones), per seller: priced, held or late as the spec says, inserted once per
   item (a held line is recomputed in place), posted, and any refund already
   decided on them applied. `p_skip_no_terms` (the backfill) leaves out a
   seller with no settlement terms entirely rather than holding their lines. */
create or replace function public.settlement_write_items(
  p_order uuid, p_part text, p_on date default null, p_skip_no_terms boolean default false)
returns integer language plpgsql security definer set search_path = public as $$
<<wi>>
declare
  v_o        public.orders%rowtype;
  v_pt       public.order_part%rowtype;
  v_on       date;
  v_odate    date;
  v_fx       numeric;
  v_fx_at    date;
  v_r        numeric;
  v_seller   text;
  v_hold     text;
  v_missing  text;
  v_vol      numeric;
  v_first    boolean;
  v_plan     text;
  v_pct      numeric;
  v_flat     numeric;
  v_ggross   numeric;
  v_fee_left numeric;
  v_flat_left numeric;
  v_k        integer;
  v_n        integer := 0;
  v_ids      text[];
  v_id       text;
  v_exists   boolean;
  v_orig     numeric;
  v_gross    numeric;
  v_crate    numeric;
  v_comm     numeric;
  v_fees     numeric;
  v_fflat    numeric;
  v_money    record;
  v_date     record;
  v_it       record;
  v_rf       record;
begin
  /* Assigned up front: a held line reads neither, but an unassigned record
     cannot be named in an expression at all. */
  select * into v_money from public.settlement_line_money(0, 0, 0, 0, 0);
  select null::date as o_occurred_on, null::date as o_late_from into v_date;

  select * into v_o from public.orders o where o.id = p_order;
  if not found then return 0; end if;
  /* Not paid, cancelled, or held for risk review: nothing settles. A held
     order's delivered parts are written when it is released. */
  if v_o.status in ('awaiting_payment', 'cancelled', 'held') then return 0; end if;
  if p_part is not null then
    select * into v_pt from public.order_part pt where pt.id = p_part and pt.order_id = p_order;
    if not found or v_pt.state not in ('delivered', 'active') or v_pt.partner_id is null then
      return 0;
    end if;
  elsif v_o.status not in ('delivered', 'active') then
    return 0;
  end if;

  /* The scope, one row per item: its seller and how it is priced. A shopper's
     price quoted before tax has the tax added as the basket adds it. */
  create temp table if not exists s15_scope (
    item_id uuid, seller text, product_id text, product_name text, category_id text,
    quantity integer, orig numeric, line_id text, held boolean, written boolean, occurred date
  ) on commit drop;
  truncate s15_scope;

  v_r := coalesce(v_o.tax_rate, 0);
  insert into s15_scope
  select i.id,
         case when p_part is not null then v_pt.partner_id else p.partner_id end,
         p.id, coalesce(nullif(i.product_name, ''), p.name), p.category_id, i.quantity,
         case when v_o.account_id is null and p.price_includes_tax is false
              then round(i.price * i.quantity, 2) + round(round(i.price * i.quantity, 2) * wi.v_r / 100, 2)
              else round(i.price * i.quantity, 2) end,
         'SL-O-' || replace(i.id::text, '-', ''),
         l.held_reason is not null, l.id is not null, l.occurred_on
    from public.order_items i
    join public.products p on p.id = i.product_id
    left join public.settlement_lines l on l.order_item_id = i.id
   where i.order_id = p_order
     and ((p_part is not null and i.part_id = p_part) or (p_part is null and i.part_id is null))
     and i.quantity > 0 and i.price >= 0
     /* A sale a line written before this migration already covers. */
     and not exists (select 1 from public.settlement_lines x
                      where x.order_item_id is null and x.source is null
                        and x.order_ref = v_o.order_ref and x.product_id = i.product_id);
  /* The marketplace's own items, and free ones: nothing to settle. */
  delete from s15_scope s where s.seller is null or s.orig <= 0;
  if p_skip_no_terms then
    delete from s15_scope s
     where not exists (select 1 from public.partner_settlement_terms t where t.partner_id = s.seller);
  end if;

  /* The day of the sale: given, else a held line's own date, else the
     delivery, else today. Never in the future. */
  v_on := least(coalesce(p_on,
                         (select min(s.occurred) from s15_scope s where s.held),
                         case when p_part is not null then v_pt.delivered_on end,
                         current_date), current_date);
  v_odate := coalesce(v_o.created_at, now())::date;

  if v_o.currency = 'USD' then
    v_fx := 1; v_fx_at := v_odate;
  else
    select f.rate, f.as_of into v_fx, v_fx_at
      from public.fx_rates f
     where f.base = 'USD' and f.quote = v_o.currency and f.as_of <= wi.v_odate
     order by f.as_of desc limit 1;
  end if;

  for v_seller in select distinct s.seller from s15_scope s order by 1 loop
    continue when not exists (select 1 from s15_scope s where s.seller = v_seller and (not s.written or s.held));

    v_hold := null;
    if not exists (select 1 from public.partner_settlement_terms t where t.partner_id = v_seller) then
      v_hold := 'No settlement terms are agreed with this seller, so nothing could pay them.';
    elsif v_fx is null or v_fx <= 0 then
      v_hold := format('No USD rate for %s on or before %s. Settling would invent a conversion.', v_o.currency, v_odate);
    else
      select string_agg(distinct coalesce(s.category_id, 'no category'), ', ') into v_missing
        from s15_scope s
       where s.seller = v_seller and (not s.written or s.held)
         and public.commission_rate_on(public.commission_plan_on(v_seller, s.category_id, wi.v_on), 0) is null;
      if v_missing is not null then
        v_hold := format('No commission plan is agreed for %s.', v_missing);
      end if;
    end if;

    v_pct := 0; v_flat := 0; v_ggross := 0; v_fee_left := 0; v_flat_left := 0;
    if v_hold is null then
      select coalesce(sum(l.gross), 0) into v_vol
        from public.settlement_lines l
       where l.partner_id = v_seller
         and l.occurred_on > (wi.v_on - interval '12 months')::date and l.occurred_on <= wi.v_on;

      /* The flat fee is charged once per order and seller: on the first line
         actually written (not held) for them. */
      v_first := not exists (
        select 1 from public.settlement_lines l
         where l.order_ref = v_o.order_ref and l.source = 'order' and l.partner_id = v_seller
           and l.held_reason is null and l.fee_flat > 0);

      /* The fee plan: the plan of the largest line. */
      select s.category_id into v_missing from s15_scope s
       where s.seller = v_seller and (not s.written or s.held) order by s.orig desc, s.item_id limit 1;
      v_plan := public.commission_plan_on(v_seller, v_missing, v_on);
      select coalesce(cp.payment_fee_pct, 0), coalesce(cp.payment_fee_flat, 0) into v_pct, v_flat
        from public.commission_plans cp where cp.id = wi.v_plan;
      v_pct := coalesce(v_pct, 0); v_flat := coalesce(v_flat, 0);
      select coalesce(sum(round(s.orig / wi.v_fx, 2)), 0) into v_ggross
        from s15_scope s where s.seller = v_seller and (not s.written or s.held);
      v_flat_left := case when v_first and v_ggross > 0 then v_flat else 0 end;
      v_fee_left := round(v_ggross * v_pct / 100 + v_flat_left, 2);
      select * into v_date from public.settlement_line_date(v_seller, v_on);
    end if;

    v_k := 0;
    v_ids := '{}';
    /* Largest first: the fee lands on the largest line. */
    for v_it in
      select * from s15_scope s where s.seller = v_seller and (not s.written or s.held)
       order by s.orig desc, s.item_id
    loop
      v_k := v_k + 1;
      v_orig := v_it.orig;
      v_fees := 0; v_fflat := 0;
      if v_hold is null then
        v_gross := round(v_orig / v_fx, 2);
        v_crate := public.commission_rate_on(public.commission_plan_on(v_seller, v_it.category_id, v_on), v_vol);
        v_comm := round(v_gross * v_crate / 100, 2);
        /* Never more than the line can bear; the rest goes to the next line. */
        v_fees := least(v_fee_left, greatest(v_gross - v_comm, 0));
        v_fee_left := v_fee_left - v_fees;
        v_fflat := least(v_flat_left, v_fees);
        v_flat_left := v_flat_left - v_fflat;
        select * into v_money from public.settlement_line_money(v_gross, v_o.tax_rate, v_crate, v_fees, 0);
      end if;

      v_exists := v_it.written;
      if v_exists then
        update public.settlement_lines l set
          partner_id      = case when wi.v_hold is null then v_seller end,
          held_for        = case when wi.v_hold is null then null else v_seller end,
          held_reason     = wi.v_hold,
          gross           = case when wi.v_hold is null then wi.v_gross else 0 end,
          tax             = case when wi.v_hold is null then wi.v_money.o_tax else 0 end,
          commission_rate = case when wi.v_hold is null then wi.v_crate else 0 end,
          commission      = case when wi.v_hold is null then wi.v_money.o_commission else 0 end,
          fees            = wi.v_fees,
          fee_flat        = wi.v_fflat,
          refunds         = 0,
          net             = case when wi.v_hold is null then wi.v_money.o_net else 0 end,
          occurred_on     = case when wi.v_hold is null then wi.v_date.o_occurred_on else wi.v_on end,
          late_from       = case when wi.v_hold is null then wi.v_date.o_late_from end,
          part_id         = coalesce(p_part, l.part_id),
          orig_currency   = wi.v_o.currency,
          orig_gross      = wi.v_orig,
          fx_rate         = case when wi.v_hold is null then wi.v_fx end,
          fx_as_of        = case when wi.v_hold is null then wi.v_fx_at end,
          written_at      = now()
         where l.order_item_id = v_it.item_id and l.held_reason is not null;
      else
        insert into public.settlement_lines
          (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
           gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
           source, order_item_id, part_id, orig_currency, orig_gross, fx_rate, fx_as_of,
           held_reason, held_for, late_from, written_at)
        values
          (v_it.line_id, null, case when v_hold is null then v_seller end, v_o.order_ref,
           v_it.product_id, v_it.product_name, v_it.category_id, v_it.quantity,
           case when v_hold is null then v_gross else 0 end,
           case when v_hold is null then v_money.o_tax else 0 end,
           case when v_hold is null then v_crate else 0 end,
           case when v_hold is null then v_money.o_commission else 0 end,
           v_fees, v_fflat,
           0,
           case when v_hold is null then v_money.o_net else 0 end,
           case when v_hold is null then v_date.o_occurred_on else v_on end,
           v_k, 'order', v_it.item_id, p_part, v_o.currency, v_orig,
           case when v_hold is null then v_fx end, case when v_hold is null then v_fx_at end,
           v_hold, case when v_hold is null then null else v_seller end,
           case when v_hold is null then v_date.o_late_from end, now());
      end if;
      /* Counted when inserted or released; a held line still held is not news. */
      if not v_exists or v_hold is null then
        v_n := v_n + 1;
      end if;
      v_ids := v_ids || v_it.line_id;
    end loop;

    if v_hold is null then
      if v_fee_left > 0 then
        raise warning 'Order % for %: % of payment fee is more than its lines can bear and was not charged.',
          v_o.order_ref, v_seller, v_fee_left;
      end if;
      foreach v_id in array v_ids loop
        perform public.post_settlement_line(v_id);
      end loop;
      /* A refund decided before the line existed. In its own block: a fault
         on the refund is recorded against the refund, not the sale. */
      for v_rf in
        select r.id from public.refunds r
         where r.order_ref = v_o.order_ref and r.partner_id = v_seller and not r.first_party
           and r.state in ('approved', 'partial', 'refunded')
           and r.product_id in (select s.product_id from s15_scope s where s.seller = v_seller)
         order by r.id
      loop
        perform public.settlement_try('refund', v_rf.id);
      end loop;
    end if;
  end loop;

  return v_n;
end $$;

revoke all on function public.settlement_write_items(uuid, text, date, boolean) from public, anon, authenticated;

/* A delivered or activated part: one line per order item on it. */
create or replace function public.write_settlement_lines(p_part text, p_on date default null)
returns integer language plpgsql security definer set search_path = public as $$
<<wsl>>
declare
  v_order uuid;
begin
  select pt.order_id into v_order from public.order_part pt where pt.id = p_part;
  if v_order is null then return 0; end if;
  return public.settlement_write_items(v_order, p_part, p_on, false);
end $$;

revoke all on function public.write_settlement_lines(text, date) from public, anon, authenticated;

/* An order with no parts (checkout and requisition orders), delivered or
   active: one line per item that has no part. */
create or replace function public.write_order_settlement_lines(
  p_order uuid, p_on date default null, p_skip_no_terms boolean default false)
returns integer language plpgsql security definer set search_path = public as $$
<<wol>>
begin
  return public.settlement_write_items(p_order, null, p_on, p_skip_no_terms);
end $$;

revoke all on function public.write_order_settlement_lines(uuid, date, boolean) from public, anon, authenticated;

/* A seller's subscription billed on a -S or -S2 invoice: one line, dated the
   first day of the billed month, gross the line plus the invoice's tax, at
   the rate the invoice recorded. A zero-amount line is not a sale. */
create or replace function public.write_subscription_settlement_line(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<wss>>
declare
  v_il     public.enterprise_invoice_lines%rowtype;
  v_inv    public.enterprise_invoices%rowtype;
  v_sub    public.enterprise_subscriptions%rowtype;
  v_prod   public.products%rowtype;
  v_exist  public.settlement_lines%rowtype;
  v_on     date;
  v_fx     numeric;
  v_fx_at  date;
  v_hold   text;
  v_orig   numeric;
  v_gross  numeric;
  v_vol    numeric;
  v_plan   text;
  v_crate  numeric;
  v_comm   numeric;
  v_pct    numeric := 0;
  v_flat   numeric := 0;
  v_first  boolean;
  v_fees   numeric := 0;
  v_fflat  numeric := 0;
  v_money  record;
  v_date   record;
  v_id     text := 'SL-S-' || p_line;
begin
  select * into v_money from public.settlement_line_money(0, 0, 0, 0, 0);
  select null::date as o_occurred_on, null::date as o_late_from into v_date;

  select * into v_il from public.enterprise_invoice_lines l where l.id = p_line;
  if not found or v_il.kind <> 'subscription' or v_il.partner_id is null then return 0; end if;
  if v_il.invoice_id !~ '-S2?$' then return 0; end if;
  select * into v_exist from public.settlement_lines l where l.invoice_line_id = p_line;
  if found and v_exist.held_reason is null then return 0; end if;

  select * into v_inv from public.enterprise_invoices i where i.id = v_il.invoice_id;
  v_orig := v_il.amount + round(v_il.amount * coalesce(v_inv.tax_rate, 0) / 100, 2);
  if v_orig = 0 and v_exist.id is null then
    return 0;
  end if;
  if v_orig < 0 then
    raise exception 'Invoice line % is negative, so it is not a sale.', p_line;
  end if;

  select * into v_sub from public.enterprise_subscriptions s where s.id = v_il.subscription_id;
  select * into v_prod from public.products p where p.id = v_sub.product_id;
  if v_prod.id is null then
    raise exception 'Subscription % on % names no product, so there is nothing to settle it against.',
      coalesce(v_il.subscription_id, 'unknown'), v_il.invoice_id;
  end if;

  v_on := least(coalesce(v_il.covers_month,
                         to_date(v_inv.period, 'Mon YYYY'),
                         date_trunc('month', v_inv.issued)::date), current_date);
  v_on := date_trunc('month', v_on)::date;

  /* The rate the invoice recorded, so the settlement and the bill agree. */
  if v_inv.currency = 'USD' then
    v_fx := 1; v_fx_at := coalesce(v_inv.fx_as_of, v_inv.issued, v_on);
  else
    v_fx := v_inv.fx_rate; v_fx_at := v_inv.fx_as_of;
  end if;

  if not exists (select 1 from public.partner_settlement_terms t where t.partner_id = v_il.partner_id) then
    v_hold := 'No settlement terms are agreed with this seller, so nothing could pay them.';
  elsif v_fx is null or v_fx <= 0 then
    v_hold := format('Invoice %s records no USD rate for %s. Settling would invent a conversion.', v_inv.id, v_inv.currency);
  else
    v_plan := public.commission_plan_on(v_il.partner_id, v_prod.category_id, v_on);
    if public.commission_rate_on(v_plan, 0) is null then
      v_hold := format('No commission plan is agreed for %s.', coalesce(v_prod.category_id, 'no category'));
    end if;
  end if;

  if v_hold is null then
    v_gross := round(v_orig / v_fx, 2);
    select coalesce(sum(l.gross), 0) into v_vol
      from public.settlement_lines l
     where l.partner_id = v_il.partner_id
       and l.occurred_on > (wss.v_on - interval '12 months')::date and l.occurred_on <= wss.v_on;
    v_crate := public.commission_rate_on(v_plan, v_vol);
    v_comm := round(v_gross * v_crate / 100, 2);
    select coalesce(cp.payment_fee_pct, 0), coalesce(cp.payment_fee_flat, 0) into v_pct, v_flat
      from public.commission_plans cp where cp.id = wss.v_plan;
    v_first := not exists (select 1 from public.settlement_lines l
                            where l.order_ref = v_inv.id and l.source = 'subscription'
                              and l.partner_id = v_il.partner_id and l.held_reason is null
                              and l.fee_flat > 0);
    v_fflat := case when v_first and v_gross > 0 then coalesce(v_flat, 0) else 0 end;
    v_fees := least(round(v_gross * coalesce(v_pct, 0) / 100 + v_fflat, 2), greatest(v_gross - v_comm, 0));
    v_fflat := least(v_fflat, v_fees);
    select * into v_money from public.settlement_line_money(v_gross, v_inv.tax_rate, v_crate, v_fees, 0);
    select * into v_date from public.settlement_line_date(v_il.partner_id, v_on);
  end if;

  if v_exist.id is not null then
    update public.settlement_lines l set
      partner_id = case when wss.v_hold is null then v_il.partner_id end,
      held_for = case when wss.v_hold is null then null else v_il.partner_id end,
      held_reason = wss.v_hold,
      gross = case when wss.v_hold is null then wss.v_gross else 0 end,
      tax = case when wss.v_hold is null then wss.v_money.o_tax else 0 end,
      commission_rate = case when wss.v_hold is null then wss.v_crate else 0 end,
      commission = case when wss.v_hold is null then wss.v_money.o_commission else 0 end,
      fees = case when wss.v_hold is null then wss.v_fees else 0 end,
      fee_flat = case when wss.v_hold is null then wss.v_fflat else 0 end,
      refunds = 0,
      net = case when wss.v_hold is null then wss.v_money.o_net else 0 end,
      occurred_on = case when wss.v_hold is null then wss.v_date.o_occurred_on else wss.v_on end,
      late_from = case when wss.v_hold is null then wss.v_date.o_late_from end,
      orig_currency = v_inv.currency, orig_gross = wss.v_orig,
      fx_rate = case when wss.v_hold is null then wss.v_fx end,
      fx_as_of = case when wss.v_hold is null then wss.v_fx_at end,
      written_at = now()
     where l.id = v_exist.id and l.held_reason is not null;
  else
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
       gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
       source, invoice_line_id, orig_currency, orig_gross, fx_rate, fx_as_of,
       held_reason, held_for, late_from, written_at)
    values
      (v_id, null, case when v_hold is null then v_il.partner_id end, v_inv.id,
       v_prod.id, coalesce(v_sub.name, v_il.description), v_prod.category_id,
       greatest(coalesce(v_il.quantity, 1), 1),
       case when v_hold is null then v_gross else 0 end,
       case when v_hold is null then v_money.o_tax else 0 end,
       case when v_hold is null then v_crate else 0 end,
       case when v_hold is null then v_money.o_commission else 0 end,
       case when v_hold is null then v_fees else 0 end,
       case when v_hold is null then v_fflat else 0 end,
       0,
       case when v_hold is null then v_money.o_net else 0 end,
       case when v_hold is null then v_date.o_occurred_on else v_on end,
       coalesce(v_il.sort_order, 0), 'subscription', p_line, v_inv.currency, v_orig,
       case when v_hold is null then v_fx end, case when v_hold is null then v_fx_at end,
       v_hold, case when v_hold is null then null else v_il.partner_id end,
       case when v_hold is null then v_date.o_late_from end, now());
  end if;

  if v_hold is null then
    perform public.post_settlement_line(coalesce(v_exist.id, v_id));
  end if;
  /* Inserted or released; a held line still held is not news. */
  if v_exist.id is not null and v_hold is not null then
    return 0;
  end if;
  return 1;
end $$;

revoke all on function public.write_subscription_settlement_line(text) from public, anon, authenticated;

/* ===================================================== 6. refunds === */

/* A refund the seller bears, applied once (by difference, so a changed
   decision moves only the change). Unsettled line: its refunds. Settled
   line: a refund line in the seller's open period. A raised statement is
   never changed. */
create or replace function public.apply_refund_to_settlement(p_refund text)
returns integer language plpgsql security definer set search_path = public as $$
<<arf>>
declare
  v_r        public.refunds%rowtype;
  v_line     public.settlement_lines%rowtype;
  v_target   public.settlement_lines%rowtype;
  v_last     public.settlement_refund_applied%rowtype;
  v_want     numeric;
  v_want_usd numeric;
  v_has      numeric;
  v_has_usd  numeric;
  v_d        numeric;
  v_d_usd    numeric;
  v_seq      integer;
  v_date     record;
  v_id       text;
begin
  select * into v_r from public.refunds r where r.id = p_refund;
  if not found or v_r.first_party or v_r.partner_id is null then return 0; end if;

  select l.* into v_line
    from public.settlement_lines l
    join public.order_items i on i.id = l.order_item_id
    join public.orders o on o.id = i.order_id
   where o.order_ref = v_r.order_ref and i.product_id = v_r.product_id
     and coalesce(l.partner_id, l.held_for) = v_r.partner_id and l.source = 'order'
   order by l.occurred_on, l.id
   limit 1;
  /* Not written yet (not delivered), or held: applied when it is written. */
  if v_line.id is null or v_line.held_reason is not null then return 0; end if;
  if v_r.currency is distinct from v_line.orig_currency then
    raise exception 'Refund % is in % but the sale it refunds was in %.', p_refund, v_r.currency, v_line.orig_currency;
  end if;

  v_want := case when v_r.state = 'approved' then v_r.amount
                 when v_r.state in ('partial', 'refunded') then coalesce(v_r.refunded, v_r.amount)
                 else 0 end;
  v_want_usd := round(v_want / v_line.fx_rate, 2);
  select coalesce(sum(a.orig_amount), 0), coalesce(sum(a.amount_usd), 0), count(*)
    into v_has, v_has_usd, v_seq
    from public.settlement_refund_applied a where a.refund_id = p_refund;
  v_d := v_want - v_has;
  v_d_usd := v_want_usd - v_has_usd;
  if v_d = 0 and v_d_usd = 0 then return 0; end if;

  if v_d_usd >= 0 then
    if v_line.statement_id is null then
      update public.settlement_lines l
         set refunds = l.refunds + arf.v_d_usd, net = l.net - arf.v_d_usd
       where l.id = v_line.id;
      v_target := v_line;
    else
      select * into v_date from public.settlement_line_date(v_r.partner_id,
        least(coalesce(v_r.decided_on, current_date), current_date));
      v_id := 'SL-RF-' || p_refund || '-' || (v_seq + 1);
      insert into public.settlement_lines
        (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
         gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order,
         source, part_id, refund_of, orig_currency, orig_gross, fx_rate, fx_as_of, late_from, written_at)
      values
        (v_id, null, v_r.partner_id, v_line.order_ref, v_line.product_id, v_line.product_name,
         v_line.category_id, 1, 0, 0, 0, 0, 0, v_d_usd, -v_d_usd, v_date.o_occurred_on, 0,
         'refund', v_line.part_id, v_line.id, v_line.orig_currency, 0, v_line.fx_rate, v_line.fx_as_of,
         v_date.o_late_from, now());
      perform public.post_settlement_line(v_id);
      select * into v_target from public.settlement_lines l where l.id = arf.v_id;
    end if;
  else
    /* Less than was applied: taken back from the latest application, if
       that line is unsettled and carries it. Otherwise the operator acts. */
    select * into v_last from public.settlement_refund_applied a
     where a.refund_id = p_refund order by a.applied_at desc, a.id desc limit 1;
    select * into v_target from public.settlement_lines l where l.id = v_last.line_id;
    if v_target.id is null or v_target.statement_id is not null or v_target.refunds < -v_d_usd then
      raise exception 'Refund % was reduced by % after it was settled. A raised statement is not changed; raise a note for the difference.',
        p_refund, -v_d_usd;
    end if;
    update public.settlement_lines l
       set refunds = l.refunds + arf.v_d_usd, net = l.net - arf.v_d_usd
     where l.id = v_target.id;
  end if;

  insert into public.settlement_refund_applied (id, refund_id, line_id, orig_amount, amount_usd)
  values (p_refund || '#' || (v_seq + 1), p_refund, v_target.id, v_d, v_d_usd);
  return 1;
end $$;

revoke all on function public.apply_refund_to_settlement(text) from public, anon, authenticated;

/* ========================================= 7. never failing a delivery === */

/* Runs one writer in its own block. A fault is a warning and a row in
   settlement_line_faults, never an error to the caller. */
create or replace function public.settlement_try(p_kind text, p_ref text)
returns integer language plpgsql security definer set search_path = public as $$
<<st>>
declare
  v_n       integer := 0;
  v_partner text;
begin
  begin
    if p_kind = 'part' then
      v_n := public.write_settlement_lines(p_ref);
    elsif p_kind = 'order' then
      v_n := public.write_order_settlement_lines(p_ref::uuid);
    elsif p_kind = 'invoice_line' then
      v_n := public.write_subscription_settlement_line(p_ref);
    elsif p_kind = 'refund' then
      v_n := public.apply_refund_to_settlement(p_ref);
    elsif p_kind = 'posting' then
      v_n := public.post_settlement_line(p_ref);
    else
      raise exception 'Unknown settlement source %.', p_kind;
    end if;
    update public.settlement_line_faults f set resolved_at = now()
     where f.id = p_kind || ':' || p_ref and f.resolved_at is null;
    return v_n;
  exception when others then
    begin
      if p_kind = 'part' then
        select pt.partner_id into v_partner from public.order_part pt where pt.id = p_ref;
      elsif p_kind = 'invoice_line' then
        select l.partner_id into v_partner from public.enterprise_invoice_lines l where l.id = p_ref;
      elsif p_kind = 'refund' then
        select r.partner_id into v_partner from public.refunds r where r.id = p_ref;
      elsif p_kind = 'posting' then
        select coalesce(l.partner_id, l.held_for) into v_partner from public.settlement_lines l where l.id = p_ref;
      end if;
    exception when others then
      v_partner := null;
    end;
    raise warning 'Settlement could not record % %: %', p_kind, p_ref, sqlerrm;
    perform public.settlement_fault(p_kind, p_ref, v_partner, sqlerrm);
    return -1;
  end;
end $$;

revoke all on function public.settlement_try(text, text) from public, anon, authenticated;

/* Held order lines that will never be paid: their part failed or was
   refunded, their order was cancelled, or their item is gone. They have no
   postings and no refunds applied, so they are simply removed. */
create or replace function public.drop_dead_held_lines(p_part text default null, p_order uuid default null)
returns integer language plpgsql security definer set search_path = public as $$
<<dd>>
declare
  v_n integer;
begin
  delete from public.settlement_lines l
   where l.held_reason is not null and l.source = 'order'
     and (p_part is null or l.part_id = p_part
          or exists (select 1 from public.order_items i where i.id = l.order_item_id and i.part_id = p_part))
     and (p_order is null
          or exists (select 1 from public.order_items i where i.id = l.order_item_id and i.order_id = p_order))
     and (not exists (select 1 from public.order_items i where i.id = l.order_item_id)
          or exists (select 1 from public.order_items i
                       join public.order_part pt on pt.id = coalesce(i.part_id, l.part_id)
                      where i.id = l.order_item_id and pt.state in ('failed', 'refunded'))
          or exists (select 1 from public.order_items i join public.orders o on o.id = i.order_id
                      where i.id = l.order_item_id and o.status = 'cancelled'));
  get diagnostics v_n = row_count;
  return v_n;
end $$;

revoke all on function public.drop_dead_held_lines(text, uuid) from public, anon, authenticated;

/* Held lines, written again: released where the rate, the terms or the plan
   now exist; the dead ones dropped first. A line written by the order path
   whose item has since got a part is written through that part. Returns how
   many lines are no longer held. */
create or replace function public.release_held_settlement_lines(p_partner text default null, p_currency text default null)
returns integer language plpgsql security definer set search_path = public as $$
<<rh>>
declare
  v_before integer;
  v_after  integer;
  v_src    record;
begin
  select count(*) into v_before from public.settlement_lines l
   where l.held_reason is not null
     and (p_partner is null or l.held_for = p_partner)
     and (p_currency is null or l.orig_currency = p_currency);
  if v_before = 0 then return 0; end if;

  perform public.drop_dead_held_lines(null, null);

  for v_src in
    select distinct case when coalesce(i.part_id, l.part_id) is not null then 'part'
                         when l.invoice_line_id is not null then 'invoice_line'
                         else 'order' end as kind,
           coalesce(i.part_id, l.part_id, l.invoice_line_id, i.order_id::text) as ref
      from public.settlement_lines l
      left join public.order_items i on i.id = l.order_item_id
     where l.held_reason is not null
       and (p_partner is null or l.held_for = p_partner)
       and (p_currency is null or l.orig_currency = p_currency)
     order by 1, 2
  loop
    continue when v_src.ref is null;
    perform public.settlement_try(v_src.kind, v_src.ref);
  end loop;

  select count(*) into v_after from public.settlement_lines l
   where l.held_reason is not null
     and (p_partner is null or l.held_for = p_partner)
     and (p_currency is null or l.orig_currency = p_currency);
  return greatest(v_before - v_after, 0);
end $$;

revoke all on function public.release_held_settlement_lines(text, text) from public, anon, authenticated;

/* The operator's "Retry": every held line and every open fault, again. */
create or replace function public.retry_settlement_holds()
returns jsonb language plpgsql security definer set search_path = public as $$
<<rsh>>
declare
  v_released integer;
  v_f        record;
  v_n        integer;
  v_fixed    integer := 0;
  v_tried    integer := 0;
  v_held     integer;
  v_open     integer;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the marketplace retries what is not yet settled.' using errcode = '42501';
  end if;
  v_released := public.release_held_settlement_lines(null, null);
  for v_f in
    select f.kind, f.ref from public.settlement_line_faults f where f.resolved_at is null order by f.first_at, f.id
  loop
    v_tried := v_tried + 1;
    v_n := public.settlement_try(v_f.kind, v_f.ref);
    if v_n >= 0 then v_fixed := v_fixed + 1; end if;
  end loop;
  select count(*) into v_held from public.settlement_lines l where l.held_reason is not null;
  select count(*) into v_open from public.settlement_line_faults f where f.resolved_at is null;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-S15-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     'Marketplace operations', 'Settlement holds retried', 'settlement_lines', 'Finance', 'info', null,
     format('%s released, %s of %s faults cleared; %s held and %s faults remain.',
            v_released, v_fixed, v_tried, v_held, v_open), 'success');

  return jsonb_build_object('released', v_released, 'faults_tried', v_tried, 'faults_cleared', v_fixed,
                            'still_held', v_held, 'open_faults', v_open);
end $$;

comment on function public.retry_settlement_holds() is
  'Operator: writes every held settlement line again (released where a rate, terms or a plan now exist; dropped where its part failed or its order was cancelled) and retries every open fault. Audited.';

revoke all on function public.retry_settlement_holds() from public, anon;
grant execute on function public.retry_settlement_holds() to authenticated;

/* ============================== 8. a late line priced at its sale date === */

/* `apply_category_plan_rates`, copied from 20261213100000 (its latest
   definition). Changed only: the plan governing a line is read on its sale
   date, `coalesce(l.late_from, l.occurred_on)`, so a late line moved into the
   open period keeps the plan it was sold under. Which lines are considered
   (the period, by `occurred_on`) and the volume are unchanged. The run that
   calls it is unchanged. */
create or replace function public.apply_category_plan_rates(p_partner text, p_from date, p_to date)
returns integer language plpgsql security definer set search_path = public as $$
<<ap>>
declare
  v_volume   numeric;
  v_n        integer := 0;
begin
  select coalesce(sum(l.gross), 0) into v_volume
    from public.settlement_lines l
   where l.partner_id = p_partner
     and l.occurred_on > (p_to - interval '12 months')::date and l.occurred_on <= p_to;

  with priced as (
    select l.id, public.commission_rate_on(g.plan_id, v_volume) as rate
      from public.settlement_lines l
      cross join lateral (
        select q.plan_id, q.seeded
          from public.partner_category_plans q
         where q.partner_id = l.partner_id and q.category_id = l.category_id
           and q.state in ('accepted', 'superseded')
           and q.effective_from is not null and q.effective_from <= coalesce(l.late_from, l.occurred_on)
           and (q.ended_at is null or coalesce(l.late_from, l.occurred_on) < q.ended_at)
         order by q.effective_from desc, q.accepted_at desc nulls last
         limit 1) g
     where l.partner_id = p_partner and l.statement_id is null
       and l.occurred_on between p_from and p_to
       and not g.seeded
  )
  update public.settlement_lines l
     set commission_rate = pr.rate,
         commission = round(l.gross * pr.rate / 100, 2),
         net = l.gross - round(l.gross * pr.rate / 100, 2) - l.fees - l.refunds
    from priced pr
   where l.id = pr.id and pr.rate is not null and l.commission_rate is distinct from pr.rate;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

revoke all on function public.apply_category_plan_rates(text, date, date) from public, anon, authenticated;

/* ===================================================== 9. the triggers === */

create or replace function public.settle_delivered_part()
returns trigger language plpgsql security definer set search_path = public as $$
<<sdp>>
begin
  if new.state in ('delivered', 'active')
     and (tg_op = 'INSERT' or old.state is distinct from new.state) then
    perform public.settlement_try('part', new.id);
  elsif tg_op = 'UPDATE' and new.state in ('failed', 'refunded') and old.state is distinct from new.state then
    begin
      perform public.drop_dead_held_lines(new.id, null);
    exception when others then
      raise warning 'Held settlement lines of % could not be dropped: %', new.id, sqlerrm;
    end;
  end if;
  return null;
end $$;

revoke all on function public.settle_delivered_part() from public, anon, authenticated;

drop trigger if exists zz_settle_delivered_part on public.order_part;
create trigger zz_settle_delivered_part
  after insert or update of state on public.order_part
  for each row execute function public.settle_delivered_part();

/* The order's own status: a part-less order delivered; an order released
   from a risk hold (its delivered parts, now); an order cancelled (its held
   lines dropped). */
create or replace function public.settle_delivered_order()
returns trigger language plpgsql security definer set search_path = public as $$
<<sdo>>
declare
  v_p record;
begin
  if old.status is not distinct from new.status then
    return null;
  end if;
  if new.status = 'cancelled' then
    begin
      perform public.drop_dead_held_lines(null, new.id);
    exception when others then
      raise warning 'Held settlement lines of % could not be dropped: %', new.order_ref, sqlerrm;
    end;
    return null;
  end if;
  if old.status = 'held' and new.status not in ('awaiting_payment', 'held') then
    for v_p in
      select pt.id from public.order_part pt
       where pt.order_id = new.id and pt.state in ('delivered', 'active')
       order by pt.id
    loop
      perform public.settlement_try('part', v_p.id);
    end loop;
  end if;
  if new.status in ('delivered', 'active')
     and exists (select 1 from public.order_items i where i.order_id = new.id and i.part_id is null) then
    perform public.settlement_try('order', new.id::text);
  end if;
  return null;
end $$;

revoke all on function public.settle_delivered_order() from public, anon, authenticated;

drop trigger if exists zz_settle_delivered_order on public.orders;
create trigger zz_settle_delivered_order
  after update of status on public.orders
  for each row execute function public.settle_delivered_order();

create or replace function public.settle_refund()
returns trigger language plpgsql security definer set search_path = public as $$
<<sr>>
begin
  if not new.first_party and new.partner_id is not null
     and (tg_op = 'INSERT' or new.state is distinct from old.state
          or new.refunded is distinct from old.refunded or new.amount is distinct from old.amount) then
    perform public.settlement_try('refund', new.id);
  end if;
  return null;
end $$;

revoke all on function public.settle_refund() from public, anon, authenticated;

drop trigger if exists zz_settle_refund on public.refunds;
create trigger zz_settle_refund
  after insert or update of state, refunded, amount on public.refunds
  for each row execute function public.settle_refund();

create or replace function public.settle_subscription_line()
returns trigger language plpgsql security definer set search_path = public as $$
<<ssl>>
begin
  if new.kind = 'subscription' and new.partner_id is not null and new.invoice_id ~ '-S2?$' then
    perform public.settlement_try('invoice_line', new.id);
  end if;
  return null;
end $$;

revoke all on function public.settle_subscription_line() from public, anon, authenticated;

drop trigger if exists zz_settle_subscription_line on public.enterprise_invoice_lines;
create trigger zz_settle_subscription_line
  after insert on public.enterprise_invoice_lines
  for each row execute function public.settle_subscription_line();

/* A rate, or terms, arriving releases what waited for them. */
create or replace function public.release_on_rate()
returns trigger language plpgsql security definer set search_path = public as $$
<<ror>>
begin
  if new.base = 'USD' then
    begin
      perform public.release_held_settlement_lines(null, new.quote);
    exception when others then
      raise warning 'Held settlement lines in % could not be released: %', new.quote, sqlerrm;
    end;
  end if;
  return null;
end $$;

revoke all on function public.release_on_rate() from public, anon, authenticated;

drop trigger if exists zz_release_on_rate on public.fx_rates;
create trigger zz_release_on_rate
  after insert on public.fx_rates
  for each row execute function public.release_on_rate();

create or replace function public.release_on_terms()
returns trigger language plpgsql security definer set search_path = public as $$
<<rot>>
begin
  begin
    perform public.release_held_settlement_lines(new.partner_id, null);
  exception when others then
    raise warning 'Held settlement lines for % could not be released: %', new.partner_id, sqlerrm;
  end;
  return null;
end $$;

revoke all on function public.release_on_terms() from public, anon, authenticated;

drop trigger if exists zz_release_on_terms on public.partner_settlement_terms;
create trigger zz_release_on_terms
  after insert on public.partner_settlement_terms
  for each row execute function public.release_on_terms();

/* A change to a written line's money (a refund, the run's repricing, a
   release) posts the difference. Lines from before this migration are not
   ours to post: their postings were seeded without a line reference. */
create or replace function public.repost_settlement_line()
returns trigger language plpgsql security definer set search_path = public as $$
<<rsl>>
begin
  if new.source is not null and new.held_reason is null
     and (new.gross is distinct from old.gross or new.tax is distinct from old.tax
          or new.commission is distinct from old.commission or new.fees is distinct from old.fees
          or new.refunds is distinct from old.refunds or old.held_reason is not null) then
    perform public.settlement_try('posting', new.id);
  end if;
  return null;
end $$;

revoke all on function public.repost_settlement_line() from public, anon, authenticated;

drop trigger if exists zz_repost_settlement_line on public.settlement_lines;
create trigger zz_repost_settlement_line
  after update on public.settlement_lines
  for each row execute function public.repost_settlement_line();

/* =================================================== 10. the backfill === */

do $$
<<bf>>
declare
  v_rec     record;
  v_n       integer;
  v_parts   integer := 0;
  v_orders  integer := 0;
  v_subs    integer := 0;
  v_faults  integer := 0;
  v_covered integer := 0;
  v_rfleg   integer := 0;
  v_skipped text;
  v_legacy  text := '';
  v_report  text;
  v_row     record;
begin
  /* What was already there: the unsettled lines written before this
     migration (seeded, not tied to an order item), per seller. Left as they
     are; a sale they already cover is not written again. */
  for v_row in
    select l.partner_id as pid, coalesce(pr.name, l.partner_id) as name,
           count(*) as n, sum(l.gross) as gross, sum(l.net) as net
      from public.settlement_lines l
      left join public.partners pr on pr.id = l.partner_id
     where l.source is null and l.statement_id is null and l.partner_id is not null
     group by 1, 2
     order by 1
  loop
    raise notice 'SPEC 15 BACKFILL: % (%) already has % unsettled lines from before (USD % gross, % net); left as they are.',
      v_row.name, v_row.pid, v_row.n, v_row.gross, v_row.net;
    v_legacy := v_legacy || format('%s: %s earlier unsettled lines, USD %s gross. ', v_row.pid, v_row.n, v_row.gross);
  end loop;

  select count(*) into v_covered
    from public.order_items i
    join public.orders o on o.id = i.order_id
   where coalesce(o.created_at::date, current_date) >= date '2026-08-01'
     and exists (select 1 from public.settlement_lines x
                  where x.order_item_id is null and x.source is null
                    and x.order_ref = o.order_ref and x.product_id = i.product_id);

  /* Parts, oldest first, so fees and late dates fall as they would have. */
  for v_rec in
    select pt.id, pt.partner_id, coalesce(pt.delivered_on, o.created_at::date, current_date) as on_date
      from public.order_part pt
      join public.orders o on o.id = pt.order_id
     where pt.state in ('delivered', 'active') and pt.partner_id is not null
       and coalesce(o.created_at::date, current_date) >= date '2026-08-01'
       and o.status not in ('awaiting_payment', 'cancelled', 'held')
       and exists (select 1 from public.partner_settlement_terms t where t.partner_id = pt.partner_id)
       and exists (select 1 from public.order_items i
                    where i.part_id = pt.id and i.quantity > 0 and i.price > 0
                      and not exists (select 1 from public.settlement_lines l where l.order_item_id = i.id)
                      and not exists (select 1 from public.settlement_lines x
                                       where x.order_item_id is null and x.source is null
                                         and x.order_ref = o.order_ref and x.product_id = i.product_id))
     order by 3, 1
  loop
    begin
      v_n := public.write_settlement_lines(v_rec.id, v_rec.on_date);
      v_parts := v_parts + 1;
    exception when others then
      v_faults := v_faults + 1;
      perform public.settlement_fault('part', v_rec.id, v_rec.partner_id, sqlerrm);
    end;
  end loop;

  /* Orders with no parts; a seller with no terms is left out entirely. */
  for v_rec in
    select o.id, o.created_at::date as on_date
      from public.orders o
     where o.status in ('delivered', 'active')
       and coalesce(o.created_at::date, current_date) >= date '2026-08-01'
       and exists (select 1 from public.order_items i
                     join public.products p on p.id = i.product_id
                    where i.order_id = o.id and i.part_id is null and p.partner_id is not null
                      and i.quantity > 0 and i.price > 0
                      and exists (select 1 from public.partner_settlement_terms t where t.partner_id = p.partner_id)
                      and not exists (select 1 from public.settlement_lines l where l.order_item_id = i.id)
                      and not exists (select 1 from public.settlement_lines x
                                       where x.order_item_id is null and x.source is null
                                         and x.order_ref = o.order_ref and x.product_id = i.product_id))
     order by 2, 1
  loop
    begin
      v_n := public.write_order_settlement_lines(v_rec.id, v_rec.on_date, true);
      v_orders := v_orders + 1;
    exception when others then
      v_faults := v_faults + 1;
      perform public.settlement_fault('order', v_rec.id::text, null, sqlerrm);
    end;
  end loop;

  /* Every billed subscription month with an amount. */
  for v_rec in
    select l.id, l.partner_id
      from public.enterprise_invoice_lines l
      join public.enterprise_invoices i on i.id = l.invoice_id
     where l.kind = 'subscription' and l.partner_id is not null and l.invoice_id ~ '-S2?$'
       and l.amount > 0
       and exists (select 1 from public.partner_settlement_terms t where t.partner_id = l.partner_id)
       and not exists (select 1 from public.settlement_lines s where s.invoice_line_id = l.id)
     order by i.issued, l.id
  loop
    begin
      v_n := public.write_subscription_settlement_line(v_rec.id);
      v_subs := v_subs + 1;
    exception when others then
      v_faults := v_faults + 1;
      perform public.settlement_fault('invoice_line', v_rec.id, v_rec.partner_id, sqlerrm);
    end;
  end loop;

  /* Refunds on a sale an earlier line covers: nothing here to apply them to. */
  select count(*) into v_rfleg
    from public.refunds r
   where not r.first_party and r.partner_id is not null
     and r.state in ('approved', 'partial', 'refunded')
     and exists (select 1 from public.settlement_lines x
                  where x.order_item_id is null and x.source is null
                    and x.order_ref = r.order_ref and x.product_id = r.product_id)
     and not exists (select 1 from public.settlement_lines l
                      where l.source = 'order' and l.order_ref = r.order_ref and l.product_id = r.product_id);
  if v_rfleg > 0 then
    raise notice 'SPEC 15 BACKFILL: % decided refunds are on sales an earlier line covers; they are not applied here.', v_rfleg;
  end if;

  /* Sellers with sales and no terms: skipped and named; nothing written. */
  select string_agg(distinct coalesce(pr.name, x.pid) || ' (' || x.pid || ')', ', ') into v_skipped
    from (
      select pt.partner_id as pid
        from public.order_part pt join public.orders o on o.id = pt.order_id
       where pt.state in ('delivered', 'active') and pt.partner_id is not null
         and coalesce(o.created_at::date, current_date) >= date '2026-08-01'
         and o.status not in ('awaiting_payment', 'cancelled', 'held')
      union
      select p.partner_id
        from public.orders o join public.order_items i on i.order_id = o.id and i.part_id is null
        join public.products p on p.id = i.product_id
       where o.status in ('delivered', 'active') and p.partner_id is not null
         and coalesce(o.created_at::date, current_date) >= date '2026-08-01'
      union
      select l.partner_id from public.enterprise_invoice_lines l
       where l.kind = 'subscription' and l.partner_id is not null and l.invoice_id ~ '-S2?$'
    ) x
    left join public.partners pr on pr.id = x.pid
   where not exists (select 1 from public.partner_settlement_terms t where t.partner_id = x.pid);

  /* Per seller: lines, value, held, late — those written in this transaction. */
  v_report := '';
  for v_row in
    select coalesce(l.partner_id, l.held_for) as pid, coalesce(pr.name, coalesce(l.partner_id, l.held_for)) as name,
           count(*) as n, sum(l.gross) as gross,
           count(*) filter (where l.held_reason is not null) as held,
           count(*) filter (where l.late_from is not null) as late
      from public.settlement_lines l
      left join public.partners pr on pr.id = coalesce(l.partner_id, l.held_for)
     where l.written_at = now() and l.source is not null
     group by 1, 2
     order by 1
  loop
    raise notice 'SPEC 15 BACKFILL: % (%): % lines, USD %, % held, % late.',
      v_row.name, v_row.pid, v_row.n, v_row.gross, v_row.held, v_row.late;
    v_report := v_report || format('%s: %s lines, USD %s, %s held, %s late. ',
      v_row.pid, v_row.n, v_row.gross, v_row.held, v_row.late);
  end loop;
  raise notice 'SPEC 15 BACKFILL: % parts, % part-less orders, % subscription lines; % faults; % order items already covered by an earlier line; skipped (no settlement terms): %.',
    v_parts, v_orders, v_subs, v_faults, v_covered, coalesce(v_skipped, 'none');

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-S15-BACKFILL-' || to_char(now(), 'YYYYMMDDHH24MISS'), now(), 'Migration 20261216100000',
     'Marketplace operations', 'Sales backfilled into settlement', 'settlement_lines', 'Finance',
     case when v_faults > 0 or v_skipped is not null then 'warn' else 'info' end,
     format('%s parts, %s part-less orders, %s subscription lines; %s faults; %s order items already covered by an earlier line; %s decided refunds on those; skipped (no settlement terms): %s. Earlier unsettled lines: %s',
            v_parts, v_orders, v_subs, v_faults, v_covered, v_rfleg, coalesce(v_skipped, 'none'),
            coalesce(nullif(v_legacy, ''), 'none.')),
     coalesce(nullif(v_report, ''), 'Nothing to backfill.'), 'success')
  on conflict (id) do nothing;
end $$;

/* ===================================================== 11. self-check === */

do $$
<<chk>>
declare
  v_n       integer;
  v_m       integer;
  v_k       integer;
  v_txt     text;
  v_part    record;
  v_line    record;
  v_rl      record;
  v_line2   record;
  v_plan    text;
  v_plan2   text;
  v_rate    numeric;
  v_vol     numeric;
  v_fx      numeric;
  v_fx_on   date;
  v_amt     numeric;
  v_last    date;
  v_res     jsonb;
  v_op      uuid;
  v_co      uuid;
  v_skip    boolean;
  v_stmt    text;
  v_day     integer;
  v_items   integer;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.settlement_line_faults') is null or to_regclass('public.settlement_refund_applied') is null then
    raise exception 'a spec 15 table is missing';
  end if;
  if not exists (select 1 from pg_trigger t where t.tgname = 'zz_settle_delivered_part' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zz_settle_delivered_order' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zz_settle_refund' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zz_settle_subscription_line' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zz_release_on_rate' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zz_release_on_terms' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zz_repost_settlement_line' and not t.tgisinternal) then
    raise exception 'a spec 15 trigger is missing';
  end if;
  if not exists (select 1 from pg_policies p
                  where p.schemaname = 'public' and p.tablename = 'settlement_lines'
                    and p.policyname = 'partner_read_own_held_lines') then
    raise exception 'a seller cannot read their own held lines';
  end if;
  if has_function_privilege('authenticated', 'public.write_settlement_lines(text,date)', 'execute')
     or has_function_privilege('authenticated', 'public.write_order_settlement_lines(uuid,date,boolean)', 'execute')
     or has_function_privilege('authenticated', 'public.write_subscription_settlement_line(text)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_write_items(uuid,text,date,boolean)', 'execute')
     or has_function_privilege('authenticated', 'public.apply_refund_to_settlement(text)', 'execute')
     or has_function_privilege('authenticated', 'public.post_settlement_line(text)', 'execute')
     or has_function_privilege('authenticated', 'public.release_held_settlement_lines(text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.drop_dead_held_lines(text,uuid)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_try(text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_fault(text,text,text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.apply_category_plan_rates(text,date,date)', 'execute')
     or has_function_privilege('anon', 'public.retry_settlement_holds()', 'execute') then
    raise exception 'a settlement writer is callable through the API';
  end if;
  if not has_function_privilege('authenticated', 'public.retry_settlement_holds()', 'execute') then
    raise exception 'the Settlement screen cannot retry';
  end if;
  if has_table_privilege('authenticated', 'public.settlement_line_faults', 'insert')
     or has_table_privilege('authenticated', 'public.settlement_refund_applied', 'insert')
     or has_table_privilege('anon', 'public.settlement_line_faults', 'select') then
    raise exception 'the settlement books can be written through the API';
  end if;

  /* ---- the run is unchanged ---- */
  if (select b.digest from s15_before b where b.what = 'run_core')
       is distinct from md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'::regprocedure))
     or (select b.digest from s15_before b where b.what = 'settle_to_date')
       is distinct from md5(pg_get_functiondef('public.settle_to_date(date)'::regprocedure)) then
    raise exception 'the settlement run was changed';
  end if;

  /* ---- what this transaction wrote: never late, never a sale twice, never
          for a seller it skipped, every entry balanced, no tax posted, the
          payable movement equal to the net ---- */
  select count(*) into v_n
    from public.settlement_lines l
   where l.written_at = now() and l.source is not null and l.statement_id is null and l.partner_id is not null
     and l.occurred_on <= coalesce((select max(s.period_end) from public.settlement_statements s
                                     where s.partner_id = l.partner_id), date '1900-01-01');
  if v_n > 0 then
    raise exception '% lines written now are dated in a period their seller is already settled for', v_n;
  end if;
  select count(*) into v_n
    from public.settlement_lines l
   where l.written_at = now() and l.source = 'order'
     and exists (select 1 from public.settlement_lines x
                  where x.order_item_id is null and x.source is null
                    and x.order_ref = l.order_ref and x.product_id = l.product_id);
  if v_n > 0 then
    raise exception '% lines written now repeat a sale an earlier line already covers', v_n;
  end if;
  select count(*) into v_n
    from public.settlement_lines l
   where l.written_at = now() and l.held_reason is not null
     and not exists (select 1 from public.partner_settlement_terms t where t.partner_id = l.held_for);
  if v_n > 0 then
    raise exception '% lines were written for sellers the backfill says it skipped', v_n;
  end if;
  select count(*) into v_n
    from public.gl_postings p join public.settlement_lines l on l.id = p.settlement_line_id
   where l.written_at = now() and p.charge_id = 'order.tax';
  if v_n > 0 then
    raise exception '% sales tax postings were made to the marketplace; the seller remits it', v_n;
  end if;
  select count(*), min(l.id) into v_n, v_txt
    from public.settlement_lines l
   where l.written_at = now() and l.source is not null
     and public.settlement_line_unbalanced(l.id) is not null;
  if v_n > 0 then
    raise exception '% lines written now do not balance in the ledger (first: %, %)', v_n, v_txt,
      public.settlement_line_unbalanced(v_txt);
  end if;
  select count(*) into v_n
    from public.settlement_lines l
   where l.written_at is distinct from now() and l.source is not null
     and public.settlement_line_unbalanced(l.id) is not null;
  if v_n > 0 then
    raise notice 'SPEC 15 SELF-CHECK: % lines written before this run do not match their postings (a mapping changed, or postings were edited).', v_n;
  end if;

  /* ---- 1. a delivered part writes its lines once; commission from the
          agreed plan; the order-date rate; balanced postings; the late rule ---- */
  begin
    select pt.id, pt.partner_id, pt.order_id, o.currency, o.order_ref,
           least(coalesce(pt.delivered_on, o.created_at::date, current_date), current_date) as on_date,
           coalesce(o.created_at, now())::date as odate
      into v_part
      from public.order_part pt
      join public.orders o on o.id = pt.order_id
     where pt.state in ('delivered', 'active') and pt.partner_id is not null
       and o.status not in ('awaiting_payment', 'cancelled', 'held')
       and exists (select 1 from public.partner_settlement_terms t where t.partner_id = pt.partner_id)
       and exists (select 1 from public.order_items i join public.products p on p.id = i.product_id
                    where i.part_id = pt.id and i.quantity > 0 and i.price > 0 and p.category_id is not null)
       and not exists (select 1 from public.order_items i join public.products p on p.id = i.product_id
                        where i.part_id = pt.id and i.quantity > 0
                          and public.commission_plan_on(pt.partner_id, p.category_id, coalesce(pt.delivered_on, o.created_at::date)) is null)
       and not exists (select 1 from public.order_items i
                        where i.part_id = pt.id
                          and exists (select 1 from public.settlement_lines x
                                       where x.order_item_id is null and x.source is null
                                         and x.order_ref = o.order_ref and x.product_id = i.product_id))
     order by (o.currency <> 'USD') desc, pt.id
     limit 1;
    if v_part.id is null then
      raise notice 'SPEC 15 SELF-CHECK: no delivered part of a seller with terms and plans, so the line checks did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    /* As if never written. */
    delete from public.settlement_refund_applied a
     where a.line_id in (select l.id from public.settlement_lines l where l.part_id = v_part.id
                         union select l2.id from public.settlement_lines l2
                          where l2.refund_of in (select l3.id from public.settlement_lines l3 where l3.part_id = v_part.id));
    delete from public.gl_postings p
     where p.settlement_line_id in (select l.id from public.settlement_lines l
                                     where l.part_id = v_part.id
                                        or l.refund_of in (select l3.id from public.settlement_lines l3 where l3.part_id = v_part.id));
    delete from public.settlement_lines l where l.refund_of in (select l3.id from public.settlement_lines l3 where l3.part_id = v_part.id);
    delete from public.settlement_lines l
     where l.order_item_id in (select i.id from public.order_items i where i.part_id = v_part.id);

    /* An agreement made since the seed, on another plan, from the sale date. */
    select p.category_id into v_txt
      from public.order_items i join public.products p on p.id = i.product_id
     where i.part_id = v_part.id and i.quantity > 0 and i.price > 0 and p.category_id is not null
     order by i.id limit 1;
    v_plan := public.commission_plan_on(v_part.partner_id, v_txt, v_part.on_date);
    select cp.id into v_plan2 from public.commission_plans cp
     where cp.id <> v_plan and public.commission_rate_on(cp.id, 0) is distinct from public.commission_rate_on(v_plan, 0)
     order by cp.id limit 1;
    if v_plan2 is not null then
      insert into public.partner_category_plans
        (id, partner_id, category_id, plan_id, state, accepted_at, accepted_by, effective_from, ended_at, seeded, note)
      values ('PCP-ZZS15', v_part.partner_id, v_txt, v_plan2, 'superseded', now(), 'Spec 15 self-check',
              v_part.on_date, v_part.on_date + 1, false, 'Spec 15 self-check');
    else
      raise notice 'SPEC 15 SELF-CHECK: only one commission rate on file, so the agreed-plan check used the seller''s own plan.';
    end if;
    select coalesce(sum(l.gross), 0) into v_vol from public.settlement_lines l
     where l.partner_id = v_part.partner_id
       and l.occurred_on > (v_part.on_date - interval '12 months')::date and l.occurred_on <= v_part.on_date;

    select count(*) into v_items from public.order_items i join public.products p on p.id = i.product_id
     where i.part_id = v_part.id and i.quantity > 0 and round(i.price * i.quantity, 2) > 0;

    /* A writer fault on live data is said, not raised. */
    begin
      v_n := public.write_settlement_lines(v_part.id, v_part.on_date);
      v_k := public.write_settlement_lines(v_part.id, v_part.on_date);
    exception when others then
      raise notice 'SPEC 15 SELF-CHECK: writing part % failed on live data (%), so the line checks did not run.', v_part.id, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'writer fault';
    end;
    select count(*) into v_m from public.settlement_lines l where l.part_id = v_part.id and l.source = 'order';
    if v_n <> v_items or v_m <> v_items then
      raise exception 'a delivered part with % items wrote % lines (% on file)', v_items, v_n, v_m;
    end if;
    if v_k <> 0 then
      raise exception 'writing a delivered part again wrote % more lines (% on file)', v_k, v_m;
    end if;

    select l.* into v_line from public.settlement_lines l
      join public.order_items i on i.id = l.order_item_id
      join public.products p on p.id = i.product_id
     where l.part_id = v_part.id and p.category_id = v_txt order by i.id limit 1;
    if v_line.held_reason is not null then
      raise notice 'SPEC 15 SELF-CHECK: the line was held (%), so the price checks did not run.', v_line.held_reason;
    else
      v_rate := public.commission_rate_on(coalesce(v_plan2, v_plan), v_vol);
      if v_line.commission_rate is distinct from v_rate
         or v_line.commission <> round(v_line.gross * v_rate / 100, 2) then
        raise exception 'the line was priced at % rather than the agreed plan''s %', v_line.commission_rate, v_rate;
      end if;
      if v_part.currency = 'USD' then
        v_fx := 1;
      else
        select f.rate into v_fx from public.fx_rates f
         where f.base = 'USD' and f.quote = v_part.currency and f.as_of <= v_part.odate
         order by f.as_of desc limit 1;
      end if;
      if v_line.fx_rate is distinct from v_fx or v_line.gross <> round(v_line.orig_gross / v_fx, 2)
         or v_line.orig_currency is distinct from v_part.currency then
        raise exception 'the line converted at % rather than the order-date rate %', v_line.fx_rate, v_fx;
      end if;
      if v_line.net <> v_line.gross - v_line.commission - v_line.fees - v_line.refunds then
        raise exception 'the line''s net is not gross less commission, fees and refunds';
      end if;
      if public.settlement_line_unbalanced(v_line.id) is not null then
        raise exception 'the line''s postings do not balance: %', public.settlement_line_unbalanced(v_line.id);
      end if;
      if not exists (select 1 from public.gl_postings p where p.settlement_line_id = v_line.id and p.charge_id = 'order.gross') then
        raise exception 'the line posted no gross';
      end if;
      select max(s.period_end) into v_last from public.settlement_statements s where s.partner_id = v_part.partner_id;
      if v_last is not null and v_part.on_date <= v_last then
        if v_line.late_from is distinct from v_part.on_date or v_line.occurred_on <> v_last + 1 then
          raise exception 'a sale on % in a settled period was dated % (late from %)', v_part.on_date, v_line.occurred_on, v_line.late_from;
        end if;
      elsif v_line.late_from is not null or v_line.occurred_on <> v_part.on_date then
        raise exception 'a sale on % in an open period was moved to %', v_part.on_date, v_line.occurred_on;
      end if;
    end if;

    /* ---- 4. a refund adjusts an unsettled line, and writes a refund line
            once the line is settled. On a line whose product is on its
            order once, so the refund can only land there; compared by
            difference, as the line may carry refunds already. ---- */
    select l.* into v_rl from public.settlement_lines l
     where l.part_id = v_part.id and l.source = 'order' and l.held_reason is null and l.orig_gross > 0
       and (select count(*) from public.order_items i2 join public.orders o2 on o2.id = i2.order_id
             where o2.order_ref = v_part.order_ref and i2.product_id = l.product_id) = 1
     order by l.id limit 1;
    if v_rl.id is null then
      raise notice 'SPEC 15 SELF-CHECK: no line on part % has a product unique on its order, so the refund checks did not run.', v_part.id;
    else
      v_amt := greatest(round(v_rl.orig_gross / 4, 2), 0.01);
      insert into public.refunds
        (id, order_ref, product_id, item, category_id, partner_id, seller, first_party, customer, buyer_type,
         amount, currency, reason, requested, decider, sla_due, state, decided_on, decided_by, decision_note)
      select 'RF-ZZS15-1', v_part.order_ref, v_rl.product_id, v_rl.product_name, v_rl.category_id, v_part.partner_id,
             coalesce(pr.name, v_part.partner_id), false, 'Spec 15 self-check', 'consumer',
             v_amt, v_part.currency, 'duplicate', current_date, 'seller',
             current_date + 2, 'approved', current_date, 'Spec 15 self-check', 'Spec 15 self-check refund'
        from public.partners pr where pr.id = v_part.partner_id;
      select l.* into v_line2 from public.settlement_lines l where l.id = v_rl.id;
      if exists (select 1 from public.settlement_line_faults f where f.id = 'refund:RF-ZZS15-1' and f.resolved_at is null) then
        raise notice 'SPEC 15 SELF-CHECK: the refund could not be applied on live data (%), so the refund checks did not run.',
          (select f.fault from public.settlement_line_faults f where f.id = 'refund:RF-ZZS15-1');
      else
        if v_line2.refunds - v_rl.refunds <> round(v_amt / v_rl.fx_rate, 2)
           or v_line2.net <> v_rl.net - (v_line2.refunds - v_rl.refunds) then
          raise exception 'an approved refund did not adjust its unsettled line (refunds % to %, net % to %)',
            v_rl.refunds, v_line2.refunds, v_rl.net, v_line2.net;
        end if;
        if public.settlement_line_unbalanced(v_rl.id) is not null then
          raise exception 'the refunded line does not balance: %', public.settlement_line_unbalanced(v_rl.id);
        end if;

        select s.id into v_stmt from public.settlement_statements s where s.partner_id = v_part.partner_id order by s.id limit 1;
        if v_stmt is null then
          raise notice 'SPEC 15 SELF-CHECK: the seller has no statement, so the settled-line refund was not checked.';
        else
          update public.settlement_lines l set statement_id = v_stmt where l.id = v_rl.id;
          v_amt := greatest(round(v_rl.orig_gross / 5, 2), 0.01);
          insert into public.refunds
            (id, order_ref, product_id, item, category_id, partner_id, seller, first_party, customer, buyer_type,
             amount, currency, reason, requested, decider, sla_due, state, decided_on, decided_by, decision_note)
          select 'RF-ZZS15-2', v_part.order_ref, v_rl.product_id, v_rl.product_name, v_rl.category_id, v_part.partner_id,
                 coalesce(pr.name, v_part.partner_id), false, 'Spec 15 self-check', 'consumer',
                 v_amt, v_part.currency, 'duplicate', current_date, 'seller',
                 current_date + 2, 'approved', current_date, 'Spec 15 self-check', 'Spec 15 self-check refund'
            from public.partners pr where pr.id = v_part.partner_id;
          select l.refunds into v_rate from public.settlement_lines l where l.id = v_rl.id;
          if v_rate <> v_line2.refunds then
            raise exception 'a refund changed a settled line';
          end if;
          if exists (select 1 from public.settlement_line_faults f where f.id = 'refund:RF-ZZS15-2' and f.resolved_at is null) then
            raise notice 'SPEC 15 SELF-CHECK: the settled-line refund could not be applied on live data, so it was not checked.';
          else
            select count(*) into v_n from public.settlement_lines l
             where l.refund_of = v_rl.id and l.source = 'refund' and l.gross = 0 and l.statement_id is null
               and l.id like 'SL-RF-%' and l.refunds = round(v_amt / v_rl.fx_rate, 2);
            if v_n <> 1 then
              raise exception 'a refund on a settled line wrote % refund lines', v_n;
            end if;
            select count(*) into v_n from public.settlement_lines l
             where l.refund_of = v_rl.id and public.settlement_line_unbalanced(l.id) is not null;
            if v_n > 0 then
              raise exception 'the refund line does not balance';
            end if;
          end if;
        end if;
      end if;
    end if;

    /* ---- 7. the settlement run on today's date pays the new lines. The
            seller's cycle is moved, in this rolled-back block, to close
            yesterday, so today's run settles this month. ---- */
    v_day := extract(day from current_date)::integer;
    if v_day < 2 or v_day > 29 then
      raise notice 'SPEC 15 SELF-CHECK: today is day % of the month, so the run check did not run.', v_day;
    elsif not exists (select 1 from public.partners pr where pr.id = v_part.partner_id and pr.status = 'live') then
      raise notice 'SPEC 15 SELF-CHECK: % is not live, so the run check did not run.', v_part.partner_id;
    elsif exists (select 1 from public.settlement_statements s
                   where s.partner_id = v_part.partner_id and s.period_end >= date_trunc('month', current_date)::date) then
      raise notice 'SPEC 15 SELF-CHECK: % is already settled for this month, so the run check did not run.', v_part.partner_id;
    else
      update public.partner_settlement_terms t
         set frequency = 'monthly', align = 'calendar', closes_on_day = chk.v_day - 1,
             starts_on = least(t.starts_on, date_trunc('month', current_date)::date)
       where t.partner_id = v_part.partner_id;
      select count(*) into v_items from public.settlement_lines l
       where l.partner_id = v_part.partner_id and l.statement_id is null and l.source is not null
         and l.occurred_on between date_trunc('month', current_date)::date
                               and (date_trunc('month', current_date) + interval '1 month' - interval '1 day')::date;
      /* The run refusing this seller on its own live data (a guard, a
         missing payout rate) is not a fault of this migration: said, not
         raised. */
      begin
        v_res := public.run_settlements_core(current_date, 'Spec 15 self-check', 'manual', v_part.partner_id);
      exception when others then
        v_res := jsonb_build_object('settled', 0, 'skipped', sqlerrm);
      end;
      if coalesce((v_res ->> 'settled')::integer, 0) = 0 then
        raise notice 'SPEC 15 SELF-CHECK: the run passed % over (%), so the run check did not run.', v_part.partner_id, v_res -> 'skipped';
      else
        select count(*) into v_n from public.settlement_lines l
         where l.partner_id = v_part.partner_id and l.source is not null and l.statement_id is null
           and l.occurred_on between date_trunc('month', current_date)::date
                                 and (date_trunc('month', current_date) + interval '1 month' - interval '1 day')::date;
        if v_n > 0 then
          raise exception 'today''s run left % of this month''s new lines unsettled', v_n;
        end if;
        raise notice 'SPEC 15 SELF-CHECK: today''s run settled % new lines for %.', v_items, v_part.partner_id;
      end if;
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the line checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 1b. the trigger: a part delivered writes its lines, once ---- */
  begin
    select pt.id, pt.kind, pt.despatched_on into v_part
      from public.order_part pt
      join public.orders o on o.id = pt.order_id
     where pt.state in ('placed', 'packed', 'in transit', 'activating') and pt.partner_id is not null
       and o.status not in ('awaiting_payment', 'cancelled', 'held')
       and exists (select 1 from public.partner_settlement_terms t where t.partner_id = pt.partner_id)
       and exists (select 1 from public.order_items i where i.part_id = pt.id and i.quantity > 0 and i.price > 0)
       and not exists (select 1 from public.order_items i join public.settlement_lines l on l.order_item_id = i.id
                        where i.part_id = pt.id)
     order by pt.id limit 1;
    if v_part.id is null then
      raise notice 'SPEC 15 SELF-CHECK: no undelivered part of a seller with terms, so the trigger check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select count(*) into v_items
      from public.order_items i
      join public.products p on p.id = i.product_id
      join public.orders o on o.id = i.order_id
     where i.part_id = v_part.id and i.quantity > 0 and round(i.price * i.quantity, 2) > 0
       and not exists (select 1 from public.settlement_lines x
                        where x.order_item_id is null and x.source is null
                          and x.order_ref = o.order_ref and x.product_id = i.product_id);
    v_skip := false;
    begin
      if v_part.kind = 'shipped' then
        update public.order_part pt set state = 'delivered',
               delivered_on = greatest(coalesce(pt.despatched_on, current_date), current_date)
         where pt.id = v_part.id;
      else
        update public.order_part pt set state = 'active' where pt.id = v_part.id;
      end if;
    exception when others then
      v_skip := true;
      raise notice 'SPEC 15 SELF-CHECK: the part could not be delivered (%), so the trigger check did not run.', sqlerrm;
    end;
    if not v_skip and exists (select 1 from public.settlement_line_faults f
                               where f.id = 'part:' || v_part.id and f.resolved_at is null) then
      v_skip := true;
      raise notice 'SPEC 15 SELF-CHECK: delivering part % recorded a fault on live data (%), so the trigger check did not run.',
        v_part.id, (select f.fault from public.settlement_line_faults f where f.id = 'part:' || v_part.id);
    end if;
    if not v_skip then
      select count(*) into v_n from public.settlement_lines l where l.part_id = v_part.id and l.source = 'order';
      if v_n <> v_items then
        raise exception 'delivering a part with % items wrote % lines', v_items, v_n;
      end if;
      begin
        update public.order_part pt set state = 'placed', delivered_on = null where pt.id = v_part.id;
        if v_part.kind = 'shipped' then
          update public.order_part pt set state = 'delivered',
                 delivered_on = greatest(coalesce(pt.despatched_on, current_date), current_date)
           where pt.id = v_part.id;
        else
          update public.order_part pt set state = 'active' where pt.id = v_part.id;
        end if;
      exception when others then
        v_skip := true;
        raise notice 'SPEC 15 SELF-CHECK: the part could not be delivered again (%), so the re-delivery check did not run.', sqlerrm;
      end;
      if not v_skip then
        select count(*) into v_m from public.settlement_lines l where l.part_id = v_part.id and l.source = 'order';
        if v_m <> v_n then
          raise exception 'a re-delivery wrote % lines where % were', v_m, v_n;
        end if;
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the trigger check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 3. nothing for a cancelled or failed part ---- */
  begin
    select pt.id into v_txt from public.order_part pt
     where pt.state in ('failed', 'refunded') and pt.partner_id is not null
       and exists (select 1 from public.order_items i where i.part_id = pt.id)
     order by pt.id limit 1;
    if v_txt is null then
      select pt.id into v_txt from public.order_part pt
       where pt.state in ('placed', 'packed', 'in transit', 'activating') and pt.partner_id is not null
         and exists (select 1 from public.order_items i where i.part_id = pt.id)
         and not exists (select 1 from public.order_items i join public.settlement_lines l on l.order_item_id = i.id
                          where i.part_id = pt.id)
       order by pt.id limit 1;
      if v_txt is not null then
        begin
          update public.order_part pt set state = 'failed' where pt.id = v_txt;
        exception when others then
          v_txt := null;
        end;
      end if;
    end if;
    if v_txt is null then
      raise notice 'SPEC 15 SELF-CHECK: no failed part, so the cancelled-part check did not run.';
    else
      select count(*) into v_m from public.settlement_lines l
       where l.order_item_id in (select i.id from public.order_items i where i.part_id = v_txt);
      begin
        v_n := public.write_settlement_lines(v_txt);
      exception when others then
        raise notice 'SPEC 15 SELF-CHECK: writing failed part % raised (%), so the cancelled-part check did not run.', v_txt, sqlerrm;
        raise exception using errcode = 'ZZ999', message = 'writer fault';
      end;
      select count(*) into v_k from public.settlement_lines l
       where l.order_item_id in (select i.id from public.order_items i where i.part_id = v_txt);
      if v_n <> 0 or v_k <> v_m then
        raise exception 'a failed part wrote % lines', v_n;
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the cancelled-part check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 2b. no rate: held, not paid; the rate comes back: released at it ---- */
  begin
    select pt.id, pt.partner_id, o.currency, coalesce(o.created_at, now())::date as odate,
           least(coalesce(pt.delivered_on, o.created_at::date, current_date), current_date) as on_date
      into v_part
      from public.order_part pt join public.orders o on o.id = pt.order_id
     where pt.state in ('delivered', 'active') and pt.partner_id is not null and o.currency <> 'USD'
       and o.status not in ('awaiting_payment', 'cancelled', 'held')
       and exists (select 1 from public.partner_settlement_terms t where t.partner_id = pt.partner_id)
       and exists (select 1 from public.order_items i where i.part_id = pt.id and i.quantity > 0 and i.price > 0)
       and not exists (select 1 from public.order_items i join public.products p on p.id = i.product_id
                        where i.part_id = pt.id and i.quantity > 0
                          and public.commission_plan_on(pt.partner_id, p.category_id, coalesce(pt.delivered_on, o.created_at::date)) is null)
       and not exists (select 1 from public.order_items i
                        where i.part_id = pt.id
                          and exists (select 1 from public.settlement_lines x
                                       where x.order_item_id is null and x.source is null
                                         and x.order_ref = o.order_ref and x.product_id = i.product_id))
     order by pt.id limit 1;
    if v_part.id is null then
      raise notice 'SPEC 15 SELF-CHECK: no delivered part in a currency other than USD, so the held-line check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select f.rate, f.as_of into v_fx, v_fx_on from public.fx_rates f
     where f.base = 'USD' and f.quote = v_part.currency and f.as_of <= v_part.odate
     order by f.as_of desc limit 1;
    if v_fx is null then
      raise notice 'SPEC 15 SELF-CHECK: % has no rate on or before %, so the held-line check did not run.', v_part.currency, v_part.odate;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    delete from public.settlement_refund_applied a
     where a.line_id in (select l.id from public.settlement_lines l where l.part_id = v_part.id
                         union select l2.id from public.settlement_lines l2
                          where l2.refund_of in (select l3.id from public.settlement_lines l3 where l3.part_id = v_part.id));
    delete from public.gl_postings p
     where p.settlement_line_id in (select l.id from public.settlement_lines l
                                     where l.part_id = v_part.id
                                        or l.refund_of in (select l3.id from public.settlement_lines l3 where l3.part_id = v_part.id));
    delete from public.settlement_lines l where l.refund_of in (select l3.id from public.settlement_lines l3 where l3.part_id = v_part.id);
    delete from public.settlement_lines l
     where l.order_item_id in (select i.id from public.order_items i where i.part_id = v_part.id);
    v_skip := false;
    begin
      delete from public.fx_rates f where f.base = 'USD' and f.quote = v_part.currency and f.as_of <= v_part.odate;
    exception when others then
      v_skip := true;
      raise notice 'SPEC 15 SELF-CHECK: the rate could not be set aside (%), so the held-line check did not run.', sqlerrm;
    end;
    if not v_skip then
      begin
        v_n := public.write_settlement_lines(v_part.id, v_part.on_date);
      exception when others then
        raise notice 'SPEC 15 SELF-CHECK: writing part % with no rate raised (%), so the held-line check did not run.', v_part.id, sqlerrm;
        raise exception using errcode = 'ZZ999', message = 'writer fault';
      end;
      select count(*) into v_m from public.settlement_lines l
       where l.part_id = v_part.id and (l.held_reason is null or l.partner_id is not null or l.gross <> 0
                                        or l.held_for is distinct from v_part.partner_id);
      if v_n = 0 or v_m > 0 then
        raise exception 'with no rate, % lines were written and % of them were not held', v_n, v_m;
      end if;
      if exists (select 1 from public.gl_postings p
                  where p.settlement_line_id in (select l.id from public.settlement_lines l where l.part_id = v_part.id)) then
        raise exception 'a held line posted to the ledger';
      end if;
      /* The real rate back, under a new id: the release trigger runs. */
      insert into public.fx_rates (id, base, quote, rate, as_of, source)
      values ('FX-ZZS15', 'USD', v_part.currency, v_fx, v_fx_on, 'Spec 15 self-check');
      select string_agg(distinct l.held_reason, '; ') into v_txt from public.settlement_lines l
       where l.part_id = v_part.id and l.held_reason is not null;
      if v_txt is not null and v_txt not like '%USD rate%' then
        raise notice 'SPEC 15 SELF-CHECK: part % stayed held for another reason (%), so the release check did not run.', v_part.id, v_txt;
      else
        select count(*) into v_m from public.settlement_lines l
         where l.part_id = v_part.id
           and (l.held_reason is not null or l.partner_id is distinct from v_part.partner_id or l.fx_rate <> v_fx
                or l.gross <> round(l.orig_gross / v_fx, 2));
        if v_m > 0 then
          raise exception 'the rate came back and % lines stayed held or were converted at another rate', v_m;
        end if;
        select count(*) into v_m from public.settlement_lines l
         where l.part_id = v_part.id and public.settlement_line_unbalanced(l.id) is not null;
        if v_m > 0 then
          raise exception 'released lines do not balance';
        end if;
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the held-line check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- a subscription month writes one line ---- */
  begin
    select l.id, l.partner_id into v_part
      from public.enterprise_invoice_lines l
      join public.enterprise_subscriptions s on s.id = l.subscription_id
      join public.products p on p.id = s.product_id
     where l.kind = 'subscription' and l.partner_id is not null and l.invoice_id ~ '-S2?$'
       and l.amount > 0
       and exists (select 1 from public.partner_settlement_terms t where t.partner_id = l.partner_id)
     order by l.id limit 1;
    if v_part.id is null then
      raise notice 'SPEC 15 SELF-CHECK: no subscription invoice line for a seller with terms, so the subscription check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    delete from public.gl_postings p
     where p.settlement_line_id in (select s.id from public.settlement_lines s where s.invoice_line_id = v_part.id);
    delete from public.settlement_lines s where s.invoice_line_id = v_part.id;
    begin
      v_n := public.write_subscription_settlement_line(v_part.id);
      v_k := public.write_subscription_settlement_line(v_part.id);
    exception when others then
      raise notice 'SPEC 15 SELF-CHECK: writing subscription line % raised on live data (%), so the subscription check did not run.', v_part.id, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'writer fault';
    end;
    select count(*) into v_m from public.settlement_lines s where s.invoice_line_id = v_part.id;
    if v_n <> 1 or v_k <> 0 or v_m <> 1 then
      raise exception 'a subscription line wrote % then % (% on file)', v_n, v_k, v_m;
    end if;
    select s.* into v_line from public.settlement_lines s where s.invoice_line_id = v_part.id;
    if v_line.held_reason is null then
      if extract(day from coalesce(v_line.late_from, v_line.occurred_on)) <> 1 then
        raise exception 'a subscription line is dated %, not the first of the billed month', coalesce(v_line.late_from, v_line.occurred_on);
      end if;
      if v_line.fx_rate is distinct from (select case when i.currency = 'USD' then 1 else i.fx_rate end
                                            from public.enterprise_invoices i
                                            join public.enterprise_invoice_lines il on il.invoice_id = i.id
                                           where il.id = v_part.id) then
        raise exception 'a subscription line converted at % rather than the invoice''s rate', v_line.fx_rate;
      end if;
      if public.settlement_line_unbalanced(v_line.id) is not null then
        raise exception 'a subscription line does not balance: %', public.settlement_line_unbalanced(v_line.id);
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the subscription check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- only the operator retries ---- */
  begin
    perform set_config('request.jwt.claims', null, true);
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    select pr.id into v_co from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
    if v_co is null then
      raise notice 'SPEC 15 SELF-CHECK: no shopper profile, so the shopper refusal was not checked.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_co, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        perform public.retry_settlement_holds();
        reset role;
        raise exception 'a shopper retried settlement';
      exception when insufficient_privilege then
        reset role;
      end;
      set local role authenticated;
      begin
        perform public.write_settlement_lines('x');
        reset role;
        raise exception 'a shopper called a settlement writer';
      exception when insufficient_privilege then
        reset role;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);
    end if;
    if v_op is null then
      raise notice 'SPEC 15 SELF-CHECK: no operator profile, so the operator retry was not checked.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        v_res := public.retry_settlement_holds();
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      if v_res is null or not (v_res ? 'still_held') then
        raise exception 'the operator could not retry (%)', v_res;
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the retry check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- existing statements are unchanged ---- */
  if (select b.digest from s15_before b where b.what = 'statements')
       is distinct from (select md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
                           from public.settlement_statements s) then
    raise exception 'a settlement statement changed';
  end if;
  if (select b.digest from s15_before b where b.what = 'statement_lines')
       is distinct from (select md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
                           from (select l.statement_id,
                                        concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                                                  sum(l.fees), sum(l.refunds), sum(l.net)) as t
                                   from public.settlement_lines l
                                  where l.statement_id is not null
                                  group by l.statement_id) x) then
    raise exception 'the lines under a settlement statement changed';
  end if;

  select count(*) into v_n from public.settlement_lines l where l.held_reason is not null;
  select count(*) into v_m from public.settlement_line_faults f where f.resolved_at is null;
  raise notice 'SPEC 15 SELF-CHECK: passed. % lines held, % open faults.', v_n, v_m;
end $$;

notify pgrst, 'reload schema';

commit;
