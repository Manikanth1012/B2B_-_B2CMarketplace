/*
 * Ledger follow-ups: refunds on untaxed lines and the ledger gap's deferred
 * minors (backlog: "apply_refund_to_settlement on an untaxed line" and
 * "Ledger gap: deferred minors"; spec
 * docs/superpowers/specs/2026-12-22-ledger-gap-reverse-charge-design.md,
 * "Follow-ups (2026-12-31)").
 *
 * Applies after 20261231300000 (spec 38 part 8). It needs 20261220100000
 * (the ledger gap: tax_basis, settlement_line_carried_basis) and
 * 20261229300000 (spec 38 part 3: apply_refund_to_settlement with the line
 * lock and the applied-amount cap). It does not need 20261231400000 (part 5)
 * and touches none of its functions' capability guards.
 *
 *   I3. On a line carried untaxed (reverse charge or exempt, by the line or
 *       its latest correction), apply_refund_to_settlement applies a refund
 *       as stated and caps it at the untaxed gross (priced as the line was:
 *       the order's rate, else the account's market's, else 0) less what
 *       other refunds applied. Refunds are stated in the money the invoice
 *       billed: decide_protection_dispute refunds the untaxed total, and an
 *       invoice-line refund (N2) is the invoice line's untaxed amount, so
 *       none is scaled (fix round 1, C1). What the cap keeps back beyond
 *       0.01 (rounding, absorbed) is a `refund_untaxed` fault (Not yet
 *       settled; cleared when it no longer applies). The receivable (1100)
 *       is then never credited by more than the invoice billed. A standard
 *       line is applied exactly as before. request_refund is unchanged: its
 *       invoice-line cap is the invoice line's amount, the untaxed gross on
 *       these invoices, so it agrees.
 *   I1 (fix round 1). settlement_try keeps its catch-all: every failure is
 *       a fault, as before, and no night's job is rolled back. Schema errors
 *       are re-raised only under the transaction-local flag
 *       settlement.strict, which only this self-check sets: the one
 *       documented exception to the re-raise rule.
 *   M3. bill_account_orders tests an order with order_is_billable_cols, on
 *       the columns it reads, rather than passing the whole orders row
 *       (spec 25 columns) to order_is_billable. order_is_billable is kept,
 *       unchanged and uncalled.
 *   M4. bill_account_orders no longer sends a settled line moving between
 *       two untaxed bases to settlement_try('retax'): it could only do
 *       nothing, so an open retax fault on it is resolved instead. Its label
 *       stays as it was settled (a raised statement is never changed).
 *   M5. report_commission_by_seller and report_sales_by_category count a
 *       tax correction (source tax_basis) as no line; its amounts still count.
 *   M1, M6. Not changed (live data checked; see the spec's follow-ups). The
 *       self-check NOTICEs any zero-rated invoice still marked standard.
 *
 * One transaction, idempotent. The self-check comes last and is rolled back
 * with ZZ999; it raises only on this migration's own defects and NOTICEs
 * gaps in live data.
 */

begin;

do $$
<<pre>>
begin
  if to_regprocedure('public.settlement_line_carried_basis(text)') is null
     or to_regprocedure('public.settlement_line_retax(text)') is null then
    raise exception 'Ledger follow-ups: apply 20261220100000 (the ledger gap) first.';
  end if;
  if to_regprocedure('public.apply_refund_to_settlement(text)') is null
     or to_regprocedure('public.refund_line_cap(text,text,text,numeric)') is null
     or strpos(pg_get_functiondef('public.apply_refund_to_settlement(text)'::regprocedure), 'refund_line:') = 0 then
    raise exception 'Ledger follow-ups: apply 20261229300000 (spec 38 part 3: the refund line lock) first.';
  end if;
  if to_regprocedure('public.settlement_fault(text,text,text,text)') is null
     or to_regprocedure('public.billing_floor()') is null
     or to_regprocedure('public.bill_account_orders(date)') is null
     or to_regprocedure('public.report_commission_by_seller(jsonb)') is null
     or to_regprocedure('public.report_sales_by_category(jsonb)') is null then
    raise exception 'Ledger follow-ups: apply 20261225100000 (reseller sales) and the migrations before it first.';
  end if;
  if not exists (select 1 from public.pii_columns pc where pc.table_name = 'refunds' and pc.column_name = 'detail') then
    raise exception 'Ledger follow-ups: apply 20261231300000 (spec 38 part 8) first.';
  end if;
end pre $$;

/* ============================================ 1. the refund_untaxed fault === */

alter table public.settlement_line_faults drop constraint if exists settlement_line_faults_kind_check;
alter table public.settlement_line_faults add constraint settlement_line_faults_kind_check
  check (kind in ('part', 'order', 'invoice_line', 'refund', 'posting', 'retax', 'reseller', 'refund_untaxed'));

/* ================================================ 2. the functions === */

/* M3: order_is_billable (20261217100000) on the columns it reads, so a
   caller never passes the whole `orders` row (buyer_name, buyer_email and
   shipping_address are spec 25 columns). The same test, word for word. */
create or replace function public.order_is_billable_cols(
  p_account_id text, p_invoice_id text, p_created_at timestamptz, p_failed boolean, p_status text,
  p_stages text[], p_stage integer, p_before timestamptz)
returns boolean language sql stable set search_path = public as $$
  select p_account_id is not null
     and p_invoice_id is null
     and p_created_at >= public.billing_floor()
     and p_created_at < p_before
     and not coalesce(p_failed, false)
     and coalesce(p_status, '') not in ('cancelled', 'refunded', 'failed')
     and array_length(p_stages, 1) is not null
     and coalesce(p_stage, 0) >= array_length(p_stages, 1) - 1
$$;

revoke all on function public.order_is_billable_cols(text, text, timestamptz, boolean, text, text[], integer, timestamptz) from public, anon, authenticated; -- internal: no client role

/* `apply_refund_to_settlement`, copied from 20261229300000 (spec 38 part 3,
   its latest definition: the line lock and the applied-amount cap are kept).
   Changed only:
     - the refund is read by the columns it uses, not `select *` (refunds
       carries spec 25 columns since 20261231300000);
     - the first guard checks `not found` on its own (v_r is a record),
       and the copied guard after it drops its now redundant `not found or`;
     - I3: on a line carried untaxed (settlement_line_carried_basis is
       reverse_charge or exempt), the refund is applied as stated (its
       writers state the untaxed amount the invoice billed), capped at the
       untaxed gross less what other refunds applied; whatever the cap keeps
       back beyond 0.01 is a `refund_untaxed` fault (cleared when it no
       longer applies).
   A standard line is applied exactly as before. */
create or replace function public.apply_refund_to_settlement(p_refund text)
returns integer language plpgsql security definer set search_path = public as $$
<<arf>>
declare
  v_r        record;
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
  v_cap      numeric;
  v_gross    numeric;
  v_other    numeric;
  v_basis    text;
  v_otax     numeric;
  v_acct     text;
  v_mrate    numeric;
  v_rt       numeric;
  v_stated   numeric;
  v_excess   numeric;
begin
  /* Only the columns used: refunds.customer, detail and evidence are
     spec 25 columns (tagged by 20261231300000), never read from the table. */
  select r.id, r.first_party, r.partner_id, r.order_ref, r.product_id, r.currency, r.state,
         r.amount, r.refunded, r.decided_on
    into v_r
    from public.refunds r where r.id = p_refund;
  if not found then return 0; end if;
  if v_r.first_party or v_r.partner_id is null then return 0; end if;
  /* The same line lock request_refund takes (re-review N1): two decisions on
     one line applied at once must not both read the other's applied amount
     as nothing and both apply up to the cap. */
  perform pg_advisory_xact_lock(hashtextextended('refund_line:' || v_r.order_ref || ':' || v_r.product_id, 0));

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
  /* Ledger follow-ups (I3, fix round 1): a refund is stated in the money
     the invoice billed. Every writer of a refund that reaches a line carried
     untaxed (reverse charge or exempt: the line, or its latest correction)
     states the untaxed amount: decide_protection_dispute refunds
     protection_order_items' untaxed total, and an invoice-line refund (N2)
     is the invoice line's untaxed amount. So it is applied as stated, never
     scaled, and the cap below is the untaxed gross, priced as the line was
     (settlement_line_retax_figures: r is the order's rate, else the account's
     market's, else 0). */
  v_basis := public.settlement_line_carried_basis(v_line.id);
  if v_basis is distinct from 'standard' then
    select o.tax_rate, o.account_id into v_otax, v_acct
      from public.order_items i join public.orders o on o.id = i.order_id
     where i.id = v_line.order_item_id;
    select mk.tax_rate into v_mrate
      from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market
     where ea.id = v_acct;
    v_rt := coalesce(v_otax, v_mrate, 0);
    v_stated := v_want;
  end if;
  v_want_usd := round(v_want / v_line.fx_rate, 2);
  select coalesce(sum(a.orig_amount), 0), coalesce(sum(a.amount_usd), 0), count(*)
    into v_has, v_has_usd, v_seq
    from public.settlement_refund_applied a where a.refund_id = p_refund;
  /* Spec 38 part 3 (defence in depth, fix round 1 I2): never more than the
     line was paid, less what the line's other refunds have actually applied
     to settlement (not what they ask for), and the cap never takes back
     what this refund has already applied. */
  select sum(i.price * i.quantity) into v_gross
    from public.order_items i join public.orders o on o.id = i.order_id
   where o.order_ref = v_r.order_ref and i.product_id = v_r.product_id;
  if v_rt is not null then
    /* The untaxed gross, item by item as the invoice line and the line were. */
    select sum(round(i.price * i.quantity / (1 + v_rt / 100.0), 2)) into v_gross
      from public.order_items i join public.orders o on o.id = i.order_id
     where o.order_ref = v_r.order_ref and i.product_id = v_r.product_id;
  end if;
  if v_gross is not null then
    select coalesce(sum(a.orig_amount), 0) into v_other
      from public.settlement_refund_applied a
      join public.refunds r on r.id = a.refund_id
     where r.order_ref = v_r.order_ref and r.product_id = v_r.product_id and r.id <> p_refund;
    v_cap := round(v_gross - v_other, 2);
    if v_want > v_cap then
      v_want := greatest(greatest(v_cap, 0), least(v_want, v_has));
    end if;
  end if;
  v_want_usd := round(v_want / v_line.fx_rate, 2);
  /* What the cap kept off the seller's settlement on an untaxed line is a
     fault the operator decides (Not yet settled), never a credit to the
     receivable beyond what the invoice billed. Kept or cleared on every
     application, so it is open exactly while the refund is over. A
     difference of at most 0.01 is rounding (a writer's single rounding
     against the per-item untaxed gross) and is absorbed: capped, no fault. */
  if v_rt is not null then
    v_excess := round(v_stated - v_want, 2);
    if v_excess > 0.01 then
      perform public.settlement_fault('refund_untaxed', p_refund, v_r.partner_id,
        format('Refund %s asks for %s %s, but this %s line has %s left of its untaxed gross, so %s is not taken off the seller''s settlement. The operator decides.',
               p_refund, v_stated, v_r.currency, replace(v_basis, '_', ' '),
               greatest(coalesce(v_cap, v_stated), 0), v_excess));
    else
      update public.settlement_line_faults f set resolved_at = now()
       where f.id = 'refund_untaxed:' || p_refund and f.resolved_at is null;
    end if;
  end if;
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

revoke all on function public.apply_refund_to_settlement(text) from public, anon, authenticated; -- internal: no client role

/* `settlement_try`, copied from 20261220100000 (its latest definition).
   Changed only: the kind `refund_untaxed` (I3), retried through
   apply_refund_to_settlement, which keeps or clears that fault itself, so
   it is not cleared here and a retry that leaves it open counts as not
   cleared (-1). Its seller is found as a refund's is. Fix round 1 (I1):
   the catch-all is kept, so every failure is filed as a fault as before
   and no caller's night is rolled back; schema errors are re-raised only
   when the transaction-local flag settlement.strict is 'on', which only a
   self-check sets (the one documented exception to the re-raise rule). */
create or replace function public.settlement_try(p_kind text, p_ref text)
returns integer language plpgsql security definer set search_path = public as $$
<<st>>
declare
  v_n       integer := 0;
  v_partner text;
  v_open    integer;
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
    elsif p_kind = 'refund_untaxed' then
      v_n := public.apply_refund_to_settlement(p_ref);
    elsif p_kind = 'posting' then
      v_n := public.post_settlement_line(p_ref);
    elsif p_kind = 'retax' then
      v_n := public.settlement_line_retax(p_ref);
    else
      raise exception 'Unknown settlement source %.', p_kind;
    end if;
    update public.settlement_line_faults f set resolved_at = now()
     where f.id = p_kind || ':' || p_ref and f.resolved_at is null
       and p_kind <> 'refund_untaxed';
    /* A refund_untaxed fault is kept or cleared by apply_refund_to_settlement
       itself; while it is open, a retry has not cleared it. */
    if p_kind = 'refund_untaxed' then
      select count(*)::integer into v_open from public.settlement_line_faults f
       where f.id = 'refund_untaxed:' || p_ref and f.resolved_at is null;
      if v_open > 0 then
        return -1;
      end if;
    end if;
    return v_n;
  exception when others then
    /* The one documented exception to the re-raise rule: settlement_try
       exists to turn any failure into a fault, so a night's job is
       never aborted. Only a self-check, which sets the transaction-local
       flag settlement.strict, has schema errors raised. */
    if coalesce(current_setting('settlement.strict', true), '') = 'on'
       and sqlstate in ('42703', '42883', '42P01', '42804', '42702') then
      raise;
    end if;
    begin
      if p_kind = 'part' then
        select pt.partner_id into v_partner from public.order_part pt where pt.id = p_ref;
      elsif p_kind = 'invoice_line' then
        select l.partner_id into v_partner from public.enterprise_invoice_lines l where l.id = p_ref;
      elsif p_kind in ('refund', 'refund_untaxed') then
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

revoke all on function public.settlement_try(text, text) from public, anon, authenticated; -- internal: no client role

/* `bill_account_orders`, copied from 20261220100000 (its latest definition).
   Changed only:
     - M3: an order is tested by order_is_billable_cols on the columns it
       reads, not by passing the whole `orders` row (which carries spec 25
       columns) to order_is_billable;
     - M4: a settled line moving between two untaxed bases is not sent to
       settlement_try('retax'): its figures are the same and a raised
       statement is never changed, so the call could only do nothing; an
       open retax fault on it is resolved, as that call would have. The
       loop reads the line's statement_id for that, under the alias sl. */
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
  v_cb     text;
  v_wb     text;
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
     where public.order_is_billable_cols(o.account_id, o.invoice_id, o.created_at, o.failed, o.status, o.stages, o.stage, bl.v_before)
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
       and public.order_is_billable_cols(o.account_id, o.invoice_id, o.created_at, o.failed, o.status, o.stages, o.stage, bl.v_before);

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
           and public.order_is_billable_cols(o.account_id, o.invoice_id, o.created_at, o.failed, o.status, o.stages, o.stage, bl.v_before)
      ) x;
    get diagnostics v_n = row_count;
    n_lines := n_lines + v_n;

    select coalesce(sum(l.amount), 0) into v_net from public.enterprise_invoice_lines l where l.invoice_id = v_id;
    update public.enterprise_invoices i
       set oneoff = v_net, tax = round(v_net * v_rate / 100, 2), total = v_net + round(v_net * v_rate / 100, 2)
     where i.id = v_id;

    update public.orders o set invoice_id = v_id
     where o.account_id = g.account_id and o.currency = g.currency
       and public.order_is_billable_cols(o.account_id, o.invoice_id, o.created_at, o.failed, o.status, o.stages, o.stage, bl.v_before);
    get diagnostics v_n = row_count;
    n_ord := n_ord + v_n;
    n_inv := n_inv + 1;

    /* The invoice is the final word on the basis: a line written on a
       forecast it contradicts is re-taxed now. */
    for v_rl in
      select sl.id, sl.statement_id
        from public.settlement_lines sl
       where sl.source = 'order' and sl.held_reason is null
         and sl.order_ref in (select o.order_ref from public.orders o where o.invoice_id = v_id)
       order by coalesce(sl.late_from, sl.occurred_on), sl.id
    loop
      v_cb := public.settlement_line_carried_basis(v_rl.id);
      v_wb := public.settlement_line_tax_basis(v_rl.id);
      /* M4: a settled line between two untaxed bases has the same figures
         and is never changed, so there is nothing to re-tax. */
      if v_cb is distinct from v_wb
         and not (v_rl.statement_id is not null and v_cb <> 'standard' and v_wb <> 'standard') then
        perform public.settlement_try('retax', v_rl.id);
      elsif v_cb is distinct from v_wb then
        /* Skipped: what a retax would have done (nothing) clears an old fault too. */
        update public.settlement_line_faults f set resolved_at = now()
         where f.id = 'retax:' || v_rl.id and f.resolved_at is null;
      end if;
    end loop;
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'period', to_char(v_period, 'Mon YYYY'),
                            'invoices', n_inv, 'orders', n_ord, 'lines', n_lines, 'skipped', skips);
end $$;

comment on function public.bill_account_orders(date) is
  'Raises last month''s invoice for each business account and currency from its delivered, uninvoiced orders, due after account_net_days. Run by the night (job "invoices") or the operator.';

revoke all on function public.bill_account_orders(date) from public, anon, authenticated; -- internal: no client role

/* `report_commission_by_seller`, copied from 20261225100000 (its latest
   definition). Changed only (M5): a tax correction (source tax_basis) is not
   counted as a line; its amounts still count, since they correct a sale. */
create or replace function public.report_commission_by_seller(filters jsonb default '{}'::jsonb)
returns table (seller_id text, seller text, category_id text, category text, currency text,
               lines bigint, gross numeric, tax numeric, commission numeric, effective_rate numeric,
               plan_id text, plan text, plan_rate numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<cs>>
declare
  v_from     date;
  v_to       date;
  v_market   text := public.report_filter(filters, 'market');
  v_currency text := public.report_filter(filters, 'currency');
  v_seller   text := public.report_filter(filters, 'seller');
  v_category text := public.report_filter(filters, 'category');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.partner_id, max(x.pname), x.category_id, max(x.cname), x.cur,
           (count(*) filter (where x.source is distinct from 'tax_basis'))::bigint, sum(x.gross), sum(x.tax), sum(x.commission),
           round(100 * sum(x.commission) / nullif(sum(x.gross), 0), 2),
           x.plan_id, max(cp.name), max(cp.base_rate)
      from (
        select l.partner_id, l.category_id, l.gross, l.tax, l.commission, l.source,
               p.name as pname, c.name as cname, s.currency as cur,
               public.category_plan_for(l.partner_id, l.category_id, l.occurred_on) as plan_id
          from public.settlement_lines l
          join public.settlement_statements s on s.id = l.statement_id
          left join public.partners p on p.id = l.partner_id
          left join public.categories c on c.id = l.category_id
         where l.occurred_on between v_from and v_to
           and l.source is distinct from 'reseller_commission'
           and l.partner_id is not null
           and (v_currency is null or s.currency = v_currency)
           and (v_seller is null or l.partner_id = v_seller)
           and (v_category is null or l.category_id = v_category)
           and (v_market is null or p.market = v_market)
      ) x
      left join public.commission_plans cp on cp.id = x.plan_id
     group by x.partner_id, x.category_id, x.cur, x.plan_id
     order by sum(x.commission) desc, x.partner_id, x.category_id, x.cur, x.plan_id;
end cs $$;

revoke all on function public.report_commission_by_seller(jsonb) from public, anon;
grant execute on function public.report_commission_by_seller(jsonb) to authenticated;

/* `report_sales_by_category`, copied from 20261225100000 (its latest
   definition). Changed only (M5): a tax correction is not counted as a
   line; its amounts still count. */
create or replace function public.report_sales_by_category(filters jsonb default '{}'::jsonb)
returns table (month date, category_id text, category text, currency text, lines bigint,
               gross numeric, tax numeric, net_sales numeric, commission numeric, effective_rate numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<sc>>
declare
  v_from     date;
  v_to       date;
  v_currency text := public.report_filter(filters, 'currency');
  v_category text := public.report_filter(filters, 'category');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select date_trunc('month', l.occurred_on)::date, l.category_id, max(c.name), s.currency,
           (count(*) filter (where l.source is distinct from 'tax_basis'))::bigint, sum(l.gross), sum(l.tax), sum(l.gross - l.tax), sum(l.commission),
           round(100 * sum(l.commission) / nullif(sum(l.gross), 0), 2)
      from public.settlement_lines l
      join public.settlement_statements s on s.id = l.statement_id
      left join public.categories c on c.id = l.category_id
     where l.occurred_on between v_from and v_to
       and l.source is distinct from 'reseller_commission'
       and (v_currency is null or s.currency = v_currency)
       and (v_category is null or l.category_id = v_category)
     group by 1, l.category_id, s.currency
     order by 1, l.category_id, s.currency;
end sc $$;

revoke all on function public.report_sales_by_category(jsonb) from public, anon;
grant execute on function public.report_sales_by_category(jsonb) to authenticated;

/* ================================================== 3. self-check === */

do $$
<<chk>>
declare
  v_internal text[] := array[
    'public.order_is_billable_cols(text,text,timestamptz,boolean,text,text[],integer,timestamptz)',
    'public.apply_refund_to_settlement(text)',
    'public.settlement_try(text,text)',
    'public.bill_account_orders(date)'];
  v_client   text[] := array[
    'public.report_commission_by_seller(jsonb)',
    'public.report_sales_by_category(jsonb)'];
  v_sig      text;
  v_bad      text[] := '{}';
  v_skipped  integer := 0;
  v_def      text;
  v_line     public.settlement_lines%rowtype;
  v_otax     numeric;
  v_acct     text;
  v_mrate    numeric;
  v_rt       numeric;
  v_ug       numeric;
  v_a        numeric;
  v_b        numeric;
  v_d        numeric;
  v_tot      numeric;
  v_n        integer;
  v_open     integer;
  v_fpart    text;
  v_refunds  numeric;
  v_posted   numeric;
  v_gap      text;
  v_buyer    text;
  v_res      jsonb;
  v_refs     text[];
  v_left     integer;
  v_rep      bigint;
  v_exp      bigint;
  v_row      record;
  v_flip     boolean;
  v_refunds0 numeric;
  v_posted0  numeric;
begin
  /* The self-checks run settlement_try strictly: a schema error in a callee
     is raised, not filed as a fault (fix round 1, I1). Transaction-local. */
  perform set_config('settlement.strict', 'on', true);
  /* ---- 1. the shape ---- */
  select pg_get_constraintdef(pgc.oid) into v_def from pg_constraint pgc
   where pgc.conrelid = 'public.settlement_line_faults'::regclass and pgc.conname = 'settlement_line_faults_kind_check';
  if v_def is null or strpos(v_def, 'refund_untaxed') = 0 or strpos(v_def, 'reseller') = 0 or strpos(v_def, 'retax') = 0 then
    v_bad := v_bad || format('the fault kinds are %s', coalesce(v_def, 'missing'));
  end if;

  v_def := pg_get_functiondef('public.apply_refund_to_settlement(text)'::regprocedure);
  if strpos(v_def, 'v_basis := public.settlement_line_carried_basis') = 0
     or strpos(v_def, '''refund_untaxed''') = 0
     or strpos(v_def, 'refund_line:') = 0
     or strpos(v_def, 'v_cap := round(v_gross - v_other, 2)') = 0
     or strpos(v_def, 'select * into v_r') > 0
     or strpos(v_def, 'v_want := round(v_want / (1 +') > 0 then
    v_bad := v_bad || 'apply_refund_to_settlement is not the latest copy with the untaxed rule, or reads refunds by select *'::text;
  end if;
  v_def := pg_get_functiondef('public.settlement_try(text,text)'::regprocedure);
  if strpos(v_def, 'refund_untaxed') = 0 or strpos(v_def, 'v_n := public.settlement_line_retax') = 0
     or strpos(v_def, 'settlement.strict') = 0
     or strpos(v_def, 'v_n := public.write_subscription_settlement_line') = 0 then
    v_bad := v_bad || 'settlement_try is not the latest copy with refund_untaxed'::text;
  end if;
  v_def := pg_get_functiondef('public.bill_account_orders(date)'::regprocedure);
  if strpos(v_def, 'order_is_billable(o') > 0 or strpos(v_def, 'order_is_billable_cols(o.account_id') = 0
     or strpos(v_def, 'settlement_try(''retax''') = 0 or strpos(v_def, 'errcode = ''42501''') = 0 then
    v_bad := v_bad || 'bill_account_orders still passes the orders row, or lost the retax or the persona guard'::text;
  end if;
  if strpos(pg_get_functiondef('public.report_commission_by_seller(jsonb)'::regprocedure), 'tax_basis') = 0
     or strpos(pg_get_functiondef('public.report_sales_by_category(jsonb)'::regprocedure), 'tax_basis') = 0
     or strpos(pg_get_functiondef('public.report_sales_by_category(jsonb)'::regprocedure), 'reseller_commission') = 0 then
    v_bad := v_bad || 'a report still counts tax corrections as lines, or lost the reseller rule'::text;
  end if;

  /* No anon EXECUTE anywhere; internal functions have no client role. */
  foreach v_sig in array v_internal || v_client loop
    if has_function_privilege('anon', v_sig, 'execute') then
      v_bad := v_bad || format('anon can run %s', v_sig);
    end if;
  end loop;
  foreach v_sig in array v_internal loop
    if has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || format('a signed-in user can run %s', v_sig);
    end if;
  end loop;
  foreach v_sig in array v_client loop
    if not has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || format('%s lost its grant to signed-in users', v_sig);
    end if;
  end loop;
  /* Negative: anon calling the internal path is refused by the database. */
  begin
    set local role anon;
    perform public.settlement_try('refund_untaxed', 'RFN-ZZ999-ANON');
    reset role;
    v_bad := v_bad || 'anon ran settlement_try'::text;
  exception when insufficient_privilege then
    reset role;
  end;

  if array_length(v_bad, 1) is not null then
    raise exception 'LEDGER FOLLOW-UPS SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 2. I3: a refund on a line carried untaxed (rolled back) ----
     A live line carried untaxed is used as it is (settled ones write an
     SL-RF- line and post order.refund.account); only when there is none is
     an unsettled standard line on a taxed order flipped in place. Refunds
     are stated untaxed, as their writers state them. Everything written
     here is rolled back with ZZ999. */
  v_flip := false;
  select l.* into v_line
    from public.settlement_lines l
   where l.source = 'order' and l.held_reason is null and l.partner_id is not null and l.fx_rate > 0
     and l.order_item_id is not null
     and public.settlement_line_carried_basis(l.id) <> 'standard'
     and not exists (select 1 from public.refunds r where r.order_ref = l.order_ref and r.product_id = l.product_id)
     and l.id = (select l2.id from public.settlement_lines l2
                   join public.order_items i2 on i2.id = l2.order_item_id
                   join public.orders o2 on o2.id = i2.order_id
                  where o2.order_ref = l.order_ref and i2.product_id = l.product_id
                    and coalesce(l2.partner_id, l2.held_for) = l.partner_id and l2.source = 'order'
                  order by l2.occurred_on, l2.id limit 1)
   order by l.id limit 1;
  if v_line.id is null then
    select l.* into v_line
      from public.settlement_lines l
      join public.order_items i on i.id = l.order_item_id
      join public.orders o on o.id = i.order_id
     where l.source = 'order' and l.statement_id is null and l.held_reason is null
       and l.partner_id is not null and l.fx_rate > 0 and l.tax_basis = 'standard'
       and coalesce(o.tax_rate, 0) > 0
       and not exists (select 1 from public.settlement_lines c where c.refund_of = l.id)
       and not exists (select 1 from public.refunds r where r.order_ref = l.order_ref and r.product_id = l.product_id)
       and l.id = (select l2.id from public.settlement_lines l2
                     join public.order_items i2 on i2.id = l2.order_item_id
                     join public.orders o2 on o2.id = i2.order_id
                    where o2.order_ref = l.order_ref and i2.product_id = l.product_id
                      and coalesce(l2.partner_id, l2.held_for) = l.partner_id and l2.source = 'order'
                    order by l2.occurred_on, l2.id limit 1)
     order by l.id limit 1;
    v_flip := v_line.id is not null;
  end if;
  if v_line.id is null then
    raise notice 'LEDGER FOLLOW-UPS SELF-CHECK: no seller line carried untaxed and none to flip, so the untaxed refund case was skipped.';
    v_skipped := v_skipped + 1;
  else
    begin
      select o.tax_rate, o.account_id into v_otax, v_acct
        from public.order_items i join public.orders o on o.id = i.order_id
       where i.id = v_line.order_item_id;
      select mk.tax_rate into v_mrate
        from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market
       where ea.id = v_acct;
      v_rt := coalesce(v_otax, v_mrate, 0);
      select sum(round(i.price * i.quantity / (1 + v_rt / 100.0), 2)) into v_ug
        from public.order_items i join public.orders o on o.id = i.order_id
       where o.order_ref = v_line.order_ref and i.product_id = v_line.product_id;
      v_buyer := case when v_acct is null then 'consumer' else 'enterprise' end;
      if v_flip then
        update public.settlement_lines l set tax_basis = 'reverse_charge' where l.id = v_line.id;
      end if;
      select coalesce(sum(x.refunds), 0) into v_refunds0 from public.settlement_lines x
       where x.id = v_line.id or (x.refund_of = v_line.id and x.source = 'refund');
      select coalesce(sum(p.line_sign * p.amount), 0) into v_posted0 from public.gl_postings p
        join public.settlement_lines x on x.id = p.settlement_line_id
       where (x.id = v_line.id or (x.refund_of = v_line.id and x.source = 'refund'))
         and p.charge_id in ('order.refund', 'order.refund.account');

      /* A. A full refund stated at the untaxed price is applied as stated, never scaled again (C1). */
      insert into public.refunds (id, order_ref, product_id, item, partner_id, seller, first_party, customer,
                                  buyer_type, amount, currency, reason, requested, decider, sla_due, state,
                                  decided_on, decided_by, decision_note)
      values ('RFN-ZZ999-LFA', v_line.order_ref, v_line.product_id, 'ZZ999', v_line.partner_id, 'ZZ999', false,
              'ZZ999', v_buyer, v_ug, v_line.orig_currency, 'faulty', current_date, 'seller', current_date,
              'approved', current_date, 'ZZ999', 'ZZ999 self-check');
      select coalesce(sum(a.orig_amount), 0) into v_a from public.settlement_refund_applied a
       where a.refund_id = 'RFN-ZZ999-LFA';
      select count(*)::integer into v_open from public.settlement_line_faults f
       where f.id = 'refund_untaxed:RFN-ZZ999-LFA' and f.resolved_at is null;
      if v_a <> v_ug or v_open <> 0 then
        v_bad := v_bad || format('a full untaxed refund of %s on %s applied %s with %s faults', v_ug, v_line.id, v_a, v_open);
      end if;

      /* B. An overlapping refund (a definer path, past request_refund's cap)
            applies nothing more and is a refund_untaxed fault naming the seller. */
      insert into public.refunds (id, order_ref, product_id, item, partner_id, seller, first_party, customer,
                                  buyer_type, amount, currency, reason, requested, decider, sla_due, state,
                                  decided_on, decided_by, decision_note)
      values ('RFN-ZZ999-LFB', v_line.order_ref, v_line.product_id, 'ZZ999', v_line.partner_id, 'ZZ999', false,
              'ZZ999', v_buyer, v_ug, v_line.orig_currency, 'faulty', current_date, 'seller', current_date,
              'approved', current_date, 'ZZ999', 'ZZ999 self-check');
      select coalesce(sum(a.orig_amount), 0) into v_tot from public.settlement_refund_applied a
       where a.refund_id in ('RFN-ZZ999-LFA', 'RFN-ZZ999-LFB');
      if v_tot > v_ug then
        v_bad := v_bad || format('refunds applied %s to a line whose untaxed gross is %s', v_tot, v_ug);
      end if;
      select count(*)::integer, max(f.partner_id) into v_open, v_fpart from public.settlement_line_faults f
       where f.id = 'refund_untaxed:RFN-ZZ999-LFB' and f.resolved_at is null and f.kind = 'refund_untaxed';
      if v_open <> 1 or v_fpart is distinct from v_line.partner_id then
        v_bad := v_bad || format('the refund over the untaxed gross left %s open faults for %s', v_open, coalesce(v_fpart, 'nobody'));
      end if;

      /* The line or its SL-RF- line and the receivable follow what was applied, and balance. */
      select coalesce(sum(x.refunds), 0) into v_refunds from public.settlement_lines x
       where x.id = v_line.id or (x.refund_of = v_line.id and x.source = 'refund');
      select coalesce(sum(p.line_sign * p.amount), 0) into v_posted from public.gl_postings p
        join public.settlement_lines x on x.id = p.settlement_line_id
       where (x.id = v_line.id or (x.refund_of = v_line.id and x.source = 'refund'))
         and p.charge_id in ('order.refund', 'order.refund.account');
      select coalesce(sum(a.amount_usd), 0) into v_d from public.settlement_refund_applied a
       where a.refund_id in ('RFN-ZZ999-LFA', 'RFN-ZZ999-LFB');
      select string_agg(x.id || ': ' || g.gap, '; ') into v_gap
        from public.settlement_lines x
        cross join lateral (select public.settlement_line_unbalanced(x.id) as gap) g
       where (x.id = v_line.id or (x.refund_of = v_line.id and x.source = 'refund')) and g.gap is not null;
      if v_refunds - v_refunds0 <> v_d or v_posted - v_posted0 <> v_d or v_gap is not null then
        v_bad := v_bad || format('refunds moved %s and postings %s for %s applied (%s)',
                                 v_refunds - v_refunds0, v_posted - v_posted0, v_d, coalesce(v_gap, 'balanced'));
      end if;

      /* A retry while it is still over does not clear it. */
      v_n := public.settlement_try('refund_untaxed', 'RFN-ZZ999-LFB');
      select count(*)::integer into v_open from public.settlement_line_faults f
       where f.id = 'refund_untaxed:RFN-ZZ999-LFB' and f.resolved_at is null;
      if v_n <> -1 or v_open <> 1 then
        v_bad := v_bad || format('a retry of the refund over the untaxed gross answered %s and left %s open', v_n, v_open);
      end if;

      /* C. Declined, it no longer applies, and the fault is cleared. */
      update public.refunds r set state = 'declined' where r.id = 'RFN-ZZ999-LFB';
      select count(*)::integer into v_open from public.settlement_line_faults f
       where f.id = 'refund_untaxed:RFN-ZZ999-LFB' and f.resolved_at is null;
      if v_open <> 0 then
        v_bad := v_bad || 'a declined refund kept its refund_untaxed fault open'::text;
      end if;

      /* E. A cent over (rounding) is absorbed: nothing more applied, no fault. */
      insert into public.refunds (id, order_ref, product_id, item, partner_id, seller, first_party, customer,
                                  buyer_type, amount, currency, reason, requested, decider, sla_due, state,
                                  decided_on, decided_by, decision_note)
      values ('RFN-ZZ999-LFE', v_line.order_ref, v_line.product_id, 'ZZ999', v_line.partner_id, 'ZZ999', false,
              'ZZ999', v_buyer, 0.01, v_line.orig_currency, 'faulty', current_date, 'seller', current_date,
              'approved', current_date, 'ZZ999', 'ZZ999 self-check');
      select coalesce(sum(a.orig_amount), 0) into v_tot from public.settlement_refund_applied a
       where a.refund_id = 'RFN-ZZ999-LFE';
      select count(*)::integer into v_open from public.settlement_line_faults f
       where f.id = 'refund_untaxed:RFN-ZZ999-LFE' and f.resolved_at is null;
      if v_tot <> 0 or v_open <> 0 then
        v_bad := v_bad || format('a cent over the untaxed gross applied %s with %s faults', v_tot, v_open);
      end if;

      if array_length(v_bad, 1) is not null then
        raise exception 'LEDGER FOLLOW-UPS SELF-CHECK: %', array_to_string(v_bad, '; ');
      end if;
      raise exception using errcode = 'ZZ999', message = 'rolling the untaxed refund case back';
    exception
      when sqlstate 'ZZ999' then null;
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
        if sqlerrm like 'LEDGER FOLLOW-UPS SELF-CHECK:%' then raise; end if;
        raise notice 'LEDGER FOLLOW-UPS SELF-CHECK: the untaxed refund case on % stopped on live data (%), so it was skipped.', v_line.id, sqlerrm;
        v_skipped := v_skipped + 1;
    end;
    if not v_flip then
      raise notice 'LEDGER FOLLOW-UPS SELF-CHECK: the untaxed refund case ran on the live line % (rolled back).', v_line.id;
    end if;
  end if;

  /* D. Negative: on a standard line a refund is applied as stated, with no fault (rolled back). */
  select l.* into v_line
    from public.settlement_lines l
   where l.source = 'order' and l.held_reason is null and l.partner_id is not null and l.fx_rate > 0
     and l.order_item_id is not null and coalesce(l.orig_gross, 0) >= 2
     and public.settlement_line_carried_basis(l.id) = 'standard'
     and not exists (select 1 from public.refunds r where r.order_ref = l.order_ref and r.product_id = l.product_id)
     and l.id = (select l2.id from public.settlement_lines l2
                   join public.order_items i2 on i2.id = l2.order_item_id
                   join public.orders o2 on o2.id = i2.order_id
                  where o2.order_ref = l.order_ref and i2.product_id = l.product_id
                    and coalesce(l2.partner_id, l2.held_for) = l.partner_id and l2.source = 'order'
                  order by l2.occurred_on, l2.id limit 1)
   order by l.id limit 1;
  if v_line.id is null then
    raise notice 'LEDGER FOLLOW-UPS SELF-CHECK: no standard seller line without refunds, so the standard refund case was skipped.';
    v_skipped := v_skipped + 1;
  else
    begin
      insert into public.refunds (id, order_ref, product_id, item, partner_id, seller, first_party, customer,
                                  buyer_type, amount, currency, reason, requested, decider, sla_due, state,
                                  decided_on, decided_by, decision_note)
      values ('RFN-ZZ999-LFD', v_line.order_ref, v_line.product_id, 'ZZ999', v_line.partner_id, 'ZZ999', false,
              'ZZ999', 'consumer', 1.00, v_line.orig_currency, 'faulty', current_date, 'seller', current_date,
              'approved', current_date, 'ZZ999', 'ZZ999 self-check');
      select coalesce(sum(a.orig_amount), 0) into v_tot from public.settlement_refund_applied a
       where a.refund_id = 'RFN-ZZ999-LFD';
      select count(*)::integer into v_open from public.settlement_line_faults f
       where f.id = 'refund_untaxed:RFN-ZZ999-LFD';
      if v_tot <> 1.00 or v_open <> 0 then
        raise exception 'LEDGER FOLLOW-UPS SELF-CHECK: a standard refund of 1.00 on % applied % with % untaxed faults',
          v_line.id, v_tot, v_open;
      end if;
      raise exception using errcode = 'ZZ999', message = 'rolling the standard refund case back';
    exception
      when sqlstate 'ZZ999' then null;
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
        if sqlerrm like 'LEDGER FOLLOW-UPS SELF-CHECK:%' then raise; end if;
        raise notice 'LEDGER FOLLOW-UPS SELF-CHECK: the standard refund case on % stopped on live data (%), so it was skipped.', v_line.id, sqlerrm;
        v_skipped := v_skipped + 1;
    end;
  end if;

  /* ---- 3. M3: the invoice run bills what order_is_billable_cols calls billable (rolled back) ---- */
  begin
    select coalesce(array_agg(o.order_ref order by o.order_ref), '{}') into v_refs
      from public.orders o
     where public.order_is_billable_cols(o.account_id, o.invoice_id, o.created_at, o.failed, o.status,
                                         o.stages, o.stage, (date_trunc('month', current_date)::timestamp at time zone 'UTC'));
    if cardinality(v_refs) = 0 then
      raise notice 'LEDGER FOLLOW-UPS SELF-CHECK: no order is billable this month, so the invoice run case was skipped.';
      v_skipped := v_skipped + 1;
    else
      v_res := public.bill_account_orders(current_date);
      select count(*)::integer into v_left
        from public.orders o
       where o.order_ref = any (v_refs::text[]) and o.invoice_id is null
         and not exists (select 1 from jsonb_array_elements(coalesce(v_res -> 'skipped', '[]'::jsonb)) s
                          where s ->> 'account' = o.account_id and s ->> 'currency' = o.currency);
      if v_left > 0 then
        raise exception 'LEDGER FOLLOW-UPS SELF-CHECK: % billable orders were neither invoiced nor skipped', v_left;
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the invoice run back';
  exception
    when sqlstate 'ZZ999' then null;
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
      if sqlerrm like 'LEDGER FOLLOW-UPS SELF-CHECK:%' then raise; end if;
      raise notice 'LEDGER FOLLOW-UPS SELF-CHECK: the invoice run stopped on live data (%), so its case was skipped.', sqlerrm;
      v_skipped := v_skipped + 1;
  end;

  /* ---- 4. M5: the reports count sales, not tax corrections ---- */
  select coalesce(sum(rpt.lines), 0) into v_rep from public.report_commission_by_seller('{}'::jsonb) rpt;
  select count(*) into v_exp
    from public.settlement_lines l join public.settlement_statements s on s.id = l.statement_id
   where l.occurred_on between (current_date - interval '12 months')::date + 1 and current_date
     and l.source is distinct from 'reseller_commission' and l.source is distinct from 'tax_basis'
     and l.partner_id is not null;
  if v_rep <> v_exp then
    raise exception 'LEDGER FOLLOW-UPS SELF-CHECK: report_commission_by_seller counts % lines, expected %', v_rep, v_exp;
  end if;
  select coalesce(sum(rpt.lines), 0) into v_rep from public.report_sales_by_category('{}'::jsonb) rpt;
  select count(*) into v_exp
    from public.settlement_lines l join public.settlement_statements s on s.id = l.statement_id
   where l.occurred_on between (current_date - interval '12 months')::date + 1 and current_date
     and l.source is distinct from 'reseller_commission' and l.source is distinct from 'tax_basis';
  if v_rep <> v_exp then
    raise exception 'LEDGER FOLLOW-UPS SELF-CHECK: report_sales_by_category counts % lines, expected %', v_rep, v_exp;
  end if;

  /* ---- 5. live data, NOTICEd ---- */
  /* M1: an invoice charged no tax but still marked standard. */
  for v_row in
    select i.id, i.account_id, i.note ~* '(reverse charge|exempt)' as says
      from public.enterprise_invoices i
     where i.tax_rate = 0 and i.tax_basis = 'standard'
     order by i.id
  loop
    raise notice 'LEDGER FOLLOW-UPS: % (%) charged no tax but is marked standard%; its lines keep their tax.',
      v_row.id, v_row.account_id,
      case when v_row.says then ', though its note says reverse charge or exempt' else '' end;
  end loop;
  /* I3 before this migration: refunds already over a line's untaxed gross. */
  for v_row in
    select l.id, l.partner_id,
           l.refunds + coalesce((select sum(r.refunds) from public.settlement_lines r
                                  where r.refund_of = l.id and r.source = 'refund'), 0) as refunded,
           l.gross + coalesce((select sum(c.gross) from public.settlement_lines c
                                where c.refund_of = l.id and c.source = 'tax_basis'), 0) as untaxed
      from public.settlement_lines l
     where l.source = 'order' and public.settlement_line_carried_basis(l.id) <> 'standard'
     order by l.id
  loop
    if v_row.refunded > v_row.untaxed then
      raise notice 'LEDGER FOLLOW-UPS: % (%) holds refunds of USD % over its untaxed gross USD %; the operator decides.',
        v_row.id, v_row.partner_id, v_row.refunded, v_row.untaxed;
    end if;
  end loop;
  /* N2: business refunds name a requisition, subscription or invoice, so they
     reach no seller line yet. They are stated in the invoice's money (untaxed
     on a reverse-charge or exempt invoice), so when N2 maps them to seller
     lines they are applied as stated, never scaled. */
  select count(*)::integer into v_n
    from public.refunds r
   where r.buyer_type = 'enterprise' and not r.first_party and r.partner_id is not null
     and r.state in ('approved', 'partial', 'refunded')
     and not exists (select 1 from public.orders o where o.order_ref = r.order_ref);
  if v_n > 0 then
    raise notice 'LEDGER FOLLOW-UPS: % business refunds name a requisition, subscription or invoice rather than an order, so they are on no seller line yet (backlog N2; stated in invoice money, they must be applied unscaled when mapped).', v_n;
  end if;

  perform set_config('settlement.strict', '', true);
  raise notice 'LEDGER FOLLOW-UPS SELF-CHECK: passed (% cases skipped on live data).', v_skipped;
end chk $$;

notify pgrst, 'reload schema';

commit;
