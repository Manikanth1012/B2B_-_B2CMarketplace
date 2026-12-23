/*
 * Reverse-charge and exempt invoices in the ledger (a spec 30 follow-up).
 *
 * docs/superpowers/specs/2026-12-22-ledger-gap-reverse-charge-design.md
 * 20261220100000: applies after 20261219100000 (spec 32), and so after
 * 20261217100000 (spec 30) and 20261217200000.
 *
 * The gap. A business order carries the market's tax whatever the account's
 * tax position, and settlement wrote its gross with that tax in it. On a
 * reverse-charge or exempt account the invoice bills the untaxed price, so
 * the receivable (1100) held tax the buyer never pays, `order.collected`
 * cleared it into the bank (1010), and the seller was credited tax nobody
 * collected, with commission and the fee charged on it.
 *
 *   1. `settlement_lines.tax_basis` and `enterprise_invoices.tax_basis`, one
 *      of standard, reverse_charge or exempt, not null, default standard.
 *      `bill_account_orders` and `open_subscription_invoice` stamp the
 *      invoice from the choice they already make. `tax_basis` joins the
 *      source values of a settlement line, and `retax` the fault kinds.
 *   2. What a line wants: `settlement_line_tax_basis(line)`. Not on account
 *      (in `settlement_line_account`'s sense): standard. On account: the
 *      order's invoice's basis once invoiced, before that the account's flags
 *      (`account_tax_basis`: reverse charge first, then exempt).
 *   3. New lines are written untaxed from the start: `settlement_write_items`
 *      prices an item on account whose basis is not standard as the invoice
 *      line does, round(price x quantity / (1 + r/100), 2), and its tax is 0.
 *   4. `settlement_line_retax(line)`, by difference, so idempotent. An
 *      unsettled line is rewritten in place and reposted. A settled line is
 *      never touched: an `SL-TB-<line>-<n>` correcting line in the seller's
 *      open period carries the difference (signed), posted through the
 *      existing charges. `bill_account_orders` re-taxes, through
 *      `settlement_try('retax', line)`, any line of the orders it invoices
 *      whose basis the invoice contradicts.
 *   5. The backfill: invoices stamped from the prefix of their note, every
 *      line on account re-taxed, oldest first, through the same function.
 *      The size is said first, per seller and currency; each affected seller
 *      is told once (spec 26, in-app); one audit row when anything moved.
 *
 * Copied from their latest definitions, changed only as the spec says:
 * `settlement_line_account`, `settlement_line_unbalanced`,
 * `post_settlement_line`, `collect_on_invoice_paid`, `bill_account_orders`
 * and `open_subscription_invoice` (20261217100000; spec 32 did not replace
 * them), `settlement_write_items`, `settlement_try` and
 * `apply_category_plan_rates` (20261216100000).
 *
 * Not changed: orders, requisitions, budgets, exposure; invoices, their lines
 * and totals; subscription settlement figures, refunds,
 * `apply_refund_to_settlement`; `run_settlements_core`, raised statements,
 * notes, carry-forward; `gl_accounts`, `gl_mapping`.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================ 0. before anything moves === */

/* Statements and the lines under them must be the same at the end. */
do $$
<<snap>>
begin
  create temp table if not exists lg_before (what text primary key, digest text) on commit drop;
  truncate lg_before;
  insert into lg_before (what, digest)
  select 'statements', md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
    from public.settlement_statements s;
  insert into lg_before (what, digest)
  select 'statement_lines', md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
    from (select l.statement_id,
                 concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                           sum(l.fees), sum(l.refunds), sum(l.net)) as t
            from public.settlement_lines l
           where l.statement_id is not null
           group by l.statement_id) x;
  insert into lg_before (what, digest)
  select 'settled_lines', md5(coalesce(string_agg(
           concat_ws(',', l.id, l.statement_id, l.gross, l.tax, l.commission, l.fees, l.fee_flat,
                     l.refunds, l.net, l.orig_gross, l.occurred_on), '|' order by l.id), ''))
    from public.settlement_lines l
   where l.statement_id is not null;
end $$;

/* ======================================================= 1. the columns === */

alter table public.settlement_lines add column if not exists tax_basis text not null default 'standard';
alter table public.enterprise_invoices add column if not exists tax_basis text not null default 'standard';

/* Constraints are replaced in blocks that look before they drop, so the
   first NOTICE this migration raises is the size of the correction. */
do $$
<<cons>>
declare
  v_c record;
begin
  /* The columns' own checks, which no correcting line could pass: a
     correction carries the difference, so its figures may be negative. */
  for v_c in
    select c.conname
      from pg_constraint c
     where c.conrelid = 'public.settlement_lines'::regclass and c.contype = 'c'
       and pg_get_constraintdef(c.oid) ~ '^CHECK \(\(\(?(gross|tax|commission|fees)\)? >= '
     order by c.conname
  loop
    execute format('alter table public.settlement_lines drop constraint %I', v_c.conname);
  end loop;
  for v_c in
    select c.conname
      from pg_constraint c
     where c.conrelid = 'public.settlement_line_faults'::regclass and c.contype = 'c'
       and pg_get_constraintdef(c.oid) like '%kind%'
     order by c.conname
  loop
    execute format('alter table public.settlement_line_faults drop constraint %I', v_c.conname);
  end loop;
  for v_c in
    select c.conname, c.conrelid::regclass::text as tbl
      from pg_constraint c
     where (c.conrelid = 'public.settlement_lines'::regclass
            and c.conname in ('settlement_lines_source_ck', 'settlement_lines_fee_flat_ck', 'settlement_lines_tax_basis_ck'))
        or (c.conrelid = 'public.enterprise_invoices'::regclass and c.conname = 'enterprise_invoices_tax_basis_ck')
     order by c.conname
  loop
    execute format('alter table %s drop constraint %I', v_c.tbl, v_c.conname);
  end loop;
end $$;

alter table public.settlement_lines add constraint settlement_lines_gross_check
  check (gross >= 0 or source = 'tax_basis');
alter table public.settlement_lines add constraint settlement_lines_tax_check
  check (tax >= 0 or source = 'tax_basis');
alter table public.settlement_lines add constraint settlement_lines_commission_check
  check (commission >= 0 or source = 'tax_basis');
alter table public.settlement_lines add constraint settlement_lines_fees_check
  check (fees >= 0 or source = 'tax_basis');
alter table public.settlement_lines add constraint settlement_lines_source_ck
  check (source is null or source in ('order', 'subscription', 'refund', 'tax_basis'));
alter table public.settlement_lines add constraint settlement_lines_fee_flat_ck
  check (fee_flat >= 0 and (fee_flat <= fees or (source = 'tax_basis' and fee_flat = 0)));
alter table public.settlement_lines add constraint settlement_lines_tax_basis_ck
  check (tax_basis in ('standard', 'reverse_charge', 'exempt'));
alter table public.enterprise_invoices add constraint enterprise_invoices_tax_basis_ck
  check (tax_basis in ('standard', 'reverse_charge', 'exempt'));
alter table public.settlement_line_faults add constraint settlement_line_faults_kind_check
  check (kind in ('part', 'order', 'invoice_line', 'refund', 'posting', 'retax'));

create index if not exists settlement_lines_refund_of_idx
  on public.settlement_lines (refund_of) where refund_of is not null;

comment on column public.settlement_lines.tax_basis is
  'standard, reverse_charge or exempt. On a line on account it is the basis its order''s invoice charges (before the invoice, the account''s flags); an untaxed line''s gross is the untaxed price and its tax is 0. On an SL-TB- correcting line, the basis it brings its original to.';
comment on column public.enterprise_invoices.tax_basis is
  'standard, reverse_charge or exempt: why the invoice charges the tax it does, as a value the ledger can compare. The note says the same in words.';

/* ======================================================= 2. the helpers === */

/* The account's tax position, the order billing reads it in: reverse charge
   first, then exempt. No account is standard. */
create or replace function public.account_tax_basis(p_account text)
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select case when coalesce(a.reverse_charge, false) then 'reverse_charge'
                               when coalesce(a.tax_exempt, false) then 'exempt'
                               else 'standard' end
                     from public.enterprise_accounts a where a.id = p_account), 'standard')
$$;

revoke all on function public.account_tax_basis(text) from public, anon, authenticated;

/* The basis an order's lines want. Standard unless the order is on account
   in `settlement_line_account`'s sense (a business order, on_account, placed
   on or after the billing floor); then its invoice's basis once invoiced,
   else the account's flags as they stand. */
create or replace function public.order_tax_basis(p_order_ref text)
returns text language plpgsql stable security definer set search_path = public as $$
<<otb>>
declare
  v_pm    text;
  v_acc   text;
  v_inv   text;
  v_at    timestamptz;
  v_basis text;
begin
  select o.payment_method, o.account_id, o.invoice_id, o.created_at into v_pm, v_acc, v_inv, v_at
    from public.orders o where o.order_ref = p_order_ref
   order by o.created_at limit 1;
  if v_acc is null or v_pm is distinct from 'on_account' or v_at is null or v_at < public.billing_floor() then
    return 'standard';
  end if;
  if v_inv is not null then
    select i.tax_basis into v_basis from public.enterprise_invoices i where i.id = v_inv;
  end if;
  return coalesce(v_basis, public.account_tax_basis(v_acc));
end $$;

revoke all on function public.order_tax_basis(text) from public, anon, authenticated;

/* The basis a settlement line wants. */
create or replace function public.settlement_line_tax_basis(p_line text)
returns text language plpgsql stable security definer set search_path = public as $$
<<sltb>>
declare
  v_acc record;
  v_ref text;
begin
  select * into v_acc from public.settlement_line_account(p_line);
  if not coalesce(v_acc.o_on_account, false) then
    return 'standard';
  end if;
  select l.order_ref into v_ref from public.settlement_lines l where l.id = p_line;
  return public.order_tax_basis(v_ref);
end $$;

revoke all on function public.settlement_line_tax_basis(text) from public, anon, authenticated;

/* The basis a line carries now: its latest correcting line's, else its own. */
create or replace function public.settlement_line_carried_basis(p_line text)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select c.tax_basis from public.settlement_lines c
      where c.refund_of = p_line and c.source = 'tax_basis'
      order by coalesce(nullif(substring(c.id from '-(\d+)$'), ''), '0')::integer desc, c.id desc
      limit 1),
    (select l.tax_basis from public.settlement_lines l where l.id = p_line))
$$;

revoke all on function public.settlement_line_carried_basis(text) from public, anon, authenticated;

/* What a line's figures are at the basis it wants, worked from the line as
   it stands (an unsettled line) or as it was settled (a settled one; it is
   never changed). Between two untaxed bases, or the same one, the figures
   are the line's own. Otherwise the original is priced again from its item
   as the invoice line is, round(price x quantity / (1 + r/100), 2) untaxed
   or round(price x quantity, 2) taxed, r = coalesce(order rate, market
   rate, 0); converted at the line's own rate; tax at the order's rate on a
   standard line, else 0; commission at the line's own rate; the percentage
   part of the fee scaled by the new gross over the old with the flat fee
   kept, never more than the gross less commission. Mirrored by
   src/lib/settlementLines.ts (untaxedGross, retaxedLine). */
create or replace function public.settlement_line_retax_figures(p_line text,
  out o_basis text, out o_orig numeric, out o_gross numeric, out o_tax numeric,
  out o_commission numeric, out o_fees numeric, out o_fee_flat numeric)
language plpgsql stable security definer set search_path = public as $$
<<srf>>
declare
  v_l     public.settlement_lines%rowtype;
  v_price numeric;
  v_qty   integer;
  v_otax  numeric;
  v_acct  text;
  v_mrate numeric;
  v_rt    numeric;
  v_money record;
begin
  select * into v_l from public.settlement_lines l where l.id = p_line;
  if not found then
    raise exception 'There is no line %.', p_line;
  end if;
  o_basis := public.settlement_line_tax_basis(p_line);

  if (o_basis = 'standard') = (v_l.tax_basis = 'standard') then
    o_orig := v_l.orig_gross;
    o_gross := v_l.gross;
    o_tax := v_l.tax;
    o_commission := v_l.commission;
    o_fees := v_l.fees;
    o_fee_flat := v_l.fee_flat;
    return;
  end if;

  select i.price, i.quantity, o.tax_rate, o.account_id into v_price, v_qty, v_otax, v_acct
    from public.order_items i join public.orders o on o.id = i.order_id
   where i.id = v_l.order_item_id;
  if v_price is null then
    raise exception 'Line % names no order item, so it cannot be priced again.', p_line;
  end if;
  if v_l.fx_rate is null or v_l.fx_rate <= 0 then
    raise exception 'Line % records no USD rate, so it cannot be priced again.', p_line;
  end if;
  select mk.tax_rate into v_mrate
    from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market
   where ea.id = v_acct;
  v_rt := coalesce(v_otax, v_mrate, 0);

  if o_basis = 'standard' then
    o_orig := round(v_price * v_qty, 2);
  else
    o_orig := round(v_price * v_qty / (1 + v_rt / 100.0), 2);
  end if;
  o_gross := round(o_orig / v_l.fx_rate, 2);
  if o_basis = 'standard' then
    select * into v_money from public.settlement_line_money(o_gross, v_otax, v_l.commission_rate, 0, 0);
    o_tax := v_money.o_tax;
  else
    o_tax := 0;
  end if;
  o_commission := round(o_gross * v_l.commission_rate / 100, 2);
  if v_l.gross <> 0 then
    o_fees := v_l.fee_flat + round((v_l.fees - v_l.fee_flat) * o_gross / v_l.gross, 2);
  else
    o_fees := v_l.fees;
  end if;
  o_fees := least(o_fees, greatest(o_gross - o_commission, 0));
  o_fee_flat := least(v_l.fee_flat, o_fees);
end $$;

revoke all on function public.settlement_line_retax_figures(text) from public, anon, authenticated;

/* Re-taxes one order line to the basis it wants, by difference: a second
   call finds nothing to do and returns 0. An unsettled line is rewritten in
   place (refunds kept) and reposted. A settled line and its statement are
   not touched: a correcting line SL-TB-<line>-<n> in the seller's open
   period carries the difference between what the original and its earlier
   corrections carry and what the wanted basis gives, signed, and posts
   through the existing charges. Refunds larger than the wanted gross are
   refused (a fault, through settlement_try): the operator decides. */
create or replace function public.settlement_line_retax(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<rt>>
declare
  v_l    public.settlement_lines%rowtype;
  v_w    record;
  v_c    record;
  v_rf   numeric;
  v_dg   numeric;
  v_dt   numeric;
  v_dc   numeric;
  v_df   numeric;
  v_do   numeric;
  v_date record;
  v_id   text;
  v_gap  text;
  v_name text;
begin
  select * into v_l from public.settlement_lines l where l.id = p_line;
  if not found then
    raise exception 'There is no line %.', p_line;
  end if;
  if v_l.source is distinct from 'order' or v_l.held_reason is not null then
    return 0;
  end if;

  select * into v_w from public.settlement_line_retax_figures(p_line);
  select coalesce(sum(r.refunds), 0) into v_rf
    from public.settlement_lines r where r.refund_of = p_line and r.source = 'refund';
  v_rf := v_rf + v_l.refunds;

  if v_l.statement_id is null then
    if v_w.o_basis = v_l.tax_basis then
      return 0;
    end if;
    if v_rf > v_w.o_gross then
      raise exception 'Refunds of % exceed the untaxed gross %; the operator decides.', v_rf, v_w.o_gross;
    end if;
    update public.settlement_lines l
       set orig_gross = rt.v_w.o_orig,
           gross      = rt.v_w.o_gross,
           tax        = rt.v_w.o_tax,
           commission = rt.v_w.o_commission,
           fees       = rt.v_w.o_fees,
           fee_flat   = rt.v_w.o_fee_flat,
           net        = rt.v_w.o_gross - rt.v_w.o_commission - rt.v_w.o_fees - l.refunds,
           tax_basis  = rt.v_w.o_basis
     where l.id = p_line;
    perform public.post_settlement_line(p_line);
    v_gap := public.settlement_line_unbalanced(p_line);
    if v_gap is not null then
      raise exception 'The entry for % does not balance after it was re-taxed: %', p_line, v_gap;
    end if;
    return 1;
  end if;

  /* Settled: what the original and its corrections carry. */
  select count(*) as n, coalesce(sum(c.gross), 0) as g, coalesce(sum(c.tax), 0) as t,
         coalesce(sum(c.commission), 0) as cm, coalesce(sum(c.fees), 0) as f,
         coalesce(sum(c.orig_gross), 0) as o
    into v_c
    from public.settlement_lines c where c.refund_of = p_line and c.source = 'tax_basis';
  v_dg := v_w.o_gross - (v_l.gross + v_c.g);
  v_dt := v_w.o_tax - (v_l.tax + v_c.t);
  v_dc := v_w.o_commission - (v_l.commission + v_c.cm);
  v_df := v_w.o_fees - (v_l.fees + v_c.f);
  v_do := coalesce(v_w.o_orig, 0) - (coalesce(v_l.orig_gross, 0) + v_c.o);
  if v_dg = 0 and v_dt = 0 and v_dc = 0 and v_df = 0 then
    /* Between two untaxed bases the figures are the same: nothing to post. */
    return 0;
  end if;
  if v_rf > v_w.o_gross then
    raise exception 'Refunds of % exceed the untaxed gross %; the operator decides.', v_rf, v_w.o_gross;
  end if;

  if v_w.o_basis = 'standard' then
    v_name := format('Tax collected after all: standard rate · %s', v_l.product_name);
  else
    v_name := format('Tax not collected: %s · %s', replace(v_w.o_basis, '_', ' '), v_l.product_name);
  end if;
  select * into v_date from public.settlement_line_date(v_l.partner_id, coalesce(v_l.late_from, v_l.occurred_on));
  v_id := 'SL-TB-' || p_line || '-' || (v_c.n + 1);
  insert into public.settlement_lines
    (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
     gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
     source, part_id, refund_of, orig_currency, orig_gross, fx_rate, fx_as_of, late_from, written_at, tax_basis)
  values
    (v_id, null, v_l.partner_id, v_l.order_ref, v_l.product_id, left(v_name, 500), v_l.category_id, 1,
     v_dg, v_dt, v_l.commission_rate, v_dc, v_df, 0, 0, v_dg - v_dc - v_df, v_date.o_occurred_on, 0,
     'tax_basis', v_l.part_id, p_line, v_l.orig_currency, v_do, v_l.fx_rate, v_l.fx_as_of,
     v_date.o_late_from, now(), v_w.o_basis);
  perform public.post_settlement_line(v_id);
  v_gap := public.settlement_line_unbalanced(v_id);
  if v_gap is not null then
    raise exception 'The correction % does not balance: %', v_id, v_gap;
  end if;
  return 1;
end $$;

revoke all on function public.settlement_line_retax(text) from public, anon, authenticated;

/* ============================================ 3. the copied functions === */

/* `settlement_line_account`, copied from 20261217100000 (its latest
   definition). Changed: a correcting line (source tax_basis) reads its order
   through order_ref, as a refund line does. */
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
  if v_src is null or v_ref is null or v_src not in ('order', 'refund', 'tax_basis') then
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
/* `settlement_line_unbalanced`, copied from 20261217100000 (its latest
   definition). Changed: for a correcting line (source tax_basis) the guard
   "commission and fees exceed the gross" reads "commission and fees have the
   gross's sign and are no larger than it". */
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
  if v_l.source = 'tax_basis' then
    if (v_l.commission <> 0 and sign(v_l.commission) <> sign(v_l.gross))
       or (v_l.fees <> 0 and sign(v_l.fees) <> sign(v_l.gross))
       or abs(v_l.commission + v_l.fees) > abs(v_l.gross) then
      v_out := format('Commission and fees (%s) do not have the sign of the gross %s, or exceed it.', v_l.commission + v_l.fees, v_l.gross);
    end if;
  elsif v_l.gross - v_l.commission - v_l.fees < 0 then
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
/* `post_settlement_line`, copied from 20261217100000 (its latest
   definition). Changed: the same guard as settlement_line_unbalanced above
   for a correcting line, whose figures may be negative. */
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
  if v_l.source = 'tax_basis' then
    if (v_l.commission <> 0 and sign(v_l.commission) <> sign(v_l.gross))
       or (v_l.fees <> 0 and sign(v_l.fees) <> sign(v_l.gross))
       or abs(v_l.commission + v_l.fees) > abs(v_l.gross) then
      raise exception 'The entry for % does not balance: commission and fees (%) do not have the sign of the gross %, or exceed it. Not posted.',
        p_line, v_l.commission + v_l.fees, v_l.gross;
    end if;
  elsif v_l.gross - v_l.commission - v_l.fees < 0 then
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
/* `collect_on_invoice_paid`, copied from 20261217100000 (its latest
   definition). Changed: a correcting line (source tax_basis) is reposted
   with the lines it corrects. The trigger is created again unchanged. */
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
       where l.source in ('order', 'refund', 'tax_basis') and l.held_reason is null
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
/* `settlement_write_items`, copied from 20261216100000 (its latest
   definition). Changed: the order is read by the columns used, not `select *`
   (spec 25); an item on account whose basis is not standard
   (`order_tax_basis`) is priced as the invoice line is, round(price x
   quantity / (1 + r/100), 2) with r = coalesce(order rate, market rate, 0);
   its tax is 0; the line records its basis. Commission, the fee and the net
   follow from that gross through the code below, unchanged. */
create or replace function public.settlement_write_items(
  p_order uuid, p_part text, p_on date default null, p_skip_no_terms boolean default false)
returns integer language plpgsql security definer set search_path = public as $$
<<wi>>
declare
  v_o        record;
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
  v_basis    text;
  v_rt       numeric;
begin
  /* Assigned up front: a held line reads neither, but an unassigned record
     cannot be named in an expression at all. */
  select * into v_money from public.settlement_line_money(0, 0, 0, 0, 0);
  select null::date as o_occurred_on, null::date as o_late_from into v_date;

  /* Only the columns this function reads (spec 25: no tagged column is read
     from the base table). */
  select o.id, o.status, o.account_id, o.tax_rate, o.order_ref, o.created_at, o.currency
    into v_o from public.orders o where o.id = p_order;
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
  v_basis := public.order_tax_basis(v_o.order_ref);
  v_rt := coalesce(v_o.tax_rate,
                   (select mk.tax_rate from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market
                     where ea.id = v_o.account_id), 0);
  insert into s15_scope
  select i.id,
         case when p_part is not null then v_pt.partner_id else p.partner_id end,
         p.id, coalesce(nullif(i.product_name, ''), p.name), p.category_id, i.quantity,
         case when wi.v_basis <> 'standard'
              then round(i.price * i.quantity / (1 + wi.v_rt / 100.0), 2)
              when v_o.account_id is null and p.price_includes_tax is false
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
        select * into v_money from public.settlement_line_money(v_gross,
          (case when wi.v_basis = 'standard' then v_o.tax_rate else 0 end), v_crate, v_fees, 0);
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
          written_at      = now(),
          tax_basis       = wi.v_basis
         where l.order_item_id = v_it.item_id and l.held_reason is not null;
      else
        insert into public.settlement_lines
          (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
           gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
           source, order_item_id, part_id, orig_currency, orig_gross, fx_rate, fx_as_of,
           held_reason, held_for, late_from, written_at, tax_basis)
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
           case when v_hold is null then v_date.o_late_from end, now(), v_basis);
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
/* `settlement_try`, copied from 20261216100000 (its latest definition).
   Changed: the kind `retax` (settlement_line_retax), its seller found as a
   posting's is. */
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
    elsif p_kind = 'retax' then
      v_n := public.settlement_line_retax(p_ref);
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
      elsif p_kind in ('posting', 'retax') then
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
/* `apply_category_plan_rates`, copied from 20261216100000 (its latest
   definition). Changed: a correcting line (source tax_basis) is skipped. Its
   commission mirrors a line already settled at its own rate. */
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
       and l.source is distinct from 'tax_basis'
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
/* `bill_account_orders`, copied from 20261217100000 (its latest definition;
   spec 32 did not replace it). Changed: the wrong persona is refused with
   42501; the invoice's tax_basis is stamped
   from the choice it already makes; and once its orders carry the invoice,
   every line of theirs whose basis the invoice contradicts (an account's
   flag changed between delivery and the 1st) is re-taxed through
   settlement_try('retax', line), so a fault is recorded, never raised. */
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
  v_basis  text;
  v_rl     record;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the schedule, or the marketplace, raises invoices.' using errcode = '42501';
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
      v_basis := 'reverse_charge';
      v_note := format('Reverse charge — %s to be accounted for by the recipient. No %s has been charged on this invoice.',
                       m.tax_label, m.tax_label);
    elsif coalesce(a.tax_exempt, false) then
      v_rate := 0;
      v_basis := 'exempt';
      v_note := format('Exempt — the account holds an exemption from %s, so none has been charged.', m.tax_label);
    else
      v_rate := m.tax_rate;
      v_basis := 'standard';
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
       status, paid_on, po_ref, note, sort_order, market, currency, fx_rate, fx_as_of, tax_basis)
    values
      (v_id, g.account_id, to_char(v_period, 'Mon YYYY'), 'oneoff', p_as_of, p_as_of + v_days,
       0, 0, v_rate, 0, 0, 'open', null, v_po, v_note, v_sort, a.market, g.currency, v_fx, v_fx_at, v_basis);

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

    /* The invoice is the final word on the basis: a line written on a
       forecast it contradicts is re-taxed now. */
    for v_rl in
      select l.id
        from public.settlement_lines l
       where l.source = 'order' and l.held_reason is null
         and l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = v_id)
       order by coalesce(l.late_from, l.occurred_on), l.id
    loop
      if public.settlement_line_carried_basis(v_rl.id) is distinct from public.settlement_line_tax_basis(v_rl.id) then
        perform public.settlement_try('retax', v_rl.id);
      end if;
    end loop;
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'period', to_char(v_period, 'Mon YYYY'),
                            'invoices', n_inv, 'orders', n_ord, 'lines', n_lines, 'skipped', skips);
end $$;

comment on function public.bill_account_orders(date) is
  'Raises last month''s invoice for each business account and currency from its delivered, uninvoiced orders, due after account_net_days. Run by the night (job "invoices") or the operator.';

revoke all on function public.bill_account_orders(date) from public, anon, authenticated;
/* `open_subscription_invoice`, copied from 20261217100000 (its latest
   definition; spec 32 calls it and did not replace it). Changed: the
   invoice's tax_basis is stamped from the choice it already makes. */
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
  v_basis  text;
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
    v_basis := 'reverse_charge';
    v_note := format('Reverse charge — %s to be accounted for by the recipient. No %s has been charged on this invoice.',
                     m.tax_label, m.tax_label);
  elsif coalesce(a.tax_exempt, false) then
    v_rate := 0;
    v_basis := 'exempt';
    v_note := format('Exempt — the account holds an exemption from %s, so none has been charged.', m.tax_label);
  else
    v_rate := m.tax_rate;
    v_basis := 'standard';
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
     status, paid_on, po_ref, note, sort_order, market, currency, fx_rate, fx_as_of, tax_basis)
  values
    (p_id, p_account, to_char(p_period, 'Mon YYYY'), 'recurring', p_as_of, p_as_of + v_days,
     0, 0, v_rate, 0, 0, 'open', null, null, v_note, v_sort, a.market, p_currency, v_fx, v_fx_at, v_basis);

  return jsonb_build_object('rate', v_rate);
end $$;

revoke all on function public.open_subscription_invoice(text, text, date, date, text, boolean) from public, anon, authenticated;

/* `write_subscription_settlement_line`, copied from 20261219100000 (its
   latest definition, spec 32). Changed: the line carries its invoice's
   tax_basis, and an invoice that is not standard is priced untaxed (its tax
   rate taken as 0, which on a reverse-charge or exempt invoice it already
   is), the same rule as an order line. */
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
  v_pname  text;
  v_basis  text;
  v_trate  numeric;
begin
  select * into v_money from public.settlement_line_money(0, 0, 0, 0, 0);
  select null::date as o_occurred_on, null::date as o_late_from into v_date;

  select * into v_il from public.enterprise_invoice_lines l where l.id = p_line;
  if not found or v_il.kind not in ('subscription', 'usage', 'credit') or v_il.partner_id is null then return 0; end if;
  if v_il.invoice_id !~ '-S2?$' then return 0; end if;
  if v_il.kind = 'credit' then
    if v_il.usage_charge_id is null then return 0; end if;
    return public.settle_usage_credit(p_line);
  end if;
  if v_il.kind = 'usage' then
    v_id := 'SL-U-' || p_line;
  end if;
  select * into v_exist from public.settlement_lines l where l.invoice_line_id = p_line;
  if found and v_exist.held_reason is null then return 0; end if;

  select * into v_inv from public.enterprise_invoices i where i.id = v_il.invoice_id;
  v_basis := coalesce(v_inv.tax_basis, 'standard');
  v_trate := (case when v_basis = 'standard' then coalesce(v_inv.tax_rate, 0) else 0 end);
  v_orig := v_il.amount + round(v_il.amount * v_trate / 100, 2);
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
  v_pname := coalesce(v_sub.name, v_il.description);
  if v_il.kind = 'usage' then
    select format('Usage · %s · %s', uc.label, to_char(uc.covers_month, 'Mon YYYY')) into v_pname
      from public.usage_charges uc where uc.id = v_il.usage_charge_id;
    v_pname := coalesce(v_pname, v_il.description);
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
    select * into v_money from public.settlement_line_money(v_gross, v_trate, v_crate, v_fees, 0);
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
      written_at = now(),
      tax_basis = wss.v_basis
     where l.id = v_exist.id and l.held_reason is not null;
  else
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
       gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
       source, invoice_line_id, orig_currency, orig_gross, fx_rate, fx_as_of,
       held_reason, held_for, late_from, written_at, tax_basis)
    values
      (v_id, null, case when v_hold is null then v_il.partner_id end, v_inv.id,
       v_prod.id, v_pname, v_prod.category_id,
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
       case when v_hold is null then v_date.o_late_from end, now(), v_basis);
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


/* ======================================================== 4. the backfill === */

/* Invoices are stamped first, from the prefix of their note; subscription
   lines take their invoice's basis as a label (their figures are already
   right). Then every line on account whose basis its invoice (or, before
   one, its account) contradicts goes through settlement_try('retax', line),
   oldest first, by difference, so a re-run moves nothing and a partly
   applied run finishes cleanly. The size is said before anything moves. */
do $$
<<bf>>
declare
  v_row    record;
  v_line   record;
  v_w      record;
  v_n      integer;
  v_inv    integer := 0;
  v_subs   integer := 0;
  v_ret    integer := 0;
  v_corr   integer := 0;
  v_flt    integer := 0;
  v_told   integer := 0;
  v_seq    integer := 0;
  v_rcv    text;
  v_rule   text;
  v_g1     char;
  v_g2     char;
  v_report text := '';
  v_faults text := '';
  v_body   text;
begin
  create temp table if not exists lg_plan (
    line_id text primary key, seq integer, partner_id text, currency text, order_ref text,
    settled boolean, d_gross numeric, d_net numeric, fault text, result integer,
    rcv_before numeric, rcv_after numeric) on commit drop;
  truncate lg_plan;

  /* guard_bill_currency is not asked again for a label: an invoice raised
     under a flag the account has since dropped would otherwise refuse it.
     Off only for this one statement, and only if it was on. */
  select t.tgenabled into v_g1 from pg_trigger t
   where t.tgrelid = 'public.enterprise_invoices'::regclass and t.tgname = 'guard_enterprise_invoice_currency';
  select t.tgenabled into v_g2 from pg_trigger t
   where t.tgrelid = 'public.enterprise_invoices'::regclass and t.tgname = 'guard_invoice_market_trg';
  if (v_g1 = 'O' or v_g2 = 'O')
     and not pg_has_role(current_user,
                         (select c.relowner from pg_class c where c.oid = 'public.enterprise_invoices'::regclass),
                         'USAGE') then
    raise exception 'This migration must be applied as the owner of public.enterprise_invoices (%), because it stamps each invoice''s tax basis with the invoice guards held off for that one statement; % is not. Nothing has been applied.',
      (select pg_get_userbyid(c.relowner) from pg_class c where c.oid = 'public.enterprise_invoices'::regclass), current_user
      using errcode = '42501';
  end if;
  if v_g1 = 'O' then
    alter table public.enterprise_invoices disable trigger guard_enterprise_invoice_currency;
  end if;
  if v_g2 = 'O' then
    alter table public.enterprise_invoices disable trigger guard_invoice_market_trg;
  end if;
  update public.enterprise_invoices i
     set tax_basis = x.b
    from (select i2.id,
                 case when coalesce(i2.note, '') like 'Reverse charge —%' then 'reverse_charge'
                      when coalesce(i2.note, '') like 'Exempt —%' then 'exempt'
                      else 'standard' end as b
            from public.enterprise_invoices i2) x
   where x.id = i.id and i.tax_basis is distinct from x.b;
  get diagnostics v_inv = row_count;
  if v_g1 = 'O' then
    alter table public.enterprise_invoices enable trigger guard_enterprise_invoice_currency;
  end if;
  if v_g2 = 'O' then
    alter table public.enterprise_invoices enable trigger guard_invoice_market_trg;
  end if;

  update public.settlement_lines l
     set tax_basis = i.tax_basis
    from public.enterprise_invoice_lines il
    join public.enterprise_invoices i on i.id = il.invoice_id
   where l.source = 'subscription' and l.invoice_line_id = il.id
     and l.tax_basis is distinct from i.tax_basis;
  get diagnostics v_subs = row_count;

  /* The plan: what each line will move, worked out before anything does. */
  for v_line in
    select l.id, l.partner_id, l.orig_currency, l.order_ref, l.statement_id is not null as settled,
           l.gross, l.net, l.refunds
      from public.settlement_lines l
     where l.source = 'order' and l.held_reason is null
       and public.settlement_line_carried_basis(l.id) is distinct from public.settlement_line_tax_basis(l.id)
     order by coalesce(l.late_from, l.occurred_on), l.id
  loop
    v_seq := v_seq + 1;
    begin
      select * into v_w from public.settlement_line_retax_figures(v_line.id);
      insert into lg_plan (line_id, seq, partner_id, currency, order_ref, settled, d_gross, d_net)
      select v_line.id, v_seq, v_line.partner_id, v_line.orig_currency, v_line.order_ref, v_line.settled,
             v_w.o_gross - (v_line.gross + coalesce(sum(c.gross), 0)),
             (v_w.o_gross - v_w.o_commission - v_w.o_fees - v_line.refunds) - (v_line.net + coalesce(sum(c.net), 0))
        from public.settlement_lines c
       where c.refund_of = v_line.id and c.source = 'tax_basis';
    exception when others then
      insert into lg_plan (line_id, seq, partner_id, currency, order_ref, settled, d_gross, d_net, fault)
      values (v_line.id, v_seq, v_line.partner_id, v_line.orig_currency, v_line.order_ref, v_line.settled, 0, 0, sqlerrm);
    end;
  end loop;

  /* A settled line whose two bases are both untaxed carries the same figures:
     nothing to post, so it is not part of the plan. */
  delete from lg_plan p where p.settled and p.fault is null and p.d_gross = 0 and p.d_net = 0;

  for v_row in
    select p.partner_id, p.currency, count(*) as n, count(*) filter (where p.settled) as s,
           sum(p.d_gross) as g, sum(p.d_net) as net, count(*) filter (where p.fault is not null) as f
      from lg_plan p
     group by p.partner_id, p.currency
     order by p.partner_id, p.currency
  loop
    raise notice 'LEDGER GAP: % (% sales): % lines to re-tax, % of them settled and so corrected in the open period; USD % of gross comes off the receivable and USD % off what the seller is owed; % cannot be priced again.',
      v_row.partner_id, v_row.currency, v_row.n, v_row.s, round(-v_row.g, 2), round(-v_row.net, 2), v_row.f;
  end loop;
  select count(*) into v_n from lg_plan;
  if v_n = 0 then
    raise notice 'LEDGER GAP: no line on account carries a tax basis its invoice or account contradicts; nothing to correct.';
  else
    raise notice 'LEDGER GAP: in all, % lines: USD % of gross off the receivable, USD % off seller payable.',
      v_n, (select round(-coalesce(sum(p.d_gross), 0), 2) from lg_plan p),
      (select round(-coalesce(sum(p.d_net), 0), 2) from lg_plan p);
  end if;

  /* The run. The receivable over each line and its corrections, before and
     after, says what moved off 1100. */
  select g.dr into v_rcv from public.gl_mapping g where g.charge_id = 'order.gross.account';
  update lg_plan p
     set rcv_before = (select coalesce(sum(case when gp.dr = bf.v_rcv then gp.amount else 0 end), 0)
                            - coalesce(sum(case when gp.cr = bf.v_rcv then gp.amount else 0 end), 0)
                         from public.gl_postings gp
                        where gp.settlement_line_id = p.line_id
                           or gp.settlement_line_id in (select c.id from public.settlement_lines c
                                                         where c.refund_of = p.line_id and c.source = 'tax_basis'));
  for v_line in select p.line_id from lg_plan p order by p.seq loop
    v_n := public.settlement_try('retax', v_line.line_id);
    update lg_plan p set result = v_n where p.line_id = v_line.line_id;
  end loop;
  update lg_plan p
     set rcv_after = (select coalesce(sum(case when gp.dr = bf.v_rcv then gp.amount else 0 end), 0)
                           - coalesce(sum(case when gp.cr = bf.v_rcv then gp.amount else 0 end), 0)
                        from public.gl_postings gp
                       where gp.settlement_line_id = p.line_id
                          or gp.settlement_line_id in (select c.id from public.settlement_lines c
                                                        where c.refund_of = p.line_id and c.source = 'tax_basis'));
  select count(*) filter (where p.result > 0 and not p.settled),
         count(*) filter (where p.result > 0 and p.settled),
         count(*) filter (where p.result < 0)
    into v_ret, v_corr, v_flt
    from lg_plan p;

  for v_row in
    select p.partner_id, p.currency,
           count(*) filter (where p.result > 0 and not p.settled) as ret,
           count(*) filter (where p.result > 0 and p.settled) as corr,
           sum(coalesce(p.rcv_before, 0) - coalesce(p.rcv_after, 0)) as off_rcv,
           count(*) filter (where p.result < 0) as flt
      from lg_plan p
     group by p.partner_id, p.currency
     order by p.partner_id, p.currency
  loop
    raise notice 'LEDGER GAP BACKFILL: % (% sales): % lines re-taxed, % corrections written, USD % moved off 1100, % faults.',
      v_row.partner_id, v_row.currency, v_row.ret, v_row.corr, round(v_row.off_rcv, 2), v_row.flt;
    v_report := v_report || format('%s %s: %s re-taxed, %s corrected, USD %s off 1100, %s faults. ',
      v_row.partner_id, v_row.currency, v_row.ret, v_row.corr, round(v_row.off_rcv, 2), v_row.flt);
  end loop;
  for v_row in
    select p.line_id, f.fault
      from lg_plan p
      join public.settlement_line_faults f on f.id = 'retax:' || p.line_id and f.resolved_at is null
     where p.result < 0
     order by p.seq
  loop
    raise notice 'LEDGER GAP BACKFILL: % was not re-taxed: %', v_row.line_id, v_row.fault;
    v_faults := v_faults || format('%s: %s ', v_row.line_id, v_row.fault);
  end loop;

  /* Each seller whose figures moved is told once (spec 26, in-app). */
  select r.id into v_rule from public.notification_rules r where r.id = 'NR-P4';
  for v_row in
    select p.partner_id, count(*) as n, sum(p.d_net) as net,
           string_agg(distinct p.order_ref, ', ') as orders,
           count(distinct p.order_ref) as n_orders
      from lg_plan p
     where p.result > 0 and p.partner_id is not null
       and exists (select 1 from public.partners pt where pt.id = p.partner_id)
     group by p.partner_id
     order by p.partner_id
  loop
    v_body := format('Tax was in the gross of %s but the invoice charged none (reverse charge or exempt), so none is yours to remit. USD %s %s; see Statement lines.',
      (case when v_row.n_orders <= 3 then v_row.orders
            else format('%s orders, %s…', v_row.n_orders, left(v_row.orders, 60)) end),
      round(abs(v_row.net), 2),
      (case when v_row.net <= 0 then 'comes off what you are owed' else 'is added to what you are owed' end));
    insert into public.notification_log
      (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id,
       subject, body, sent_at, state, detail, cost, ref)
    values
      ('NL-LG-' || v_row.partner_id || '-' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSMS'), v_rule, 'inapp', null,
       'partner', 'Finance contacts', null, v_row.partner_id,
       'Tax corrected on reverse-charge and exempt sales', left(v_body, 240), now(), 'delivered', null, 0,
       left(v_row.orders, 200))
    on conflict (id) do nothing;
    v_told := v_told + 1;
  end loop;

  raise notice 'LEDGER GAP BACKFILL: % invoices stamped, % subscription lines labelled, % lines re-taxed, % corrections written, % faults, % sellers told.',
    v_inv, v_subs, v_ret, v_corr, v_flt, v_told;

  /* Once per run that moved something: a re-run that moves nothing adds no row. */
  if v_inv = 0 and v_subs = 0 and v_ret = 0 and v_corr = 0 then
    return;
  end if;
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-LEDGERGAP-BACKFILL-' || to_char(now(), 'YYYYMMDDHH24MISS'), now(), 'Migration 20261220100000',
     'Marketplace operations', 'Reverse-charge and exempt sales taken out of the receivable', 'settlement_lines', 'Finance',
     case when v_flt > 0 then 'warn' else 'info' end,
     format('%s invoices stamped with their tax basis; %s subscription lines labelled.', v_inv, v_subs),
     left(format('%s lines re-taxed, %s corrections written, %s faults, %s sellers told. %s%s',
            v_ret, v_corr, v_flt, v_told, coalesce(nullif(v_report, ''), ''),
            coalesce(nullif('Faults: ' || v_faults, 'Faults: '), '')), 4000),
     'success')
  on conflict (id) do nothing;
end $$;

/* ====================================================== 5. self-check === */

do $$
<<chk>>
declare
  v_n       integer;
  v_m       integer;
  v_txt     text;
  v_row     record;
  v_line    record;
  v_acc     record;
  v_l0      public.settlement_lines%rowtype;
  v_l1      public.settlement_lines%rowtype;
  v_l2      public.settlement_lines%rowtype;
  v_c       public.settlement_lines%rowtype;
  v_pay     text;
  v_bank    text;
  v_rcv     text;
  v_mpay    numeric;
  v_mrcv    numeric;
  v_mbank   numeric;
  v_price   numeric;
  v_qty     integer;
  v_otax    numeric;
  v_mrate   numeric;
  v_rt      numeric;
  v_orig    numeric;
  v_gross   numeric;
  v_comm    numeric;
  v_fees    numeric;
  v_want    numeric;
  v_ids     text[];
  v_basis   text;
  v_inv     text;
  v_acct    text;
  v_cur     text;
  v_res     jsonb;
  v_paid    boolean;
  v_before  jsonb;
  v_after   jsonb;
  v_status  text;
  v_was     text;
  v_fig     record;
  v_diff    numeric;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;
  select g.cr, g.dr into v_pay, v_bank from public.gl_mapping g where g.charge_id = 'order.gross';
  select g.dr into v_rcv from public.gl_mapping g where g.charge_id = 'order.gross.account';
  if v_pay is null or v_bank is null or v_rcv is null then
    raise exception 'the order.gross or order.gross.account mapping is missing';
  end if;

  /* ---- 1. the shape ---- */
  select count(*) into v_n from information_schema.columns c
   where c.table_schema = 'public' and c.column_name = 'tax_basis' and c.is_nullable = 'NO'
     and c.table_name in ('settlement_lines', 'enterprise_invoices');
  if v_n <> 2 then
    raise exception 'tax_basis is missing, or nullable, on settlement_lines or enterprise_invoices';
  end if;
  if coalesce(pg_get_constraintdef((select c.oid from pg_constraint c where c.conname = 'settlement_lines_source_ck'
                            and c.conrelid = 'public.settlement_lines'::regclass)), '') not like '%''tax_basis''%'
     or coalesce(pg_get_constraintdef((select c.oid from pg_constraint c where c.conname = 'settlement_line_faults_kind_check'
                               and c.conrelid = 'public.settlement_line_faults'::regclass)), '') not like '%''retax''%'
     or coalesce(pg_get_constraintdef((select c.oid from pg_constraint c where c.conname = 'settlement_lines_tax_basis_ck'
                               and c.conrelid = 'public.settlement_lines'::regclass)), '') not like '%''reverse_charge''%''exempt''%'
     or coalesce(pg_get_constraintdef((select c.oid from pg_constraint c where c.conname = 'enterprise_invoices_tax_basis_ck'
                               and c.conrelid = 'public.enterprise_invoices'::regclass)), '') not like '%''reverse_charge''%''exempt''%' then
    raise exception 'a tax_basis constraint is missing or does not name its values';
  end if;
  select count(*) into v_n from pg_constraint c
   where c.conrelid = 'public.settlement_lines'::regclass and c.contype = 'c'
     and c.conname in ('settlement_lines_gross_check', 'settlement_lines_tax_check',
                       'settlement_lines_commission_check', 'settlement_lines_fees_check', 'settlement_lines_fee_flat_ck')
     and pg_get_constraintdef(c.oid) like '%tax_basis%';
  if v_n <> 5 then
    raise exception 'the figure checks on settlement_lines do not all admit a correcting line (% of 5)', v_n;
  end if;
  if not exists (select 1 from pg_trigger t where t.tgname = 'zz_collect_on_invoice_paid' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zz_repost_settlement_line' and not t.tgisinternal) then
    raise exception 'zz_collect_on_invoice_paid or zz_repost_settlement_line is missing';
  end if;
  if exists (select 1 from pg_trigger t
              where t.tgrelid = 'public.enterprise_invoices'::regclass
                and t.tgname in ('guard_enterprise_invoice_currency', 'guard_invoice_market_trg')
                and t.tgenabled = 'D') then
    raise exception 'an invoice guard was left switched off';
  end if;
  select count(*), min(i.id) into v_n, v_txt from public.enterprise_invoices i
   where (coalesce(i.note, '') like 'Reverse charge —%' and i.tax_basis <> 'reverse_charge')
      or (coalesce(i.note, '') like 'Exempt —%' and i.tax_basis <> 'exempt')
      or (coalesce(i.note, '') not like 'Reverse charge —%' and coalesce(i.note, '') not like 'Exempt —%'
          and i.tax_basis <> 'standard');
  if v_n > 0 then
    raise exception '% invoices carry a tax basis their note does not give (first: %)', v_n, v_txt;
  end if;
  if has_function_privilege('authenticated', 'public.settlement_line_retax(text)', 'execute')
     or has_function_privilege('anon', 'public.settlement_line_retax(text)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_line_retax_figures(text)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_line_tax_basis(text)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_line_carried_basis(text)', 'execute')
     or has_function_privilege('authenticated', 'public.order_tax_basis(text)', 'execute')
     or has_function_privilege('authenticated', 'public.account_tax_basis(text)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_try(text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.post_settlement_line(text)', 'execute')
     or has_function_privilege('authenticated', 'public.bill_account_orders(date)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_write_items(uuid,text,date,boolean)', 'execute')
     or has_function_privilege('authenticated', 'public.write_subscription_settlement_line(text)', 'execute') then
    raise exception 'a ledger function is callable through the API';
  end if;
  if strpos(pg_get_functiondef('public.settlement_try(text,text)'::regprocedure), 'settlement_line_retax(p_ref)') = 0
     or strpos(pg_get_functiondef('public.bill_account_orders(date)'::regprocedure), 'settlement_try(''retax''') = 0
     or strpos(pg_get_functiondef('public.open_subscription_invoice(text,text,date,date,text,boolean)'::regprocedure), 'v_basis') = 0
     or strpos(pg_get_functiondef('public.settlement_write_items(uuid,text,date,boolean)'::regprocedure), 'order_tax_basis') = 0
     or strpos(pg_get_functiondef('public.apply_category_plan_rates(text,date,date)'::regprocedure), '''tax_basis''') = 0
     or strpos(pg_get_functiondef('public.write_subscription_settlement_line(text)'::regprocedure), 'tax_basis = wss.v_basis') = 0
     or strpos(pg_get_functiondef('public.settlement_write_items(uuid,text,date,boolean)'::regprocedure), 'select * into v_o') > 0
     or strpos(pg_get_functiondef('public.bill_account_orders(date)'::regprocedure), 'errcode = ''42501''') = 0 then
    raise exception 'a copied function is missing its tax basis change';
  end if;

  /* ---- 2. raised statements are unchanged ---- */
  if (select b.digest from lg_before b where b.what = 'statements')
     is distinct from (select md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
                         from public.settlement_statements s) then
    raise exception 'a raised statement changed';
  end if;
  if (select b.digest from lg_before b where b.what = 'statement_lines')
     is distinct from (select md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
                         from (select l.statement_id,
                                      concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                                                sum(l.fees), sum(l.refunds), sum(l.net)) as t
                                 from public.settlement_lines l
                                where l.statement_id is not null
                                group by l.statement_id) x) then
    raise exception 'the lines under a raised statement changed';
  end if;
  if (select b.digest from lg_before b where b.what = 'settled_lines')
     is distinct from (select md5(coalesce(string_agg(
                         concat_ws(',', l.id, l.statement_id, l.gross, l.tax, l.commission, l.fees, l.fee_flat,
                                   l.refunds, l.net, l.orig_gross, l.occurred_on), '|' order by l.id), ''))
                         from public.settlement_lines l where l.statement_id is not null) then
    raise exception 'a settled line''s figures changed';
  end if;

  /* ---- 3. the round trip on an unsettled line on account ---- */
  begin
    select l.id, o.account_id, o.invoice_id into v_line
      from public.settlement_lines l
      join public.orders o on o.order_ref = l.order_ref
      join public.order_items i on i.id = l.order_item_id
     where l.source = 'order' and l.held_reason is null and l.statement_id is null
       and l.tax_basis = 'standard' and l.gross > 0 and l.fx_rate > 0
       and l.commission + l.fees < l.gross / 2 and l.refunds * 2 < l.gross
       and o.payment_method = 'on_account' and o.account_id is not null
       and o.created_at >= public.billing_floor() and coalesce(o.tax_rate, 0) > 0
       and l.orig_gross = round(i.price * i.quantity, 2)
       and l.gross = round(l.orig_gross / l.fx_rate, 2)
       and round(round(i.price * i.quantity / (1 + o.tax_rate / 100.0), 2) / l.fx_rate, 2) < l.gross
       and l.commission = round(l.gross * l.commission_rate / 100, 2)
       and l.tax = round(l.gross * o.tax_rate / (100 + o.tax_rate), 2)
       and public.settlement_line_tax_basis(l.id) = 'standard'
       and not exists (select 1 from public.settlement_lines c where c.refund_of = l.id)
       and not exists (select 1 from public.settlement_line_faults f
                        where f.id in ('posting:' || l.id, 'retax:' || l.id) and f.resolved_at is null)
       and public.settlement_line_unbalanced(l.id) is null
     order by (o.invoice_id is null) desc, l.id
     limit 1;
    if v_line.id is null then
      raise notice 'LEDGER GAP SELF-CHECK: no unsettled line on account to round-trip, so check 3 was skipped.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select * into v_l0 from public.settlement_lines l where l.id = v_line.id;
    select i.price, i.quantity, o.tax_rate into v_price, v_qty, v_otax
      from public.order_items i join public.orders o on o.id = i.order_id where i.id = v_l0.order_item_id;
    select mk.tax_rate into v_mrate
      from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market where ea.id = v_line.account_id;
    v_rt := coalesce(v_otax, v_mrate, 0);
    v_orig := round(v_price * v_qty / (1 + v_rt / 100.0), 2);
    v_gross := round(v_orig / v_l0.fx_rate, 2);
    v_comm := round(v_gross * v_l0.commission_rate / 100, 2);
    v_fees := least(v_l0.fee_flat + round((v_l0.fees - v_l0.fee_flat) * v_gross / v_l0.gross, 2),
                    greatest(v_gross - v_comm, 0));
    select i.tax_basis into v_was from public.enterprise_invoices i where i.id = v_line.invoice_id;

    begin
      if v_line.invoice_id is null then
        update public.enterprise_accounts a set reverse_charge = true where a.id = v_line.account_id;
      else
        update public.enterprise_invoices i set tax_basis = 'reverse_charge' where i.id = v_line.invoice_id;
      end if;
    exception when others then
      raise notice 'LEDGER GAP SELF-CHECK: % could not be put on reverse charge on live data (%), so check 3 was skipped.',
        coalesce(v_line.invoice_id, v_line.account_id), sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    begin
      v_n := public.settlement_line_retax(v_line.id);
    exception when others then
      raise notice 'LEDGER GAP SELF-CHECK: % could not be re-taxed on live data (%), so check 3 was skipped.', v_line.id, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'writer fault';
    end;
    if v_n is distinct from 1 then
      raise exception 'retax of unsettled line % returned % rather than 1', v_line.id, v_n;
    end if;
    select * into v_l1 from public.settlement_lines l where l.id = v_line.id;
    if v_l1.gross <> v_gross or v_l1.orig_gross <> v_orig or v_l1.tax <> 0 or v_l1.tax_basis <> 'reverse_charge' then
      raise exception 'line % re-taxed to gross % (orig %, tax %, %) rather than the untaxed % (orig %)',
        v_line.id, v_l1.gross, v_l1.orig_gross, v_l1.tax, v_l1.tax_basis, v_gross, v_orig;
    end if;
    if v_l1.commission <> v_comm or v_l1.fees <> v_fees or v_l1.refunds <> v_l0.refunds
       or v_l1.net <> v_l1.gross - v_l1.commission - v_l1.fees - v_l1.refunds then
      raise exception 'line % re-taxed to commission % and fees % rather than % and %', v_line.id, v_l1.commission, v_l1.fees, v_comm, v_fees;
    end if;
    select coalesce(sum(case when p.cr = v_pay then p.amount else 0 end), 0) - coalesce(sum(case when p.dr = v_pay then p.amount else 0 end), 0),
           coalesce(sum(case when p.dr = v_rcv then p.amount else 0 end), 0) - coalesce(sum(case when p.cr = v_rcv then p.amount else 0 end), 0)
      into v_mpay, v_mrcv
      from public.gl_postings p where p.settlement_line_id = v_line.id;
    select * into v_acc from public.settlement_line_account(v_line.id);
    v_want := v_l1.gross - v_l1.refunds;
    if v_acc.o_paid then
      v_want := 0;
    end if;
    if v_mpay <> v_l1.net or v_mrcv <> v_want then
      raise exception 'line % re-taxed moved payable % (net %) and the receivable % (want %)', v_line.id, v_mpay, v_l1.net, v_mrcv, v_want;
    end if;
    v_txt := public.settlement_line_unbalanced(v_line.id);
    if v_txt is not null then
      raise exception 're-taxed line % does not balance: %', v_line.id, v_txt;
    end if;
    select count(*) into v_m from public.gl_postings p where p.settlement_line_id = v_line.id;
    v_n := public.settlement_line_retax(v_line.id);
    if v_n <> 0 then
      raise exception 'a second retax of % returned %', v_line.id, v_n;
    end if;
    select count(*) into v_n from public.gl_postings p where p.settlement_line_id = v_line.id;
    if v_n <> v_m then
      raise exception 'a second retax of % added % postings', v_line.id, v_n - v_m;
    end if;

    /* Flipped back. */
    if v_line.invoice_id is null then
      update public.enterprise_accounts a set reverse_charge = false where a.id = v_line.account_id;
    else
      update public.enterprise_invoices i set tax_basis = coalesce(v_was, 'standard') where i.id = v_line.invoice_id;
    end if;
    v_n := public.settlement_line_retax(v_line.id);
    if v_n is distinct from 1 then
      raise exception 'retax of % back to standard returned %', v_line.id, v_n;
    end if;
    select * into v_l2 from public.settlement_lines l where l.id = v_line.id;
    v_fees := least(v_l1.fee_flat + round((v_l1.fees - v_l1.fee_flat) * v_l2.gross / v_l1.gross, 2),
                    greatest(v_l2.gross - v_l2.commission, 0));
    if v_l2.gross <> v_l0.gross or v_l2.tax <> v_l0.tax or v_l2.commission <> v_l0.commission
       or v_l2.refunds <> v_l0.refunds or v_l2.orig_gross <> v_l0.orig_gross or v_l2.tax_basis <> 'standard'
       or v_l2.fee_flat <> v_l0.fee_flat then
      raise exception 'line % flipped back is not its original (gross % against %, tax % against %, commission % against %)',
        v_line.id, v_l2.gross, v_l0.gross, v_l2.tax, v_l0.tax, v_l2.commission, v_l0.commission;
    end if;
    /* The fee's percentage part is scaled twice, so it may come back a cent
       out; it must be exactly what the rule gives. */
    if v_l2.fees <> v_fees or abs(v_l2.fees - v_l0.fees) > 0.01
       or v_l2.net <> v_l2.gross - v_l2.commission - v_l2.fees - v_l2.refunds then
      raise exception 'line % flipped back has fees % (rule %, original %)', v_line.id, v_l2.fees, v_fees, v_l0.fees;
    end if;
    if v_l2.fees <> v_l0.fees then
      raise notice 'LEDGER GAP SELF-CHECK: % came back with fees % against %: the percentage part of the fee was rounded twice.',
        v_line.id, v_l2.fees, v_l0.fees;
    end if;
    v_txt := public.settlement_line_unbalanced(v_line.id);
    if v_txt is not null then
      raise exception 'line % flipped back does not balance: %', v_line.id, v_txt;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling check 3 back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 4. a settled line on account ---- */
  begin
    select l.id, o.account_id, o.invoice_id into v_line
      from public.settlement_lines l
      join public.orders o on o.order_ref = l.order_ref
      join public.order_items i on i.id = l.order_item_id
     where l.source = 'order' and l.held_reason is null and l.statement_id is not null and l.partner_id is not null
       and l.tax_basis = 'standard' and l.gross > 0 and l.fx_rate > 0
       and l.commission + l.fees < l.gross / 2 and l.refunds * 2 < l.gross
       and o.payment_method = 'on_account' and o.account_id is not null
       and o.created_at >= public.billing_floor() and coalesce(o.tax_rate, 0) > 0
       and l.orig_gross = round(i.price * i.quantity, 2)
       and l.gross = round(l.orig_gross / l.fx_rate, 2)
       and round(round(i.price * i.quantity / (1 + o.tax_rate / 100.0), 2) / l.fx_rate, 2) < l.gross
       and public.settlement_line_tax_basis(l.id) = 'standard'
       and not exists (select 1 from public.settlement_lines c where c.refund_of = l.id)
       and not exists (select 1 from public.settlement_line_faults f
                        where f.id in ('posting:' || l.id, 'retax:' || l.id) and f.resolved_at is null)
       and public.settlement_line_unbalanced(l.id) is null
     order by (o.invoice_id is null) desc, l.id
     limit 1;
    if v_line.id is null then
      raise notice 'LEDGER GAP SELF-CHECK: no settled line on account to correct, so check 4 was skipped.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select * into v_l0 from public.settlement_lines l where l.id = v_line.id;
    select to_jsonb(l) into v_before from public.settlement_lines l where l.id = v_line.id;
    select i.price, i.quantity, o.tax_rate into v_price, v_qty, v_otax
      from public.order_items i join public.orders o on o.id = i.order_id where i.id = v_l0.order_item_id;
    select mk.tax_rate into v_mrate
      from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market where ea.id = v_line.account_id;
    v_rt := coalesce(v_otax, v_mrate, 0);
    v_gross := round(round(v_price * v_qty / (1 + v_rt / 100.0), 2) / v_l0.fx_rate, 2);

    begin
      if v_line.invoice_id is null then
        update public.enterprise_accounts a set reverse_charge = true where a.id = v_line.account_id;
      else
        update public.enterprise_invoices i set tax_basis = 'reverse_charge' where i.id = v_line.invoice_id;
      end if;
    exception when others then
      raise notice 'LEDGER GAP SELF-CHECK: % could not be put on reverse charge on live data (%), so check 4 was skipped.',
        coalesce(v_line.invoice_id, v_line.account_id), sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    begin
      v_n := public.settlement_line_retax(v_line.id);
    exception when others then
      raise notice 'LEDGER GAP SELF-CHECK: % could not be corrected on live data (%), so check 4 was skipped.', v_line.id, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'writer fault';
    end;
    if v_n is distinct from 1 then
      raise exception 'retax of settled line % returned % rather than 1', v_line.id, v_n;
    end if;
    select to_jsonb(l) into v_after from public.settlement_lines l where l.id = v_line.id;
    if v_after is distinct from v_before then
      raise exception 'settled line % was changed by its correction', v_line.id;
    end if;
    select count(*) into v_n from public.settlement_lines c where c.refund_of = v_line.id and c.source = 'tax_basis';
    if v_n <> 1 then
      raise exception 'settled line % has % correcting lines rather than one', v_line.id, v_n;
    end if;
    select * into v_c from public.settlement_lines c where c.refund_of = v_line.id and c.source = 'tax_basis';
    if v_c.id <> 'SL-TB-' || v_line.id || '-1' or v_c.statement_id is not null
       or v_c.occurred_on <= (select max(s.period_end) from public.settlement_statements s where s.partner_id = v_l0.partner_id)
       or v_c.late_from is distinct from coalesce(v_l0.late_from, v_l0.occurred_on)
       or v_c.tax_basis <> 'reverse_charge' or v_c.partner_id <> v_l0.partner_id then
      raise exception 'the correction % is not in the seller''s open period, or not named for its line', v_c.id;
    end if;
    if v_l0.gross + v_c.gross <> v_gross or v_l0.tax + v_c.tax <> 0
       or v_c.net <> v_c.gross - v_c.commission - v_c.fees or v_c.gross >= 0 then
      raise exception 'line % with its correction carries gross % and tax % rather than the untaxed % and 0',
        v_line.id, v_l0.gross + v_c.gross, v_l0.tax + v_c.tax, v_gross;
    end if;
    v_ids := array[v_line.id, v_c.id];
    select coalesce(sum(case when p.cr = v_pay then p.amount else 0 end), 0) - coalesce(sum(case when p.dr = v_pay then p.amount else 0 end), 0),
           coalesce(sum(case when p.dr = v_rcv then p.amount else 0 end), 0) - coalesce(sum(case when p.cr = v_rcv then p.amount else 0 end), 0),
           coalesce(sum(case when p.dr = v_bank then p.amount else 0 end), 0) - coalesce(sum(case when p.cr = v_bank then p.amount else 0 end), 0)
      into v_mpay, v_mrcv, v_mbank
      from public.gl_postings p where p.settlement_line_id = any (v_ids);
    select * into v_acc from public.settlement_line_account(v_line.id);
    v_paid := coalesce(v_acc.o_paid, false);
    if v_mpay <> v_l0.net + v_c.net then
      raise exception 'line % and its correction moved payable % against % net', v_line.id, v_mpay, v_l0.net + v_c.net;
    end if;
    if (not v_paid and (v_mrcv <> v_gross - v_l0.refunds or v_mbank <> 0))
       or (v_paid and (v_mrcv <> 0 or v_mbank <> v_gross - v_l0.refunds)) then
      raise exception 'line % and its correction hold % in the receivable and % in the bank (untaxed % less refunds %, paid %)',
        v_line.id, v_mrcv, v_mbank, v_gross, v_l0.refunds, v_paid;
    end if;
    v_txt := concat_ws(' ', public.settlement_line_unbalanced(v_line.id), public.settlement_line_unbalanced(v_c.id));
    if v_txt <> '' then
      raise exception 'line % or its correction does not balance: %', v_line.id, v_txt;
    end if;
    v_n := public.settlement_line_retax(v_line.id);
    if v_n <> 0 then
      raise exception 'a second retax of settled line % returned %', v_line.id, v_n;
    end if;
    select count(*) into v_n from public.settlement_lines c where c.refund_of = v_line.id;
    if v_n <> 1 then
      raise exception 'a second retax of settled line % wrote another line', v_line.id;
    end if;

    /* Paid: the receivable clears across both, the bank holds the untaxed. */
    if v_paid then
      raise notice 'LEDGER GAP SELF-CHECK: % was already on a paid invoice; checked as paid above.', v_line.id;
      raise exception using errcode = 'ZZ999', message = 'done';
    end if;
    if v_line.invoice_id is null then
      raise notice 'LEDGER GAP SELF-CHECK: % is not invoiced yet, so the payment step of check 4 was skipped.', v_line.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to pay';
    end if;
    begin
      update public.enterprise_invoices i set status = 'paid', paid_on = current_date where i.id = v_line.invoice_id;
    exception when others then
      raise notice 'LEDGER GAP SELF-CHECK: % could not be paid on live data (%), so the payment step of check 4 was skipped.',
        v_line.invoice_id, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end;
    select count(*) into v_n from public.settlement_line_faults f
     where f.id in ('posting:' || v_line.id, 'posting:' || v_c.id) and f.resolved_at is null;
    if v_n > 0 then
      raise notice 'LEDGER GAP SELF-CHECK: paying % left a posting fault on live data, so the payment step of check 4 was skipped.',
        v_line.invoice_id;
      raise exception using errcode = 'ZZ999', message = 'live fault';
    end if;
    select coalesce(sum(case when p.dr = v_rcv then p.amount else 0 end), 0) - coalesce(sum(case when p.cr = v_rcv then p.amount else 0 end), 0),
           coalesce(sum(case when p.dr = v_bank then p.amount else 0 end), 0) - coalesce(sum(case when p.cr = v_bank then p.amount else 0 end), 0)
      into v_mrcv, v_mbank
      from public.gl_postings p where p.settlement_line_id = any (v_ids);
    if v_mrcv <> 0 or v_mbank <> v_gross - v_l0.refunds then
      raise exception 'after payment line % and its correction hold % in the receivable and % in the bank (want 0 and %)',
        v_line.id, v_mrcv, v_mbank, v_gross - v_l0.refunds;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling check 4 back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 5. the invoice path: an account on reverse charge (flipped there
          if need be, as a flag changed after delivery) is invoiced, and its
          orders' lines carry the invoice's basis ---- */
  begin
    select o.account_id, o.currency into v_acct, v_cur
      from public.orders o
      join public.enterprise_accounts ea on ea.id = o.account_id
     where public.order_is_billable(o, (date_trunc('month', current_date)::timestamp at time zone 'UTC'))
       and o.payment_method = 'on_account'
       and exists (select 1 from public.settlement_lines l
                    where l.order_ref = o.order_ref and l.source = 'order' and l.held_reason is null)
       and not exists (select 1 from public.enterprise_invoices i
                        where i.id = format('INV-%s-%s-%s', replace(o.account_id, 'ENT-', ''),
                                            to_char((date_trunc('month', current_date) - interval '1 month')::date, 'YYYYMM'),
                                            o.currency))
     order by (coalesce(ea.reverse_charge, false) or coalesce(ea.tax_exempt, false)) desc, o.account_id, o.currency
     limit 1;
    if v_acct is null then
      raise notice 'LEDGER GAP SELF-CHECK: no account has a billable order on account with settlement lines, so check 5 was skipped.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if public.account_tax_basis(v_acct) = 'standard' then
      begin
        update public.enterprise_accounts a set reverse_charge = true where a.id = v_acct;
      exception when others then
        raise notice 'LEDGER GAP SELF-CHECK: % could not be put on reverse charge on live data (%), so check 5 was skipped.', v_acct, sqlerrm;
        raise exception using errcode = 'ZZ999', message = 'setup fault';
      end;
    end if;
    v_basis := public.account_tax_basis(v_acct);
    begin
      v_res := public.bill_account_orders(current_date);
    exception when others then
      raise notice 'LEDGER GAP SELF-CHECK: bill_account_orders failed on live data (%), so check 5 was skipped.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'writer fault';
    end;
    v_inv := format('INV-%s-%s-%s', replace(v_acct, 'ENT-', ''),
                    to_char((date_trunc('month', current_date) - interval '1 month')::date, 'YYYYMM'), v_cur);
    select i.tax_basis into v_txt from public.enterprise_invoices i where i.id = v_inv;
    if v_txt is null then
      raise notice 'LEDGER GAP SELF-CHECK: % was not raised (%), so check 5 was skipped.', v_inv, v_res -> 'skipped';
      raise exception using errcode = 'ZZ999', message = 'not raised';
    end if;
    if v_txt <> v_basis then
      raise exception '% was stamped % but the account is %', v_inv, v_txt, v_basis;
    end if;
    for v_row in
      select l.id, public.settlement_line_carried_basis(l.id) as carried,
             coalesce((select a.o_on_account from public.settlement_line_account(l.id) a), false) as on_account,
             public.settlement_line_tax_basis(l.id) as wanted,
             exists (select 1 from public.settlement_line_faults f
                      where f.id in ('retax:' || l.id, 'posting:' || l.id) and f.resolved_at is null) as faulted
        from public.settlement_lines l
       where l.source = 'order' and l.held_reason is null
         and l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = v_inv)
       order by l.id
    loop
      continue when not v_row.on_account;
      if v_row.faulted then
        raise notice 'LEDGER GAP SELF-CHECK: % on % has a fault on live data, so its basis was not checked.', v_row.id, v_inv;
      elsif v_row.wanted <> v_txt then
        raise exception 'line % on % wants % rather than the invoice''s %', v_row.id, v_inv, v_row.wanted, v_txt;
      elsif v_row.carried <> v_txt then
        /* A settled line whose retax rightly wrote nothing (no tax in its
           figures: a 0% rate, or tax that rounds to 0.00 USD) keeps its old
           label. Said, not raised; any real difference is a defect. */
        select * into v_fig from public.settlement_line_retax_figures(v_row.id);
        select abs(v_fig.o_gross - (l.gross + coalesce(sum(c.gross), 0)))
             + abs(v_fig.o_tax - (l.tax + coalesce(sum(c.tax), 0)))
             + abs(v_fig.o_commission - (l.commission + coalesce(sum(c.commission), 0)))
             + abs(v_fig.o_fees - (l.fees + coalesce(sum(c.fees), 0)))
          into v_diff
          from public.settlement_lines l
          left join public.settlement_lines c on c.refund_of = l.id and c.source = 'tax_basis'
         where l.id = v_row.id
         group by l.id, l.gross, l.tax, l.commission, l.fees;
        if coalesce(v_diff, 0) = 0 then
          raise notice 'LEDGER GAP SELF-CHECK: % on % keeps the label % against the invoice''s %: nothing to correct (no tax in its figures).',
            v_row.id, v_inv, v_row.carried, v_txt;
        else
          raise exception 'line % on % carries % rather than the invoice''s %, and its figures are % off',
            v_row.id, v_inv, v_row.carried, v_txt, v_diff;
        end if;
      end if;
    end loop;
    raise exception using errcode = 'ZZ999', message = 'rolling check 5 back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 6. the gap after the backfill, measured per invoice and currency ---- */
  for v_row in
    select x.currency, count(*) as n, sum(x.billed) as billed, sum(x.settled) as settled,
           count(*) filter (where x.billed <> x.settled) as off
      from (select i.id, i.currency,
                   (select coalesce(sum(il.amount), 0) from public.enterprise_invoice_lines il
                     where il.invoice_id = i.id and il.partner_id is not null and il.kind = 'oneoff') as billed,
                   (select coalesce(sum(l.orig_gross), 0) from public.settlement_lines l
                     where l.source in ('order', 'tax_basis') and l.held_reason is null
                       and l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = i.id)) as settled
              from public.enterprise_invoices i
             where i.tax_basis <> 'standard'
               and exists (select 1 from public.orders o where o.invoice_id = i.id)) x
     group by x.currency
     order by x.currency
  loop
    raise notice 'LEDGER GAP SELF-CHECK: % % reverse-charge and exempt invoices bill sellers'' lines of % and settlement carries % (difference %); % invoices differ.',
      v_row.n, v_row.currency, v_row.billed, v_row.settled, round(v_row.settled - v_row.billed, 2), v_row.off;
  end loop;
  for v_row in
    select i.id, i.currency,
           (select coalesce(sum(il.amount), 0) from public.enterprise_invoice_lines il
             where il.invoice_id = i.id and il.partner_id is not null and il.kind = 'oneoff') as billed,
           (select coalesce(sum(l.orig_gross), 0) from public.settlement_lines l
             where l.source in ('order', 'tax_basis') and l.held_reason is null
               and l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = i.id)) as settled,
           exists (select 1 from public.settlement_lines l
                    where l.held_reason is not null
                      and l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = i.id)) as held,
           exists (select 1 from public.settlement_lines l
                    where l.source is null
                      and l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = i.id)) as legacy,
           exists (select 1 from public.settlement_lines l
                     join public.settlement_line_faults f on f.id = 'retax:' || l.id and f.resolved_at is null
                    where l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = i.id)) as faulted,
           exists (select 1 from public.orders o
                    where o.invoice_id = i.id and o.payment_method is distinct from 'on_account') as other_method
      from public.enterprise_invoices i
     where i.tax_basis <> 'standard'
       and exists (select 1 from public.orders o where o.invoice_id = i.id)
     order by i.id
  loop
    continue when v_row.billed = v_row.settled;
    raise notice 'LEDGER GAP SELF-CHECK: % bills % % for sellers'' lines and settlement carries %: %.',
      v_row.id, v_row.billed, v_row.currency, v_row.settled,
      concat_ws('; ',
        (case when v_row.held then 'a line is held' end),
        (case when v_row.legacy then 'a line was written before spec 15' end),
        (case when v_row.faulted then 'a retax fault is open' end),
        (case when v_row.other_method then 'an order on it was not bought on account, so its lines keep their tax' end),
        (case when not (v_row.held or v_row.legacy or v_row.faulted or v_row.other_method)
              then 'no held, legacy or faulted line, so the orders'' items differ from the invoice''s lines (an item that is free, the marketplace''s own, or changed since)' end));
  end loop;
  /* An invoice that charges nothing but says neither reverse charge nor
     exempt is left standard, as the spec says; named so it is not missed. */
  select count(*), string_agg(i.id, ', ' order by i.id) into v_n, v_txt
    from public.enterprise_invoices i
   where i.tax_basis = 'standard' and i.tax_rate = 0
     and exists (select 1 from public.orders o where o.invoice_id = i.id and o.payment_method = 'on_account');
  if v_n > 0 then
    raise notice 'LEDGER GAP SELF-CHECK: % invoices charge no tax but their note names neither reverse charge nor exemption, so their lines keep their tax: %.',
      v_n, left(v_txt, 1000);
  end if;
  for v_row in
    select i.id,
           (select coalesce(sum(case when p.dr = v_rcv then p.amount else 0 end), 0)
                 - coalesce(sum(case when p.cr = v_rcv then p.amount else 0 end), 0)
              from public.gl_postings p
              join public.settlement_lines l on l.id = p.settlement_line_id
             where l.source in ('order', 'refund', 'tax_basis')
               and l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = i.id)) as rcv
      from public.enterprise_invoices i
     where i.tax_basis <> 'standard' and i.status = 'paid'
       and exists (select 1 from public.orders o where o.invoice_id = i.id)
     order by i.id
  loop
    continue when v_row.rcv = 0;
    raise notice 'LEDGER GAP SELF-CHECK: paid invoice % still has % in the receivable (%).', v_row.id, v_row.rcv, v_rcv;
  end loop;

  /* ---- 7. every line the backfill touched balances, or has an open fault ---- */
  for v_row in
    select p.line_id, p.result,
           (select string_agg(c.id, ',') from public.settlement_lines c
             where c.refund_of = p.line_id and c.source = 'tax_basis') as corrections
      from lg_plan p
     where p.result is distinct from 0
     order by p.seq
  loop
    v_txt := public.settlement_line_unbalanced(v_row.line_id);
    select string_agg(x.id || ': ' || public.settlement_line_unbalanced(x.id), '; ') into v_basis
      from public.settlement_lines x
     where x.refund_of = v_row.line_id and x.source = 'tax_basis'
       and public.settlement_line_unbalanced(x.id) is not null;
    continue when v_txt is null and v_basis is null;
    if exists (select 1 from public.settlement_line_faults f
                where f.resolved_at is null
                  and (f.id in ('retax:' || v_row.line_id, 'posting:' || v_row.line_id)
                       or f.id in (select 'posting:' || c.id from public.settlement_lines c
                                    where c.refund_of = v_row.line_id and c.source = 'tax_basis'))) then
      raise notice 'LEDGER GAP SELF-CHECK: % (corrections %) does not balance and has an open fault: % %',
        v_row.line_id, coalesce(v_row.corrections, 'none'), coalesce(v_txt, ''), coalesce(v_basis, '');
    else
      raise exception 'line % touched by the backfill does not balance and has no fault: % %',
        v_row.line_id, coalesce(v_txt, ''), coalesce(v_basis, '');
    end if;
  end loop;

  raise notice 'LEDGER GAP SELF-CHECK: passed.';
end $$;

commit;

notify pgrst, 'reload schema';
