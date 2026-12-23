/*
 * The demo catches up and fills in: the demo data pass.
 *
 * Scope: docs/superpowers/backlog.md, "Persona data audit (2026-12-22,
 * read-only) and the demo data pass", approved 2026-12-22 with its "Scope
 * approved" and "Data pass also" lines. Applies after 20261218100000 (spec 31, business units).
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
 *    9. Regional onboarding requirements published from the templates. Existing
 *       sellers, accounts and shoppers stay on the version they onboarded
 *       under (null: version 1 of default).
 *   10. Help: five held articles published, five retired (left held, tagged
 *       retired: they describe what the app does not do); operator FAQs.
 *   11. Reorder lists for SmartBuild and Meridian, saved by their own users.
 *   14. Nimbus: product units (its commission plans are not touched).
 *
 * How it runs. One transaction, all or nothing: any error in any area aborts
 * the whole pass with that error, so it can be fixed and applied again. A
 * re-run is safe: inserts are keyed by stable ids, updates are guarded so a
 * second run changes nothing (re-dated work is dated from a fixed day, 22 Dec
 * 2026, and only rows still dated before 1 Dec move), and the deletes match
 * only the leftovers, named.
 *
 * Real paths. Where the app goes through a function, so does this:
 * settle_payment_attempt (signed in as the shopper), place_requisition_order
 * and release_credit_hold, report_renewal (signed in as the seller),
 * raise_quote / send_quote / raise_sales, clear_einvoice, score_order,
 * create_requirement_draft / publish_requirement_version,
 * save_reorder_list, sso_link. Signing in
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
  v_refs   text[] := array['ORD-13013607-1', 'ORD-13013607-2', 'ORD-13093022-1', 'ORD-13093022-2',
                           'ORD-35771372', 'ORD-13327384'];
  v_any    integer := 0;
  v_stub   integer := 0;
  v_bad    text;
  v_op     uuid;
  v_pa     integer := 0;
  v_sub    integer := 0;
  v_com    integer := 0;
  v_evt    integer := 0;
  v_unit   integer := 0;
  v_ord    integer := 0;
  v_pairs  integer := 0;
  v_suite  integer := 0;
  v_l1     integer := 0;
  v_l2     integer := 0;
  v_b1     integer;
  v_b2     integer;
  v_a1     integer;
  v_a2     integer;
begin
  /* The six stub orders, by name: Priya's (IN) test checkouts of 5 and 7 Aug
     that never got a placed date, a vertical or a stage. They are the stubs
     the audit counted (it saw them without a placed date, vertical or stage;
     they do carry the test payment's reference). Each must still look exactly
     like that, or nothing is deleted. On a re-run none is left. */
  select count(*) into v_any from public.orders o where o.order_ref = any (v_refs);
  if v_any > 0 then
    create temp table dp_stub on commit drop as
    select o.id, o.order_ref, o.payment_ref
      from public.orders o
     where o.order_ref = any (v_refs)
       and o.account_id is null
       and o.user_id = 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'
       and o.market = 'IN'
       and o.status = 'placed'
       and o.placed_date is null
       and o.vertical is null
       and coalesce(o.stage, 0) = 0
       and o.invoice_id is null
       and o.created_at >= timestamptz '2026-08-05 00:00:00+00'
       and o.created_at <  timestamptz '2026-08-08 00:00:00+00';
    select count(*) into v_stub from dp_stub;
    if v_stub <> 6 then
      raise exception 'DATA PASS 13: % of the six stub orders are on file and % of them still look like stubs. Nothing was deleted.',
        v_any, v_stub;
    end if;

    /* Nothing unexpected attached: money that moved, points, a dispute, a
       number, a ticket, a refund, a settlement line, a risk check. */
    select string_agg(x.what, ', ') into v_bad from (
      select 'a payment that moved wallet money' as what
       where exists (select 1 from public.payment_attempts pa
                      where pa.reference in (select s.payment_ref from dp_stub s)
                        and (pa.ledger_id is not null or pa.wallet_id is not null or pa.purpose <> 'order'))
      union all select 'a payment shared with another order'
       where exists (select 1 from public.payment_attempts pa
                      join public.orders o on o.payment_ref = pa.reference
                     where pa.reference in (select s.payment_ref from dp_stub s)
                       and o.id not in (select s.id from dp_stub s))
      union all select 'a wallet movement'
       where exists (select 1 from public.wallet_ledger w
                      where w.ref in (select s.payment_ref from dp_stub s) or w.ref = any (v_refs))
      union all select 'loyalty points'
       where exists (select 1 from public.loyalty_ledger l where l.ref = any (v_refs))
      union all select 'a seller dispute'
       where exists (select 1 from public.disputes d where d.order_ref = any (v_refs))
      union all select 'a number'
       where exists (select 1 from public.number_resource n where n.order_ref = any (v_refs))
      union all select 'a support ticket'
       where exists (select 1 from public.support_tickets t where t.ref = any (v_refs))
      union all select 'a refund'
       where exists (select 1 from public.refunds r where r.order_ref = any (v_refs))
      union all select 'a settlement line'
       where exists (select 1 from public.settlement_lines l where l.order_ref = any (v_refs))
      union all select 'a risk check'
       where exists (select 1 from public.order_risk r where r.order_id in (select s.id from dp_stub s))
      union all select 'a charged subscription'
       where exists (select 1 from public.subscriptions sb join public.subscription_charge c on c.subscription_id = sb.id
                      where sb.ref = any (v_refs))
    ) x;
    if v_bad is not null then
      raise exception 'DATA PASS 13: the stub orders have % attached. Nothing was deleted.', v_bad;
    end if;

    /* Dependants first. The test card payments (taken by no wallet): two of
       them read 'succeeded' (a simulated card, no wallet or ledger movement,
       the order never got past stage 0); they go with their test order. */
    delete from public.payment_attempts pa
     where pa.purpose = 'order' and pa.ledger_id is null and pa.wallet_id is null
       and pa.reference in (select s.payment_ref from dp_stub s where s.payment_ref is not null);
    get diagnostics v_pa = row_count;

    /* The cancelled subscriptions checkout wrote with them, never charged. */
    delete from public.subscriptions sb
     where sb.ref = any (v_refs)
       and sb.user_id = 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'
       and sb.status = 'cancelled';
    get diagnostics v_sub = row_count;

    /* What the network was asked to do for them (its events cascade). */
    delete from public.com_order c where c.order_ref = any (v_refs);
    get diagnostics v_com = row_count;

    /* A handset held back for one of them goes back on the shelf, and its
       history says why rather than that it was received again. */
    delete from public.stock_unit_event e where e.order_ref = any (v_refs);
    get diagnostics v_evt = row_count;
    update public.stock_unit u
       set state = 'in_stock', order_id = null, order_item_id = null, order_ref = null,
           customer = null, hold_reason = null
     where u.order_id in (select s.id from dp_stub s) and u.state = 'reserved';
    get diagnostics v_unit = row_count;
    update public.stock_unit_event e
       set detail = 'Released from a test checkout that was removed (demo data pass); it never left the warehouse.'
     where e.to_state = 'in_stock' and e.at >= now() - interval '1 minute'
       and e.serial in (select u.serial from public.stock_unit u
                         where u.state = 'in_stock' and u.updated_at >= now() - interval '1 minute');

    /* The orders, as the marketplace: guard_order_delete checks its own list
       (payments, refunds, settlement, numbers, disputes, invoice, status)
       again. Their lines and parts go with them. */
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    if v_op is null then
      raise exception 'DATA PASS 13: no operator sign-in to delete the stub orders as.';
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    delete from public.orders o where o.id in (select s.id from dp_stub s);
    get diagnostics v_ord = row_count;
    perform set_config('request.jwt.claims', null, true);
  end if;

  /* The loops: the suite redeemed and reversed the same option over and
     over. Deleted: each app-minted redeem (LTX-26…, LTX-RDX-1101-26…) that a
     reversal points at, with that reversal; and on LM-4001 the unreversed
     redeems with the suite's exact signature (−100 points, its note, inside
     the loop's dates), which credited no wallet. Nothing else. */
  select coalesce(sum(l.points), 0) into v_b1 from public.loyalty_ledger l where l.member = 'LM-4001';
  select coalesce(sum(l.points), 0) into v_b2 from public.loyalty_ledger l where l.member = 'LM-4104';

  create temp table dp_loop on commit drop as
  select l.id, l.member, 'pair-redeem'::text as kind from public.loyalty_ledger l
   where ((l.member = 'LM-4001' and l.ref = 'RDM-01' and l.id like 'LTX-26%')
       or (l.member = 'LM-4104' and l.ref = 'RDM-02' and l.id like 'LTX-RDX-1101-26%'))
     and l.type = 'redeem'
     and exists (select 1 from public.loyalty_ledger r
                  where r.type = 'reverse' and r.member = l.member and r.ref = l.id)
     and not exists (select 1 from public.enterprise_redemptions x where x.ledger_ref = l.id);
  insert into dp_loop
  select r.id, r.member, 'pair-reverse' from public.loyalty_ledger r
   where r.type = 'reverse' and r.member in ('LM-4001', 'LM-4104')
     and r.ref in (select d.id from dp_loop d where d.kind = 'pair-redeem');
  insert into dp_loop
  select l.id, l.member, 'suite-redeem' from public.loyalty_ledger l
   where l.member = 'LM-4001' and l.ref = 'RDM-01' and l.type = 'redeem'
     and l.id like 'LTX-26%'
     and l.points = -100
     and l.note = 'Redeemed for wallet credit — ₹100'
     and to_date(l.when_date, 'DD Mon YYYY') between date '2026-08-03' and date '2026-11-12'
     and not exists (select 1 from public.loyalty_ledger r where r.type = 'reverse' and r.ref = l.id)
     and not exists (select 1 from public.enterprise_redemptions x where x.ledger_ref = l.id)
     and not exists (select 1 from public.wallet_ledger w where w.ref = l.id);
  select count(*) filter (where d.kind = 'pair-redeem'), count(*) filter (where d.kind = 'suite-redeem')
    into v_pairs, v_suite from dp_loop d;

  delete from public.loyalty_ledger l where l.id in (select d.id from dp_loop d where d.member = 'LM-4001');
  get diagnostics v_l1 = row_count;
  delete from public.loyalty_ledger l where l.id in (select d.id from dp_loop d where d.member = 'LM-4104');
  get diagnostics v_l2 = row_count;

  /* The balances move only by what the unreversed suite redeems took. */
  select coalesce(sum(l.points), 0) into v_a1 from public.loyalty_ledger l where l.member = 'LM-4001';
  select coalesce(sum(l.points), 0) into v_a2 from public.loyalty_ledger l where l.member = 'LM-4104';
  if v_a1 - v_b1 <> 100 * v_suite or v_a2 - v_b2 <> 0 then
    raise exception 'DATA PASS 13: the loop delete would move LM-4001 by % (expected %) and LM-4104 by % (expected 0).',
      v_a1 - v_b1, 100 * v_suite, v_a2 - v_b2;
  end if;

  /* What a member has redeemed, as apply_redemption computes it. */
  update public.loyalty_members m
     set lifetime_redeemed = x.redeemed
    from (select mm.id,
                 (select coalesce(-sum(l.points), 0) from public.loyalty_ledger l
                   where l.member = mm.id and l.type = 'redeem'
                     and not exists (select 1 from public.loyalty_ledger r
                                      where r.type = 'reverse' and r.ref = l.id)) as redeemed
            from public.loyalty_members mm where mm.id in ('LM-4001', 'LM-4104')) x
   where m.id = x.id and m.lifetime_redeemed is distinct from x.redeemed;

  raise notice 'DATA PASS 13 (deletes): % stub orders (%; with their lines and parts), % test payments, % cancelled subscriptions, % network orders, % stock events, % stock unit(s) back in stock (its new event says it was released, not received); loyalty: % rows on LM-4001 and % on LM-4104 (% reversed pairs, % unreversed suite redeems); the audit counted 222 and 209.',
    v_ord, array_to_string(v_refs, ', '), v_pa, v_sub, v_com, v_evt, v_unit, v_l1, v_l2, v_pairs, v_suite;
  insert into dp_log (area, what, n) values
    ('13', 'stub shopper orders deleted', v_ord),
    ('13', 'their test payments deleted', v_pa),
    ('13', 'their cancelled subscriptions deleted', v_sub),
    ('13', 'their network orders deleted', v_com),
    ('13', 'their stock events deleted', v_evt),
    ('13', 'stock units released', v_unit),
    ('13', 'loyalty loop rows deleted on LM-4001', v_l1),
    ('13', 'loyalty loop rows deleted on LM-4104', v_l2);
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

  if v_keep is null then
    raise exception 'DATA PASS 12: SmartBuild (ENT-2007) has no overdue invoice to keep on purpose, so the pay-on-account hold would not show.';
  end if;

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
end a12 $$;

/* ===================================================== 1. the calendar === */

/* 1a. December's rates (illustrative, as the seed's are), and open work moved
   so that, on 22 Dec 2026, some is on track, some at risk and some breached.
   Dates are offsets from that fixed day, never from today, and only rows
   whose deadline is still before 1 Dec move, so a re-run on any day moves
   nothing. */
do $$
<<a1a>>
declare
  v_fx  integer := 0;
  v_rf  integer := 0;
  v_ds  integer := 0;
  v_lq  integer := 0;
begin
  insert into public.fx_rates (id, base, quote, rate, as_of, source, pegged) values
    ('FX-USD-INR-20261201', 'USD', 'INR',  88.9500, date '2026-12-01', 'Marketplace treasury', false),
    ('FX-USD-AED-20261201', 'USD', 'AED',   3.6725, date '2026-12-01', 'Central bank peg',     true),
    ('FX-USD-KES-20261201', 'USD', 'KES', 129.2000, date '2026-12-01', 'Marketplace treasury', false)
  on conflict (id) do nothing;
  get diagnostics v_fx = row_count;

  /* Refunds: one in four on track (asked today), one at risk (due today), the
     rest breached; an escalated one is always breached, escalated the day
     after its deadline. Each keeps its own SLA length. */
  with o as (
    select r.id, r.state, greatest(coalesce(r.sla_due - r.requested, 2), 1) as gap,
           row_number() over (order by r.id) as rn
      from public.refunds r
     where r.decided_on is null and r.sla_due < date '2026-12-01')
  update public.refunds r
     set requested    = x.req,
         sla_due      = x.req + x.gap,
         escalated_on = case when r.state = 'escalated' then x.req + x.gap + 1 else r.escalated_on end
    from (select o.id, o.gap,
                 case when o.state = 'escalated' then date '2026-12-22' - o.gap - 3
                      when o.rn % 4 = 1 then date '2026-12-22'
                      when o.rn % 4 = 2 then date '2026-12-22' - o.gap
                      else date '2026-12-22' - o.gap - 2 - (o.rn % 3)::integer end as req
            from o) x
   where r.id = x.id;
  get diagnostics v_rf = row_count;

  /* Disputes on the desk (every kind): due in five days, due tomorrow, or
     three days past, in turn; each keeps the time it was given. */
  with o as (
    select d.id, greatest(coalesce(d.due_on - d.raised, 7), 2) as gap,
           row_number() over (order by d.id) as rn
      from public.disputes d
     where d.status not in ('resolved', 'rejected')
       and coalesce(d.due_on, d.raised, date '2026-01-01') < date '2026-12-01')
  update public.disputes d
     set due_on = x.due,
         raised = least(x.due - x.gap, date '2026-12-22')
    from (select o.id, o.gap,
                 case o.rn % 3 when 1 then date '2026-12-22' + 5
                               when 2 then date '2026-12-22' + 1
                               else date '2026-12-22' - 3 end as due
            from o) x
   where d.id = x.id;
  get diagnostics v_ds = row_count;

  /* Listing queries: an open one asked yesterday, an overdue one six days ago. */
  update public.listing_queries q
     set asked_on = case when q.status = 'overdue' then date '2026-12-22' - 6 else date '2026-12-22' - 1 end,
         due_on   = case when q.status = 'overdue' then date '2026-12-22' - 2 else date '2026-12-22' + 3 end
   where q.status in ('open', 'overdue') and q.due_on < date '2026-12-01';
  get diagnostics v_lq = row_count;

  raise notice 'DATA PASS 1a (open work): % December rates; % open refunds, % open disputes and % listing queries moved to on track, at risk or breached.',
    v_fx, v_rf, v_ds, v_lq;
  insert into dp_log (area, what, n) values
    ('1', 'December USD rates added', v_fx),
    ('1', 'open refunds re-dated', v_rf),
    ('1', 'open disputes re-dated', v_ds),
    ('1', 'open listing queries re-dated', v_lq);
end a1a $$;

/* 1b. Tickets. Open ones are re-opened against now so their SLA clocks read
   on track, at risk or breached in turn (the refresh trigger recomputes each
   clock); a ticket somebody is working gets its first response; a resolved
   ticket with no resolution time is resolved within its target (met); and
   each persona gets one recent ticket. */
do $$
<<a1b>>
declare
  v_mv  integer := 0;
  v_fr  integer := 0;
  v_met integer := 0;
  v_new integer := 0;
begin
  with o as (
    select t.id, s.resolve_mins, s.respond_mins, t.status,
           (t.waiting_on_customer and t.waiting_since is not null) as waiting,
           row_number() over (order by t.id) as rn
      from public.support_tickets t
      join public.support_sla s on s.priority = t.priority
     where t.status in ('new', 'open', 'waiting', 'escalated')
       and t.opened_at < timestamptz '2026-12-01 00:00:00+00'),
  x as (
    select o.*, timestamptz '2026-12-22 12:00:00+00' - make_interval(mins => (o.resolve_mins *
             case o.rn % 3 when 1 then 0.20 when 2 then 0.85 else 1.80 end)::integer) as opened
      from o)
  update public.support_tickets t
     set opened_at = x.opened,
         waiting_since = case when x.waiting
                              then x.opened + make_interval(mins => (x.resolve_mins * 0.15)::integer)
                              else t.waiting_since end,
         first_response_mins = case when t.first_response_mins is null and x.status <> 'new'
                                    then greatest(5, (x.respond_mins * 0.6)::integer)
                                    else t.first_response_mins end
    from x
   where t.id = x.id;
  get diagnostics v_mv = row_count;

  select count(*) into v_fr from public.support_tickets t
   where t.status in ('open', 'waiting', 'escalated') and t.first_response_mins is not null;

  /* Resolved with no time on record: it was resolved within its target. */
  update public.support_tickets t
     set resolved_at = t.opened_at + make_interval(mins => (s.resolve_mins * 0.4)::integer)
    from public.support_sla s
   where s.priority = t.priority and t.status in ('resolved', 'closed')
     and t.resolved_at is null and t.opened_at is not null;
  get diagnostics v_met = row_count;

  /* One recent ticket per persona. */
  insert into public.support_tickets
    (id, subject, category, priority, status, opened_by, org, owner, opened_at, sla_mins,
     breached, escalated, waiting_on_customer, messages, sort_order,
     persona, account_id, partner_id, user_id, raised_by_member, ref, channel, first_response_mins)
  select v.id, v.subject, v.category, v.priority, v.status, v.opened_by, v.org, v.owner,
         now() - make_interval(mins => v.ago), s.resolve_mins,
         false, false, false, '[]'::jsonb, 0,
         v.persona, v.account_id, v.partner_id, v.user_id, v.member, v.ref, v.channel, v.fr
    from (values
      ('SUP-DP-C-IN', 'Charger order shows delivered but one is missing', 'delivery', 'P3', 'open',
       'Priya Raman', 'Consumer · India', 'Support desk', 'consumer', null, null,
       'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'::uuid, null, null, 'Self-care portal', 95, 35),
      ('SUP-DP-C-KE', 'Charged twice for Beacon IoT Care in November', 'billing', 'P2', 'new',
       'Wanjiru Kamau', 'Consumer · Kenya', null, 'consumer', null, null,
       '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13'::uuid, null, 'SUB-KE-770920', 'Self-care portal', 40, null),
      ('SUP-DP-P-IN', 'Despatch callback rejected for two December orders', 'provisioning', 'P3', 'open',
       'Nimbus Sensors', 'Seller · Nimbus Sensors', 'Partner desk', 'partner', null, 'PTR-1004',
       null::uuid, null, null, 'Seller console', 300, 120),
      ('SUP-DP-P-KE', 'When will our fourth-quarter statement be raised?', 'billing', 'P4', 'open',
       'Beacon Reseller Co', 'Seller · Beacon Reseller Co', 'Partner desk', 'partner', null, 'PTR-1009',
       null::uuid, null, 'ss-1009-202607', 'Seller console', 600, 240),
      ('SUP-DP-B-IN', 'Requisition held on credit after the invoice was paid', 'billing', 'P2', 'open',
       'SmartBuild Ltd', 'Enterprise · SmartBuild Ltd', 'Enterprise desk', 'enterprise', 'ENT-2007', null,
       null::uuid, 'EU-2007-01', null, 'Enterprise portal', 150, 45),
      ('SUP-DP-B-KE', 'eTIMS numbers missing on the November invoice copy', 'billing', 'P3', 'open',
       'Harbourpoint Retail', 'Enterprise · Harbourpoint Retail', 'Enterprise desk', 'enterprise', 'ENT-2014', null,
       null::uuid, 'EU-2014-01', null, 'Enterprise portal', 1200, 200)
    ) as v(id, subject, category, priority, status, opened_by, org, owner, persona, account_id, partner_id,
           user_id, member, ref, channel, ago, fr)
    join public.support_sla s on s.priority = v.priority
   where not exists (select 1 from public.support_tickets t where t.id = v.id)
  on conflict (id) do nothing;
  get diagnostics v_new = row_count;

  raise notice 'DATA PASS 1b (tickets): % open tickets re-dated; % open tickets now carry a first response; % resolved tickets given a resolution time (met); % new recent tickets.',
    v_mv, v_fr, v_met, v_new;
  insert into dp_log (area, what, n) values
    ('1', 'open tickets re-dated', v_mv),
    ('1', 'open tickets with a first response', v_fr),
    ('1', 'resolved tickets given a resolution time', v_met),
    ('1', 'recent tickets, one per persona', v_new);
end a1b $$;

/* 1c. Renewals a seller owns: each seller reports the cycles that fell due,
   through report_renewal, signed in as that seller (or the marketplace on
   their behalf when they have no sign-in). Beacon reports November and not
   December, so it is still on the chase list. */
do $$
<<a1c>>
declare
  v_s      record;
  v_uid    uuid;
  v_op     uuid;
  v_due    date;
  v_k      integer;
  v_n      integer := 0;
  v_beacon integer := 0;
begin
  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;

  for v_s in
    select s.id, s.ref, p.partner_id as vendor
      from public.subscriptions s
      join public.products p on p.id = s.product_id
     where s.status = 'active' and s.auto_renew and p.partner_id is not null and s.ref is not null
       and s.next_renewal is not null and s.next_renewal <= current_date
       and (s.ends_at is null or s.ends_at > s.next_renewal)
     order by s.ref
  loop
    v_uid := null;
    select pr.id into v_uid from public.profiles pr
     where pr.persona = 'partner' and pr.partner_id = v_s.vendor order by pr.id limit 1;
    v_uid := coalesce(v_uid, v_op);
    if v_uid is null then
      raise notice 'DATA PASS 1c: nobody to report % for (no seller or operator sign-in).', v_s.ref;
      continue;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_k := 0;
    loop
      select s.next_renewal into v_due from public.subscriptions s where s.id = v_s.id;
      exit when v_due is null or v_due > current_date;
      exit when v_s.vendor = 'PTR-1009' and v_due >= date '2026-12-01';
      /* A subscription that ends before this cycle does not renew. */
      exit when exists (select 1 from public.subscriptions s2
                         where s2.id = v_s.id and s2.ends_at is not null and s2.ends_at <= v_due);
      v_k := v_k + 1;
      exit when v_k > 24;
      perform public.report_renewal(v_s.ref, v_due,
        format('%s-%s', upper(left(regexp_replace(v_s.vendor, '[^0-9]', '', 'g'), 4)),
               to_char(v_due, 'YYMMDD') || right(regexp_replace(v_s.ref, '[^0-9]', '', 'g'), 4)),
        null);
      v_n := v_n + 1;
      if v_s.vendor = 'PTR-1009' then v_beacon := v_beacon + 1; end if;
    end loop;
    perform set_config('request.jwt.claims', null, true);
  end loop;

  raise notice 'DATA PASS 1c (renewals): % cycles reported by their sellers, % of them Beacon''s November cycle.', v_n, v_beacon;
  insert into dp_log (area, what, n) values
    ('1', 'seller-renewed cycles reported', v_n),
    ('1', 'Beacon November cycles reported', v_beacon);
end a1c $$;

/* 1d. Shopper orders, late November to today, placed the way checkout places
   them: the order waits for its payment, the payment attempt is settled by
   the provider's callback (settle_payment_attempt, signed in as the shopper),
   which places the order and scores it for risk; then the seller moves its
   part along, which restates the order and, on delivery, writes the
   settlement lines. Otieno's last order (two flagship phones and an eSIM on
   carrier billing, to an address none of his orders went to) scores high
   enough to be held, as the check holds one. Ids: ORD-D2612-Snn, PA-D2612-Snn,
   PAY-D2612-Snn. */
create temp table if not exists dp_shop (
  ref text primary key, uid uuid, buyer text, email text, market text, cur text, method text,
  days_ago integer, lines text, target text, addr jsonb
) on commit drop;
insert into dp_shop values
  ('ORD-D2612-S01', 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e', 'Priya Raman', 'priya.raman@example.com', 'IN', 'INR', 'upi',
   26, 'SKU-4008:2', 'delivered', '{"city":"Chennai","address":"12 Besant Avenue, Adyar","country":"India"}'),
  ('ORD-D2612-S02', 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e', 'Priya Raman', 'priya.raman@example.com', 'IN', 'INR', 'card',
   13, 'SKU-5005:1', 'delivered', '{"city":"Chennai","address":"12 Besant Avenue, Adyar","country":"India"}'),
  ('ORD-D2612-S03', 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e', 'Priya Raman', 'priya.raman@example.com', 'IN', 'INR', 'upi',
   2, 'SKU-4004:1', 'placed', '{"city":"Chennai","address":"12 Besant Avenue, Adyar","country":"India"}'),
  ('ORD-D2612-S04', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13', 'Wanjiru Kamau', 'wanjiru.kamau@example.com', 'KE', 'KES', 'mobile_money',
   24, 'SKU-4003:1', 'delivered', '{"city":"Nairobi","address":"Riara Road, Kilimani — Apartment 4B","country":"Kenya"}'),
  ('ORD-D2612-S05', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13', 'Wanjiru Kamau', 'wanjiru.kamau@example.com', 'KE', 'KES', 'card',
   6, 'SKU-4008:1', 'in transit', '{"city":"Nairobi","address":"Riara Road, Kilimani — Apartment 4B","country":"Kenya"}'),
  ('ORD-D2612-S06', 'e5b3c7a1-9d42-4f68-b015-7c3e9a2b4d81', 'Otieno Odhiambo', 'otieno.odhiambo@example.com', 'KE', 'USD', 'carrier_billing',
   1, 'SKU-4001:2,SKU-2003:1', 'held', '{"city":"Nairobi","address":"Westlands, Waiyaki Way — Office 12","country":"Kenya"}')
on conflict (ref) do nothing;

do $$
<<a1d>>
declare
  s        record;
  v_oid    uuid;
  v_at     timestamptz;
  v_rate   numeric;
  v_amt    numeric;
  v_pa     text;
  v_pay    text;
  v_prov   text;
  v_lines  integer;
  v_priced integer;
  v_seller text;
  v_res    jsonb;
  v_placed integer := 0;
  v_held   integer := 0;
begin
  create temp table if not exists dp_shop_line (
    ref text, n integer, product_id text, qty integer, name text, seller text, partner_id text,
    fulfil text, vertical text, price numeric
  ) on commit drop;
  truncate dp_shop_line;

  for s in select * from dp_shop order by ref loop
    begin
      v_oid := md5(s.ref)::uuid;
      v_pa  := replace(s.ref, 'ORD-', 'PA-');
      v_pay := replace(s.ref, 'ORD-', 'PAY-');
      if exists (select 1 from public.orders o where o.id = v_oid) then
        continue;
      end if;
      if not exists (select 1 from auth.users u where u.id = s.uid) then
        raise notice 'DATA PASS 1d: shopper for % is not on this database; skipped.', s.ref;
        continue;
      end if;

      insert into dp_shop_line
      select s.ref, x.n::integer, p.id, split_part(x.l, ':', 2)::integer, p.name,
             coalesce(p.seller, 'Aventa Telecom'), p.partner_id, p.fulfil, p.category_id, pp.price
        from unnest(string_to_array(s.lines, ',')) with ordinality as x(l, n)
        join public.products p on p.id = split_part(x.l, ':', 1)
        join public.product_prices pp on pp.product_id = p.id and pp.currency = s.cur;
      select count(*) into v_priced from dp_shop_line l where l.ref = s.ref;
      v_lines := array_length(string_to_array(s.lines, ','), 1);
      if v_priced <> v_lines then
        raise notice 'DATA PASS 1d: % names a product with no % price; skipped.', s.ref, s.cur;
        continue;
      end if;

      select mk.tax_rate into v_rate from public.markets mk where mk.code = s.market;
      select sum(round(l.price * l.qty, 2)) into v_amt from dp_shop_line l where l.ref = s.ref;
      select case when count(distinct l.seller) = 1 then min(l.seller) end into v_seller
        from dp_shop_line l where l.ref = s.ref;
      select pm.provider into v_prov from public.payment_method_markets pm
       where pm.method_id = s.method and pm.market_code = s.market limit 1;
      v_at := ((current_date - s.days_ago) + time '10:20') at time zone 'UTC';

      insert into public.payment_attempts
        (id, reference, user_id, purpose, amount, currency, method_id, market_code, provider,
         state, started_at, order_ref)
      values (v_pa, v_pay, s.uid, 'order', v_amt, s.cur, s.method, s.market, v_prov,
              'initiated', v_at, s.ref)
      on conflict (id) do nothing;

      insert into public.orders
        (id, order_ref, status, total, subtotal, tax, discount, payment_method, buyer_name, buyer_email,
         shipping_address, created_at, placed_date, seller, vertical, failed, stage, stages, user_id,
         currency, market, tax_rate, payment_ref)
      values
        (v_oid, s.ref, 'awaiting_payment', v_amt, round(v_amt / (1 + v_rate / 100), 2),
         v_amt - round(v_amt / (1 + v_rate / 100), 2), 0, s.method, s.buyer, s.email,
         s.addr, v_at, to_char(v_at at time zone 'UTC', 'DD Mon YYYY'), v_seller,
         (select l.vertical from dp_shop_line l where l.ref = s.ref order by l.price * l.qty desc limit 1),
         false, 0, array['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered'], s.uid,
         s.cur, s.market, v_rate, v_pay)
      on conflict (id) do nothing;

      insert into public.order_part (id, order_id, seller, partner_id, kind, state, sort_order)
      select format('%s-%s', s.ref, x.k), v_oid, x.seller, x.partner_id, x.fulfil, 'placed', x.k
        from (select l.seller, l.fulfil, max(l.partner_id) as partner_id,
                     (dense_rank() over (order by l.seller, l.fulfil))::integer as k
                from dp_shop_line l where l.ref = s.ref group by l.seller, l.fulfil) x
      on conflict (order_id, seller, kind) do nothing;

      insert into public.order_items
        (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id, part_id)
      select md5(s.ref || '-' || l.n)::uuid, v_oid, l.product_id, l.name, l.price, l.qty, l.fulfil, 'placed', s.uid,
             (select pt.id from public.order_part pt
               where pt.order_id = v_oid and pt.seller = l.seller and pt.kind = l.fulfil)
        from dp_shop_line l where l.ref = s.ref
      on conflict (id) do nothing;

      /* With nobody signed in, the parts trigger restates the order from its
         parts ('placed'); checkout's order is still waiting to be paid until
         the provider calls back, so it is put back to waiting. */
      update public.orders o set status = 'awaiting_payment'
       where o.id = v_oid and o.status is distinct from 'awaiting_payment';

      /* The provider calls back. Signed in as the shopper, as the callback is. */
      perform set_config('request.jwt.claims', json_build_object('sub', s.uid, 'role', 'authenticated')::text, true);
      v_res := public.settle_payment_attempt(v_pa, 'succeeded',
                 case s.method when 'upi' then 'UPI · ok' when 'card' then 'Card ending 4419'
                               when 'mobile_money' then 'M-Pesa' else 'Billed to the mobile account' end,
                 upper(left(coalesce(v_prov, 'GATE'), 4)) || '-' || upper(substr(md5(v_pa), 1, 6)));
      perform set_config('request.jwt.claims', null, true);

      /* When it actually happened. */
      update public.payment_attempts pa set decided_at = pa.started_at + interval '45 seconds'
       where pa.id = v_pa and pa.decided_at > pa.started_at + interval '1 hour';
      update public.order_risk r set scored_at = v_at + interval '1 minute'
       where r.order_id = v_oid and r.scored_at > v_at + interval '1 hour';
      update public.orders o set stage = 1 where o.id = v_oid and o.status = 'placed' and coalesce(o.stage, 0) = 0;
      update public.com_event e set occurred_at = v_at + interval '1 minute'
       where e.com_order in (select c.id from public.com_order c where c.order_ref = s.ref)
         and e.occurred_at > v_at + interval '1 hour';
      update public.com_order c set created_at = v_at, next_attempt_at = v_at + interval '1 minute'
       where c.order_ref = s.ref and c.created_at > v_at + interval '1 hour';

      if coalesce(v_res ->> 'state', '') = 'succeeded' then v_placed := v_placed + 1; end if;
      if jsonb_array_length(coalesce(v_res -> 'held', '[]'::jsonb)) > 0 then v_held := v_held + 1; end if;
    end;
  end loop;

  raise notice 'DATA PASS 1d (shopper orders): % paid and placed, % of them held by the risk check.', v_placed, v_held;
  insert into dp_log (area, what, n) values
    ('1', 'shopper orders paid and placed', v_placed),
    ('1', 'shopper orders held by the risk check', v_held);
end a1d $$;

/* 1e. Business orders, placed the way the app places them: a requisition is
   raised, approved (the credit guard decides whether it is held), and
   ordered with place_requisition_order, or, where it was held on credit,
   released by finance with release_credit_hold, which orders it. The order
   is dated when it was approved. Ids: REQ-D2612-nn, lines RL-D2612-nn-k. */
create temp table if not exists dp_biz (
  req text primary key, account_id text, raised_by text, decided_by text, days_ago integer,
  title text, vertical text, cost_centre text, lines text, target text
) on commit drop;
insert into dp_biz values
  ('REQ-D2612-01', 'ENT-2007', 'EU-2007-04', 'EU-2007-01', 27, 'Kestrel K7 handsets for the new store staff', 'device', 'CC-RETAIL', 'SKU-4003:6', 'delivered'),
  ('REQ-D2612-02', 'ENT-2007', 'EU-2007-05', 'EU-2007-01', 12, 'Trackers for the Pune site equipment', 'iot', 'CC-4100', 'SKU-5005:12', 'in transit'),
  ('REQ-D2612-03', 'ENT-2007', 'EU-2007-05', 'EU-2007-01', 3, 'Cold-chain sensors for the new chiller room', 'iot', 'CC-4100', 'SKU-5003:10', 'placed'),
  ('REQ-D2612-04', 'ENT-2014', 'EU-2014-01', 'EU-2014-01', 25, 'Kestrel K9 Lite for the area managers', 'device', 'CC-2014-RET', 'SKU-4002:5', 'delivered'),
  ('REQ-D2612-05', 'ENT-2014', 'EU-2014-01', 'EU-2014-01', 9, 'Voice bundle for the new Mombasa store', 'iot', 'CC-2014-RET', 'SKU-7009:1', 'placed'),
  ('REQ-D2612-06', 'ENT-2014', 'EU-2014-01', 'EU-2014-01', 4, 'Twenty more managed SIMs for the delivery vans', 'iot', 'CC-2014-LOG', 'SKU-7010:20', 'placed'),
  ('REQ-D2612-07', 'ENT-2012', 'EU-2012-01', 'EU-2012-01', 20, 'Cold-chain sensors for the Al Quoz store', 'iot', 'CC-2012-COLD', 'SKU-5003:15', 'delivered'),
  ('REQ-D2612-08', 'ENT-2011', 'EU-2011-01', 'EU-2011-01', 18, 'Kestrel Tab 11 for the field auditors', 'device', null, 'SKU-4006:4', 'delivered'),
  ('REQ-D2612-09', 'ENT-2013', 'EU-2013-01', 'EU-2013-01', 7, 'LTE gateways for the show flats', 'iot', null, 'SKU-5007:2', 'placed')
on conflict (req) do nothing;

do $$
<<a1e>>
declare
  r        record;
  a        record;
  v_op     uuid;
  v_cur    text;
  v_amt    numeric;
  v_n      integer;
  v_hold   boolean;
  v_ref    text;
  v_res    jsonb;
  v_oid    uuid;
  v_at     timestamptz;
  v_c      record;
  v_new    integer := 0;
  v_rel    integer := 0;
  v_ord    integer := 0;
  v_com    integer := 0;
begin
  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;

  for r in select * from dp_biz order by req loop
    begin
      select ea.id, ea.currency, ea.market into a from public.enterprise_accounts ea where ea.id = r.account_id;
      if a.id is null then
        raise notice 'DATA PASS 1e: no account % for %; skipped.', r.account_id, r.req;
        continue;
      end if;
      v_cur := a.currency;
      v_at := ((current_date - r.days_ago) + time '09:30') at time zone 'UTC';

      if not exists (select 1 from public.enterprise_requisitions q where q.id = r.req) then
        create temp table if not exists dp_biz_line (
          req text, n integer, product_id text, name text, seller text, partner_id text, qty integer, price numeric
        ) on commit drop;
        delete from dp_biz_line where req = r.req;
        insert into dp_biz_line
        select r.req, x.n::integer, p.id, p.name, p.seller, p.partner_id, split_part(x.l, ':', 2)::integer, pp.price
          from unnest(string_to_array(r.lines, ',')) with ordinality as x(l, n)
          join public.products p on p.id = split_part(x.l, ':', 1)
          join public.product_prices pp on pp.product_id = p.id and pp.currency = v_cur;
        select count(*) into v_n from dp_biz_line l where l.req = r.req;
        if v_n <> array_length(string_to_array(r.lines, ','), 1) then
          raise notice 'DATA PASS 1e: % names a product with no % price; skipped.', r.req, v_cur;
          continue;
        end if;
        select sum(round(l.price * l.qty, 2)) into v_amt from dp_biz_line l where l.req = r.req;

        insert into public.enterprise_requisitions
          (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre, amount, model, reason,
           need, policy_note, state, po_ref, sort_order, currency, quantity, credit_hold)
        values
          (r.req, r.account_id, r.raised_by, (v_at at time zone 'UTC')::date - 1,
           to_char((v_at at time zone 'UTC')::date - 1, 'DD Mon'), r.title, r.vertical, r.cost_centre, v_amt,
           'oneoff', 'Raised for ' || to_char(v_at at time zone 'UTC', 'Mon YYYY') || '.',
           'none', 'Within the account''s buying rules', 'pending',
           'PO-' || replace(r.account_id, 'ENT-', '') || '-' || replace(r.req, 'REQ-', ''), 900, v_cur, 1, false);

        insert into public.enterprise_requisition_lines
          (id, requisition_id, product_id, name, seller, partner_id, quantity, unit_price, line_total, sort_order)
        select format('RL-%s-%s', replace(r.req, 'REQ-', ''), l.n), r.req, l.product_id, l.name, l.seller,
               l.partner_id, l.qty, l.price, round(l.price * l.qty, 2), l.n
          from dp_biz_line l where l.req = r.req;

        /* The approval. The credit guard decides here whether it is held. */
        update public.enterprise_requisitions q
           set state = 'approved', decided_by = r.decided_by, decided_on = (v_at at time zone 'UTC')::date,
               decision_note = 'Approved.'
         where q.id = r.req and q.state = 'pending';
        v_new := v_new + 1;
      end if;

      v_ref := null;
      select o.order_ref into v_ref from public.orders o where o.requisition_id = r.req limit 1;
      if v_ref is null then
        select coalesce(q.credit_hold, false) into v_hold from public.enterprise_requisitions q where q.id = r.req;
        if v_hold then
          /* Finance releases it, which orders it. */
          perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
          v_res := public.release_credit_hold(r.req, 'Finance',
                     'Released: the overdue invoice is arranged and this order is within the agreed plan.');
          perform set_config('request.jwt.claims', null, true);
          v_rel := v_rel + 1;
        else
          /* Spec 31: placed as the marketplace (or the schedule), which may
             place any account's approved order. */
          if not public.is_scheduler() and v_op is not null then
            perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
          end if;
          v_ref := public.place_requisition_order(r.req);
          perform set_config('request.jwt.claims', null, true);
        end if;
        select o.order_ref into v_ref from public.orders o where o.requisition_id = r.req limit 1;
        if v_ref is not null then v_ord := v_ord + 1; end if;
      end if;
      if v_ref is null then
        raise notice 'DATA PASS 1e: % was approved but not ordered.', r.req;
        continue;
      end if;

      select o.id into v_oid from public.orders o where o.order_ref = v_ref;
      update public.orders o
         set created_at = v_at, placed_date = to_char(v_at at time zone 'UTC', 'DD Mon YYYY')
       where o.id = v_oid and o.created_at > v_at + interval '1 day';

      /* One part per seller and way of fulfilling, as every order is split. */
      insert into public.order_part (id, order_id, seller, partner_id, kind, state, sort_order)
      select format('%s-%s', v_ref, x.k), v_oid, x.seller, x.partner_id, x.fulfil, 'placed', x.k
        from (select coalesce(p.seller, 'Aventa Telecom') as seller, i.fulfil, max(p.partner_id) as partner_id,
                     (dense_rank() over (order by coalesce(p.seller, 'Aventa Telecom'), i.fulfil))::integer as k
                from public.order_items i join public.products p on p.id = i.product_id
               where i.order_id = v_oid
               group by coalesce(p.seller, 'Aventa Telecom'), i.fulfil) x
      on conflict (order_id, seller, kind) do nothing;
      update public.order_items i
         set part_id = pt.id
        from public.products p, public.order_part pt
       where i.order_id = v_oid and i.part_id is null and p.id = i.product_id
         and pt.order_id = v_oid and pt.seller = coalesce(p.seller, 'Aventa Telecom') and pt.kind = i.fulfil;

      /* Anything the network has to switch on is sent to the order manager,
         dated with the order. */
      update public.com_event e set occurred_at = v_at + interval '1 minute'
       where e.com_order in (select c.id from public.com_order c where c.order_ref = v_ref)
         and e.occurred_at > v_at + interval '1 hour';
      update public.com_order c set created_at = v_at, next_attempt_at = v_at + interval '1 minute'
       where c.order_ref = v_ref and c.created_at > v_at + interval '1 hour';
      for v_c in select c.id from public.com_order c where c.order_ref = v_ref and c.state = 'queued' order by c.id loop
        perform public.com_send(v_c.id, v_at + interval '2 hours');
        v_com := v_com + 1;
      end loop;
    end;
  end loop;

  raise notice 'DATA PASS 1e (business orders): % requisitions raised and approved, % released from a credit hold by finance, % ordered, % sent to the order manager.',
    v_new, v_rel, v_ord, v_com;
  insert into dp_log (area, what, n) values
    ('1', 'business requisitions raised and approved', v_new),
    ('1', 'of them released from a credit hold', v_rel),
    ('1', 'business orders placed', v_ord),
    ('1', 'network orders sent to the order manager', v_com);
end a1e $$;

/* 1f. The seller moves each part along: despatched, then delivered, with the
   carrier and the tracking reference. The part's state restates the order;
   delivery writes the settlement lines (spec 15). */
do $$
<<a1f>>
declare
  t        record;
  v_oid    uuid;
  v_day    date;
  v_carrier text;
  v_n      integer := 0;
  v_d      integer := 0;
begin
  for t in
    select x.ref, x.target, x.days_ago, x.market
      from (select s.ref, s.target, s.days_ago, s.market from dp_shop s
            union all
            select o.order_ref, b.target, b.days_ago, a.market
              from dp_biz b
              join public.orders o on o.requisition_id = b.req
              join public.enterprise_accounts a on a.id = b.account_id) x
     where x.target in ('delivered', 'in transit')
     order by x.ref
  loop
    select o.id into v_oid from public.orders o where o.order_ref = t.ref and o.status not in ('held', 'cancelled', 'awaiting_payment');
    continue when v_oid is null;
    v_day := current_date - t.days_ago;
    v_carrier := case t.market when 'IN' then 'BlueDart' when 'KE' then 'G4S Courier' else 'Aramex' end;

    update public.order_part pt
       set state = 'in transit', carrier = v_carrier,
           tracking_ref = case t.market when 'IN' then 'BD' when 'KE' then 'G4S' else 'ARX' end
                          || lpad((abs(hashtext(pt.id)) % 1000000000)::text, 9, '0'),
           despatched_on = least(v_day + 1, current_date)
     where pt.order_id = v_oid and pt.kind = 'shipped' and pt.state in ('placed', 'packed');
    get diagnostics v_d = row_count;
    v_n := v_n + v_d;
    update public.orders o set stage = 3
     where o.id = v_oid and coalesce(o.stage, 0) < 3
       and exists (select 1 from public.order_part pt
                    where pt.order_id = v_oid and pt.kind = 'shipped' and pt.state in ('in transit', 'delivered'));

    if t.target = 'delivered' then
      update public.order_part pt
         set state = 'delivered', delivered_on = least(v_day + 3, current_date)
       where pt.order_id = v_oid and pt.kind = 'shipped' and pt.state = 'in transit';
      update public.order_items i set status = 'delivered'
        from public.order_part pt
       where i.order_id = v_oid and i.part_id = pt.id and pt.kind = 'shipped' and pt.state = 'delivered'
         and i.status <> 'delivered';
      update public.orders o set stage = 4
       where o.id = v_oid and o.status = 'delivered' and coalesce(o.stage, 0) < 4;
    end if;
  end loop;

  raise notice 'DATA PASS 1f (fulfilment): % new parts despatched (and delivered where they were due).', v_n;
  insert into dp_log (area, what, n) values ('1', 'new order parts despatched', v_n);
end a1f $$;


/* ====================================================== 4. order parts === */

/* Every part that went anywhere says when, and a parcel says how: despatched
   the day after the order and delivered two days later (never after today);
   an activation is dated the day it came up. Only parts whose order already
   reads what its parts say are touched, so the restate this fires changes no
   order (a held or cancelled order is left exactly as it is). */
do $$
<<a4>>
declare
  v_ship integer := 0;
  v_act  integer := 0;
  v_left integer := 0;
begin
  update public.order_part pt
     set despatched_on = coalesce(pt.despatched_on,
                                  least(o.created_at::date + 1, current_date, coalesce(pt.delivered_on, current_date))),
         delivered_on  = case when pt.state in ('delivered', 'refunded')
                              then coalesce(pt.delivered_on,
                                            greatest(least(o.created_at::date + 3, current_date),
                                                     coalesce(pt.despatched_on, least(o.created_at::date + 1, current_date))))
                              else pt.delivered_on end,
         carrier       = coalesce(pt.carrier,
                           case o.market when 'IN' then 'BlueDart' when 'KE' then 'G4S Courier' else 'Aramex' end),
         tracking_ref  = coalesce(pt.tracking_ref,
                           case o.market when 'IN' then 'BD' when 'KE' then 'G4S' else 'ARX' end
                           || lpad((abs(hashtext(pt.id)) % 1000000000)::text, 9, '0'))
    from public.orders o
   where o.id = pt.order_id
     and pt.kind = 'shipped'
     and pt.state in ('in transit', 'delivered', 'refunded')
     and (pt.despatched_on is null or pt.carrier is null or pt.tracking_ref is null
          or (pt.state in ('delivered', 'refunded') and pt.delivered_on is null))
     and o.created_at is not null
     and o.status not in ('held', 'cancelled', 'awaiting_payment')
     and o.status is not distinct from public.order_state_from_parts(o.id);
  get diagnostics v_ship = row_count;

  /* An activated part (an eSIM, a plan) carries no dates at all: only a
     parcel has carriage (order_part_carriage_is_for_parcels). */
  v_act := 0;

  select count(*) into v_left from public.order_part pt
   where pt.kind = 'shipped' and pt.state in ('in transit', 'delivered') and pt.despatched_on is null and pt.delivered_on is null;

  raise notice 'DATA PASS 4 (order parts): % parcels dated with carrier and tracking (% activations: they carry no dates by design); % parcels that went somewhere still undated (their order does not read what its parts say).',
    v_ship, v_act, v_left;
  insert into dp_log (area, what, n) values
    ('4', 'shipped parts dated with carrier and tracking', v_ship),
    ('4', 'activated parts dated', v_act),
    ('4', 'parts still undated (order and parts disagree)', v_left);
end a4 $$;

/* =============================================== 2. bills and statements === */

/* 2a. Shopper bills. Every subscription charge for a period before December
   goes on a bill: the bill of its own month where that is still open, else
   the shopper's bill for that month (from August) in the charge's money,
   raised here if there is none. A bill carries the plan charge of the
   shopper's last bill in that money, the subscriptions net of the tax their
   prices include, and the market's tax. August to October are paid; of
   November's, Priya's is still open (due 15 Dec) and the others are paid.
   Bills already on file keep the status they have. December's charges wait
   for the bill raised on 1 January. */
do $$
<<a2a>>
declare
  b        record;
  v_rate   numeric;
  v_plan   numeric;
  v_subs   numeric;
  v_tax    numeric;
  v_fx     numeric;
  v_fx_at  date;
  v_issue  date;
  v_new    integer := 0;
  v_att    integer := 0;
  v_paid   integer := 0;
  v_left   integer := 0;
begin
  create temp table dp_ch on commit drop as
  select c.id, c.user_id, c.currency, c.amount, date_trunc('month', c.period_start)::date as month,
         null::text as bill_id, null::date as bill_month
    from public.subscription_charge c
   where c.bill_id is null and c.user_id is not null and c.period_start < date '2026-12-01';

  /* Its own month's bill, if still open. */
  update dp_ch d set bill_id = cb.id, bill_month = d.month
    from public.consumer_bills cb
   where cb.user_id = d.user_id and cb.currency = d.currency
     and cb.period = to_char(d.month, 'FMMonth YYYY') and cb.status <> 'paid';

  /* Otherwise the bill of its month, from August. */
  update dp_ch d set bill_month = greatest(d.month, date '2026-08-01') where d.bill_id is null;
  update dp_ch d set bill_id = cb.id
    from public.consumer_bills cb
   where d.bill_id is null and cb.user_id = d.user_id and cb.currency = d.currency
     and cb.period = to_char(d.bill_month, 'FMMonth YYYY') and cb.status <> 'paid';
  update dp_ch d
     set bill_id = case d.user_id
                     when 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e' then 'BILL-' || to_char(d.bill_month, 'YYYY-MM')
                     when '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13' then 'BILL-449288-' || to_char(d.bill_month, 'YYYY-MM') || '-' || d.currency
                     when 'e5b3c7a1-9d42-4f68-b015-7c3e9a2b4d81' then 'BILL-450031-' || to_char(d.bill_month, 'YYYY-MM') || '-' || d.currency
                     else 'BILL-' || left(d.user_id::text, 8) || '-' || to_char(d.bill_month, 'YYYY-MM') || '-' || d.currency end
   where d.bill_id is null;

  for b in
    select d.bill_id, d.user_id, d.currency, d.bill_month, sum(d.amount) as charged
      from dp_ch d
     where not exists (select 1 from public.consumer_bills cb where cb.id = d.bill_id)
     group by d.bill_id, d.user_id, d.currency, d.bill_month
     order by d.bill_id
  loop
    v_issue := (b.bill_month + interval '1 month')::date;
    v_plan := null;
    select cb.plan_charge into v_plan from public.consumer_bills cb
     where cb.user_id = b.user_id and cb.currency = b.currency
     order by cb.fx_as_of desc nulls last, cb.id desc limit 1;
    v_plan := coalesce(v_plan, 0);
    select mk.tax_rate into v_rate
      from public.markets mk
     where mk.code = (select cb.market from public.consumer_bills cb where cb.user_id = b.user_id order by cb.id desc limit 1);
    if v_rate is null then
      raise notice 'DATA PASS 2a: no market on file for the shopper of %; not raised.', b.bill_id;
      continue;
    end if;
    v_subs := round(b.charged / (1 + v_rate / 100), 2);
    v_tax := round((v_plan + v_subs) * v_rate / 100, 2);
    if b.currency = 'USD' then
      v_fx := 1; v_fx_at := v_issue;
    else
      v_fx := null;
      select f.rate, f.as_of into v_fx, v_fx_at from public.fx_rates f
       where f.base = 'USD' and f.quote = b.currency and f.as_of <= v_issue
       order by f.as_of desc limit 1;
    end if;

    insert into public.consumer_bills
      (id, period, issued, due, plan_charge, subscriptions, oneoff, tax, total, status, paid_on, pages,
       user_id, tax_rate, market, currency, fx_rate, fx_as_of)
    select b.bill_id, to_char(b.bill_month, 'FMMonth YYYY'), to_char(v_issue, 'DD Mon YYYY'),
           to_char(v_issue + 14, 'DD Mon YYYY'), v_plan, v_subs, 0, v_tax, v_plan + v_subs + v_tax,
           case when b.bill_month = date '2026-11-01' and b.user_id = 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'
                then 'open' else 'paid' end,
           case when b.bill_month = date '2026-11-01' and b.user_id = 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'
                then null else to_char(v_issue + 8, 'DD Mon YYYY') end,
           3, b.user_id, v_rate,
           (select cb.market from public.consumer_bills cb where cb.user_id = b.user_id order by cb.id desc limit 1),
           b.currency, v_fx, v_fx_at
    on conflict (id) do nothing;
    v_new := v_new + 1;
  end loop;

  update public.subscription_charge c
     set bill_id = d.bill_id, applied_on = to_date(cb.issued, 'DD Mon YYYY')
    from dp_ch d
    join public.consumer_bills cb on cb.id = d.bill_id
   where c.id = d.id and c.bill_id is null;
  get diagnostics v_att = row_count;


  select count(*) into v_left from public.subscription_charge c
   where c.bill_id is null and c.period_start < date '2026-12-01';

  raise notice 'DATA PASS 2a (shopper bills): % bills raised for Aug to Nov, % charges billed; % charges before December still unbilled.',
    v_new, v_att, v_left;
  insert into dp_log (area, what, n) values
    ('2', 'shopper bills raised (Aug to Nov)', v_new),
    ('2', 'subscription charges billed', v_att);
end a2a $$;

/* 2b. Orphan settlement lines: unsettled, and dated on or before the latest
   statement a seller has for a closed period, so the run will never settle
   them backwards. Each moves to the day after that statement, the seller's
   open period, with late_from keeping the day it happened (spec 15's late
   rule). The next run of that seller's cycle settles them. */
do $$
<<a2b>>
declare
  v_n   integer := 0;
  v_by  text;
begin
  with lastp as (
    select s.partner_id, max(s.period_end) as last_end
      from public.settlement_statements s
     where s.partner_id is not null and s.period_end < current_date
     group by s.partner_id),
  moved as (
    update public.settlement_lines l
       set occurred_on = lp.last_end + 1,
           late_from   = coalesce(l.late_from, l.occurred_on)
      from lastp lp
     where l.partner_id = lp.partner_id
       and l.statement_id is null
       and l.held_reason is null
       and l.occurred_on <= lp.last_end
    returning l.partner_id)
  select count(*), string_agg(distinct m.partner_id, ', ') into v_n, v_by from moved m;

  raise notice 'DATA PASS 2b (orphan lines): % unsettled lines moved into their seller''s open period (%); the audit counted 78 unsettled lines in all.',
    v_n, coalesce(v_by, 'none');
  insert into dp_log (area, what, n) values ('2', 'orphan settlement lines moved to the open period', v_n);
end a2b $$;

/* 2c. Withholding certificates. A quarter is numbered and filed only once
   the seller has a statement closed after it ended, so nothing the next run
   adds can change a filed return; it is issued once its issue date has
   passed. A certificate for a quarter that has ended but is not yet closed
   for its seller is due to be filed ('pending'), unnumbered. And Beacon's
   paid statements record who approved them. */
do $$
<<a2c>>
declare
  v_iss integer := 0;
  v_fil integer := 0;
  v_pen integer := 0;
  v_list text;
  v_ap  integer := 0;
begin
  with c0 as (
    select c.id,
           exists (select 1 from public.settlement_statements s
                    where s.partner_id = c.partner_id and s.closed_on > c.period_end) as closed
      from public.withholding_certificate c
     where c.status in ('filed', 'pending') and c.period_end < current_date and c.certificate_no is null)
  update public.withholding_certificate c
     set status = case when c0.closed and c.period_end + 46 <= current_date then 'issued'
                       when c0.closed then 'filed'
                       else 'pending' end,
         certificate_no = case when not c0.closed then null else
           case c.form
             when 'Form 16A' then upper(substr(md5(c.id), 1, 7))
             when 'GSTR-8 statement' then 'AA29' || to_char(c.period_end + 31, 'MMYY')
                                          || lpad((abs(hashtext(c.id)) % 10000000)::text, 7, '0')
             when 'KRA WHT certificate' then 'KRAWHT' || to_char(c.period_end, 'YYYY')
                                             || lpad((abs(hashtext(c.id)) % 1000000)::text, 6, '0')
             else 'WHT-' || upper(substr(md5(c.id), 1, 8)) end end,
         filed_on  = case when c0.closed then coalesce(c.filed_on, least(c.period_end + 31, current_date)) end,
         issued_on = case when c0.closed and c.period_end + 46 <= current_date
                          then coalesce(c.issued_on, c.period_end + 46) else c.issued_on end
    from c0
   where c.id = c0.id
     and (c.status is distinct from (case when c0.closed and c.period_end + 46 <= current_date then 'issued'
                                          when c0.closed then 'filed' else 'pending' end)
          or c0.closed);
  select count(*) filter (where c.status = 'pending'), string_agg(c.id, ', ') filter (where c.status = 'pending')
    into v_pen, v_list
    from public.withholding_certificate c where c.period_end < current_date;
  select count(*) filter (where c.status = 'issued'), count(*) filter (where c.status = 'filed')
    into v_iss, v_fil
    from public.withholding_certificate c where c.certificate_no is not null;

  update public.settlement_statements s
     set approved_by = 'Anika Sharma',
         approved_at = ((coalesce(s.closed_on, s.period_end) + 6) + time '11:00') at time zone 'UTC'
   where s.partner_id = 'PTR-1009' and s.status = 'paid' and s.approved_by is null;
  get diagnostics v_ap = row_count;

  raise notice 'DATA PASS 2c (certificates, approvals): % certificates issued and % filed, with numbers; % pending until their quarter is closed for the seller (%); % of Beacon''s paid statements given an approver.',
    v_iss, v_fil, v_pen, coalesce(v_list, 'none'), v_ap;
  insert into dp_log (area, what, n) values
    ('2', 'withholding certificates issued with a number', v_iss),
    ('2', 'withholding certificates filed with a number', v_fil),
    ('2', 'withholding certificates pending (quarter not closed for the seller)', v_pen),
    ('2', 'Beacon paid statements given an approver', v_ap);
end a2c $$;

/* ===================================================== 3. e-invoicing === */

/* Business invoices from September, and shopper bills from September, that
   have no clearance are cleared as they would have been on the day they were
   issued: through clear_einvoice, which applies each market's regime (India's
   IRP returns an IRN, acknowledgement and signed QR; Kenya's eTIMS a control
   unit number, serial and verification link; the UAE's Peppol a transmission
   reference; an Indian shopper bill is recorded as not required). Signed in
   as the marketplace, whose job clearing is. */
do $$
<<a3>>
declare
  d      record;
  v_op   uuid;
  v_res  jsonb;
  v_inv  integer := 0;
  v_bill integer := 0;
  v_ok   integer := 0;
  v_nr   integer := 0;
  v_bad  integer := 0;
begin
  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
  if v_op is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
  end if;

  for d in
    select i.id, coalesce(i.market, a.market) as market, i.issued
      from public.enterprise_invoices i
      left join public.enterprise_accounts a on a.id = i.account_id
     where i.issued >= date '2026-09-01'
       and not exists (select 1 from public.einvoice_clearance x
                        where x.doc_kind = 'enterprise_invoice' and x.doc_id = i.id)
     order by i.issued, i.id
  loop
    v_res := public.clear_einvoice('enterprise_invoice', d.id, d.market, 'b2b',
                                   (d.issued + time '09:00') at time zone 'UTC');
    v_inv := v_inv + 1;
    if v_res ->> 'status' = 'cleared' then v_ok := v_ok + 1;
    elsif v_res ->> 'status' = 'not-required' then v_nr := v_nr + 1;
    else v_bad := v_bad + 1; end if;
  end loop;

  for d in
    select cb.id, cb.market, to_date(cb.issued, 'DD Mon YYYY') as issued
      from public.consumer_bills cb
     where to_date(cb.issued, 'DD Mon YYYY') >= date '2026-09-01'
       and not exists (select 1 from public.einvoice_clearance x
                        where x.doc_kind = 'consumer_bill' and x.doc_id = cb.id)
     order by 3, cb.id
  loop
    v_res := public.clear_einvoice('consumer_bill', d.id, d.market, 'b2c',
                                   (d.issued + time '09:00') at time zone 'UTC');
    v_bill := v_bill + 1;
    if v_res ->> 'status' = 'cleared' then v_ok := v_ok + 1;
    elsif v_res ->> 'status' = 'not-required' then v_nr := v_nr + 1;
    else v_bad := v_bad + 1; end if;
  end loop;

  perform set_config('request.jwt.claims', null, true);
  raise notice 'DATA PASS 3 (e-invoicing): % business invoices (the audit found 31) and % shopper bills sent: % cleared, % recorded as not required, % not cleared.',
    v_inv, v_bill, v_ok, v_nr, v_bad;
  insert into dp_log (area, what, n) values
    ('3', 'business invoices cleared or recorded', v_inv),
    ('3', 'shopper bills cleared or recorded', v_bill),
    ('3', 'documents not cleared', v_bad);
end a3 $$;

/* ================================================ 5. Beacon (PTR-1009) === */

/* Beacon's screens were blank. Its orders are Harbourpoint's two (1e). Here:
   where it may sell, what it was asked (through raise_quote, signed in as
   Harbourpoint, and answered with send_quote, signed in as Beacon), its
   integrations, a dispute, messages, refunds, rewards, reviews, notification
   preferences and two colleagues. */
do $$
<<a5>>
declare
  v_hp     uuid;
  v_bc     uuid;
  v_e      text;
  v_line   text;
  v_ref    text;
  v_tot    numeric;
  v_per    numeric;
  v_pm     integer := 0;
  v_enq    integer := 0;
  v_ep     integer := 0;
  v_ds     integer := 0;
  v_msg    integer := 0;
  v_rf     integer := 0;
  v_rw     integer := 0;
  v_rv     integer := 0;
  v_np     integer := 0;
  v_pu     integer := 0;
begin
  /* Its live listings are sold in Kenya, where it is approved. */
  insert into public.product_markets (product_id, market_code)
  select p.id, 'KE' from public.products p
   where p.partner_id = 'PTR-1009' and p.status = 'live'
  on conflict (product_id, market_code) do nothing;
  get diagnostics v_pm = row_count;

  /* Enquiries: Harbourpoint asks, Beacon answers one of them. */
  select u.user_id into v_hp from public.enterprise_users u where u.id = 'EU-2014-01';
  select pr.id into v_bc from public.profiles pr where pr.persona = 'partner' and pr.partner_id = 'PTR-1009' order by pr.id limit 1;
  if v_hp is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', v_hp, 'role', 'authenticated')::text, true);
    if not exists (select 1 from public.enquiries q where q.account_id = 'ENT-2014' and q.subject = 'Sixty more managed SIMs for the new stores') then
      v_e := public.raise_quote('Sixty more managed SIMs for the new stores',
               '[{"product_id": "SKU-7010", "quantity": 60, "target_unit_price": 290}]'::jsonb,
               current_date + 30, 'Two stores open in February. Can you hold this year''s price per SIM?');
      v_enq := v_enq + 1;
    end if;
    if not exists (select 1 from public.enquiries q where q.account_id = 'ENT-2014' and q.subject = 'Second voice bundle for the Mombasa store') then
      v_e := public.raise_quote('Second voice bundle for the Mombasa store',
               '[{"product_id": "SKU-7009", "quantity": 2}]'::jsonb, current_date + 21, null);
      v_enq := v_enq + 1;
    end if;
    if not exists (select 1 from public.enquiries q where q.account_id = 'ENT-2014' and q.subject = 'eTIMS numbers on our invoice copies') then
      v_e := public.raise_sales('eTIMS numbers on our invoice copies',
               'Our auditors want the control unit number printed on every invoice copy we download. Is that on the PDF?',
               'email');
      v_enq := v_enq + 1;
    end if;
    perform set_config('request.jwt.claims', null, true);
  end if;
  if v_bc is not null then
    select q.id into v_e from public.enquiries q
     where q.account_id = 'ENT-2014' and q.subject = 'Sixty more managed SIMs for the new stores' and q.status = 'submitted';
    if v_e is not null then
      select l.id into v_line from public.enquiry_lines l where l.enquiry_id = v_e order by l.sort_order limit 1;
      perform set_config('request.jwt.claims', json_build_object('sub', v_bc, 'role', 'authenticated')::text, true);
      perform public.send_quote(v_e, jsonb_build_object(v_line, 300), current_date + 21,
                'We can do KSh 300 a SIM for sixty, on the same contract terms.');
      perform set_config('request.jwt.claims', null, true);
    end if;
  end if;

  /* Integrations. */
  insert into public.partner_endpoints
    (id, partner_id, name, url, method, auth, enabled, events, created_at, env, retry, timeout_ms, note, sort_order)
  values
    ('EP-1009-01', 'PTR-1009', 'Provisioning webhook', 'https://api.beacon-reseller.example/provision', 'POST',
     'HMAC-SHA256', true, array['order.created', 'order.cancelled'], now() - interval '40 days', 'Production',
     '3 attempts, exponential backoff', 5000, 'Activates SIMs on the estate as an order lands.', 1),
    ('EP-1009-02', 'PTR-1009', 'Renewal reports', 'https://api.beacon-reseller.example/renewals', 'POST',
     'Bearer token', true, array['subscription.renewed', 'subscription.updated'], now() - interval '40 days', 'Sandbox',
     '2 attempts', 4000, 'Mirrors the renewals Beacon reports for IoT Care.', 2)
  on conflict (id) do nothing;
  get diagnostics v_ep = row_count;

  /* A dispute: Harbourpoint says the voice bundle is not live. */
  select o.order_ref, o.total into v_ref, v_tot from public.orders o where o.requisition_id = 'REQ-D2612-05' limit 1;
  if v_ref is not null then
    insert into public.disputes
      (id, partner_id, order_ref, product_id, category_id, reason, detail, claimant, raised, amount, owner,
       status, due_on, sort_order, currency, kind, subject_ref, account_id)
    values
      ('DSP-DP-1009-1', 'PTR-1009', v_ref, 'SKU-7009', 'partner', 'Not activated',
       'The voice bundle for the Mombasa store was ordered over a week ago and none of the lines are live.',
       'Harbourpoint Retail', current_date - 2, v_tot, 'seller', 'awaiting_seller', current_date + 5, 1, 'KES',
       'order', v_ref, 'ENT-2014')
    on conflict (id) do nothing;
    get diagnostics v_ds = row_count;
  end if;

  /* Messages with the marketplace. */
  insert into public.partner_messages
    (id, partner_id, subject, topic, body, raised_by, raised_at, status, priority, ref,
     answered_by, answered_at, answer, sort_order)
  values
    ('PMS-DP-1009-1', 'PTR-1009', 'Fourth-quarter statement', 'settlement',
     'Our statements are quarterly. Can you confirm the October to December statement is raised in the first week of January?',
     'Beacon Reseller Co', current_date - 4, 'open', 'normal', 'ss-1009-202607', null, null, null, 1),
    ('PMS-DP-1009-2', 'PTR-1009', 'Provisioning webhook timeouts', 'technical',
     'Our provisioning endpoint timed out twice yesterday. Is the marketplace retrying?',
     'Beacon Reseller Co', current_date - 12, 'answered', 'urgent', 'EP-1009-01', 'Partner desk', current_date - 11,
     'Yes: three attempts with backoff, and both calls went through on the second attempt. Nothing was lost.', 2)
  on conflict (id) do nothing;
  get diagnostics v_msg = row_count;

  /* Refunds on its IoT Care plan: one to decide, one approved (credited on
     the shopper's next bill, so no money has moved yet). */
  insert into public.refunds
    (id, order_ref, product_id, item, category_id, partner_id, seller, first_party, customer, buyer_type,
     user_id, amount, refunded, currency, reason, detail, requested, decider, sla_due, state,
     decided_on, decided_by, decision_note, sort_order)
  values
    ('RFN-DP-1009-1', 'SUB-KE-770920', 'SKU-7011', 'Beacon IoT Care — 5 devices', 'iot', 'PTR-1009',
     'Beacon Reseller Co', false, 'Wanjiru Kamau', 'consumer', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13',
     649, null, 'KES', 'duplicate', 'November''s plan was charged twice on my bill.', current_date - 1, 'seller',
     current_date + 1, 'requested', null, null, null, 1),
    ('RFN-DP-1009-2', 'SUB-KE-450121', 'SKU-7011', 'Beacon IoT Care — 5 devices', 'iot', 'PTR-1009',
     'Beacon Reseller Co', false, 'Otieno Odhiambo', 'consumer', 'e5b3c7a1-9d42-4f68-b015-7c3e9a2b4d81',
     4.99, null, 'USD', 'not-activated', 'Two of the five devices never showed up on the plan in November.',
     current_date - 15, 'seller', current_date - 13, 'approved', current_date - 14, 'Beacon Reseller Co',
     'Approved in full: the devices were not added to the plan until December. Credited on the next bill.', 2)
  on conflict (id) do nothing;
  get diagnostics v_rf = row_count;

  /* Rewards earned on what Beacon sells. */
  select coalesce(min(r.per_unit), 1) into v_per from public.loyalty_point_rates r where r.currency = 'KES';
  insert into public.loyalty_ledger
    (id, member, when_date, type, points, ref, rule_id, funder, seller_id, value, note, user_id, currency)
  select v.id, v.member, to_char(v.on_day, 'DD Mon YYYY'), 'earn', v.points, v.ref, 'ERN-04', 'operator',
         'PTR-1009', round(v.points / v_per, 2), v.note, v.uid, 'KES'
    from (values
      ('LTX-DP-1009-1', 'LM-4030', current_date - 40, 6, 'SC-SUB-KE-770920-202611',
       'IoT earn on Beacon IoT Care — Nov 2026', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13'::uuid),
      ('LTX-DP-1009-2', 'LM-450031', current_date - 42, 6, 'SC-SUB-KE-450121-202611',
       'IoT earn on Beacon IoT Care — Nov 2026', 'e5b3c7a1-9d42-4f68-b015-7c3e9a2b4d81'::uuid),
      ('LTX-DP-1009-3', 'LM-4102', current_date - 21, 744, 'INV-2014-202611-KES-S',
       'IoT earn on the Beacon managed SIM estate — Nov 2026', null::uuid)
    ) as v(id, member, on_day, points, ref, note, uid)
   where exists (select 1 from public.loyalty_members m where m.id = v.member and m.currency = 'KES')
  on conflict (id) do nothing;
  get diagnostics v_rw = row_count;

  /* Reviews of its listings. */
  insert into public.product_reviews
    (id, product_id, rating, title, body, author, submitted, status, reply_by, reply_at, reply_text,
     user_id, customer_id, account_id, order_ref, linked_on)
  values
    ('REV-DP-1009-1', 'SKU-7011', 4, 'Easy to set up',
     'Added the alarm, the cameras and the water meter in an evening. The app could say more about data use.',
     'Wanjiru K.', current_date - 10, 'published', 'Beacon Reseller Co', current_date - 8,
     'Thank you. Data use per device is coming to the app in January.',
     '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13', 'me-449288', null, null, current_date - 10),
    ('REV-DP-1009-2', 'SKU-7011', 3, 'Works, slowly',
     'Devices took a week to appear on the plan. Fine since.',
     'Otieno O.', current_date - 3, 'pending', null, null, null,
     'e5b3c7a1-9d42-4f68-b015-7c3e9a2b4d81', 'cp-e5b3c7a19d424f68b0157c3e9a2b4d81', null, null, current_date - 3),
    ('REV-DP-1009-3', 'SKU-7010', 5, 'Our whole fleet runs on it',
     'Two hundred and twenty SIMs across three sites and the vans. Swaps are done the same day.',
     'Harbourpoint Retail', current_date - 30, 'published', null, null, null,
     null, null, 'ENT-2014', null, current_date - 30)
  on conflict (id) do nothing;
  get diagnostics v_rv = row_count;

  /* Notification preferences: every seller rule, on its own channels. */
  insert into public.notification_preferences (id, rule_id, scope, user_id, partner_id, enabled, kinds, updated_on)
  select 'NP-1009-' || r.id, r.id, 'partner', null, 'PTR-1009', true, r.kinds, current_date - 30
    from public.notification_rules r
   where r.persona = 'partner' and array_length(r.kinds, 1) > 0
  on conflict (id) do nothing;
  get diagnostics v_np = row_count;

  /* Two colleagues, invited and since signed in. */
  insert into public.partner_users
    (id, partner_id, name, email, job_title, role, status, joined, language, timezone, date_format, digest, sort_order)
  values
    ('PU-1009-2', 'PTR-1009', 'Kevin Mutua', 'kevin.mutua@beacon-reseller.example', 'Provisioning lead', 'fulfilment',
     'invited', current_date - 60, 'English', 'Africa/Nairobi (EAT)', 'DD MMM YYYY', 'Daily, 07:00', 2),
    ('PU-1009-3', 'PTR-1009', 'Faith Njeri', 'faith.njeri@beacon-reseller.example', 'Finance manager', 'finance',
     'invited', current_date - 60, 'English', 'Africa/Nairobi (EAT)', 'DD MMM YYYY', 'Monthly, on the run date', 3)
  on conflict (id) do nothing;
  get diagnostics v_pu = row_count;
  update public.partner_users u
     set status = 'active', mfa = true, sessions = 1, must_reset = false,
         joined = current_date - 58, pwd_changed = current_date - 58, pwd_strength = 'strong',
         last_active = 'Yesterday'
   where u.id in ('PU-1009-2', 'PU-1009-3') and u.status = 'invited';

  raise notice 'DATA PASS 5 (Beacon): % markets, % enquiries raised, % endpoints, % dispute, % messages, % refunds, % reward rows, % reviews, % notification preferences, % colleagues.',
    v_pm, v_enq, v_ep, v_ds, v_msg, v_rf, v_rw, v_rv, v_np, v_pu;
  insert into dp_log (area, what, n) values
    ('5', 'product_markets rows (KE)', v_pm), ('5', 'enquiries raised to or by Harbourpoint', v_enq),
    ('5', 'endpoints', v_ep), ('5', 'disputes', v_ds), ('5', 'messages', v_msg), ('5', 'refunds', v_rf),
    ('5', 'reward rows', v_rw), ('5', 'reviews', v_rv), ('5', 'notification preferences', v_np),
    ('5', 'team members', v_pu);
end a5 $$;

/* 1g (after Beacon, whose dispute one of them names). What the notification
   log would hold for the weeks just past, one or two per persona, through the
   rules each one is sent under, and only about things that exist. In-app and
   email, with no paid gateway, so they cost nothing. */
do $$
<<a1g>>
declare
  v_op_rule text;
  v_n       integer := 0;
begin
  select r.id into v_op_rule from public.notification_rules r
   where r.persona = 'operator' and r.enabled order by r.sort_order, r.id limit 1;

  insert into public.notification_log
    (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id, subject, body, sent_at, state, detail, cost, ref)
  select v.id, v.rule_id, v.kind, null, v.persona, v.recipient, v.user_id, v.partner_id, v.subject, v.body,
         now() - make_interval(hours => v.hours_ago), 'delivered', null, 0, v.ref
    from (values
      ('NL-DP-C-IN-1', 'NR-C1', 'push', 'consumer', 'You', 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'::uuid, null,
       'Your tracker has been delivered', 'ORD-D2612-S02 was delivered. Rate it from Orders.', 230, 'ORD-D2612-S02'),
      ('NL-DP-C-IN-2', 'NR-C7', 'email', 'consumer', 'You', 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'::uuid, null,
       'Your November bill is ready', 'Your bill for November 2026 is on your account, due 15 Dec 2026.', 500, null),
      ('NL-DP-C-KE-1', 'NR-C1', 'push', 'consumer', 'You', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13'::uuid, null,
       'Your charger is on its way', 'ORD-D2612-S05 left the warehouse with G4S Courier.', 110, 'ORD-D2612-S05'),
      ('NL-DP-C-KE-2', 'NR-C3', 'email', 'consumer', 'You', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13'::uuid, null,
       'Beacon IoT Care renews soon', 'Your Beacon IoT Care plan renews this month at KSh 649.', 380, 'SUB-KE-770920'),
      ('NL-DP-P-IN-1', 'NR-P1', 'inapp', 'partner', 'Fulfilment operators', null::uuid, 'PTR-1004',
       'New order to fulfil', 'SmartBuild ordered ten cold-chain sensors. Despatch from Orders.', 60, 'REQ-D2612-03'),
      ('NL-DP-P-KE-1', 'NR-P1', 'inapp', 'partner', 'Fulfilment operators', null::uuid, 'PTR-1009',
       'New order to fulfil', 'Harbourpoint Retail ordered twenty managed SIMs.', 90, 'REQ-D2612-06'),
      ('NL-DP-P-KE-2', 'NR-P1', 'inapp', 'partner', 'Fulfilment operators', null::uuid, 'PTR-1009',
       'New order to fulfil', 'Harbourpoint Retail ordered a voice bundle for its Mombasa store.', 210, 'REQ-D2612-05'),
      ('NL-DP-P-KE-3', 'NR-P6', 'inapp', 'partner', 'Seller admin', null::uuid, 'PTR-1009',
       'A buyer raised a dispute', 'Harbourpoint Retail says the voice bundle lines are not live yet.', 30, 'REQ-D2612-05'),
      ('NL-DP-B-IN-1', 'NR-B2', 'inapp', 'enterprise', 'The requester', null::uuid, null,
       'Your requisition was approved', 'REQ-D2612-03 was approved and has gone to the seller.', 70, 'REQ-D2612-03'),
      ('NL-DP-B-IN-2', 'NR-B5', 'email', 'enterprise', 'Finance approvers', null::uuid, null,
       'Invoice issued', 'The November subscription invoice is on the account, due 31 Dec 2026.', 500, 'INV-2007-202611-INR-S'),
      ('NL-DP-B-KE-1', 'NR-B2', 'inapp', 'enterprise', 'The requester', 'c4f8b213-6e07-4a95-b3d2-8f19c7e05a64'::uuid, null,
       'Your requisition was approved', 'REQ-D2612-06 was approved and has gone to Beacon Reseller Co.', 95, 'REQ-D2612-06'),
      ('NL-DP-B-KE-2', 'NR-B5', 'email', 'enterprise', 'Finance approvers', 'c4f8b213-6e07-4a95-b3d2-8f19c7e05a64'::uuid, null,
       'Invoice issued', 'The November subscription invoice is on the account.', 510, 'INV-2014-202611-KES-S')
    ) as v(id, rule_id, kind, persona, recipient, user_id, partner_id, subject, body, hours_ago, ref)
   where exists (select 1 from public.notification_rules r where r.id = v.rule_id)
     and case when v.id = 'NL-DP-P-KE-3' then exists (select 1 from public.disputes d where d.id = 'DSP-DP-1009-1')
              when v.ref like 'ORD-%' then exists (select 1 from public.orders o where o.order_ref = v.ref)
              when v.ref like 'REQ-%' then exists (select 1 from public.orders o where o.requisition_id = v.ref)
              when v.ref like 'INV-%' then exists (select 1 from public.enterprise_invoices i where i.id = v.ref)
              when v.ref like 'SUB-%' then exists (select 1 from public.subscriptions sb where sb.ref = v.ref)
              else true end
  on conflict (id) do nothing;
  get diagnostics v_n = row_count;

  /* SmartBuild's are for its lead's sign-in, whoever that is on this database. */
  update public.notification_log l set user_id = u.user_id
    from public.enterprise_users u
   where l.id in ('NL-DP-B-IN-1', 'NL-DP-B-IN-2') and l.user_id is null
     and u.id = 'EU-2007-01' and u.user_id is not null;

  if v_op_rule is not null
     and exists (select 1 from public.orders o where o.order_ref = 'ORD-D2612-S06' and o.status = 'held') then
    insert into public.notification_log
      (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id, subject, body, sent_at, state, cost, ref)
    values
      ('NL-DP-O-1', v_op_rule, 'inapp', null, 'operator', 'Marketplace operations', null, null,
       'An order was held for review', 'ORD-D2612-S06 scored high enough to be held. Decide it on the Risk screen.',
       now() - interval '20 hours', 'delivered', 0, 'ORD-D2612-S06')
    on conflict (id) do nothing;
    if found then v_n := v_n + 1; end if;
  end if;

  raise notice 'DATA PASS 1g (notifications): % recent log rows.', v_n;
  insert into dp_log (area, what, n) values ('1', 'recent notification log rows', v_n);
end a1g $$;

/* ========================================== 6. Harbourpoint (ENT-2014) === */

/* Its enquiries are raised in 5. Here: two colleagues and their sessions; a
   requisition waiting for approval; numbers and SIMs on its two Beacon
   subscriptions; two negotiated prices and a preferred seller; notification
   preferences; documents on its onboarding steps, with the overdue mandate
   step done; and a cost centre on the orders that had none. */
do $$
<<a6>>
declare
  v_hp   uuid;
  v_us   integer := 0;
  v_ss   integer := 0;
  v_rq   integer := 0;
  v_nr   integer := 0;
  v_ap   integer := 0;
  v_pf   integer := 0;
  v_np   integer := 0;
  v_ob   integer := 0;
  v_cc   integer := 0;
  v_k    integer;
begin
  insert into public.enterprise_users
    (id, account_id, user_id, name, email, title, role, can_raise, approves_finance, approves_it, approve_limit,
     cost_centre, phone, mfa, status, sort_order, user_ref, joined, timezone, language, date_format,
     mfa_method, must_reset, last_sign_in, password_changed, out_of_office, delegate_id, invited_by, invited_on)
  values
    ('EU-2014-02', 'ENT-2014', null, 'Daniel Kiptoo', 'daniel.kiptoo@harbourpoint.co.ke', 'Logistics manager',
     'buyer-ENT-2014', true, false, false, null, 'CC-2014-LOG', '+254 722 410 388', true, 'active', 41,
     'USR-2014-02', current_date - 120, 'Africa/Nairobi (EAT)', 'English', 'DD MMM YYYY',
     'Authenticator app', false, now() - interval '2 days', current_date - 90, false, null, 'EU-2014-01', current_date - 121),
    ('EU-2014-03', 'ENT-2014', null, 'Achieng Otieno', 'achieng.otieno@harbourpoint.co.ke', 'Finance controller',
     'finance-approver-ENT-2014', false, true, false, 25000, 'CC-2014-HQ', '+254 733 902 115', true, 'active', 42,
     'USR-2014-03', current_date - 95, 'Africa/Nairobi (EAT)', 'English', 'DD MMM YYYY',
     'Authenticator app', false, now() - interval '5 hours', current_date - 60, false, null, 'EU-2014-01', current_date - 96)
  on conflict (id) do nothing;
  get diagnostics v_us = row_count;

  insert into public.enterprise_sessions
    (id, account_id, member_id, device, browser, location, ip, started, last_seen, current, trusted, sort_order)
  values
    ('SES-2014-1', 'ENT-2014', 'EU-2014-01', 'ThinkPad X1', 'Edge 131', 'Nairobi, Kenya', '41.90.64.18',
     now() - interval '3 hours', now() - interval '10 minutes', true, true, 1),
    ('SES-2014-2', 'ENT-2014', 'EU-2014-01', 'Galaxy S24', 'Chrome 131', 'Nairobi, Kenya', '41.90.64.18',
     now() - interval '4 days', now() - interval '1 day', false, true, 2),
    ('SES-2014-3', 'ENT-2014', 'EU-2014-02', 'MacBook Air', 'Safari 18', 'Mombasa, Kenya', '197.232.11.40',
     now() - interval '2 days', now() - interval '2 days' + interval '3 hours', false, false, 3)
  on conflict (id) do nothing;
  get diagnostics v_ss = row_count;

  /* Waiting for approval: over the KSh 130,000 threshold, so finance signs it. */
  begin
    if not exists (select 1 from public.enterprise_requisitions q where q.id = 'REQ-D2612-20') then
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre, amount, model, reason,
         need, policy_note, state, po_ref, sort_order, currency, quantity, credit_hold)
      select 'REQ-D2612-20', 'ENT-2014', 'EU-2014-02', current_date - 1, 'Yesterday',
             'Asset trackers for the new delivery vans', 'iot', 'CC-2014-LOG', round(pp.price * 12, 2), 'oneoff',
             'Twelve vans join the fleet in January and each needs a tracker before it goes out.',
             'finance', 'Above the KSh 130,000 threshold, so it needs finance approval.', 'pending',
             'PO-HP-2026-12A', 0, 'KES', 1, false
        from public.product_prices pp where pp.product_id = 'SKU-5005' and pp.currency = 'KES';
      insert into public.enterprise_requisition_lines
        (id, requisition_id, product_id, name, seller, partner_id, quantity, unit_price, line_total, sort_order)
      select 'RL-D2612-20-1', 'REQ-D2612-20', p.id, p.name, p.seller, p.partner_id, 12, pp.price, round(pp.price * 12, 2), 1
        from public.products p join public.product_prices pp on pp.product_id = p.id and pp.currency = 'KES'
       where p.id = 'SKU-5005';
      v_rq := 1;
    end if;
  end;

  /* Numbers and SIMs on its two Beacon subscriptions. */
  insert into public.number_resource
    (id, kind, value, range_id, market, purpose, state, account_id, holder_name, paired_with,
     subscription_id, plan, bss_ref, assigned_on, activated_on, note)
  select x.id, x.kind, x.value, x.range_id, 'KE', x.purpose, 'assigned', 'ENT-2014', 'Harbourpoint Retail',
         x.paired, x.sub, x.plan, 'TMF652-' || upper(substr(md5(x.id), 1, 10)),
         date '2025-09-01', date '2025-09-02', null
    from (values
      ('MSISDN-711900101', 'msisdn', '711900101', 'RNG-KE-M2M', 'iot', 'ICCID-8925402000000000101', 'ESUB-2014-01', 'Beacon managed SIM estate'),
      ('ICCID-8925402000000000101', 'iccid', '8925402000000000101', 'RNG-KE-SIM', 'iot', 'MSISDN-711900101', 'ESUB-2014-01', 'Beacon managed SIM estate'),
      ('MSISDN-711900102', 'msisdn', '711900102', 'RNG-KE-M2M', 'iot', 'ICCID-8925402000000000102', 'ESUB-2014-01', 'Beacon managed SIM estate'),
      ('ICCID-8925402000000000102', 'iccid', '8925402000000000102', 'RNG-KE-SIM', 'iot', 'MSISDN-711900102', 'ESUB-2014-01', 'Beacon managed SIM estate'),
      ('MSISDN-711900103', 'msisdn', '711900103', 'RNG-KE-M2M', 'iot', 'ICCID-8925402000000000103', 'ESUB-2014-01', 'Beacon managed SIM estate'),
      ('ICCID-8925402000000000103', 'iccid', '8925402000000000103', 'RNG-KE-SIM', 'iot', 'MSISDN-711900103', 'ESUB-2014-01', 'Beacon managed SIM estate'),
      ('MSISDN-711300151', 'msisdn', '711300151', 'RNG-KE-RTL', 'retail', 'ICCID-8925401000000000151', 'ESUB-2014-02', 'Beacon wholesale voice bundle'),
      ('ICCID-8925401000000000151', 'iccid', '8925401000000000151', 'RNG-KE-RTLSIM', 'retail', 'MSISDN-711300151', 'ESUB-2014-02', 'Beacon wholesale voice bundle'),
      ('MSISDN-711300152', 'msisdn', '711300152', 'RNG-KE-RTL', 'retail', 'ICCID-8925401000000000152', 'ESUB-2014-02', 'Beacon wholesale voice bundle'),
      ('ICCID-8925401000000000152', 'iccid', '8925401000000000152', 'RNG-KE-RTLSIM', 'retail', 'MSISDN-711300152', 'ESUB-2014-02', 'Beacon wholesale voice bundle')
    ) as x(id, kind, value, range_id, purpose, paired, sub, plan)
   where exists (select 1 from public.number_range r where r.id = x.range_id)
  on conflict do nothing;
  get diagnostics v_nr = row_count;

  /* Negotiated prices, each in its own attempt: the price guard decides. */
  begin
    insert into public.account_prices
      (id, account_id, product_id, currency, unit_price, starts_on, ends_on, source, note, set_by, set_at)
    values ('AP-DP-2014-1', 'ENT-2014', 'SKU-7010', 'KES', 300, current_date - 14, null, 'negotiated',
            'Agreed at the estate review for 200 SIMs and more.', 'Anika Sharma', now() - interval '14 days')
    on conflict (id) do nothing;
    if found then v_ap := v_ap + 1; end if;
  end;
  begin
    insert into public.account_prices
      (id, account_id, product_id, currency, unit_price, starts_on, ends_on, source, note, set_by, set_at)
    values ('AP-DP-2014-2', 'ENT-2014', 'SKU-4003', 'KES', 20999, current_date - 14, null, 'negotiated',
            'Store handsets, agreed for the 2026 refresh.', 'Anika Sharma', now() - interval '14 days')
    on conflict (id) do nothing;
    if found then v_ap := v_ap + 1; end if;
  end;

  insert into public.account_preferences (id, account_id, kind, partner_id, product_id, note, added_by, added_on)
  values ('PREF-DP-2014-S', 'ENT-2014', 'seller', 'PTR-1009', null,
          'Runs our SIM estate and the store voice lines.', 'Grace Wanjiru', current_date - 14)
  on conflict (id) do nothing;
  get diagnostics v_pf = row_count;

  /* Notification preferences for the lead's sign-in. */
  select u.user_id into v_hp from public.enterprise_users u where u.id = 'EU-2014-01';
  if v_hp is not null then
    insert into public.notification_preferences (id, rule_id, scope, user_id, partner_id, enabled, kinds, updated_on)
    select 'NP-2014-' || r.id, r.id, 'user', v_hp, null, (r.enabled or r.mandatory), r.kinds, current_date - 30
      from public.notification_rules r
     where r.persona = 'enterprise' and array_length(r.kinds, 1) > 0
    on conflict (id) do nothing;
    get diagnostics v_np = row_count;
  end if;

  /* Onboarding: the documents each step was decided on, and the mandate. */
  update public.enterprise_onboarding o
     set state = 'done', done_on = current_date - 10, done_by = 'Ruben Oyelaran'
   where o.id = 'BO-2014-4' and o.state <> 'done';
  get diagnostics v_k = row_count;
  v_ob := v_ob + v_k;
  update public.enterprise_onboarding o
     set documents = case o.gate_id
       when 'verify'  then '[{"name":"Certificate of incorporation","kind":"PDF","size":"0.9 MB"},{"name":"CR12 — directors and shareholders","kind":"PDF","size":"0.4 MB"}]'::jsonb
       when 'tax'     then '[{"name":"KRA PIN certificate","kind":"PDF","size":"0.2 MB"},{"name":"VAT registration","kind":"PDF","size":"0.3 MB"}]'::jsonb
       when 'credit'  then '[{"name":"Audited accounts FY2025","kind":"PDF","size":"2.4 MB"},{"name":"Two trade references","kind":"PDF","size":"0.6 MB"}]'::jsonb
       when 'mandate' then '[{"name":"Direct debit mandate, signed","kind":"PDF","size":"0.5 MB"}]'::jsonb
       when 'policy'  then '[{"name":"Purchase order policy letter","kind":"PDF","size":"0.2 MB"}]'::jsonb
       else o.documents end
   where o.account_id = 'ENT-2014' and o.state = 'done'
     and coalesce(jsonb_array_length(o.documents), 0) = 0
     and o.gate_id in ('verify', 'tax', 'credit', 'mandate', 'policy');
  get diagnostics v_k = row_count;
  v_ob := v_ob + v_k;

  /* A cost centre on every order, by what was bought. */
  update public.orders o
     set cost_centre = case when o.vertical = 'iot' then 'CC-2014-LOG'
                            when o.vertical = 'security' then 'CC-2014-HQ'
                            else 'CC-2014-RET' end
   where o.account_id = 'ENT-2014' and o.cost_centre is null;
  get diagnostics v_cc = row_count;

  raise notice 'DATA PASS 6 (Harbourpoint): % colleagues, % sessions, % pending requisition, % numbers and SIMs, % account prices, % preferred seller, % notification preferences, % onboarding changes, % orders given a cost centre.',
    v_us, v_ss, v_rq, v_nr, v_ap, v_pf, v_np, v_ob, v_cc;
  insert into dp_log (area, what, n) values
    ('6', 'colleagues', v_us), ('6', 'sessions', v_ss), ('6', 'pending requisition', v_rq),
    ('6', 'numbers and SIMs', v_nr), ('6', 'account prices', v_ap), ('6', 'preferred seller', v_pf),
    ('6', 'notification preferences', v_np), ('6', 'onboarding steps changed', v_ob),
    ('6', 'orders given a cost centre', v_cc);
end a6 $$;

/* ===================================================== 7. the Kenyan shopper === */

/* Wanjiru links her account to her Aventa subscription (sso_link, confirmed
   with the Aventa ID's password), so the network status fills in; she has her number and the
   eSIM it is on, which went from released to enabled the way a handset takes
   it (SGP.22, one state at a time). */
do $$
<<a7>>
declare
  v_uid  uuid := '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13';
  v_id   integer := 0;
  v_ln   integer := 0;
  v_nr   integer := 0;
  v_es   integer := 0;
begin
  if not exists (select 1 from auth.users u where u.id = v_uid) then
    raise notice 'DATA PASS 7: the Kenyan shopper is not on this database; skipped.';
    insert into dp_log (area, what, n) values ('7', 'skipped: no Kenyan shopper', 0);
    return;
  end if;

  insert into public.telco_identities
    (subject, name, email, msisdn, market, city, line1, pin, kyc_level, kyc_id_kind, kyc_id_masked,
     kyc_verified_on, customer_since, plan, id_secret, sort_order)
  values ('AV-KE-44928801', 'Wanjiru Kamau', 'wanjiru.kamau@example.com', '+254 711 300 104', 'KE', 'Nairobi',
          'Riara Road, Kilimani — Apartment 4B', '00100', 'Full', 'National ID', 'XXXXX 2210',
          date '2023-04-11', date '2023-04-11', 'Aventa Freedom 50 GB', 'telco1234', 6)
  on conflict (subject) do nothing;
  get diagnostics v_id = row_count;

  /* Linked the way she would link it: signed in as herself, proving the
     Aventa ID's password (sso_link). The link holds no credential. */
  if not exists (select 1 from public.identity_links l where l.user_id = v_uid or l.subject = 'AV-KE-44928801') then
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    perform public.sso_link('AV-KE-44928801', 'telco1234', null);
    perform set_config('request.jwt.claims', null, true);
    v_ln := 1;
  end if;

  insert into public.number_resource
    (id, kind, value, range_id, market, purpose, state, user_id, holder_name, paired_with,
     plan, bss_ref, assigned_on, activated_on)
  values
    ('MSISDN-711300104', 'msisdn', '711300104', 'RNG-KE-RTL', 'KE', 'retail', 'assigned', v_uid, 'Wanjiru Kamau',
     'ICCID-8925401000000000104', 'Aventa Freedom 50 GB', 'TMF652-' || upper(substr(md5('MSISDN-711300104'), 1, 10)),
     date '2023-04-11', date '2023-04-11'),
    ('ICCID-8925401000000000104', 'iccid', '8925401000000000104', 'RNG-KE-RTLSIM', 'KE', 'retail', 'assigned', v_uid,
     'Wanjiru Kamau', 'MSISDN-711300104', 'Aventa Freedom 50 GB',
     'TMF652-' || upper(substr(md5('ICCID-8925401000000000104'), 1, 10)), current_date - 35, current_date - 35)
  on conflict do nothing;
  get diagnostics v_nr = row_count;

  insert into public.esim_profile (iccid, eid, resource_id, state, smdp, activation_code, released_on, note)
  values ('8925401000000000104', '89049032000000000000000000004104', 'ICCID-8925401000000000104', 'released',
          'smdp.aventa.com', 'LPA:1$smdp.aventa.com$' || upper(substr(md5('8925401000000000104'), 1, 16)),
          current_date - 35, 'Moved to an eSIM when she changed handsets.')
  on conflict do nothing;
  get diagnostics v_es = row_count;
  update public.esim_profile e set state = 'downloaded' where e.iccid = '8925401000000000104' and e.state = 'released';
  update public.esim_profile e set state = 'installed'  where e.iccid = '8925401000000000104' and e.state = 'downloaded';
  update public.esim_profile e set state = 'enabled'    where e.iccid = '8925401000000000104' and e.state = 'installed';

  raise notice 'DATA PASS 7 (Kenyan shopper): % telco identity, % link, % number and SIM rows, % eSIM profile (now enabled).',
    v_id, v_ln, v_nr, v_es;
  insert into dp_log (area, what, n) values
    ('7', 'telco identity', v_id), ('7', 'identity link', v_ln),
    ('7', 'number and SIM', v_nr), ('7', 'eSIM profile', v_es);
end a7 $$;

/* ======================================================= 8. order risk === */

/* Recent shopper orders paid before scoring existed are scored now, with the
   same score_order the checkout uses, as of when they were placed. The held
   order is the one the checkout held in 1d. */
do $$
<<a8>>
declare
  o     record;
  v_s   jsonb;
  v_n   integer := 0;
  v_f   integer := 0;
  v_hd  integer := 0;
  v_sk  integer := 0;
begin
  for o in
    select x.id, x.created_at, x.status from public.orders x
     where x.account_id is null and x.user_id is not null
       and x.created_at >= now() - interval '120 days'
       and x.status not in ('awaiting_payment', 'cancelled', 'failed')
       and not exists (select 1 from public.order_risk r where r.order_id = x.id)
     order by x.created_at
  loop
    begin
      v_s := public.score_order(o.id);
      /* A back-score that would hold an order nobody held is not recorded:
         only the check at payment holds, and this one went through. */
      if v_s ->> 'band' = 'hold' then
        v_sk := v_sk + 1;
        continue;
      end if;
      insert into public.order_risk (order_id, score, band, reasons, scored_at, status)
      values (o.id, (v_s ->> 'score')::integer, v_s ->> 'band', coalesce(v_s -> 'reasons', '[]'::jsonb),
              coalesce(o.created_at, now()) + interval '1 minute', 'scored')
      on conflict (order_id) do nothing;
      v_n := v_n + 1;
    exception when others then
      /* The checkout itself expects score_order to fault on some real
         orders; one old order that cannot be scored is counted, not fatal. */
      v_f := v_f + 1;
    end;
  end loop;

  select count(*) into v_hd from public.orders x join public.order_risk r on r.order_id = x.id
   where x.status = 'held' and r.band = 'hold';
  raise notice 'DATA PASS 8 (risk): % recent shopper orders scored; % skipped because the back-score would read ''hold'' on an order that was never held; % could not be scored; % held order(s) on the Risk screen.', v_n, v_sk, v_f, v_hd;
  insert into dp_log (area, what, n) values
    ('8', 'recent shopper orders scored', v_n), ('8', 'orders held for review', v_hd);
end a8 $$;

/* ======================================== 9. onboarding requirements === */

/* Each regional template becomes its market's published requirements, the
   way the operator does it (create_requirement_draft from the template, then
   publish_requirement_version), signed in as the marketplace. Existing
   accounts are not re-papered (apply to existing: no) and keep the version
   they onboarded under; the regional versions apply to new applications. */
do $$
<<a9>>
declare
  t      record;
  v_op   uuid;
  v_ver  uuid;
  v_res  jsonb;
  v_pub  integer := 0;
  v_p    integer := 0;
  v_a    integer := 0;
  v_c    integer := 0;
begin
  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
  if v_op is null then
    raise notice 'DATA PASS 9: no operator sign-in, so nothing was published.';
  else
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    for t in select * from public.onboarding_requirement_templates order by audience, market loop
      continue when exists (
        select 1 from public.onboarding_requirement_versions v
          join public.onboarding_requirement_sets s on s.id = v.set_id
         where s.audience = t.audience and s.market = t.market and v.state = 'published');
      v_ver := null;
      select v.id into v_ver from public.onboarding_requirement_versions v
        join public.onboarding_requirement_sets s on s.id = v.set_id
       where s.audience = t.audience and s.market = t.market and v.state = 'draft';
      if v_ver is null then
        v_ver := public.create_requirement_draft(t.audience, t.market, null, t.id,
                   'From the template: ' || t.name || '.');
      end if;
      v_res := public.publish_requirement_version(v_ver,
                 'Regional requirements for ' || t.market || ', published from the ' || t.name || ' template.',
                 false, 30);
      v_pub := v_pub + 1;
    end loop;
    perform set_config('request.jwt.claims', null, true);
  end if;

  raise notice 'DATA PASS 9 (onboarding requirements): % regional versions published. Existing sellers, accounts and shoppers stay on the version they onboarded under; new applications get their market''s.',
    v_pub;
  insert into dp_log (area, what, n) values
    ('9', 'regional requirement versions published', v_pub);
end a9 $$;

/* ============================================================= 10. help === */

/* The ten held articles, checked against what the app does. Published: the
   cost floor and commercial models (KB-O05), a message that did not arrive
   (KB-O08), bulk changes with a dry run (KB-O10), stock and reservations
   (KB-P05) and credit and debit notes (KB-P10). Retired, left held and
   tagged so the desk sees why: KB-B03 (minimum quantities and unsigned
   prices, which account prices do not have), KB-B04 (bulk-loading users from
   an HR file, which the business console cannot do), KB-O07 (says numbers
   and SIMs are not held here; they are), KB-P06 (seller branding, which does
   not exist) and KB-P11 (seller-owned collection ladders, which do not exist).
   And the operator, who had none, gets four FAQs. */
do $$
<<a10>>
declare
  v_pub integer := 0;
  v_ret integer := 0;
  v_faq integer := 0;
begin
  with pub as (
    update public.kb_articles a
       set status = 'published', updated = to_char(current_date, 'DD Mon YYYY')
     where a.id in ('KB-O05', 'KB-O08', 'KB-O10', 'KB-P05', 'KB-P10') and a.status = 'held'
    returning a.id, a.title, a.personas)
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  select 'AUD-DP-KB-' || p.id, now(), 'Anika Sharma', 'Marketplace operations', 'kb.article.published',
         p.title, 'Configuration', 'info', 'held',
         'published: live for ' || array_to_string(p.personas, ' and '), 'success'
    from pub p
  on conflict (id) do nothing;
  get diagnostics v_pub = row_count;

  update public.kb_articles a
     set tags = coalesce(a.tags, array[]::text[]) || array['retired']
   where a.id in ('KB-B03', 'KB-B04', 'KB-O07', 'KB-P06', 'KB-P11') and a.status = 'held'
     and not ('retired' = any (coalesce(a.tags, array[]::text[])));
  get diagnostics v_ret = row_count;

  insert into public.kb_faqs
    (id, question, answer, personas, topic, status, asked, helpful, article_id, updated, updated_by, sort_order, audience_ids)
  values
    ('FAQ-OP-01', 'Why did the nightly settlement skip a seller?',
     'The run settles each seller on their own. A seller who is not live, whose period has not closed, or whose period could not be settled is listed on the run with the reason, and every other seller is settled as normal.',
     array['operator'], 'Settlement', 'published', 0, 0, null, to_char(current_date, 'DD Mon YYYY'), 'Anika Sharma', 1, array[]::text[]),
    ('FAQ-OP-02', 'Why is a business requisition held on credit?',
     'An approval over the account''s limit, on an account with an overdue invoice, with credit refused, or with no exchange rate to measure it is held for finance. The reason is on the requisition; release it under Credit, Held, once it is paid or arranged.',
     array['operator'], 'Credit', 'published', 0, 0, null, to_char(current_date, 'DD Mon YYYY'), 'Anika Sharma', 2, array[]::text[]),
    ('FAQ-OP-03', 'How do I decide an order held for fraud review?',
     'Open it on the Risk screen. The reasons it scored as it did are listed; release it to the seller or cancel it with a note. Nothing else moves a held order.',
     array['operator'], 'Risk', 'published', 0, 0, null, to_char(current_date, 'DD Mon YYYY'), 'Anika Sharma', 3, array[]::text[]),
    ('FAQ-OP-04', 'A seller says their renewal report was refused. Why?',
     'A seller reports the cycle that is due, not a later one, and not one that has not started. If they report the cycle again it is answered as already reported. A subscription with auto-renew off, or ending before its renewal, does not renew.',
     array['operator'], 'Subscriptions', 'published', 0, 0, null, to_char(current_date, 'DD Mon YYYY'), 'Anika Sharma', 4, array[]::text[])
  on conflict (id) do nothing;
  get diagnostics v_faq = row_count;

  raise notice 'DATA PASS 10 (help): % held articles published, % retired (left held, tagged), % operator FAQs.', v_pub, v_ret, v_faq;
  insert into dp_log (area, what, n) values
    ('10', 'held articles published', v_pub), ('10', 'held articles retired', v_ret), ('10', 'operator FAQs', v_faq);
end a10 $$;

/* ===================================================== 11. reorder lists === */

/* Saved by the accounts' own leads through save_reorder_list, with lines
   only on products the account can buy today (live, sold to business, sold
   in its market, priced in its money). */
create temp table if not exists dp_rl (
  account_id text, member text, name text, product_id text, qty integer, cost_centre text, sort integer
) on commit drop;
insert into dp_rl values
  ('ENT-2007', 'EU-2007-01', 'Site office refresh',  'SKU-4004', 3,  'CC-2200',   1),
  ('ENT-2007', 'EU-2007-01', 'Site office refresh',  'SKU-5007', 2,  'CC-2200',   2),
  ('ENT-2007', 'EU-2007-01', 'Site office refresh',  'SKU-4008', 10, 'CC-2200',   3),
  ('ENT-2007', 'EU-2007-01', 'Depot sensors top-up', 'SKU-5003', 20, 'CC-4100',   1),
  ('ENT-2007', 'EU-2007-01', 'Depot sensors top-up', 'SKU-5005', 10, 'CC-4100',   2),
  ('ENT-2007', 'EU-2007-01', 'New starter kit',      'SKU-4003', 5,  'CC-RETAIL', 1),
  ('ENT-2007', 'EU-2007-01', 'New starter kit',      'SKU-4008', 5,  'CC-RETAIL', 2),
  ('ENT-2012', 'EU-2012-01', 'Cold-chain restock',   'SKU-5003', 30, 'CC-2012-COLD',  1),
  ('ENT-2012', 'EU-2012-01', 'Cold-chain restock',   'SKU-5007', 2,  'CC-2012-DEPOT', 2),
  ('ENT-2012', 'EU-2012-01', 'Store opening',        'SKU-4005', 2,  'CC-2012-IT',    1),
  ('ENT-2012', 'EU-2012-01', 'Store opening',        'SKU-4004', 2,  'CC-2012-IT',    2);

do $$
<<a11>>
declare
  l      record;
  v_uid  uuid;
  v_lines jsonb;
  v_res  jsonb;
  v_n    integer := 0;
  v_skip integer := 0;
begin
  for l in select distinct d.account_id, d.member, d.name from dp_rl d order by 1, 3 loop
    continue when exists (select 1 from public.reorder_lists r
                           where r.account_id = l.account_id and lower(btrim(r.name)) = lower(l.name));
    v_uid := null;
    select u.user_id into v_uid from public.enterprise_users u
     where u.id = l.member and u.status = 'active' and u.can_raise;
    if v_uid is null then
      raise notice 'DATA PASS 11: % has no sign-in that can raise, so "%" was not saved.', l.member, l.name;
      v_skip := v_skip + 1;
      continue;
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('product_id', d.product_id, 'quantity', d.qty,
                                                 'cost_centre', d.cost_centre) order by d.sort), '[]'::jsonb)
      into v_lines
      from dp_rl d
      join public.enterprise_accounts a on a.id = d.account_id
      join public.products p on p.id = d.product_id
     where d.account_id = l.account_id and d.name = l.name
       and p.status = 'live' and 'enterprise' = any (coalesce(p.audiences, array[]::text[]))
       and exists (select 1 from public.product_markets pm where pm.product_id = p.id and pm.market_code = a.market)
       and exists (select 1 from public.product_prices pp where pp.product_id = p.id and pp.currency = a.currency)
       and exists (select 1 from public.enterprise_cost_centres c where c.id = d.cost_centre and c.account_id = d.account_id);
    continue when jsonb_array_length(v_lines) = 0;
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_res := public.save_reorder_list(null, l.name, v_lines, null);
    perform set_config('request.jwt.claims', null, true);
    v_n := v_n + 1;
  end loop;

  raise notice 'DATA PASS 11 (reorder lists): % lists saved, % not saved.', v_n, v_skip;
  insert into dp_log (area, what, n) values ('11', 'reorder lists saved', v_n);
end a11 $$;

/* ======================================================= 14. Nimbus === */

/* Its listings say what a unit is. (The persona card's "Paid in $" is a text
   fix in src/lib/demoShoppers.ts: Nimbus is paid in rupees.) */
do $$
<<a14>>
declare
  v_u integer := 0;
begin
  update public.products p
     set unit = case when p.id = 'SKU-5006' then 'kit of 25' else 'sensor' end
   where p.partner_id = 'PTR-1004' and coalesce(btrim(p.unit), '') = '';
  get diagnostics v_u = row_count;

  raise notice 'DATA PASS 14 (Nimbus): % listings given a unit.', v_u;
  insert into dp_log (area, what, n) values ('14', 'Nimbus listings given a unit', v_u);
end a14 $$;

/* ======================================================== the audit row === */

do $$
<<aud>>
declare
  v_sum    text;
begin
  select string_agg(format('%s %s: %s', d.area, d.what, d.n), '; ' order by d.at)
    into v_sum
    from dp_log d;
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-DATAPASS-20261218200000', now(), 'Database session', 'Marketplace operations',
     'Demo data pass applied', 'demo_data_pass:20261218200000', 'Configuration',
     'info',
     'Persona audit of 22 Dec 2026', left(coalesce(v_sum, 'nothing recorded'), 4000),
     'success')
  on conflict (id) do update
    set when_ts = excluded.when_ts, severity = excluded.severity,
        after_val = excluded.after_val, outcome = excluded.outcome;
end aud $$;

/* ========================================================= self-check === */

/* What the audit found blank is no longer blank. Live data that differs from
   the audit is said, never refused: every finding is a NOTICE. The nightly
   settlement is dry-run (rolled back) to say what the next night will raise. */
do $$
<<chk>>
declare
  v_n    integer;
  v_op   uuid;
  v_dry  jsonb;
  v_err  text;
  v_bad  text := '';
begin
  /* Beacon. */
  select count(*) into v_n from public.order_items i join public.products p on p.id = i.product_id where p.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon orders;'; end if;
  select count(*) into v_n from public.enquiries q where q.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon enquiries;'; end if;
  select count(*) into v_n from public.partner_endpoints e where e.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon endpoints;'; end if;
  select count(*) into v_n from public.disputes d where d.partner_id = 'PTR-1009' and d.kind = 'order';
  if v_n = 0 then v_bad := v_bad || ' Beacon disputes;'; end if;
  select count(*) into v_n from public.partner_messages m where m.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon messages;'; end if;
  select count(*) into v_n from public.support_tickets t where t.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon tickets;'; end if;
  select count(*) into v_n from public.refunds r where r.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon refunds;'; end if;
  select count(*) into v_n from public.loyalty_ledger l where l.seller_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon rewards;'; end if;
  select count(*) into v_n from public.product_reviews r join public.products p on p.id = r.product_id where p.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon reviews;'; end if;
  select count(*) into v_n from public.notification_preferences p where p.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon notification preferences;'; end if;
  select count(*) into v_n from public.notification_log l where l.partner_id = 'PTR-1009';
  if v_n = 0 then v_bad := v_bad || ' Beacon notification log;'; end if;
  select count(*) into v_n from public.partner_users u where u.partner_id = 'PTR-1009';
  if v_n < 2 then v_bad := v_bad || ' Beacon team of one;'; end if;
  select count(*) into v_n from public.products p
   where p.partner_id = 'PTR-1009' and p.status = 'live'
     and not exists (select 1 from public.product_markets m where m.product_id = p.id and m.market_code = 'KE');
  if v_n > 0 then v_bad := v_bad || ' Beacon live listings without Kenya;'; end if;

  /* Harbourpoint. */
  select count(*) into v_n from public.enquiries q where q.account_id = 'ENT-2014';
  if v_n = 0 then v_bad := v_bad || ' Harbourpoint enquiries;'; end if;
  select count(*) into v_n from public.number_resource r where r.account_id = 'ENT-2014';
  if v_n = 0 then v_bad := v_bad || ' Harbourpoint numbers;'; end if;
  select count(*) into v_n from public.enterprise_requisitions q where q.account_id = 'ENT-2014' and q.state = 'pending';
  if v_n = 0 then v_bad := v_bad || ' Harbourpoint approvals queue;'; end if;
  select count(*) into v_n from public.account_prices a where a.account_id = 'ENT-2014';
  if v_n = 0 then v_bad := v_bad || ' Harbourpoint price book;'; end if;
  select count(*) into v_n from public.account_preferences a where a.account_id = 'ENT-2014';
  if v_n = 0 then v_bad := v_bad || ' Harbourpoint preferred seller;'; end if;
  select count(*) into v_n from public.notification_preferences p
    join public.enterprise_users u on u.user_id = p.user_id where u.account_id = 'ENT-2014';
  if v_n = 0 then v_bad := v_bad || ' Harbourpoint notification preferences;'; end if;
  select count(*) into v_n from public.enterprise_users u where u.account_id = 'ENT-2014';
  if v_n < 2 then v_bad := v_bad || ' Harbourpoint team of one;'; end if;
  select count(*) into v_n from public.enterprise_sessions s where s.account_id = 'ENT-2014';
  if v_n = 0 then v_bad := v_bad || ' Harbourpoint sessions;'; end if;
  select count(*) into v_n from public.orders o where o.account_id = 'ENT-2014' and o.cost_centre is null;
  if v_n > 0 then v_bad := v_bad || ' Harbourpoint orders without a cost centre;'; end if;
  select count(*) into v_n from public.enterprise_onboarding o
   where o.account_id = 'ENT-2014' and o.state <> 'done' and o.due_on < current_date;
  if v_n > 0 then v_bad := v_bad || ' Harbourpoint overdue onboarding step;'; end if;

  /* The Kenyan shopper. */
  select count(*) into v_n from public.number_resource r
   where r.user_id = '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13' and r.state = 'assigned';
  if v_n = 0 then v_bad := v_bad || ' Kenyan shopper number;'; end if;
  select count(*) into v_n from public.esim_profile e where e.resource_id = 'ICCID-8925401000000000104';
  if v_n = 0 then v_bad := v_bad || ' Kenyan shopper eSIM;'; end if;
  select count(*) into v_n from public.identity_links l where l.user_id = '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13';
  if v_n = 0 then v_bad := v_bad || ' Kenyan shopper network link;'; end if;

  /* Risk, the calendar and the money. */
  select count(*) into v_n from public.order_risk;
  if v_n = 0 then v_bad := v_bad || ' order risk scores;'; end if;
  select count(*) into v_n from public.orders o join public.order_risk r on r.order_id = o.id
   where o.status = 'held' and r.band = 'hold';
  if v_n = 0 then v_bad := v_bad || ' a held order;'; end if;
  select count(*) into v_n from public.orders o where o.created_at >= timestamptz '2026-11-12 00:00:00+00';
  if v_n = 0 then v_bad := v_bad || ' orders after 11 Nov;'; end if;
  select count(*) into v_n from public.orders o
   where o.created_at >= timestamptz '2026-11-12 00:00:00+00' and o.status in ('placed', 'in transit');
  if v_n = 0 then v_bad := v_bad || ' recent orders still to fulfil;'; end if;
  select count(*) into v_n from public.subscriptions s join public.products p on p.id = s.product_id
   where s.status = 'active' and s.auto_renew and p.partner_id is not null and p.partner_id <> 'PTR-1009'
     and s.next_renewal < current_date and (s.ends_at is null or s.ends_at > s.next_renewal);
  if v_n > 0 then v_bad := v_bad || format(' %s seller-renewed subscriptions still past due;', v_n); end if;
  select count(*) into v_n from public.refunds r where r.decided_on is null and r.sla_due >= current_date;
  if v_n = 0 then v_bad := v_bad || ' no open refund on track;'; end if;
  select count(*) into v_n from public.support_tickets t
    join public.ticket_sla s on s.ticket_id = t.id
   where t.status in ('new', 'open', 'escalated') and s.state in ('on_track', 'at_risk');
  if v_n = 0 then v_bad := v_bad || ' no open ticket on track or at risk;'; end if;
  select count(*) into v_n from public.subscription_charge c where c.bill_id is null and c.period_start < date '2026-12-01';
  if v_n > 0 then v_bad := v_bad || format(' %s charges before December unbilled;', v_n); end if;
  select count(*) into v_n from public.enterprise_invoices i
   where i.issued >= date '2026-09-01'
     and not exists (select 1 from public.einvoice_clearance x where x.doc_kind = 'enterprise_invoice' and x.doc_id = i.id);
  if v_n > 0 then v_bad := v_bad || format(' %s invoices since September without clearance;', v_n); end if;
  select count(*) into v_n from public.order_part p
   where p.kind = 'shipped' and p.state = 'delivered' and p.delivered_on is null;
  if v_n > 0 then v_bad := v_bad || format(' %s delivered parcels undated;', v_n); end if;
  select count(*) into v_n from public.enterprise_invoices i where i.status = 'overdue';
  if v_n <> 1 then v_bad := v_bad || format(' %s overdue invoices (one is meant);', v_n); end if;
  select count(*) into v_n from public.withholding_certificate c
   where c.period_end < current_date and c.status in ('filed', 'issued') and c.certificate_no is null;
  if v_n > 0 then v_bad := v_bad || format(' %s certificates without a number;', v_n); end if;

  /* Requirements, help, lists, leftovers. */
  select count(*) into v_n from public.onboarding_requirement_versions v
    join public.onboarding_requirement_sets s on s.id = v.set_id
   where s.market <> 'default' and v.state = 'published';
  if v_n = 0 then v_bad := v_bad || ' regional requirement sets;'; end if;
  select count(*) into v_n from public.kb_faqs f where 'operator' = any (f.personas) and f.status = 'published';
  if v_n = 0 then v_bad := v_bad || ' operator FAQs;'; end if;
  select count(*) into v_n from public.reorder_lists r where r.account_id in ('ENT-2007', 'ENT-2012');
  if v_n = 0 then v_bad := v_bad || ' reorder lists;'; end if;
  select count(*) into v_n from public.loyalty_ledger l
   where (l.member = 'LM-4001' and l.ref = 'RDM-01' and l.id like 'LTX-26%')
      or (l.member = 'LM-4104' and l.ref = 'RDM-02' and l.id like 'LTX-RDX-1101-26%');
  if v_n > 0 then v_bad := v_bad || ' loyalty loops still there;'; end if;
  select count(*) into v_n from public.orders o
   where o.account_id is null and o.user_id = 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'
     and o.placed_date is null and o.vertical is null and coalesce(o.stage, 0) = 0;
  if v_n > 0 then v_bad := v_bad || ' stub orders still there;'; end if;

  if v_bad = '' then
    raise notice 'DATA PASS SELF-CHECK: everything the audit found blank now has data.';
  else
    raise notice 'DATA PASS SELF-CHECK: still blank or not as the audit expected:%', v_bad;
  end if;

  /* The next night's settlement, dry-run and rolled back. */
  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
  begin
    if not public.is_scheduler() and v_op is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    end if;
    v_dry := public.settle_to_date(current_date);
    raise exception using errcode = 'ZZ999', message = 'rolling the settlement dry run back';
  exception
    when sqlstate 'ZZ999' then null;
    when others then v_err := sqlerrm;
  end;
  perform set_config('request.jwt.claims', null, true);
  if v_err is not null then
    raise notice 'DATA PASS SELF-CHECK: the settlement dry run failed: %', v_err;
  else
    raise notice 'DATA PASS SELF-CHECK: the next nightly settlement will raise % statement(s) (Sep to Nov for the monthly sellers), with % seller(s) failing and % orphan line group(s).',
      coalesce(jsonb_array_length(v_dry -> 'today' -> 'statements'), 0),
      coalesce(jsonb_array_length(v_dry -> 'today' -> 'failed'), 0),
      coalesce(jsonb_array_length(v_dry -> 'today' -> 'orphan_lines'), 0);
  end if;
end chk $$;

commit;

notify pgrst, 'reload schema';
