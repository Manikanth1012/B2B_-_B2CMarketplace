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
 *       30 Dec 2026; six refunds decided (five by the marketplace, one by its
 *       seller) and four disputes resolved; the expired quote re-quoted by its
 *       seller (send_quote); two new tickets; the Kenyan renewals the sellers
 *       own reported through report_renewal, each signed in as the vendor's
 *       seller (B-1); five new shopper baskets paid the spec 38 way (order
 *       awaiting payment, lines priced by the triggers, start_payment as the
 *       shopper, payment_sandbox_simulate) with one failed and one cancelled
 *       payment; S03 sent on, S05 delivered, S06 released through the hold
 *       path; two of SmartBuild's July requisitions approved and ordered, the
 *       third re-raised; the July and August shopper bills paid; one December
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
    exception when others then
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
    exception when others then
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
  exception when others then
    perform set_config('request.jwt.claims', null, true);
    raise notice 'DEMO DEC 3: % was not paid: %', v_inv.id, sqlerrm;
  end;
end a3 $$;


commit;
