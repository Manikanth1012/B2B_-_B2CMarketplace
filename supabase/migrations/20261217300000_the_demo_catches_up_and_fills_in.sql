/*
 * The demo catches up and fills in: the demo data pass.
 *
 * Scope: docs/superpowers/backlog.md, "Persona data audit (2026-12-22,
 * read-only) and the demo data pass", approved 2026-12-22 with its "Scope
 * approved" and "Data pass also" lines. Applies after 20261217200000.
 *
 * What it does, by area (each area is one sub-block; see "How it runs"):
 *
 *   13. Test leftovers out: the redeem/reverse loops on LM-4001 (RDM-01) and
 *       LM-4104 (RDM-02), and the six stub shopper-IN orders of 5 and 7 Aug
 *       (no placed date, no vertical, stage 0), each with its dependants first.
 *   12. Pay on account: the stale overdue invoices on ENT-2011 to ENT-2014,
 *       and all but one on ENT-2007, are paid. Exactly one stays overdue on
 *       purpose (SmartBuild), so the pay-on-account hold still shows.
 *    1. The calendar: Dec rates; open refunds, disputes, listing queries and
 *       tickets moved so some are on track, some at risk, some breached;
 *       first responses and met tickets; one recent ticket per persona;
 *       sellers report the renewal cycles that fell due (Beacon to November
 *       only, so it is still on the chase list); orders through late Nov and
 *       Dec for every persona, some still to fulfil, placed the way the app
 *       places them (a shopper's through a payment, a business's through a
 *       requisition); recent notification log rows.
 *    4. Order parts: despatch and delivery dates, carrier and tracking,
 *       consistent with each part's state.
 *    2. Bills and statements: shopper bills Aug to Nov so every charge before
 *       December is billed; orphan settlement lines moved into the seller's
 *       next period (late_from kept); withholding certificates numbered;
 *       Beacon's paid statements get an approver. Statements themselves are
 *       not written here: the nightly settlement run raises Sep to Nov.
 *    3. E-invoicing: business invoices from September and the new shopper
 *       bills are cleared through clear_einvoice, under each market's regime.
 *    5. Beacon (PTR-1009), 6. Harbourpoint (ENT-2014), 7. the Kenyan shopper.
 *    8. Order risk: recent shopper orders scored with score_order.
 *    9. Regional onboarding requirements published from the templates;
 *       sellers, accounts and shoppers linked to the version for their market.
 *   10. Help: five held articles published, five retired (left held, tagged
 *       retired: they describe what the app does not do); operator FAQs.
 *   11. Reorder lists for SmartBuild and Meridian, saved by their own users.
 *   14. Nimbus: product units, and its device category on the device plan.
 *
 * How it runs. One transaction. Each area is its own sub-block: an error in
 * one rolls back that area only, is raised as a WARNING ("DATA PASS area n
 * FAILED") and is written to the audit row, and the other areas carry on. A
 * re-run is safe: inserts are keyed by stable ids, updates are guarded so a
 * second run changes nothing, and the deletes match only the leftovers.
 *
 * Real paths. Where the app goes through a function, so does this:
 * settle_payment_attempt (signed in as the shopper), place_requisition_order
 * and release_credit_hold, report_renewal (signed in as the seller),
 * raise_quote / send_quote / raise_sales, clear_einvoice, score_order,
 * create_requirement_draft / publish_requirement_version,
 * save_reorder_list, propose_category_plan / accept_category_plan. Signing in
 * is done the way the pay-on-account self-check does it
 * (request.jwt.claims), and cleared straight after. Triggers are never
 * disabled. Tagged personal columns are written, never read back from base
 * tables. No function is replaced.
 */

begin;

create temp table if not exists dp_log (
  area text, what text, n integer, at timestamptz default clock_timestamp()
) on commit drop;

/* ============================================ 13. test leftovers out === */

do $$
<<a13>>
declare
  v_stub   integer := 0;
  v_pa     integer := 0;
  v_sub    integer := 0;
  v_com    integer := 0;
  v_evt    integer := 0;
  v_unit   integer := 0;
  v_ord    integer := 0;
  v_l1     integer := 0;
  v_l2     integer := 0;
begin
  /* The six stub orders: Priya's (IN) test checkouts of 5 and 7 Aug that never
     got a placed date, a vertical or a stage. Nothing money-shaped beyond their
     own payment attempts refers to them (checked below). */
  create temp table dp_stub on commit drop as
  select o.id, o.order_ref, o.payment_ref
    from public.orders o
   where o.account_id is null
     and o.user_id = 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'
     and o.market = 'IN'
     and o.status = 'placed'
     and o.placed_date is null
     and o.vertical is null
     and coalesce(o.stage, 0) = 0
     and o.invoice_id is null
     and o.created_at >= timestamptz '2026-08-05 00:00:00+00'
     and o.created_at <  timestamptz '2026-08-08 00:00:00+00'
     and not exists (select 1 from public.refunds r where r.order_ref = o.order_ref)
     and not exists (select 1 from public.settlement_lines l where l.order_ref = o.order_ref)
     and not exists (select 1 from public.disputes d where d.order_ref = o.order_ref)
     and not exists (select 1 from public.order_risk r where r.order_id = o.id)
     and not exists (select 1 from public.number_resource n where n.order_ref = o.order_ref);
  select count(*) into v_stub from dp_stub;
  if v_stub <> 6 then
    raise notice 'DATA PASS 13: % stub shopper orders match (the audit found 6).', v_stub;
  end if;

  /* Their payment attempts, where no other order rides on the same payment. */
  delete from public.payment_attempts pa
   where pa.purpose = 'order'
     and pa.reference in (select s.payment_ref from dp_stub s where s.payment_ref is not null)
     and not exists (select 1 from public.orders o
                      where o.payment_ref = pa.reference
                        and o.id not in (select s.id from dp_stub s));
  get diagnostics v_pa = row_count;

  /* The cancelled subscriptions checkout wrote with them, never charged. */
  delete from public.subscriptions sb
   where sb.ref in (select s.order_ref from dp_stub s)
     and sb.user_id = 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'
     and sb.status = 'cancelled'
     and not exists (select 1 from public.subscription_charge c where c.subscription_id = sb.id);
  get diagnostics v_sub = row_count;

  /* What the network was asked to do for them (its events cascade). */
  delete from public.com_order c where c.order_ref in (select s.order_ref from dp_stub s);
  get diagnostics v_com = row_count;

  /* A handset held back for one of them goes back on the shelf. */
  delete from public.stock_unit_event e where e.order_ref in (select s.order_ref from dp_stub s);
  get diagnostics v_evt = row_count;
  update public.stock_unit u
     set state = 'in_stock', order_id = null, order_item_id = null, order_ref = null,
         customer = null, hold_reason = null
   where u.order_id in (select s.id from dp_stub s) and u.state = 'reserved';
  get diagnostics v_unit = row_count;

  /* The orders; their lines and parts go with them. */
  delete from public.orders o where o.id in (select s.id from dp_stub s);
  get diagnostics v_ord = row_count;

  /* The loops: a test redeemed and reversed the same option over and over.
     The redeem rows the app minted (LTX-26…, LTX-RDX-1101-26…) and the
     reversals that point at them. The seeded redemptions (LTX-70103,
     LTX-71900) and anything an invoice credit or wallet names stay. */
  create temp table dp_loop on commit drop as
  select l.id, l.member from public.loyalty_ledger l
   where ((l.member = 'LM-4001' and l.ref = 'RDM-01' and l.id like 'LTX-26%')
       or (l.member = 'LM-4104' and l.ref = 'RDM-02' and l.id like 'LTX-RDX-1101-26%'))
     and l.type = 'redeem'
     and not exists (select 1 from public.enterprise_redemptions x where x.ledger_ref = l.id)
     and not exists (select 1 from public.wallet_ledger w where w.ref = l.id);
  insert into dp_loop
  select r.id, r.member from public.loyalty_ledger r
   where r.type = 'reverse' and r.member in ('LM-4001', 'LM-4104')
     and r.ref in (select d.id from dp_loop d);

  delete from public.loyalty_ledger l
   where l.id in (select d.id from dp_loop d where d.member = 'LM-4001');
  get diagnostics v_l1 = row_count;
  delete from public.loyalty_ledger l
   where l.id in (select d.id from dp_loop d where d.member = 'LM-4104');
  get diagnostics v_l2 = row_count;

  raise notice 'DATA PASS 13 (deletes): % stub orders (with their lines and parts), % payment attempts, % cancelled subscriptions, % network orders, % stock events, % stock unit(s) back in stock; loyalty loop rows % on LM-4001 and % on LM-4104 (the audit counted 222 and 209).',
    v_ord, v_pa, v_sub, v_com, v_evt, v_unit, v_l1, v_l2;
  insert into dp_log (area, what, n) values
    ('13', 'stub shopper orders deleted', v_ord),
    ('13', 'their payment attempts deleted', v_pa),
    ('13', 'their cancelled subscriptions deleted', v_sub),
    ('13', 'their network orders deleted', v_com),
    ('13', 'their stock events deleted', v_evt),
    ('13', 'stock units released', v_unit),
    ('13', 'loyalty loop rows deleted on LM-4001', v_l1),
    ('13', 'loyalty loop rows deleted on LM-4104', v_l2);
exception when others then
  raise warning 'DATA PASS area 13 FAILED and was rolled back: % (%)', sqlerrm, sqlstate;
  insert into dp_log (area, what, n) values ('13', 'FAILED: ' || sqlerrm, -1);
end a13 $$;

/* ============================================= 12. pay on account === */

do $$
<<a12>>
declare
  v_keep text;
  v_n    integer := 0;
  v_left integer;
begin
  /* SmartBuild keeps exactly one overdue invoice on purpose: its most recent,
     smallest one, so the hold on its approvals still shows. */
  select i.id into v_keep
    from public.enterprise_invoices i
   where i.account_id = 'ENT-2007' and i.status = 'overdue'
   order by i.due desc, i.total, i.id
   limit 1;

  update public.enterprise_invoices i
     set status = 'paid',
         paid_on = least(current_date - 1, greatest(i.due + 5, current_date - 6))
   where i.status = 'overdue'
     and i.account_id in ('ENT-2007', 'ENT-2011', 'ENT-2012', 'ENT-2013', 'ENT-2014')
     and i.id is distinct from v_keep;
  get diagnostics v_n = row_count;

  select count(*) into v_left from public.enterprise_invoices i where i.status = 'overdue';
  raise notice 'DATA PASS 12 (pay on account): % overdue invoices paid; % kept overdue on purpose; % overdue in all.',
    v_n, coalesce(v_keep, 'none'), v_left;
  insert into dp_log (area, what, n) values
    ('12', 'overdue invoices paid', v_n),
    ('12', 'overdue invoices left (one on purpose: ' || coalesce(v_keep, 'none') || ')', v_left);
exception when others then
  raise warning 'DATA PASS area 12 FAILED and was rolled back: % (%)', sqlerrm, sqlstate;
  insert into dp_log (area, what, n) values ('12', 'FAILED: ' || sqlerrm, -1);
end a12 $$;
