/*
 * The demo catches up with December: the second demo data pass.
 *
 * Scope: the read-only persona audit of 2026-12-30 (seven demo logins) and its
 * proposal in twelve parts, with the bug diagnosis (B-1 and B-3 are data, not
 * code). Applies after 20261229300000 (spec 38 part 3). Data only: no
 * function, trigger, policy or grant is created, replaced or changed.
 *
 * What it does, by part (each part is one or more sub-blocks):
 *
 *    1. The calendar. Open refunds, disputes and tickets re-dated around
 *       30 Dec 2026; four refunds decided (three by the marketplace, one by
 *       its seller) and two order disputes resolved, leaving an escalated
 *       refund, a note dispute and a statement dispute open for the
 *       integration tests; the expired quote re-quoted by its
 *       seller (send_quote); two new tickets; the Kenyan renewals the sellers
 *       own reported through report_renewal, each signed in as the vendor's
 *       seller (B-1); five new shopper baskets paid the spec 38 way (order
 *       awaiting payment, lines priced by the triggers, start_payment as the
 *       shopper, payment_sandbox_simulate) with one failed and one cancelled
 *       payment; S03 sent on, S05 delivered, S06 released through the hold
 *       path; SmartBuild's July requisitions left pending for the tests, and
 *       Harbourpoint's raised and decided signed in; the July and August
 *       shopper bills paid; one December
 *       wallet top-up per shopper through start_payment('topup').
 *    2. Saved cards: a sandbox Visa (4242) for Priya and a sandbox Mastercard
 *       (4444) for Wanjiru, through payment_sandbox_tokenise as each shopper.
 *    3. Pay on account: SmartBuild pays its overdue October invoice on the
 *       payment page (start_payment('invoice') and the sandbox).
 *    4. Business units for SmartBuild and Harbourpoint (save_business_unit,
 *       move_cost_centre_to_unit, save_unit_rules).
 *    5. Two Harbourpoint reorder lists (save_reorder_list).
 *    6. Usage: SmartBuild's December data and archive records to today
 *       (record_usage), a Beacon data meter on Harbourpoint's SIM estate
 *       (save_product_meter, attach_subscription_meter) with December records,
 *       and a Nimbus meter on a sensor listing.
 *    7. Buyer protection switched on in India and Kenya (save_protection_terms),
 *       fresh deliveries protected by the delivery triggers, one problem
 *       reported (raise_protection_dispute).
 *    8. TMF: one SmartBuild sandbox application with TMF620 (catalogue) and
 *       TMF648 (quote) subscriptions, and two token attempts.
 *    9. Reseller: Harbourpoint assigned to Beacon, two attributed business
 *       orders delivered, Wanjiru referred by BEACON-KE before she buys.
 *   10. Financing: one device plan for Priya through start_payment,
 *       financing_apply and financing_accept_offer (the sandbox financier).
 *   11. Notifications: reminder rules and steps on the dated events with
 *       their in-app templates (B-3), the abandoned-basket steps on, consent
 *       and an SMS STOP through the shopper's own functions, the night's
 *       reminders run once, and this pass's own sandbox messages played
 *       through notify_sandbox_run (attempts and receipts).
 *   12. Settlements: June to October statements approved and paid, November
 *       approved and left to pay, through their guards; GL July to November
 *       closed; the Q3 withholding certificates numbered and filed.
 *
 * Skipped on purpose (see each part): the TMF listener (tmf_register_hub
 * writes a Vault secret and needs the application's integration identity, so
 * it cannot be created disabled from here); Wanjiru's declined and referred
 * finance applications (the sandbox decides by the amount's cents, .13 and
 * .77, and no catalogue basket comes to such an amount); Beacon's attribution
 * dispute (raise_attribution_dispute needs a second reseller holding the
 * customer, and Beacon is the only reseller); a clawback (it needs a refund
 * decided on an attributed line that has been delivered and settled, which
 * this pass would have to fabricate end to end); raising SmartBuild's credit
 * limit (no amendment function: the hold is released by finance instead, as
 * the app does); the old saved-card rows without a brand (a token can only
 * come from the tokeniser, so they are left as they are and the new cards sit
 * beside them); the basket-clearing steps (email and WhatsApp: left off so
 * nothing could ever leave on a live channel if the mode is switched).
 *
 * How it runs. One transaction. Each item is its own sub-block: an item that
 * a function refuses is rolled back on its own and NOTICEd, and the rest
 * carries on. Re-runnable: fixed ids and references, `where not exists` or
 * `on conflict do nothing`, and re-dating only moves rows still dated before
 * a fixed day. Signing in is `request.jwt.claims` ({sub, role: authenticated})
 * for exactly one call or a short run of calls, and it is set back to null
 * straight after, in the exception handlers too. Where a table is written
 * directly as postgres (dates, statements, GL periods, certificates, bills,
 * reminder steps) that is because the app writes it the same way (an UPDATE
 * from its screen) or because no function exists; every constraint and
 * trigger on it still runs. Payments only ever start through start_payment and
 * end through payment_sandbox_simulate or settle_payment_attempt('cancelled');
 * no payment_attempts or consumer_payment_tokens row is inserted here.
 *
 * Safety. Payments are sandbox only (the pass checks the mode first and skips
 * every payment if it is not sandbox). Notifications are routed by the
 * router; in the sandbox notify mode they go to the sandbox channels, and
 * this pass only plays its own sandbox rows. The seeded rows on the live
 * channels ch-001 to ch-006 and channel_integration are never touched. Cards
 * are the public test numbers only (last four 4242 and 4444). No Vault
 * secret is created and no callback host is registered.
 */

begin;

create temp table if not exists dd_log (
  area text, what text, n integer, at timestamptz default clock_timestamp()
) on commit drop;

create temp table if not exists dd_flag (
  k text primary key, v text
) on commit drop;

/* The messages already on file before this pass: the pass's own messages are
   the ones not in this list (played in part 11, checked in ZZ). */
create temp table if not exists dd_nl_before on commit drop as
  select x.id from public.notification_log x;

/* ===================================================== 0. preflight === */

do $$
<<a0>>
declare
  v_op    uuid;
  v_pay   text;
  v_note  text;
begin
  if to_regprocedure('public.start_payment(text,text,text,numeric,numeric)') is null
     or to_regprocedure('public.payment_sandbox_simulate(text,text,integer)') is null
     or to_regprocedure('public.mark_enterprise_invoice_paid(text,text,date)') is null
     or to_regprocedure('public.request_refund(text,text,text,numeric,text)') is null then
    raise exception 'DEMO DEC: apply 20261229300000 (spec 38 part 3) first.';
  end if;
  if to_regprocedure('public.save_protection_terms(text,boolean,integer,integer,integer)') is null
     or to_regprocedure('public.register_account_application(text,text,text,text,boolean)') is null
     or to_regprocedure('public.assign_reseller_customer(text,text,text)') is null
     or to_regprocedure('public.financing_apply(text,text,boolean)') is null
     or to_regprocedure('public.record_usage(jsonb)') is null
     or to_regprocedure('public.notify_sandbox_run(text)') is null then
    raise exception 'DEMO DEC: apply specs 32 to 37 (usage, financing, protection, TMF, notifications, reseller) first.';
  end if;

  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
  if v_op is null then
    raise exception 'DEMO DEC: there is no operator sign-in to act as.';
  end if;
  insert into dd_flag values ('op', v_op::text) on conflict (k) do update set v = excluded.v;

  v_pay := public.payment_mode_now();
  select s.mode into v_note from public.notify_settings s where s.id;
  insert into dd_flag values ('payment_mode', v_pay) on conflict (k) do update set v = excluded.v;
  insert into dd_flag values ('notify_mode', coalesce(v_note, 'sandbox')) on conflict (k) do update set v = excluded.v;
  if v_pay is distinct from 'sandbox' then
    raise notice 'DEMO DEC 0: payments are in % mode, so every payment in this pass is skipped (the sandbox is refused in live mode).', v_pay;
  end if;
  if coalesce(v_note, 'sandbox') <> 'sandbox' then
    raise notice 'DEMO DEC 0: notifications are in % mode, so the reminders are not run and no message is played here.', v_note;
  end if;
  perform set_config('request.jwt.claims', null, true);
end a0 $$;

/* ============================================ 7a. buyer protection on === */

/* First, so that the deliveries below are protected by the delivery
   triggers as any delivery would be. The operator switches it on in India
   (shipped 7 days, activated 3, decide in 5) and Kenya (7 and 2, decide in
   5). The UAE stays off. Skipped where it already reads so. */
do $$
<<a7a>>
declare
  v_op  uuid := (select v::uuid from dd_flag where k = 'op');
  t     record;
  v_n   integer := 0;
begin
  for t in
    select * from (values ('IN', 7, 3, 5), ('KE', 7, 2, 5)) as x(market, shipped, activated, decide)
  loop
    continue when exists (select 1 from public.order_protection_terms p
                           where p.market = t.market and p.enabled
                             and p.shipped_days = t.shipped and p.activated_days = t.activated);
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      perform public.save_protection_terms(t.market, true, t.shipped, t.activated, t.decide);
      perform set_config('request.jwt.claims', null, true);
      v_n := v_n + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 7a: protection in % was not switched on: %', t.market, sqlerrm;
    end;
  end loop;
  raise notice 'DEMO DEC 7a (protection terms): % markets switched on.', v_n;
  insert into dd_log values ('7', 'protection terms switched on', v_n);
end a7a $$;

/* ===================================== 11a. reminder rules and steps === */

/* B-3: every reminders run had zero steps, because only the six basket steps
   existed and all were off. One rule per dated event the reminders know,
   in-app only (it needs no address and never leaves the app), each with its
   steps on and an in-app template per step. The app writes these tables the
   same way (remindersRepo: insert and update), and guard_rule_persona,
   guard_rule_class, guard_rule_step, guard_step_template and
   guard_template_placeholders all run. The abandoned-basket steps (in-app)
   are switched on with their rules; the clearing steps (email, WhatsApp)
   stay off. */
insert into public.notification_rules (id, persona, event_id, name, audience, kinds, throttle,
                                       severity, enabled, mandatory, why, last_sent, sort_order, class)
select v.id, v.persona, v.event_id, v.name, v.audience, array['inapp'], 'Every time', v.severity,
       true, false, v.why, null, v.sort_order, 'service'
  from (values
    ('NR-B-INV-DUE', 'enterprise', 'invoice.due', 'An invoice is falling due', 'Finance approvers', 'normal',
     'Three days before, on the day, and a week after an invoice falls due, so nobody is surprised by a hold on approvals.', 50),
    ('NR-C-SUB-RENEW', 'consumer', 'subscription.renewal', 'Your subscription renews soon', 'You', 'low',
     'A week''s notice before a subscription renews by itself.', 51),
    ('NR-B-SUB-RENEW', 'enterprise', 'subscription.renewal', 'A subscription renews soon', 'Procurement lead', 'low',
     'A week''s notice before a business subscription renews by itself.', 52),
    ('NR-B-QUOTE-EXPIRY', 'enterprise', 'quote.expiry', 'A quote is about to expire', 'Whoever asked for it', 'normal',
     'Two days before a quote runs out, so it can be accepted at the quoted price.', 53),
    ('NR-B-AGREEMENT-NOTICE', 'enterprise', 'agreement.notice', 'An agreement''s notice deadline is near', 'Procurement lead', 'normal',
     'Two weeks before the last day to give notice on an agreement.', 54)
  ) as v(id, persona, event_id, name, audience, severity, why, sort_order)
 where exists (select 1 from public.notification_events e where e.id = v.event_id and e.anchor is not null)
on conflict (id) do nothing;

insert into public.notification_rule_steps (id, rule_id, offset_days, kinds, enabled, sort_order)
select v.id, v.rule_id, v.offset_days, array['inapp'], true, v.sort_order
  from (values
    ('NRS-B-INV-DUE-M3', 'NR-B-INV-DUE', -3, 1),
    ('NRS-B-INV-DUE-0',  'NR-B-INV-DUE',  0, 2),
    ('NRS-B-INV-DUE-P7', 'NR-B-INV-DUE',  7, 3),
    ('NRS-C-SUB-RENEW-M7', 'NR-C-SUB-RENEW', -7, 1),
    ('NRS-B-SUB-RENEW-M7', 'NR-B-SUB-RENEW', -7, 1),
    ('NRS-B-QUOTE-EXPIRY-M2', 'NR-B-QUOTE-EXPIRY', -2, 1),
    ('NRS-B-AGREEMENT-NOTICE-M14', 'NR-B-AGREEMENT-NOTICE', -14, 1)
  ) as v(id, rule_id, offset_days, sort_order)
 where exists (select 1 from public.notification_rules r where r.id = v.rule_id)
on conflict (id) do nothing;

insert into public.notification_step_templates (id, step_id, kind_id, subject, body, edited_by, edited_on)
select v.step_id || '-inapp', v.step_id, 'inapp', v.subject, v.body, 'Demo data pass', date '2026-12-30'
  from (values
    ('NRS-B-INV-DUE-M3', 'Invoice {order} is due {days_left}',
     'Invoice {order} for {listing}, {amount}, is due on {anchor_date}.'),
    ('NRS-B-INV-DUE-0', 'Invoice {order} is due today',
     'Invoice {order} for {listing}, {amount}, is due today. Pay it on the payment page or arrange a transfer.'),
    ('NRS-B-INV-DUE-P7', 'Invoice {order} is a week overdue',
     'Invoice {order}, {amount}, was due on {anchor_date}. New approvals may be held until it is paid.'),
    ('NRS-C-SUB-RENEW-M7', '{listing} renews {days_left}',
     '{listing} renews on {anchor_date} at {amount}. Change or cancel it in Subscriptions before then.'),
    ('NRS-B-SUB-RENEW-M7', '{listing} renews {days_left}',
     '{listing} renews on {anchor_date} at {amount} a month. Review it in Subscriptions before then.'),
    ('NRS-B-QUOTE-EXPIRY-M2', 'Quote {order} expires {days_left}',
     'The quote for {listing} is valid until {anchor_date}. Accept it before then to keep the quoted prices.'),
    ('NRS-B-AGREEMENT-NOTICE-M14', 'Notice on {listing} is due {days_left}',
     'The last day to give notice on {listing} is {anchor_date}. After it the agreement renews on its terms.')
  ) as v(step_id, subject, body)
 where exists (select 1 from public.notification_rule_steps s where s.id = v.step_id)
on conflict (step_id, kind_id) do nothing;

/* The abandoned-basket nudges (in-app, marketing: sent only with consent). */
update public.notification_rules r set enabled = true
 where r.id in ('NR-C-BSK-ABANDONED', 'NR-B-BSK-ABANDONED') and not r.enabled;
update public.notification_rule_steps s set enabled = true
 where s.id in ('NRS-C-BSK-ABANDONED-0', 'NRS-B-BSK-ABANDONED-0') and not s.enabled
   and s.kinds = array['inapp'];

/* ================================================= 2. saved cards === */

/* A sandbox card for each shopper, from the sandbox tokeniser signed in as
   that shopper (payment_sandbox_tokenise writes the method and its token
   through save_payment_method). Public test numbers only. */
do $$
<<a2>>
declare
  c      record;
  v_n    integer := 0;
begin
  if (select v from dd_flag where k = 'payment_mode') is distinct from 'sandbox' then
    raise notice 'DEMO DEC 2: not in sandbox mode; no card saved.';
    return;
  end if;
  for c in
    select * from (values
      ('d5a4012b-56dc-4ade-ab33-a00b55a5f32e'::uuid, 'Visa', '4242', 12, 2028),
      ('7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13'::uuid, 'Mastercard', '4444', 9, 2029)
    ) as x(uid, brand, last4, m, y)
  loop
    continue when not exists (select 1 from public.profiles pr where pr.id = c.uid and pr.persona = 'consumer');
    continue when exists (select 1 from public.consumer_payment_methods pm
                           where pm.user_id = c.uid and pm.psp = 'sandbox' and pm.last4 = c.last4);
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', c.uid, 'role', 'authenticated')::text, true);
      perform public.payment_sandbox_tokenise(c.brand, c.last4, c.m, c.y);
      perform set_config('request.jwt.claims', null, true);
      v_n := v_n + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 2: the % card was not saved: %', c.brand, sqlerrm;
    end;
  end loop;
  raise notice 'DEMO DEC 2 (saved cards): % sandbox cards saved through the tokeniser.', v_n;
  insert into dd_log values ('2', 'sandbox cards saved', v_n);
end a2 $$;

/* ============================================== 3. pay on account === */

/* SmartBuild pays its overdue October invoice on the payment page, signed in
   as its procurement lead (a role that pays): start_payment('invoice') takes
   the amount from the invoice, and the sandbox succeeds it, which marks it
   paid through the settle core. The invoice falling due on 31 Dec at
   ENT-2013 becomes the overdue one tomorrow night (mark_overdue_invoices). */
do $$
<<a3>>
declare
  v_uid  uuid;
  v_inv  record;
  v_pa   jsonb;
  v_res  jsonb;
begin
  if (select v from dd_flag where k = 'payment_mode') is distinct from 'sandbox' then
    raise notice 'DEMO DEC 3: not in sandbox mode; the invoice was not paid.';
    return;
  end if;
  select u.user_id into v_uid from public.enterprise_users u
   where u.id = 'EU-2007-01' and u.status = 'active' and u.user_id is not null;
  select i.id, i.total, i.status into v_inv from public.enterprise_invoices i where i.id = 'INV-2007-202610-INR';
  if v_uid is null or v_inv.id is null or v_inv.status not in ('open', 'overdue') then
    raise notice 'DEMO DEC 3: INV-2007-202610-INR is % (or SmartBuild has no lead); nothing to pay.', coalesce(v_inv.status, 'missing');
    return;
  end if;
  begin
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_pa := public.start_payment('invoice', v_inv.id, 'card', round(v_inv.total, 2), null);
    v_res := public.payment_sandbox_simulate(v_pa ->> 'id', 'succeeded', null);
    perform set_config('request.jwt.claims', null, true);
    raise notice 'DEMO DEC 3 (pay on account): % paid on the payment page (%).', v_inv.id, v_res ->> 'state';
    insert into dd_log values ('3', 'invoices paid through start_payment', 1);
  exception
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
    perform set_config('request.jwt.claims', null, true);
    raise notice 'DEMO DEC 3: % was not paid: %', v_inv.id, sqlerrm;
  end;
end a3 $$;

/* ==================================== 1a. open work, re-dated to 30 Dec === */

/* Refunds still waiting from before 24 Dec: one in three on track (asked
   today), one at risk (due today), one breached two days ago; an escalated
   one is breached and escalated the day after its deadline. Disputes on the
   desk due before 29 Dec move to 2 to 6 January. Tickets opened before 24 Dec
   are opened again against now, so their clocks read on track, at risk or
   breached in turn. The day is fixed (30 Dec), so a re-run moves nothing. */
do $$
<<a1a>>
declare
  v_rf integer := 0;
  v_ds integer := 0;
  v_tk integer := 0;
begin
  with o as (
    select r.id, r.state, greatest(coalesce(r.sla_due - r.requested, 2), 1) as gap,
           row_number() over (order by r.id) as rn
      from public.refunds r
     where r.decided_on is null and r.requested < date '2026-12-24'
       and r.id not in ('RFN-3229', 'RFN-3204', 'RFN-3227', 'RFN-3221'))
  update public.refunds r
     set requested    = x.req,
         sla_due      = x.req + x.gap,
         escalated_on = case when r.state = 'escalated' then x.req + x.gap + 1 else r.escalated_on end
    from (select o.id, o.gap,
                 case when o.state = 'escalated' then date '2026-12-30' - o.gap - 3
                      when o.rn % 3 = 1 then date '2026-12-30'
                      when o.rn % 3 = 2 then date '2026-12-30' - o.gap
                      else date '2026-12-30' - o.gap - 2 end as req
            from o) x
   where r.id = x.id;
  get diagnostics v_rf = row_count;

  with o as (
    select d.id, greatest(coalesce(d.due_on - d.raised, 7), 2) as gap,
           row_number() over (order by d.id) as rn
      from public.disputes d
     where d.status not in ('resolved', 'rejected')
       and d.due_on < date '2026-12-29'
       and d.id not in ('DSP-2201', 'DSP-2205'))
  update public.disputes d
     set due_on = x.due,
         raised = least(greatest(x.due - x.gap, d.raised), date '2026-12-30')
    from (select o.id, o.gap, date '2027-01-01' + 1 + ((o.rn - 1) % 5)::integer as due from o) x
   where d.id = x.id;
  get diagnostics v_ds = row_count;

  with o as (
    select t.id, s.resolve_mins, s.respond_mins, t.status,
           (t.waiting_on_customer and t.waiting_since is not null) as waiting,
           row_number() over (order by t.id) as rn
      from public.support_tickets t
      join public.support_sla s on s.priority = t.priority
     where t.status in ('new', 'open', 'waiting', 'escalated')
       and t.opened_at < timestamptz '2026-12-24 00:00:00+00'),
  x as (
    select o.*, least(timestamptz '2026-12-30 09:00:00+00', now()) - make_interval(mins => (o.resolve_mins *
             case o.rn % 3 when 1 then 0.20 when 2 then 0.85 else 1.60 end)::integer) as opened
      from o)
  update public.support_tickets t
     set opened_at = x.opened,
         waiting_since = case when x.waiting
                              then x.opened + make_interval(mins => (x.resolve_mins * 0.15)::integer)
                              else t.waiting_since end
    from x
   where t.id = x.id;
  get diagnostics v_tk = row_count;

  raise notice 'DEMO DEC 1a (open work): % refunds, % disputes and % tickets re-dated around 30 Dec.', v_rf, v_ds, v_tk;
  insert into dd_log values ('1', 'refunds re-dated', v_rf), ('1', 'disputes re-dated', v_ds), ('1', 'tickets re-dated', v_tk);
end a1a $$;

/* 1b. Decisions. Three of the five escalated refunds are the marketplace's
   to decide (the operator, as Refunds does: an UPDATE of the decision, which
   guard_refund and the settlement, financing and reseller triggers act on);
   Nimbus's two escalated ones (RFN-3222, RFN-3241) stay escalated and
   re-dated, because refunds.integration reads an escalated refund in the
   book and one for PTR-1004. One waiting on Nimbus is decided by Nimbus
   (RFN-3220 and RFN-3240 stay requested). Two order disputes are closed with
   an outcome and an answer (guard_dispute); the only open note dispute
   (DSP-2213) and statement dispute (DSP-2214) stay open and are re-dated,
   because disputes.integration needs one of each. Two new tickets. */
do $$
<<a1b>>
declare
  v_op   uuid := (select v::uuid from dd_flag where k = 'op');
  v_pt   uuid;
  d      record;
  v_rn   integer := 0;
  v_dn   integer := 0;
  v_tn   integer := 0;
begin
  for d in
    select * from (values
      ('RFN-3229', 'approve', null::numeric, 'marketplace', 'Charged for a month the service was down; refunded in full.'),
      ('RFN-3204', 'decline', null, 'marketplace', 'The handset was used for three weeks and has no fault on test. Declined under the published policy.'),
      ('RFN-3227', 'approve', null, 'marketplace', 'Licences never activated on the account; refunded in full.'),
      ('RFN-3221', 'approve', null, 'seller', 'Returned unopened within the window. Refunded in full.')
    ) as x(id, decision, refunded, who, note)
  loop
    continue when not exists (select 1 from public.refunds r
                               where r.id = d.id and r.decided_on is null
                                 and r.state = case d.who when 'seller' then 'requested' else 'escalated' end);
    begin
      if d.who = 'seller' then
        select pr.id into v_pt from public.profiles pr
          join public.refunds r on r.partner_id = pr.partner_id
         where r.id = d.id and pr.persona = 'partner' order by pr.id limit 1;
        if v_pt is null then
          raise notice 'DEMO DEC 1b: % has no seller sign-in; left for the seller.', d.id;
          continue;
        end if;
        perform set_config('request.jwt.claims', json_build_object('sub', v_pt, 'role', 'authenticated')::text, true);
      else
        perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      end if;
      update public.refunds r
         set state = case d.decision when 'approve' then 'approved' when 'decline' then 'declined' else 'partial' end,
             refunded = case when d.decision = 'partial' then least(d.refunded, r.amount) end,
             decided_on = least(date '2026-12-29', current_date),
             decided_by = case d.who when 'seller' then coalesce(r.seller, 'Seller') else 'Anika Sharma' end,
             decision_note = d.note
       where r.id = d.id and r.decided_on is null;
      perform set_config('request.jwt.claims', null, true);
      v_rn := v_rn + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 1b: refund % was not decided: %', d.id, sqlerrm;
    end;
  end loop;

  for d in
    select * from (values
      ('DSP-2201', 'refunded', 'The sensors were short-shipped; the seller refunded the missing units.'),
      ('DSP-2205', 'redelivered', 'The seller re-sent the subscription activation and the customer confirmed it works.')
    ) as x(id, outcome, resolution)
  loop
    continue when not exists (select 1 from public.disputes x2 where x2.id = d.id and x2.status not in ('resolved', 'rejected'));
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      update public.disputes x2
         set status = case when d.outcome in ('upheld_seller', 'withdrawn') then 'rejected' else 'resolved' end,
             outcome = d.outcome,
             resolution = d.resolution,
             resolved_on = greatest(x2.raised, least(date '2026-12-29', current_date))
       where x2.id = d.id;
      perform set_config('request.jwt.claims', null, true);
      v_dn := v_dn + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 1b: dispute % was not closed: %', d.id, sqlerrm;
    end;
  end loop;

  insert into public.support_tickets
    (id, subject, category, priority, status, opened_by, org, owner, opened_at, sla_mins,
     breached, escalated, waiting_on_customer, messages, sort_order,
     persona, account_id, partner_id, user_id, raised_by_member, ref, channel, first_response_mins)
  select v.id, v.subject, v.category, v.priority, v.status, v.opened_by, v.org, v.owner,
         least(timestamptz '2026-12-30 08:00:00+00', now()) - make_interval(mins => v.ago), s.resolve_mins,
         false, false, false, '[]'::jsonb, 0,
         v.persona, v.account_id, v.partner_id, v.user_id, v.member, v.ref, v.channel, v.fr
    from (values
      ('SUP-DD-C-IN', 'My card payment failed but the bank shows a pending charge', 'billing', 'P3', 'open',
       'Priya Raman', 'Consumer · India', 'Support desk', 'consumer', null, null,
       'd5a4012b-56dc-4ade-ab33-a00b55a5f32e'::uuid, null, 'PAY-D3012-P02', 'Self-care portal', 90, 30),
      ('SUP-DD-B-IN', 'Our sandbox integration token says it needs binding', 'technical', 'P3', 'new',
       'SmartBuild Ltd', 'Enterprise · SmartBuild Ltd', null, 'enterprise', 'ENT-2007', null,
       null::uuid, 'EU-2007-01', null, 'Enterprise portal', 40, null)
    ) as v(id, subject, category, priority, status, opened_by, org, owner, persona, account_id, partner_id,
           user_id, member, ref, channel, ago, fr)
    join public.support_sla s on s.priority = v.priority
   where not exists (select 1 from public.support_tickets t where t.id = v.id)
  on conflict (id) do nothing;
  get diagnostics v_tn = row_count;

  raise notice 'DEMO DEC 1b (decisions): % refunds decided, % disputes closed, % new tickets.', v_rn, v_dn, v_tn;
  insert into dd_log values ('1', 'refunds decided', v_rn), ('1', 'disputes closed', v_dn), ('1', 'new tickets', v_tn);
end a1b $$;

/* 1c. The expired quote, quoted again by its seller (send_quote on a quoted
   quote is a re-quote), at the same prices, valid to 1 January, so the
   quote-expiry reminder has something to say. */
do $$
<<a1c>>
declare
  v_e     record;
  v_pt    uuid;
  v_p     jsonb;
  v_miss  integer;
begin
  select q.id, q.partner_id, q.status, q.valid_until into v_e from public.enquiries q where q.id = 'ENQ-SEED-1';
  if v_e.id is null or v_e.status <> 'quoted' or v_e.valid_until >= date '2026-12-30' then
    raise notice 'DEMO DEC 1c: ENQ-SEED-1 needs no re-quote (%, valid until %).', coalesce(v_e.status, 'missing'), v_e.valid_until;
    return;
  end if;
  select jsonb_object_agg(l.id, l.quoted_unit_price), count(*) filter (where l.quoted_unit_price is null)
    into v_p, v_miss
    from public.enquiry_lines l where l.enquiry_id = v_e.id;
  select pr.id into v_pt from public.profiles pr
   where pr.persona = 'partner' and pr.partner_id = v_e.partner_id order by pr.id limit 1;
  if v_p is null or v_miss > 0 or v_pt is null then
    raise notice 'DEMO DEC 1c: ENQ-SEED-1 has unpriced lines or no seller sign-in; not re-quoted.';
    return;
  end if;
  begin
    perform set_config('request.jwt.claims', json_build_object('sub', v_pt, 'role', 'authenticated')::text, true);
    perform public.send_quote(v_e.id, v_p, greatest(date '2027-01-01', current_date + 2),
              'Re-quoted at the same prices for the new year.');
    perform set_config('request.jwt.claims', null, true);
    insert into dd_log values ('1', 'quotes re-quoted', 1);
  exception
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
    perform set_config('request.jwt.claims', null, true);
    raise notice 'DEMO DEC 1c: ENQ-SEED-1 was not re-quoted: %', sqlerrm;
  end;
end a1c $$;

/* 1d. B-1: renewals a seller owns are left `awaiting` by the nightly job for
   the seller's report. Each Kenyan one that fell due is reported here by
   report_renewal, signed in as the vendor's seller (the marketplace on their
   behalf where the seller has no sign-in), one cycle at a time to today.
   SUB-KE-450121 stays in dollars on purpose: it belongs to Otieno, who is
   billed in dollars (his December basket ORD-D2612-S06 is in USD too), so
   re-pricing it to shillings would break guard_subscription_currency.
   SUB-KE-771744 (PlayForge Cloud Gaming, Wanjiru) is in USD too: it was
   sold in dollars, although the Kenyan shelf now prices the plan in
   shillings. Changing a customer's agreed price is the seller's decision,
   not a data fix, so it is reported as it stands; if
   guard_subscription_currency refuses its renewal, the item is NOTICEd and
   skipped. */
do $$
<<a1d>>
declare
  s       record;
  v_op    uuid := (select v::uuid from dd_flag where k = 'op');
  v_uid   uuid;
  v_due   date;
  v_k     integer;
  v_n     integer := 0;
begin
  for s in
    select x.id, x.ref, p.partner_id as vendor
      from public.subscriptions x
      join public.products p on p.id = x.product_id
     where x.ref in ('SUB-KE-770781', 'SUB-KE-771744', 'SUB-KE-450121', 'SUB-KE-770920')
       and x.status = 'active' and x.auto_renew and p.partner_id is not null
       and x.next_renewal is not null and x.next_renewal <= current_date
     order by x.ref
  loop
    v_uid := null;
    select pr.id into v_uid from public.profiles pr
     where pr.persona = 'partner' and pr.partner_id = s.vendor order by pr.id limit 1;
    v_uid := coalesce(v_uid, v_op);
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
      v_k := 0;
      loop
        select x.next_renewal into v_due from public.subscriptions x where x.id = s.id;
        exit when v_due is null or v_due > current_date;
        v_k := v_k + 1;
        exit when v_k > 3;
        perform public.report_renewal(s.ref, v_due,
          format('%s-%s', right(regexp_replace(s.vendor, '[^0-9]', '', 'g'), 4),
                 to_char(v_due, 'YYMMDD') || right(regexp_replace(s.ref, '[^0-9]', '', 'g'), 4)),
          null);
        v_n := v_n + 1;
      end loop;
      perform set_config('request.jwt.claims', null, true);
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 1d: % was not reported: %', s.ref, sqlerrm;
    end;
  end loop;
  raise notice 'DEMO DEC 1d (B-1, Kenyan renewals): % cycles reported by their sellers.', v_n;
  insert into dd_log values ('1', 'KE renewal cycles reported', v_n);
end a1d $$;

/* 1e. Shopper baskets, the spec 38 way. Each basket: the order is written as
   checkout writes it (awaiting payment, no account, its payment reference);
   its lines are priced from the catalogue and the order totalled by the
   triggers; the shopper starts the payment (start_payment, at the server's
   total); the sandbox answers (payment_sandbox_simulate), or the shopper
   cancels (settle_payment_attempt 'cancelled'). A placed basket then gets one
   part per seller, as the fulfilment screen shows it, and those due are
   delivered by their seller's part, which restates the order and fires the
   settlement, protection and reseller triggers. Wanjiru arrives through
   Beacon's link before her first basket (record_referral). Priya's device
   plan basket is part 10. Refs ORD-D3012-xxx, PAY-D3012-xxx. */
create temp table if not exists dd_shop (
  ref text primary key, uid uuid, buyer text, email text, market text, cur text, method text,
  days_ago integer, lines text, outcome text, target text, addr jsonb, referral text
) on commit drop;
insert into dd_shop values
  ('ORD-D3012-P01', 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e', 'Priya Raman', 'priya.raman@example.com', 'IN', 'INR', 'card',
   8, 'SKU-4004:1', 'succeeded', 'delivered', '{"city":"Chennai","address":"12 Besant Avenue, Adyar","country":"India"}', null),
  ('ORD-D3012-P02', 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e', 'Priya Raman', 'priya.raman@example.com', 'IN', 'INR', 'card',
   1, 'SKU-4008:2', 'failed', null, '{"city":"Chennai","address":"12 Besant Avenue, Adyar","country":"India"}', null),
  ('ORD-D3012-P03', 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e', 'Priya Raman', 'priya.raman@example.com', 'IN', 'INR', 'upi',
   0, 'SKU-5005:1', 'succeeded', 'placed', '{"city":"Chennai","address":"12 Besant Avenue, Adyar","country":"India"}', null),
  ('ORD-D3012-W01', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13', 'Wanjiru Kamau', 'wanjiru.kamau@example.com', 'KE', 'KES', 'mobile_money',
   0, 'SKU-4003:1', 'succeeded', 'delivered', '{"city":"Nairobi","address":"Riara Road, Kilimani — Apartment 4B","country":"Kenya"}', 'BEACON-KE'),
  ('ORD-D3012-W02', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13', 'Wanjiru Kamau', 'wanjiru.kamau@example.com', 'KE', 'KES', 'card',
   2, 'SKU-4008:1', 'cancelled', null, '{"city":"Nairobi","address":"Riara Road, Kilimani — Apartment 4B","country":"Kenya"}', null)
on conflict (ref) do nothing;

do $$
<<a1e>>
declare
  s        record;
  v_oid    uuid;
  v_pay    text;
  v_at     timestamptz;
  v_n      integer;
  v_amt    numeric;
  v_pa     jsonb;
  v_res    jsonb;
  v_day    date;
  v_ok     integer := 0;
  v_fail   integer := 0;
  v_canc   integer := 0;
  v_del    integer := 0;
  v_ref    integer := 0;
begin
  if (select v from dd_flag where k = 'payment_mode') is distinct from 'sandbox' then
    raise notice 'DEMO DEC 1e: not in sandbox mode; no basket was paid.';
    return;
  end if;

  for s in select * from dd_shop order by ref loop
    v_oid := md5(s.ref)::uuid;
    v_pay := replace(s.ref, 'ORD-', 'PAY-');
    continue when exists (select 1 from public.orders o where o.id = v_oid or o.order_ref = s.ref);
    continue when exists (select 1 from public.payment_attempts pa where pa.reference = v_pay);
    continue when not exists (select 1 from public.profiles pr where pr.id = s.uid and pr.persona = 'consumer');
    begin
      /* Never in the future, whenever this is applied. A referred basket is
         not back-dated at all: order_reseller_for attributes an order to a
         referral first seen on or before the order's day, and the referral
         is recorded now, just before it. */
      v_at := least(((current_date - s.days_ago) + time '10:40') at time zone 'UTC', now() - interval '10 minutes');
      if s.referral is not null then
        v_at := now();
      end if;

      /* Referred first, as the link is followed before the shopper buys. */
      if s.referral is not null then
        perform set_config('request.jwt.claims', json_build_object('sub', s.uid, 'role', 'authenticated')::text, true);
        v_res := public.record_referral(s.referral);
        perform set_config('request.jwt.claims', null, true);
        if coalesce((v_res ->> 'recorded')::boolean, false) then v_ref := v_ref + 1; end if;
      end if;

      /* 1. The basket's order, as checkout writes it; the database zeroes
            and then writes its figures (zz_zero_basket_order_totals). */
      insert into public.orders
        (id, order_ref, status, total, subtotal, tax, discount, payment_method, buyer_name, buyer_email,
         shipping_address, created_at, placed_date, seller, vertical, failed, stage, stages, user_id,
         currency, market, tax_rate, payment_ref)
      select v_oid, s.ref, 'awaiting_payment', 0, 0, 0, 0, s.method, s.buyer, s.email,
             s.addr, v_at, to_char(v_at at time zone 'UTC', 'DD Mon YYYY'),
             (select case when count(distinct coalesce(p.seller, 'Aventa Telecom')) = 1
                          then min(coalesce(p.seller, 'Aventa Telecom')) end
                from unnest(string_to_array(s.lines, ',')) x(l)
                join public.products p on p.id = split_part(x.l, ':', 1)),
             (select p.category_id from unnest(string_to_array(s.lines, ',')) x(l)
                join public.products p on p.id = split_part(x.l, ':', 1) limit 1),
             false, 0, array['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered'], s.uid,
             s.cur, s.market, coalesce((select mk.tax_rate from public.markets mk where mk.code = s.market), 0), v_pay;

      /* 2. Its lines: priced by zz_reprice_order_item, totalled by
            zz_total_order. The price written here is replaced. */
      insert into public.order_items
        (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id)
      select md5(s.ref || '-' || x.n)::uuid, v_oid, p.id, p.name, 0, split_part(x.l, ':', 2)::integer,
             coalesce(p.fulfil, 'shipped'), 'placed', s.uid
        from unnest(string_to_array(s.lines, ',')) with ordinality as x(l, n)
        join public.products p on p.id = split_part(x.l, ':', 1);
      get diagnostics v_n = row_count;
      if v_n <> array_length(string_to_array(s.lines, ','), 1) then
        raise exception 'a line of % names no listing', s.ref;
      end if;

      /* 3. The shopper starts the payment at the total the server wrote. */
      select coalesce(sum(o.total), 0) into v_amt from public.orders o where o.payment_ref = v_pay;
      perform set_config('request.jwt.claims', json_build_object('sub', s.uid, 'role', 'authenticated')::text, true);
      v_pa := public.start_payment('order', v_pay, s.method, v_amt, null);

      /* 4. The answer: the sandbox's, or the shopper's cancel. */
      if s.outcome = 'cancelled' then
        v_res := public.settle_payment_attempt(v_pa ->> 'id', 'cancelled', null, null, 'Cancelled at the payment page.');
      else
        v_res := public.payment_sandbox_simulate(v_pa ->> 'id', s.outcome, null);
      end if;
      perform set_config('request.jwt.claims', null, true);

      /* When it happened: the attempt is dated with its basket (a direct
         UPDATE of its two times as postgres; stamp_attempt_sandbox allows
         it, the sandbox flag is unchanged), never later than it really was.
         Its sandbox payment event keeps the time it was played (today): the
         event trail is the provider's record and is not rewritten. */
      update public.payment_attempts pa
         set started_at = least(v_at + interval '2 minutes', pa.started_at),
             decided_at = case when pa.decided_at is not null
                               then least(v_at + interval '3 minutes', pa.decided_at) end
       where pa.id = v_pa ->> 'id' and pa.started_at > v_at + interval '1 hour';

      if s.outcome = 'failed' then v_fail := v_fail + 1; continue; end if;
      if s.outcome = 'cancelled' then v_canc := v_canc + 1; continue; end if;
      if not exists (select 1 from public.orders o where o.id = v_oid and o.status = 'placed') then
        raise notice 'DEMO DEC 1e: % was paid but is % (held by the risk check, say); left as it is.',
          s.ref, (select o.status from public.orders o where o.id = v_oid);
        v_ok := v_ok + 1;
        continue;
      end if;
      v_ok := v_ok + 1;
      update public.orders o set stage = 1 where o.id = v_oid and coalesce(o.stage, 0) = 0;

      /* 5. One part per seller and way of fulfilling. */
      insert into public.order_part (id, order_id, seller, partner_id, kind, state, sort_order)
      select format('%s-%s', s.ref, x.k), v_oid, x.seller, x.partner_id, x.fulfil, 'placed', x.k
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

      /* 6. Delivered, by the parcel's own moves. */
      if s.target = 'delivered' then
        v_day := current_date - s.days_ago;
        update public.order_part pt
           set state = 'in transit',
               carrier = case s.market when 'IN' then 'BlueDart' else 'G4S Courier' end,
               tracking_ref = case s.market when 'IN' then 'BD' else 'G4S' end
                              || lpad((abs(hashtext(pt.id)) % 1000000000)::text, 9, '0'),
               despatched_on = least(v_day + 1, current_date)
         where pt.order_id = v_oid and pt.kind = 'shipped' and pt.state = 'placed';
        update public.order_part pt
           set state = 'delivered', delivered_on = least(v_day + 3, current_date)
         where pt.order_id = v_oid and pt.kind = 'shipped' and pt.state = 'in transit';
        update public.order_items i set status = 'delivered'
          from public.order_part pt
         where i.order_id = v_oid and i.part_id = pt.id and pt.state = 'delivered' and i.status <> 'delivered';
        update public.orders o set stage = 4 where o.id = v_oid and o.status = 'delivered' and coalesce(o.stage, 0) < 4;
        if exists (select 1 from public.orders o where o.id = v_oid and o.status = 'delivered') then
          v_del := v_del + 1;
        end if;
      end if;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 1e: basket % was not written: % (%)', s.ref, sqlerrm, sqlstate;
    end;
  end loop;

  raise notice 'DEMO DEC 1e (baskets): % paid through start_payment and the sandbox, % failed, % cancelled, % delivered; % referral recorded.',
    v_ok, v_fail, v_canc, v_del, v_ref;
  insert into dd_log values
    ('1', 'baskets paid through start_payment', v_ok), ('1', 'basket payments failed', v_fail),
    ('1', 'basket payments cancelled', v_canc), ('1', 'baskets delivered', v_del), ('9', 'shopper referrals', v_ref);
end a1e $$;

/* 1f. Stale December orders move on: S03 is despatched by its seller's part;
   S05 is delivered (and protected, part 7); S06, held by the risk check, is
   released by the marketplace through decide_held_order. */
do $$
<<a1f>>
declare
  v_op  uuid := (select v::uuid from dd_flag where k = 'op');
  v_n   integer := 0;
  v_k   integer;
begin
  begin
    update public.order_part pt
       set state = 'in transit', carrier = 'BlueDart',
           tracking_ref = 'BD' || lpad((abs(hashtext(pt.id)) % 1000000000)::text, 9, '0'),
           despatched_on = least(date '2026-12-29', current_date)
     where pt.id = 'ORD-D2612-S03-1' and pt.kind = 'shipped' and pt.state in ('placed', 'packed');
    get diagnostics v_k = row_count;
    v_n := v_n + v_k;
    update public.orders o set stage = 3
     where o.order_ref = 'ORD-D2612-S03' and o.status = 'in transit' and coalesce(o.stage, 0) < 3;
  exception
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
    raise notice 'DEMO DEC 1f: ORD-D2612-S03 was not despatched: %', sqlerrm;
  end;

  begin
    update public.order_part pt
       set state = 'delivered', delivered_on = greatest(coalesce(pt.despatched_on, current_date), least(date '2026-12-29', current_date))
     where pt.id = 'ORD-D2612-S05-1' and pt.kind = 'shipped' and pt.state = 'in transit';
    get diagnostics v_k = row_count;
    v_n := v_n + v_k;
    update public.order_items i set status = 'delivered'
      from public.order_part pt
     where pt.id = 'ORD-D2612-S05-1' and i.part_id = pt.id and pt.state = 'delivered' and i.status <> 'delivered';
    update public.orders o set stage = 4
     where o.order_ref = 'ORD-D2612-S05' and o.status = 'delivered' and coalesce(o.stage, 0) < 4;
  exception
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
    raise notice 'DEMO DEC 1f: ORD-D2612-S05 was not delivered: %', sqlerrm;
  end;

  if exists (select 1 from public.orders o where o.order_ref = 'ORD-D2612-S06' and o.status = 'held') then
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      perform public.decide_held_order('ORD-D2612-S06', 'release',
        'Called the customer on the number on file: he confirmed the order and the office address. Released.');
      perform set_config('request.jwt.claims', null, true);
      v_n := v_n + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 1f: ORD-D2612-S06 was not released: %', sqlerrm;
    end;
  end if;
  raise notice 'DEMO DEC 1f (stale orders): % moved on.', v_n;
  insert into dd_log values ('1', 'stale December orders moved on', v_n);
end a1f $$;

/* 1g and 9b. Business orders, the way the app places them. A requisition is
   raised by a member who can raise, signed in (guard_requisition and
   check_requisition_raise run, the line guards price each line), approved by
   an approver signed in (separation of duties, role, limit and the credit
   guard run, and decided_by is stamped), then ordered by
   place_requisition_order, or released by finance with release_credit_hold.
   SmartBuild's July requisitions (REQ-5512, REQ-5514, REQ-5521) stay pending
   as they are: enterprise.integration and credit.integration need two the
   lead may decide and one the lead raised. SmartBuild's new demand
   (REQ-D3012-03) is raised by its lead and needs another approver with a
   sign-in; the demo has none, so it is skipped with a NOTICE. Harbourpoint's
   two requisitions are raised by its lead, who also decides them where the
   account's own rules allow self-approval (the guard refuses otherwise, and
   the item is skipped), after Harbourpoint is assigned to Beacon (part 9), so
   the orders are attributed to the reseller; they are dated today and
   delivered. New ids REQ-D3012-nn, lines RL-D3012-nn-k. */
do $$
<<a9a>>
declare
  v_op uuid := (select v::uuid from dd_flag where k = 'op');
begin
  if exists (select 1 from public.reseller_customers c
              where c.customer_kind = 'business' and c.customer_ref = 'ENT-2014' and c.ended_reason is null) then
    return;
  end if;
  begin
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    perform public.assign_reseller_customer('PTR-1009', 'ENT-2014',
      'Harbourpoint buys its SIM estate and voice lines through Beacon; assigned at Beacon''s request, agreed with the account.');
    perform set_config('request.jwt.claims', null, true);
    insert into dd_log values ('9', 'reseller customers assigned', 1);
  exception
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
    perform set_config('request.jwt.claims', null, true);
    raise notice 'DEMO DEC 9a: Harbourpoint was not assigned to Beacon: %', sqlerrm;
  end;
end a9a $$;

create temp table if not exists dd_biz (
  req text primary key, account_id text, raised_by text, approver text,
  title text, vertical text, cost_centre text, lines text, target text
) on commit drop;
insert into dd_biz values
  ('REQ-D3012-01', 'ENT-2014', 'EU-2014-01', 'EU-2014-01', 'Kestrel K7 handsets for the Mombasa store team', 'device',
   'CC-2014-RET', 'SKU-4003:4', 'delivered'),
  ('REQ-D3012-02', 'ENT-2014', 'EU-2014-01', 'EU-2014-01', 'Asset trackers for the delivery vans', 'iot',
   'CC-2014-LOG', 'SKU-5005:6', 'delivered'),
  ('REQ-D3012-03', 'ENT-2007', 'EU-2007-01', null, 'Asset trackers for the Pune site, second batch', 'iot',
   'CC-4100', 'SKU-5005:4', 'placed')
on conflict (req) do nothing;

do $$
<<a1g>>
declare
  r        record;
  a        record;
  rr       record;
  v_op     uuid := (select v::uuid from dd_flag where k = 'op');
  v_ruid   uuid;
  v_apid   text;
  v_auid   uuid;
  v_amt    numeric;
  v_n      integer;
  v_need   text;
  v_hold   boolean;
  v_ref    text;
  v_oid    uuid;
  v_new    integer := 0;
  v_rel    integer := 0;
  v_ord    integer := 0;
  v_del    integer := 0;
begin
  for r in select * from dd_biz order by req loop
    continue when exists (select 1 from public.enterprise_requisitions q where q.id = r.req);
    /* Who raises it (a sign-in that can raise) and who decides it. */
    select u.user_id into v_ruid from public.enterprise_users u
     where u.id = r.raised_by and u.account_id = r.account_id and u.status = 'active' and u.can_raise
       and u.user_id is not null;
    v_apid := null; v_auid := null;
    if r.approver is not null then
      select u.id, u.user_id into v_apid, v_auid from public.enterprise_users u
       where u.id = r.approver and u.account_id = r.account_id and u.status = 'active' and u.user_id is not null;
    else
      select u.id, u.user_id into v_apid, v_auid
        from public.enterprise_users u join public.enterprise_roles ro on ro.id = u.role
       where u.account_id = r.account_id and u.status = 'active' and u.user_id is not null
         and u.id <> r.raised_by and (u.approves_finance or ro.approves_finance)
       order by u.sort_order, u.id limit 1;
    end if;
    if v_ruid is null or v_auid is null then
      raise notice 'DEMO DEC 1g: % skipped: % has no sign-in that can raise it, or no other approver with a sign-in can decide it.',
        r.req, r.account_id;
      continue;
    end if;
    begin
      select ea.id, ea.currency into a from public.enterprise_accounts ea where ea.id = r.account_id;
      create temp table if not exists dd_biz_line (
        req text, n integer, product_id text, name text, seller text, partner_id text, qty integer, price numeric
      ) on commit drop;
      delete from dd_biz_line where req = r.req;
      /* The price guard_requisition_line_price holds a line to: the
         account's price where one runs today (never under the floor, never
         over the book), else the book price in the account's money. */
      insert into dd_biz_line
      select r.req, x.n::integer, p.id, p.name, p.seller, p.partner_id, split_part(x.l, ':', 2)::integer,
             coalesce(
               (select least(round(pp.price, 2), greatest(round(ap.unit_price, 2), coalesce(round(pp.floor_price, 2), 0)))
                  from public.account_prices ap
                 where ap.account_id = r.account_id and ap.product_id = p.id and ap.currency = a.currency
                   and ap.starts_on <= current_date and (ap.ends_on is null or ap.ends_on >= current_date)
                 order by ap.starts_on desc limit 1),
               round(pp.price, 2))
        from unnest(string_to_array(r.lines, ',')) with ordinality as x(l, n)
        join public.products p on p.id = split_part(x.l, ':', 1)
        join public.product_prices pp on pp.product_id = p.id and pp.currency = a.currency;
      select count(*) into v_n from dd_biz_line l where l.req = r.req;
      if v_n <> array_length(string_to_array(r.lines, ','), 1) then
        raise exception '% names a product with no % price', r.req, a.currency;
      end if;
      select sum(round(l.price * l.qty, 2)) into v_amt from dd_biz_line l where l.req = r.req;
      /* The approval it needs, computed as check_requisition_raise computes
         it (need_minimum over the rules of the cost centre's unit); the
         guard checks it again on the insert. */
      select * into rr from public.unit_rules_for(public.requisition_unit(r.account_id, r.cost_centre));
      v_need := public.need_minimum(v_amt, r.vertical, rr.threshold, rr.security_signoff);

      /* Raised by the raiser, signed in: guard_requisition and
         check_requisition_raise run, and the line guards price each line. */
      perform set_config('request.jwt.claims', json_build_object('sub', v_ruid, 'role', 'authenticated')::text, true);
      insert into public.enterprise_requisitions
        (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre, amount, model, reason,
         need, policy_note, state, po_ref, sort_order, currency, quantity, credit_hold)
      values
        (r.req, r.account_id, r.raised_by, current_date, to_char(current_date, 'DD Mon'), r.title, r.vertical,
         r.cost_centre, v_amt, 'oneoff', 'Raised for ' || to_char(current_date, 'Mon YYYY') || '.',
         v_need, case when v_need = 'none' then 'Within the account''s buying rules'
                      else 'Needs ' || v_need || ' approval under the unit''s rules' end,
         'pending', 'PO-' || replace(r.account_id, 'ENT-', '') || '-' || replace(r.req, 'REQ-', ''), 900, a.currency, 1, false);
      insert into public.enterprise_requisition_lines
        (id, requisition_id, product_id, name, seller, partner_id, quantity, unit_price, line_total, sort_order)
      select format('RL-%s-%s', replace(r.req, 'REQ-', ''), l.n), r.req, l.product_id, l.name, l.seller,
             l.partner_id, l.qty, l.price, round(l.price * l.qty, 2), l.n
        from dd_biz_line l where l.req = r.req;
      v_new := v_new + 1;

      /* Decided by the approver, signed in, as the Approvals screen does:
         guard_requisition checks separation of duties (the account's
         self-approval rule), the role and the limit, and stamps decided_by;
         guard_requisition_credit decides whether it is held. */
      perform set_config('request.jwt.claims', json_build_object('sub', v_auid, 'role', 'authenticated')::text, true);
      update public.enterprise_requisitions q
         set state = 'approved', decided_on = current_date, decision_note = 'Approved.'
       where q.id = r.req and q.state = 'pending';

      /* Ordered by the marketplace, or released by finance if held. */
      select coalesce(q.credit_hold, false) into v_hold from public.enterprise_requisitions q where q.id = r.req;
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      if v_hold then
        perform public.release_credit_hold(r.req, 'Finance',
                  'Released: within the agreed plan for the account.');
        v_rel := v_rel + 1;
      else
        perform public.place_requisition_order(r.req);
      end if;
      perform set_config('request.jwt.claims', null, true);

      select o.order_ref, o.id into v_ref, v_oid from public.orders o where o.requisition_id = r.req limit 1;
      if v_ref is null then
        raise exception '% was approved but not ordered', r.req;
      end if;
      v_ord := v_ord + 1;

      /* One part per seller and way of fulfilling. Not back-dated: the
         order is dated today, on or after the Beacon assignment it is
         attributed under. */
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

      if r.target = 'delivered' then
        update public.order_part pt
           set state = 'in transit', carrier = 'G4S Courier',
               tracking_ref = 'G4S' || lpad((abs(hashtext(pt.id)) % 1000000000)::text, 9, '0'),
               despatched_on = current_date
         where pt.order_id = v_oid and pt.kind = 'shipped' and pt.state in ('placed', 'packed');
        update public.order_part pt
           set state = 'delivered', delivered_on = current_date
         where pt.order_id = v_oid and pt.kind = 'shipped' and pt.state = 'in transit';
        update public.order_items i set status = 'delivered'
          from public.order_part pt
         where i.order_id = v_oid and i.part_id = pt.id and pt.state = 'delivered' and i.status <> 'delivered';
        update public.orders o set stage = 4 where o.id = v_oid and o.status = 'delivered' and coalesce(o.stage, 0) < 4;
        if exists (select 1 from public.orders o where o.id = v_oid and o.status = 'delivered') then
          v_del := v_del + 1;
        end if;
      end if;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
        perform set_config('request.jwt.claims', null, true);
        raise notice 'DEMO DEC 1g: % was not raised and ordered: % (%)', r.req, sqlerrm, sqlstate;
    end;
  end loop;

  raise notice 'DEMO DEC 1g (business orders): % requisitions raised and approved, % released from a credit hold, % ordered, % delivered. Reseller commission on the delivered Harbourpoint orders arrives with their settlement lines, which buyer protection holds for its window (about 7 days), so it reads 0 today.',
    v_new, v_rel, v_ord, v_del;
  insert into dd_log values
    ('1', 'business requisitions raised and approved', v_new), ('1', 'released from a credit hold', v_rel),
    ('1', 'business orders placed', v_ord), ('9', 'attributed business orders delivered', v_del);
end a1g $$;

/* 1h. Shopper bills. The July and August bills still open are paid (paid in
   the last days of December); Priya's November bill stays overdue on
   purpose. There is no bill payment function yet (start_payment refuses
   bills), so the bill is marked paid as the earlier passes did; its paid
   check (paid_on with paid) and currency guard run. This is a demo fix: no
   attempt, wallet line or reference records how it was paid. */
do $$
<<a1h>>
declare
  v_id text;
  v_k  integer;
  v_n  integer := 0;
begin
  /* Wanjiru's two July bills (BILL-449288-2026-07-KES and -USD) stay open:
     twoCurrencyBuyer.integration needs her open bills in two currencies
     (re-review C4). */
  foreach v_id in array array['BILL-2026-07', 'BILL-450031-2026-08-KES'] loop
    begin
      update public.consumer_bills b
         set status = 'paid', paid_on = '28 Dec 2026'
       where b.id = v_id and b.status = 'open';
      get diagnostics v_k = row_count;
      v_n := v_n + v_k;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      raise notice 'DEMO DEC 1h: bill % was not paid: %', v_id, sqlerrm;
    end;
  end loop;
  raise notice 'DEMO DEC 1h (bills): % July and August bills paid; BILL-2026-11 and Wanjiru''s two July bills stay open.', v_n;
  insert into dd_log values ('1', 'old shopper bills paid', v_n);
end a1h $$;

/* 1i. One December top-up per shopper: start_payment('topup') on the
   shopper's own wallet, succeeded by the sandbox, which credits the wallet
   through the settle core. */
do $$
<<a1i>>
declare
  t      record;
  v_pa   jsonb;
  v_n    integer := 0;
begin
  if (select v from dd_flag where k = 'payment_mode') is distinct from 'sandbox' then
    raise notice 'DEMO DEC 1i: not in sandbox mode; no top-up.';
    return;
  end if;
  for t in
    select * from (values
      ('d5a4012b-56dc-4ade-ab33-a00b55a5f32e'::uuid, 'WAL-4100', 'upi', 2000::numeric),
      ('7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13'::uuid, 'WAL-4130', 'mobile_money', 1500::numeric)
    ) as x(uid, wallet, method, amount)
  loop
    continue when not exists (select 1 from public.wallets w where w.id = t.wallet and w.user_id = t.uid and w.state = 'active');
    continue when exists (select 1 from public.payment_attempts pa
                           where pa.wallet_id = t.wallet and pa.purpose = 'wallet_topup'
                             and pa.started_at >= timestamptz '2026-12-24 00:00:00+00');
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', t.uid, 'role', 'authenticated')::text, true);
      v_pa := public.start_payment('topup', t.wallet, t.method, t.amount, t.amount);
      perform public.payment_sandbox_simulate(v_pa ->> 'id', 'succeeded', null);
      perform set_config('request.jwt.claims', null, true);
      v_n := v_n + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 1i: % was not topped up: %', t.wallet, sqlerrm;
    end;
  end loop;
  raise notice 'DEMO DEC 1i (top-ups): % wallets topped up through start_payment.', v_n;
  insert into dd_log values ('1', 'wallet top-ups through start_payment', v_n);
end a1i $$;

/* ================================================ 4. business units === */

/* Saved by each account's procurement lead (who sets the policy, from the
   top unit) through save_business_unit, move_cost_centre_to_unit and
   save_unit_rules. A unit already on file under that name is reused. */
create temp table if not exists dd_unit (
  account_id text, member text, name text, code text, cost_centres text[], rules jsonb, sort integer
) on commit drop;
insert into dd_unit values
  ('ENT-2007', 'EU-2007-01', 'Facilities', 'FAC', array['CC-1000'],
   '{"threshold": 25000, "note": "Facilities buys its own consumables up to the threshold."}', 1),
  ('ENT-2007', 'EU-2007-01', 'IT & Security', 'ITSEC', array['CC-2200'],
   '{"threshold": 100000, "security_signoff": true, "note": "Security tools need the IT approver as well."}', 2),
  ('ENT-2007', 'EU-2007-01', 'Sites North', 'SITES-N', array['CC-4100'],
   '{"threshold": 50000, "off_contract": "reason"}', 3),
  ('ENT-2007', 'EU-2007-01', 'Sites South', 'SITES-S', array['CC-RETAIL'],
   '{"threshold": 50000}', 4),
  ('ENT-2014', 'EU-2014-01', 'Stores', 'STORES', array['CC-2014-RET', 'CC-2014-LOG'],
   '{"threshold": 150000, "note": "Store and van kit up to the threshold."}', 1),
  ('ENT-2014', 'EU-2014-01', 'Head office', 'HQ', array['CC-2014-HQ'],
   '{"security_signoff": true}', 2);

do $$
<<a4>>
declare
  u      record;
  v_uid  uuid;
  v_root text;
  v_id   text;
  v_cc   text;
  v_res  jsonb;
  v_un   integer := 0;
  v_cn   integer := 0;
  v_rn   integer := 0;
begin
  for u in select * from dd_unit order by account_id, sort loop
    select x.user_id into v_uid from public.enterprise_users x
     where x.id = u.member and x.account_id = u.account_id and x.status = 'active' and x.user_id is not null;
    select eu.id into v_root from public.enterprise_units eu where eu.account_id = u.account_id and eu.parent_id is null;
    if v_uid is null or v_root is null then
      raise notice 'DEMO DEC 4: % has no lead sign-in or no top unit; % skipped.', u.account_id, u.name;
      continue;
    end if;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
      select eu.id into v_id from public.enterprise_units eu
       where eu.account_id = u.account_id and eu.parent_id = v_root and lower(btrim(eu.name)) = lower(u.name);
      if v_id is null then
        v_res := public.save_business_unit(null, v_root, u.name, u.code);
        v_id := v_res ->> 'id';
        v_un := v_un + 1;
      end if;
      foreach v_cc in array u.cost_centres loop
        if exists (select 1 from public.enterprise_cost_centres c
                    where c.id = v_cc and c.account_id = u.account_id and c.unit_id is distinct from v_id) then
          perform public.move_cost_centre_to_unit(v_cc, v_id);
          v_cn := v_cn + 1;
        end if;
      end loop;
      if not exists (select 1 from public.enterprise_unit_rules r where r.unit_id = v_id) then
        perform public.save_unit_rules(v_id, u.rules);
        v_rn := v_rn + 1;
      end if;
      perform set_config('request.jwt.claims', null, true);
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 4: unit % of % was not saved: %', u.name, u.account_id, sqlerrm;
    end;
  end loop;
  raise notice 'DEMO DEC 4 (units): % units created, % cost centres moved, % unit rules set.', v_un, v_cn, v_rn;
  insert into dd_log values ('4', 'business units created', v_un), ('4', 'cost centres moved', v_cn), ('4', 'unit rules set', v_rn);
end a4 $$;

/* =============================================== 5. reorder lists === */

/* Harbourpoint's lead saves two lists through save_reorder_list, with lines
   only on products the account can buy today (live, sold to business, sold
   in Kenya, priced in shillings). */
create temp table if not exists dd_rl (
  account_id text, member text, name text, product_id text, qty integer, cost_centre text, sort integer
) on commit drop;
insert into dd_rl values
  ('ENT-2014', 'EU-2014-01', 'New store opening kit', 'SKU-4002', 2,  'CC-2014-RET', 1),
  ('ENT-2014', 'EU-2014-01', 'New store opening kit', 'SKU-4004', 1,  'CC-2014-RET', 2),
  ('ENT-2014', 'EU-2014-01', 'New store opening kit', 'SKU-4008', 4,  'CC-2014-RET', 3),
  ('ENT-2014', 'EU-2014-01', 'Van fleet top-up',      'SKU-5005', 10, 'CC-2014-LOG', 1),
  ('ENT-2014', 'EU-2014-01', 'Van fleet top-up',      'SKU-5007', 2,  'CC-2014-LOG', 2);

do $$
<<a5>>
declare
  l       record;
  v_uid   uuid;
  v_lines jsonb;
  v_n     integer := 0;
begin
  for l in select distinct d.account_id, d.member, d.name from dd_rl d order by 1, 3 loop
    continue when exists (select 1 from public.reorder_lists r
                           where r.account_id = l.account_id and lower(btrim(r.name)) = lower(l.name));
    select u.user_id into v_uid from public.enterprise_users u
     where u.id = l.member and u.status = 'active' and u.can_raise and u.user_id is not null;
    if v_uid is null then
      raise notice 'DEMO DEC 5: % has no sign-in that can raise; "%" not saved.', l.member, l.name;
      continue;
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('product_id', d.product_id, 'quantity', d.qty,
                                                 'cost_centre', d.cost_centre) order by d.sort), '[]'::jsonb)
      into v_lines
      from dd_rl d
      join public.enterprise_accounts a on a.id = d.account_id
      join public.products p on p.id = d.product_id
     where d.account_id = l.account_id and d.name = l.name
       and p.status = 'live' and 'enterprise' = any (coalesce(p.audiences, array[]::text[]))
       and exists (select 1 from public.product_markets pm where pm.product_id = p.id and pm.market_code = a.market)
       and exists (select 1 from public.product_prices pp where pp.product_id = p.id and pp.currency = a.currency)
       and exists (select 1 from public.enterprise_cost_centres c where c.id = d.cost_centre and c.account_id = d.account_id);
    continue when jsonb_array_length(v_lines) = 0;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
      perform public.save_reorder_list(null, l.name, v_lines, null);
      perform set_config('request.jwt.claims', null, true);
      v_n := v_n + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 5: "%" was not saved: %', l.name, sqlerrm;
    end;
  end loop;
  raise notice 'DEMO DEC 5 (reorder lists): % Harbourpoint lists saved.', v_n;
  insert into dd_log values ('5', 'reorder lists saved', v_n);
end a5 $$;

/* ====================================================== 6. usage === */

/* SmartBuild's December to today: its IoT data (Aventa's own listing, so the
   marketplace records it) takes it past the 800 GB allowance; ClearVault
   (PTR-1010) sends its archive records itself, so its Ingest log has the
   rows. Harbourpoint's SIM estate gets a Beacon data meter: Beacon prices
   it on its listing (save_product_meter), the marketplace attaches it to
   ESUB-2014-01 from 1 December (attach_subscription_meter), and Beacon sends
   December's records. Nimbus prices readings on its sensor listing. No usage
   charge is written: the 1 January jobs rate the month. Each batch is sent
   once: a re-run finds its external ids and sends nothing. */
do $$
<<a6>>
declare
  v_op    uuid := (select v::uuid from dd_flag where k = 'op');
  v_cv    uuid;
  v_bc    uuid;
  v_nb    uuid;
  v_recs  jsonb;
  v_res   jsonb;
  v_n1    integer := 0;
  v_n2    integer := 0;
  v_n3    integer := 0;
  v_m     integer := 0;
begin
  select pr.id into v_cv from public.profiles pr where pr.persona = 'partner' and pr.partner_id = 'PTR-1010' order by pr.id limit 1;
  select pr.id into v_bc from public.profiles pr where pr.persona = 'partner' and pr.partner_id = 'PTR-1009' order by pr.id limit 1;
  select pr.id into v_nb from public.profiles pr where pr.persona = 'partner' and pr.partner_id = 'PTR-1004' order by pr.id limit 1;

  /* SmartBuild data (SUB-7783), 24 Dec to today, as the marketplace. */
  select jsonb_agg(jsonb_build_object('external_id', 'DEMO-7783-' || to_char(d, 'YYYYMMDD'), 'subscription_id', 'SUB-7783',
                                      'meter', 'data', 'occurred_on', d,
                                      'quantity', 34.5 + ((extract(day from d)::integer * 7) % 9)) order by d)
    into v_recs
    from generate_series(date '2026-12-24', least(date '2026-12-31', current_date), interval '1 day') g(x),
         lateral (select g.x::date as d) dd
   where not exists (select 1 from public.usage_records r
                      where r.subscription_id = 'SUB-7783' and r.external_id = 'DEMO-7783-' || to_char(dd.d, 'YYYYMMDD'));
  if v_recs is not null and exists (select 1 from public.subscription_meters m where m.subscription_id = 'SUB-7783' and m.meter = 'data') then
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_res := public.record_usage(v_recs);
      perform set_config('request.jwt.claims', null, true);
      v_n1 := coalesce((v_res ->> 'accepted')::integer, 0);
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 6: SmartBuild data records were not sent: %', sqlerrm;
    end;
  end if;

  /* SmartBuild archive (SUB-7784), by ClearVault. */
  select jsonb_agg(jsonb_build_object('external_id', 'DEMO-7784-' || to_char(d, 'YYYYMMDD'), 'subscription_id', 'SUB-7784',
                                      'meter', 'archive', 'occurred_on', d,
                                      'quantity', 115 + ((extract(day from d)::integer * 5) % 11)) order by d)
    into v_recs
    from generate_series(date '2026-12-24', least(date '2026-12-31', current_date), interval '1 day') g(x),
         lateral (select g.x::date as d) dd
   where not exists (select 1 from public.usage_records r
                      where r.subscription_id = 'SUB-7784' and r.external_id = 'DEMO-7784-' || to_char(dd.d, 'YYYYMMDD'));
  if v_recs is not null and exists (select 1 from public.subscription_meters m where m.subscription_id = 'SUB-7784' and m.meter = 'archive') then
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', coalesce(v_cv, v_op), 'role', 'authenticated')::text, true);
      v_res := public.record_usage(v_recs);
      perform set_config('request.jwt.claims', null, true);
      v_n2 := coalesce((v_res ->> 'accepted')::integer, 0);
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 6: SmartBuild archive records were not sent: %', sqlerrm;
    end;
  end if;

  /* Harbourpoint: Beacon's data meter on its SIM estate. */
  if v_bc is not null and not exists (select 1 from public.subscription_meters m
                                       where m.subscription_id = 'ESUB-2014-01' and m.meter = 'data') then
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_bc, 'role', 'authenticated')::text, true);
      perform public.save_product_meter('SKU-7010', 'data', jsonb_build_object(
        'currency', 'KES', 'label', 'Data', 'unit', 'GB', 'included_per_unit', 1, 'included_fixed', 0,
        'tiers', jsonb_build_array(jsonb_build_object('up_to', 500, 'unit_price', 45),
                                   jsonb_build_object('up_to', null, 'unit_price', 30))));
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      perform public.attach_subscription_meter('ESUB-2014-01', 'data', jsonb_build_object('effective_from', '2026-12-01'));
      perform set_config('request.jwt.claims', null, true);
      v_m := v_m + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 6: the Harbourpoint data meter was not set up: %', sqlerrm;
    end;
  end if;
  select jsonb_agg(jsonb_build_object('external_id', 'DEMO-2014-01-' || to_char(d, 'YYYYMMDD'), 'subscription_id', 'ESUB-2014-01',
                                      'meter', 'data', 'occurred_on', d,
                                      'quantity', 6.5 + ((extract(day from d)::integer * 3) % 5) * 0.8) order by d)
    into v_recs
    from generate_series(date '2026-12-01', least(date '2026-12-31', current_date), interval '1 day') g(x),
         lateral (select g.x::date as d) dd
   where not exists (select 1 from public.usage_records r
                      where r.subscription_id = 'ESUB-2014-01' and r.external_id = 'DEMO-2014-01-' || to_char(dd.d, 'YYYYMMDD'));
  if v_recs is not null and v_bc is not null
     and exists (select 1 from public.subscription_meters m where m.subscription_id = 'ESUB-2014-01' and m.meter = 'data') then
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_bc, 'role', 'authenticated')::text, true);
      v_res := public.record_usage(v_recs);
      perform set_config('request.jwt.claims', null, true);
      v_n3 := coalesce((v_res ->> 'accepted')::integer, 0);
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 6: Harbourpoint records were not sent: %', sqlerrm;
    end;
  end if;

  /* Nimbus: readings priced on its cold-chain sensor, in rupees. */
  if v_nb is not null and not exists (select 1 from public.product_meters pm where pm.product_id = 'SKU-5003' and pm.meter = 'readings') then
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_nb, 'role', 'authenticated')::text, true);
      perform public.save_product_meter('SKU-5003', 'readings', jsonb_build_object(
        'currency', 'INR', 'label', 'Sensor readings', 'unit', 'k readings', 'included_per_unit', 50, 'included_fixed', 0,
        'tiers', jsonb_build_array(jsonb_build_object('up_to', 1000, 'unit_price', 4),
                                   jsonb_build_object('up_to', null, 'unit_price', 2.5))));
      perform set_config('request.jwt.claims', null, true);
      v_m := v_m + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 6: the Nimbus meter was not saved: %', sqlerrm;
    end;
  end if;

  raise notice 'DEMO DEC 6 (usage): % SmartBuild data, % archive and % Harbourpoint records accepted; % meters set up.',
    v_n1, v_n2, v_n3, v_m;
  insert into dd_log values
    ('6', 'SmartBuild data records', v_n1), ('6', 'SmartBuild archive records', v_n2),
    ('6', 'Harbourpoint records', v_n3), ('6', 'meters set up', v_m);
end a6 $$;

/* ========================================= 7b. a problem reported === */

/* Wanjiru reports her December charger (S05, delivered and protected by the
   delivery trigger) as not working, signed in as herself. */
do $$
<<a7b>>
declare
  v_id text;
begin
  select pr.id into v_id from public.order_protection pr
   where pr.order_ref = 'ORD-D2612-S05' and pr.state = 'protected' and pr.dispute_id is null
   order by pr.id limit 1;
  if v_id is null then
    raise notice 'DEMO DEC 7b: S05 has no open protection (already reported, or not protected); nothing raised.';
    return;
  end if;
  begin
    perform set_config('request.jwt.claims', json_build_object('sub', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13', 'role', 'authenticated')::text, true);
    perform public.raise_protection_dispute(v_id, 'faulty',
      'The charger stops after ten minutes and gets very hot to the touch.');
    perform set_config('request.jwt.claims', null, true);
    insert into dd_log values ('7', 'protection problems reported', 1);
  exception
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
    perform set_config('request.jwt.claims', null, true);
    raise notice 'DEMO DEC 7b: the problem was not reported: %', sqlerrm;
  end;
end a7b $$;

/* ======================================================== 8. TMF === */

/* SmartBuild's lead registers a sandbox application (it is issued its
   sandbox key, whose secret is never kept here), subscribes it to TMF620
   (catalogue, read) and TMF648 (quote), and the integration asks for a token
   twice: once with a wrong secret (refused) and once with the right one
   (answered "needs binding": no integration user is bound, so no token is
   issued). No listener is registered: tmf_register_hub writes a Vault
   secret and is the integration's own call, so it cannot be made disabled
   from here; the dispatcher stays with nothing to send. */
do $$
<<a8>>
declare
  v_uid   uuid;
  v_app   jsonb;
  v_ver   text;
  v_scope text[];
  v_sub   integer := 0;
  v_tok   integer := 0;
begin
  select u.user_id into v_uid from public.enterprise_users u
   where u.id = 'EU-2007-01' and u.status = 'active' and u.user_id is not null;
  if v_uid is null then
    raise notice 'DEMO DEC 8: SmartBuild has no lead sign-in; no application.';
    return;
  end if;
  if exists (select 1 from public.api_applications a where a.account_id = 'ENT-2007' and a.name = 'SmartBuild procurement sync') then
    raise notice 'DEMO DEC 8: the SmartBuild application is already on file.';
    return;
  end if;
  begin
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_app := public.register_account_application('SmartBuild procurement sync',
               'Reads the catalogue and raises quote requests from the SmartBuild ERP, in the sandbox first.',
               'Vikram Shah', 'vikram.shah@smartbuild.in', true);
    for v_ver, v_scope in
      select v.id, case when a.id = 'AP-CAT' then array(select s from unnest(a.scopes) s where s like '%:read')
                        else a.scopes end
        from public.api_versions v join public.operator_apis a on a.id = v.api_id
       where v.api_id in ('AP-CAT', 'AP-QUO') and v.lifecycle = 'current'
       order by v.api_id
    loop
      perform public.subscribe_application(v_app ->> 'application_id', v_ver, 'sandbox', v_scope, null);
      v_sub := v_sub + 1;
    end loop;
    perform set_config('request.jwt.claims', null, true);

    /* The token endpoint is anonymous: nobody is signed in for it. */
    perform public.tmf_issue_token(v_app ->> 'client_id', 'ak_sandbox_not_the_secret', null);
    perform public.tmf_issue_token(v_app ->> 'client_id', v_app ->> 'client_secret', null);
    v_tok := 2;
    v_app := null;
    insert into dd_log values ('8', 'TMF applications', 1), ('8', 'TMF subscriptions', v_sub), ('8', 'TMF token attempts', v_tok);
    raise notice 'DEMO DEC 8 (TMF): 1 sandbox application, % subscriptions, % token attempts; no listener (needs Vault and the integration).', v_sub, v_tok;
  exception
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
    perform set_config('request.jwt.claims', null, true);
    v_app := null;
    raise notice 'DEMO DEC 8: the TMF application was not set up: %', sqlerrm;
  end;
end a8 $$;

/* ================================================== 10. financing === */

/* Priya buys a Kestrel K9 Lite on a six-month device plan: the basket is
   written as checkout writes it, she starts the payment with the device plan,
   applies (financing_apply, with her consent) and the sandbox financier
   approves; she accepts the offer (financing_accept_offer), which settles
   the payment and places the order. The plan's payout comes when it is
   delivered. Wanjiru's declined and referred applications are skipped: the
   sandbox decides by the amount's cents (.13, .77) and no catalogue basket
   in shillings comes to such an amount. */
do $$
<<a10>>
declare
  v_uid  uuid := 'd5a4012b-56dc-4ade-ab33-a00b55a5f32e';
  v_ref  text := 'ORD-D3012-F01';
  v_pay  text := 'PAY-D3012-F01';
  v_oid  uuid := md5('ORD-D3012-F01')::uuid;
  v_at   timestamptz := least(((current_date - 1) + time '18:15') at time zone 'UTC', now() - interval '10 minutes');
  v_amt  numeric;
  v_pa   jsonb;
  v_ap   jsonb;
  v_ac   jsonb;
begin
  if (select v from dd_flag where k = 'payment_mode') is distinct from 'sandbox' then
    raise notice 'DEMO DEC 10: not in sandbox mode; no device plan.';
    return;
  end if;
  if exists (select 1 from public.orders o where o.id = v_oid or o.order_ref = v_ref)
     or exists (select 1 from public.payment_attempts pa where pa.reference = v_pay) then
    return;
  end if;
  begin
    insert into public.orders
      (id, order_ref, status, total, subtotal, tax, discount, payment_method, buyer_name, buyer_email,
       shipping_address, created_at, placed_date, seller, vertical, failed, stage, stages, user_id,
       currency, market, tax_rate, payment_ref)
    select v_oid, v_ref, 'awaiting_payment', 0, 0, 0, 0, 'device_plan', 'Priya Raman', 'priya.raman@example.com',
           '{"city":"Chennai","address":"12 Besant Avenue, Adyar","country":"India"}'::jsonb, v_at,
           to_char(v_at at time zone 'UTC', 'DD Mon YYYY'), p.seller, p.category_id, false, 0,
           array['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered'], v_uid,
           'INR', 'IN', coalesce((select mk.tax_rate from public.markets mk where mk.code = 'IN'), 0), v_pay
      from public.products p where p.id = 'SKU-4002';
    insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id)
    select md5(v_ref || '-1')::uuid, v_oid, p.id, p.name, 0, 1, coalesce(p.fulfil, 'shipped'), 'placed', v_uid
      from public.products p where p.id = 'SKU-4002';
    select coalesce(sum(o.total), 0) into v_amt from public.orders o where o.payment_ref = v_pay;

    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_pa := public.start_payment('order', v_pay, 'device_plan', v_amt, null);
    v_ap := public.financing_apply(v_pa ->> 'id', 'sandbox-IN-6', true);
    if v_ap ->> 'state' = 'approved' then
      v_ac := public.financing_accept_offer(v_ap ->> 'application');
    end if;
    perform set_config('request.jwt.claims', null, true);
    raise notice 'DEMO DEC 10 (financing): % applied (%), offer %; the order is %.',
      v_ref, coalesce(v_ap ->> 'state', '?'), coalesce(v_ac ->> 'state', 'not accepted'),
      (select o.status from public.orders o where o.id = v_oid);
    insert into dd_log values ('10', 'device plan applications', 1);
  exception
    when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
    when others then
    perform set_config('request.jwt.claims', null, true);
    raise notice 'DEMO DEC 10: the device plan was not set up: % (%)', sqlerrm, sqlstate;
  end;
end a10 $$;

/* ============================================== 11b. notifications === */

/* Consent through the recipient's own function (Priya for the shopper's
   basket nudge, SmartBuild's lead for the business one), and one SMS STOP
   for Wanjiru (save_my_optout, which hashes her number with the Vault salt
   that is already there; refused and skipped if it is not). Then the night's
   reminders are run once as the marketplace (run_reminders keeps its own log,
   so a re-run sends nothing twice), and this pass's own sandbox messages
   (sandbox channels only, not on file before the pass) are played twice
   through notify_sandbox_run: queued to sent, sent to delivered, with their
   attempts, receipts and costs. Nothing on a live channel is touched. */
do $$
<<a11>>
declare
  v_op   uuid := (select v::uuid from dd_flag where k = 'op');
  v_sb   uuid;
  c      record;
  l      record;
  v_res  jsonb;
  v_k    integer;
  v_con  integer := 0;
  v_opt  integer := 0;
  v_run  integer := 0;
  v_play integer := 0;
begin
  select u.user_id into v_sb from public.enterprise_users u where u.id = 'EU-2007-01' and u.user_id is not null;
  for c in
    select * from (values
      ('d5a4012b-56dc-4ade-ab33-a00b55a5f32e'::uuid, 'NR-C-BSK-ABANDONED'),
      (v_sb, 'NR-B-BSK-ABANDONED')
    ) as x(uid, rule)
  loop
    continue when c.uid is null;
    continue when exists (select 1 from public.notification_preferences p
                           where p.rule_id = c.rule and p.user_id = c.uid and p.consented_at is not null);
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', c.uid, 'role', 'authenticated')::text, true);
      perform public.save_my_marketing_consent(c.rule, array['inapp']);
      perform set_config('request.jwt.claims', null, true);
      v_con := v_con + 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 11: consent for % was not saved: %', c.rule, sqlerrm;
    end;
  end loop;

  if not exists (select 1 from public.notification_optouts o where o.kind_id = 'sms' and o.created_at >= timestamptz '2026-12-29 00:00:00+00') then
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', '7c9e1f42-3b8a-4d61-9e05-2a7f6b4c8d13', 'role', 'authenticated')::text, true);
      perform public.save_my_optout('sms', true);
      perform set_config('request.jwt.claims', null, true);
      v_opt := 1;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 11: Wanjiru''s SMS STOP was not saved: %', sqlerrm;
    end;
  end if;

  if (select v from dd_flag where k = 'notify_mode') = 'sandbox' then
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_res := public.run_reminders(current_date);
      perform set_config('request.jwt.claims', null, true);
      v_run := 1;
      raise notice 'DEMO DEC 11: the reminders ran: %', left(v_res::text, 300);
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'DEMO DEC 11: the reminders did not run: %', sqlerrm;
    end;

    for v_k in 1 .. 2 loop
      for l in
        select x.id from public.notification_log x
          join public.operator_channels oc on oc.id = x.channel_id
         where x.sandbox and oc.mode = 'sandbox' and x.state in ('queued', 'sent')
           and not exists (select 1 from dd_nl_before b where b.id = x.id)
         order by x.id
      loop
        begin
          perform public.notify_sandbox_run(l.id);
          v_play := v_play + 1;
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
          when others then
          raise notice 'DEMO DEC 11: sandbox message % was not played: %', l.id, sqlerrm;
        end;
      end loop;
    end loop;
  end if;

  raise notice 'DEMO DEC 11 (notifications): % consents, % opt-outs, reminders run %, % sandbox plays.', v_con, v_opt, v_run, v_play;
  insert into dd_log values ('11', 'marketing consents', v_con), ('11', 'SMS opt-outs', v_opt),
                            ('11', 'reminder runs', v_run), ('11', 'sandbox plays', v_play);
end a11 $$;

/* ================================================= 12. settlements === */

/* Statements move the way the desk moves them (an UPDATE of the status from
   the Settlement screen), so guard_statement_period, the exposure and
   holdback guard (guard_statement_not_negative: a statement signed off with
   its net unchanged) and dispute_from_statement all run. Each statement is
   approved first and then paid, never straight to paid. June: paid (those
   without an approver get one). July to September and October: approved,
   then paid. November: approved on 20 Dec and left to pay. A statement still
   disputed, still open or closed after 20 Dec is left as it is. A demo fix,
   as in the earlier passes: `paid` has no payout record or bank file behind
   it, so the seller screens read it as paid on the statement alone. */
do $$
<<a12>>
declare
  s      record;
  v_ap   integer := 0;
  v_pd   integer := 0;
  v_left integer := 0;
begin
  for s in
    select st.id, st.status, st.period_end, st.closed_on, st.approved_by
      from public.settlement_statements st
     where st.status in ('pending', 'approved')
       and not coalesce(st.disputed, false)
       and st.closed_on is not null and st.closed_on <= date '2026-12-20'
       and st.period_end < date '2026-12-01'
     order by st.period_end, st.id
  loop
    begin
      if s.status = 'pending' then
        update public.settlement_statements x
           set status = 'approved',
               approved_by = 'Ruben Oyelaran',
               approved_at = case when s.period_end >= date '2026-11-01'
                                  then timestamptz '2026-12-20 10:30:00+00'
                                  else ((least(s.closed_on + 5, date '2026-12-20')) + time '10:30') at time zone 'UTC' end
         where x.id = s.id and x.status = 'pending';
        v_ap := v_ap + 1;
      elsif s.approved_by is null then
        update public.settlement_statements x
           set approved_by = 'Ruben Oyelaran',
               approved_at = coalesce(x.approved_at, ((s.closed_on + 5) + time '10:30') at time zone 'UTC')
         where x.id = s.id;
      end if;
      if s.period_end < date '2026-11-01' then
        update public.settlement_statements x set status = 'paid' where x.id = s.id and x.status = 'approved';
        v_pd := v_pd + 1;
      end if;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then
      raise notice 'DEMO DEC 12: statement % was not moved: %', s.id, sqlerrm;
    end;
  end loop;
  select count(*) into v_left from public.settlement_statements st
   where st.status in ('pending', 'approved') and st.due_on < current_date;
  raise notice 'DEMO DEC 12 (statements): % approved, % paid; % still unpaid past their due date.', v_ap, v_pd, v_left;
  insert into dd_log values ('12', 'statements approved', v_ap), ('12', 'statements paid', v_pd);
end a12 $$;

/* GL July to November closed (the Ledger screen's UPDATE, with the
   closed-on and closed-by its check needs); December stays open. The Q3
   withholding certificates, now that every seller has a statement closed
   after the quarter, are numbered and filed (issued 46 days after the
   quarter) by the same rule the first pass used. */
do $$
<<a12b>>
declare
  v_gl  integer := 0;
  v_wht integer := 0;
begin
  update public.gl_periods g
     set status = 'closed', closed_on = (g.ends + 5), closed_by = 'Ruben Oyelaran'
   where g.id in ('2026-07', '2026-08', '2026-09', '2026-10', '2026-11') and g.status = 'open';
  get diagnostics v_gl = row_count;

  with c0 as (
    select c.id
      from public.withholding_certificate c
     where c.status = 'pending' and c.certificate_no is null
       and c.period_end = date '2026-09-30'
       and exists (select 1 from public.settlement_statements s
                    where s.partner_id = c.partner_id and s.closed_on > c.period_end))
  update public.withholding_certificate c
     set status = case when c.period_end + 46 <= current_date then 'issued' else 'filed' end,
         certificate_no = case c.form
             when 'Form 16A' then upper(substr(md5(c.id), 1, 7))
             when 'GSTR-8 statement' then 'AA29' || to_char(c.period_end + 31, 'MMYY')
                                          || lpad((abs(hashtext(c.id)) % 10000000)::text, 7, '0')
             when 'KRA WHT certificate' then 'KRAWHT' || to_char(c.period_end, 'YYYY')
                                             || lpad((abs(hashtext(c.id)) % 1000000)::text, 6, '0')
             else 'WHT-' || upper(substr(md5(c.id), 1, 8)) end,
         filed_on  = coalesce(c.filed_on, least(c.period_end + 31, current_date)),
         issued_on = case when c.period_end + 46 <= current_date then coalesce(c.issued_on, c.period_end + 46) else c.issued_on end
    from c0
   where c.id = c0.id;
  get diagnostics v_wht = row_count;

  raise notice 'DEMO DEC 12b (ledger): % GL periods closed; % Q3 withholding certificates numbered and filed.', v_gl, v_wht;
  insert into dd_log values ('12', 'GL periods closed', v_gl), ('12', 'Q3 certificates filed', v_wht);
end a12b $$;

/* ======================================== ZZ. the self-check (reads) === */

/* Read only: it writes nothing, so nothing is rolled back. It NOTICEs what
   each feature now holds, and raises only if a row this pass writes itself
   (the reminder rules, steps and templates) is missing or wrong, if a
   message this pass created sits on a live channel, if a sign-in was left
   set, if anon is no longer refused, or if a test row is left. */
do $$
<<zz>>
declare
  v_rules  integer;
  v_steps  integer;
  v_tpl    integer;
  v_live   integer;
  v_claims text;
  v_test   integer;
  v_anon1  boolean;
  v_anon2  boolean;
  v_anon3  boolean;
  v_hubs   integer;
  lg       record;
begin
  select count(*) into v_rules from public.notification_rules x
   where x.id in ('NR-B-INV-DUE', 'NR-C-SUB-RENEW', 'NR-B-SUB-RENEW', 'NR-B-QUOTE-EXPIRY', 'NR-B-AGREEMENT-NOTICE')
     and x.enabled and x.kinds = array['inapp'];
  select count(*) into v_steps from public.notification_rule_steps s
   where s.rule_id in ('NR-B-INV-DUE', 'NR-C-SUB-RENEW', 'NR-B-SUB-RENEW', 'NR-B-QUOTE-EXPIRY', 'NR-B-AGREEMENT-NOTICE')
     and s.enabled;
  select count(*) into v_tpl from public.notification_step_templates tt
   where tt.step_id like 'NRS-B-INV-DUE-%' or tt.step_id in ('NRS-C-SUB-RENEW-M7', 'NRS-B-SUB-RENEW-M7',
                                                          'NRS-B-QUOTE-EXPIRY-M2', 'NRS-B-AGREEMENT-NOTICE-M14');
  if v_rules <> 5 or v_steps <> 7 or v_tpl <> 7 then
    raise exception 'DEMO DEC ZZ: the reminder rules, steps or templates are not all on file (rules %, steps %, templates %; expected 5, 7, 7).',
      v_rules, v_steps, v_tpl;
  end if;

  select count(*) into v_live from public.notification_log x
   where not exists (select 1 from dd_nl_before b where b.id = x.id)
     and x.channel_id in ('ch-001', 'ch-002', 'ch-003', 'ch-004', 'ch-005', 'ch-006');
  if v_live > 0 then
    raise exception 'DEMO DEC ZZ: % messages written by this pass sit on a live channel.', v_live;
  end if;

  select count(*) into v_hubs from public.tmf_hubs h
    join public.api_applications a on a.id = h.application_id
   where a.account_id = 'ENT-2007';
  if v_hubs > 0 then
    raise exception 'DEMO DEC ZZ: SmartBuild has % TMF listeners; this pass registers none.', v_hubs;
  end if;

  v_claims := nullif(current_setting('request.jwt.claims', true), '');
  if v_claims is not null then
    raise exception 'DEMO DEC ZZ: a sign-in was left set (%).', v_claims;
  end if;

  v_anon1 := has_table_privilege('anon', 'public.payment_events', 'select');
  v_anon2 := has_function_privilege('anon', 'public.start_payment(text,text,text,numeric,numeric)', 'execute');
  v_anon3 := has_table_privilege('anon', 'public.notification_log', 'select');
  if v_anon1 or v_anon2 or v_anon3 then
    raise exception 'DEMO DEC ZZ: anon is not refused (payment_events %, start_payment %, notification_log %).', v_anon1, v_anon2, v_anon3;
  end if;

  select (select count(*) from public.orders o where o.order_ref ilike 'ORD-ZZ%' or o.order_ref ilike '%test%')
       + (select count(*) from public.payment_attempts pa where pa.id like 'PA-ZZ%' or pa.reference like 'PAY-ZZ%')
       + (select count(*) from public.api_applications a where a.name ilike 'zz%' or a.name ilike '%self-check%')
       + (select count(*) from public.notification_rules x where x.id like 'NR-SELFCHECK%' or x.id like 'NR-ZZ%')
    into v_test;
  if v_test > 0 then
    raise exception 'DEMO DEC ZZ: % ZZ or test rows are on file.', v_test;
  end if;

  raise notice 'DEMO DEC ZZ: orders 20-31 Dec %; payments started through start_payment % (sandbox succeeded %, failed %, cancelled %); payment events %.',
    (select count(*) from public.orders o where o.created_at >= timestamptz '2026-12-20 00:00:00+00'),
    (select count(*) from public.payment_attempts pa where pa.psp = 'sandbox'),
    (select count(*) from public.payment_attempts pa where pa.psp = 'sandbox' and pa.state = 'succeeded'),
    (select count(*) from public.payment_attempts pa where pa.psp = 'sandbox' and pa.state = 'failed'),
    (select count(*) from public.payment_attempts pa where pa.psp = 'sandbox' and pa.state = 'cancelled'),
    (select count(*) from public.payment_events e);
  raise notice 'DEMO DEC ZZ: sandbox saved cards %; protections % (disputed %); financing applications %, plans %.',
    (select count(*) from public.consumer_payment_methods m where m.psp = 'sandbox'),
    (select count(*) from public.order_protection p),
    (select count(*) from public.order_protection p where p.state = 'disputed'),
    (select count(*) from public.financing_applications a),
    (select count(*) from public.financing_plans p);
  raise notice 'DEMO DEC ZZ: reseller customers %, referrals %, attributed orders %, commission lines %; usage records in December %, meters %; units %, unit rules %; reorder lists %.',
    (select count(*) from public.reseller_customers c where c.ended_reason is null),
    (select count(*) from public.reseller_referrals r),
    (select count(*) from public.orders o where o.reseller_id is not null),
    (select count(*) from public.reseller_commission_lines l),
    (select count(*) from public.usage_records u where u.occurred_on >= date '2026-12-01'),
    (select count(*) from public.subscription_meters m),
    (select count(*) from public.enterprise_units u where u.parent_id is not null),
    (select count(*) from public.enterprise_unit_rules r),
    (select count(*) from public.reorder_lists l where l.account_id = 'ENT-2014');
  raise notice 'DEMO DEC ZZ: TMF applications on accounts %, subscriptions on them %, token attempts %; reminder steps on %; sandbox messages %; consents %; opt-outs %.',
    (select count(*) from public.api_applications a where a.owner_kind = 'account'),
    (select count(*) from public.operator_api_subscriptions s
       join public.api_applications a on a.id = s.application_id where a.owner_kind = 'account'),
    (select count(*) from public.tmf_token_attempts tk),
    (select count(*) from public.notification_rule_steps s where s.enabled),
    (select count(*) from public.notification_log x where x.sandbox),
    (select count(*) from public.notification_preferences p where p.consented_at is not null),
    (select count(*) from public.notification_optouts o);
  raise notice 'DEMO DEC ZZ: statements paid %, approved and unpaid %, pending %; GL periods open %; withholding pending %; bills open %.',
    (select count(*) from public.settlement_statements s where s.status = 'paid'),
    (select count(*) from public.settlement_statements s where s.status = 'approved'),
    (select count(*) from public.settlement_statements s where s.status = 'pending'),
    (select count(*) from public.gl_periods g where g.status = 'open'),
    (select count(*) from public.withholding_certificate c where c.status = 'pending'),
    (select count(*) from public.consumer_bills b where b.status = 'open');
  for lg in select l.area, l.what, l.n from dd_log l order by l.at loop
    raise notice 'DEMO DEC log: part % — %: %', lg.area, lg.what, lg.n;
  end loop;
end zz $$;

commit;
