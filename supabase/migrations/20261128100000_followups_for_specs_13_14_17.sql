/*
 * Follow-ups for specs 13, 14 and 17.
 *
 * Backlog "Follow-ups for specs 13, 14 and 17" (2026-11-28). Applies after
 * 20261127300000; independent of 20261127400000 (scheduled reminders), whose
 * `run_nightly` and basket functions this migration does not touch.
 *
 * Spec 17 (orders are records once paid):
 *
 *   1. `settle_payment_attempt` (latest copy, 20261113600000) refuses a
 *      payment whose orders come to more or less than it was for (beyond
 *      0.01 in its currency), or that carries an order in another currency.
 *      Nothing is placed: the attempt is failed with what the provider said
 *      ("Paid amount X differs from the orders' total Y") and marked
 *      `refund_due` (new column), because the provider has the money; its
 *      unpaid orders are removed, as on the bundle refusal. The operator's
 *      Orders screen lists every payment with a refund due.
 *
 *   2. A seller moving their part recalculates the order's header.
 *      `restate_order` (latest copy, 20260810000000) runs as security definer
 *      with a strict guard: for a seller, only when the part moved is their
 *      own, only the status (the one field it derives), only on an order
 *      past payment and neither held nor cancelled, and only to what
 *      `order_state_from_parts` says. It sets `aventa.restate_order` around
 *      that one update; `guard_order_fulfilment` (latest copy,
 *      20261113600000) and `guard_order_currency` (latest copy,
 *      20261127100000) let exactly that update through and nothing else
 *      (every other column unchanged, status equal to the derived one). The
 *      operator and a session with nobody signed in restate as before; any
 *      other persona (who cannot write a part) restates nothing, as before.
 *      And a part stays where it is: `guard_order_part_edit` (new) lets
 *      anyone but the operator and the schedule change only a part's state
 *      and carriage, never its order or its seller, so a seller cannot move
 *      their part onto another order to restate that order's header.
 *
 *   3. (Client) `orderOpsRepo.setLineStatus` removed: no callers, no policy.
 *
 * Spec 14 (subscription billing):
 *
 *   4. Part months. A subscription billable in an earlier month whose
 *      invoice was already raised without it gets a line on the next
 *      subscription invoice raised for its account and currency:
 *      "<name> — Part month 20–30 Sep 2026", pro rata by days from the day
 *      it started (a whole month missed reads "Month not billed at the time:
 *      Sep 2026"). A raised invoice is never changed. Only the one month
 *      before the month being billed is caught up: an older missed month is
 *      not billed automatically.
 *
 *   5. Supplementary invoices. The month before the run's own month (from
 *      August 2026), with a subscription billable in it and no subscription
 *      invoice for that account and currency at all gets one, raised by the
 *      next run, numbered `INV-<digits>-<YYYYMM>-<currency>-S2`. The rule
 *      between the two: `-S2` only when the account-month has no
 *      subscription invoice (neither `-S` nor `-S2`); otherwise the month
 *      goes on the next invoice as a part-month line. Each invoice is raised
 *      once (its id), and each subscription-month is billed once
 *      (`subscription_billed_for`, which reads the new
 *      `enterprise_invoice_lines.covers_month`, or the invoice's period for
 *      lines written before it).
 *      `bill_account_subscriptions` (latest copy, 20261126100000) does both;
 *      its header half moves to `open_subscription_invoice` and its totals
 *      to `close_subscription_invoice`, unchanged, so both kinds share them.
 *      `run_invoicing` is unchanged. A regular invoice is not raised for a
 *      month that already has its `-S2` (a back-dated run), and it bills only
 *      the subscriptions not yet billed for that month.
 *
 * Spec 13 (fraud and risk scoring):
 *
 *   6. A scoring fault leaves a trace: `order_risk.status` ('scored' or
 *      'score_failed') and `order_risk.fault` (the error). Score and band
 *      may be empty only on a failed row. Settle writes the trace in its own
 *      block, so a fault writing it still never fails a paid checkout.
 *
 *   7. (Client) The Flagged list's 30 days count from the decision.
 *
 *   8. A seller never sees an order cancelled after a fraud review (it was
 *      held from the moment it was paid, so they never saw it), nor its
 *      lines, parts or refunds (where the cancel note is). The seller read
 *      policies (latest copies: orders, order_items, order_part from
 *      20261113600000; refunds from 20260731190000) gain that clause, through
 *      `order_fraud_cancelled` / `order_ref_fraud_cancelled`.
 *
 * Idempotent, one transaction, self-check last (all of it rolled back).
 */

begin;

/* ============================================== 6. the trace of a fault -- */

alter table public.order_risk add column if not exists status text not null default 'scored';
alter table public.order_risk add column if not exists fault text;
alter table public.order_risk alter column score drop not null;
alter table public.order_risk alter column band drop not null;

alter table public.order_risk drop constraint if exists order_risk_status_check;
alter table public.order_risk add constraint order_risk_status_check
  check (status in ('scored', 'score_failed'));

alter table public.order_risk drop constraint if exists order_risk_scored_check;
alter table public.order_risk add constraint order_risk_scored_check
  check ((status = 'scored' and score is not null and band is not null)
         or (status = 'score_failed' and fault is not null));

comment on column public.order_risk.fault is
  'Why the order could not be scored when it was paid for (status score_failed). Operator only.';

/* ================================================= 1. what was charged -- */

/* A payment the provider took that the marketplace refused to place: to be
   refunded at the provider. Only a failed order payment can be. */
alter table public.payment_attempts add column if not exists refund_due boolean not null default false;
alter table public.payment_attempts drop constraint if exists payment_attempts_refund_due_check;
alter table public.payment_attempts add constraint payment_attempts_refund_due_check
  check (not refund_due or (state = 'failed' and purpose = 'order'));

comment on column public.payment_attempts.refund_due is
  'The provider took this payment but the marketplace refused to place its orders (20261128100000): refund it at the provider.';

/* Who marked the refund done at the provider, when, and how. */
alter table public.payment_attempts add column if not exists refunded_at timestamptz;
alter table public.payment_attempts add column if not exists refunded_by text;
alter table public.payment_attempts add column if not exists refund_note text;
alter table public.payment_attempts drop constraint if exists payment_attempts_refunded_check;
alter table public.payment_attempts add constraint payment_attempts_refunded_check
  check (refunded_at is null
         or (not refund_due and state = 'failed' and purpose = 'order'
             and refunded_by is not null and refund_note is not null));

/* `settle_payment_attempt`, copied from 20261113600000 (its latest
   definition). Changed only: before the orders are placed, their total is
   checked against the attempt (1); a scoring fault leaves its trace on
   `order_risk` (6); and a provider calling back again about a payment
   refused with a refund due is told so again. Same signature, so the grant
   is unchanged. */
create or replace function public.settle_payment_attempt(
  p_attempt text, p_outcome text,
  p_instrument text default null, p_gateway_ref text default null, p_reason text default null,
  /* What the financier came back with. Null on every method that is not
     financing; required on one that is, and refused below rather than by a
     constraint the client cannot read. */
  p_tenure integer default null, p_instalment numeric default null, p_financier text default null
) returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare
  a          payment_attempts%rowtype;
  w          wallets%rowtype;
  m          payment_methods%rowtype;
  mine       boolean;
  led        text;
  ceiling    numeric;
  n_orders   integer;
  v_broken   text;
  v_why      text := 'A bundle was not bought whole, so nothing was charged.';
  v_refs     text[];
  v_held     text[] := '{}';
  v_owed     numeric;
  v_count    integer;
  v_odd      integer;
  v_short    text;
begin
  if p_outcome not in ('succeeded', 'failed', 'cancelled', 'expired') then
    raise exception 'A payment is not %.', p_outcome;
  end if;

  select * into a from payment_attempts where id = p_attempt for update;
  if not found then
    raise exception 'There is no payment %.', p_attempt;
  end if;

  select * into m from payment_methods where id = a.method_id;

  /* Who is allowed to answer for this payment. A top-up hangs off the wallet's
     owner; an order payment off whoever started it, because an order has no
     wallet to ask. */
  if a.purpose = 'wallet_topup' then
    select * into w from wallets where id = a.wallet_id for update;
    if not found then
      raise exception 'That payment is against a wallet that no longer exists.';
    end if;
    mine := (w.user_id = auth.uid())
         or (w.account_id is not null and w.account_id = current_account_id());
  else
    mine := (a.user_id = auth.uid());
  end if;

  if not mine then
    raise exception 'That payment is not yours.';
  end if;

  if a.state <> 'initiated' then
    /* Not an error. A provider calling back twice is ordinary, and the second
       call must find the first call's answer rather than a failure. */
    /* A payment refused with a refund due (20261128100000) says so again,
       so a provider retrying is shown the same outcome. */
    if a.refund_due then
      return jsonb_build_object(
        'already', true, 'state', a.state, 'reference', a.reference,
        'note', a.failure_reason, 'reason', a.failure_reason, 'refund_due', true);
    end if;
    return jsonb_build_object(
      'already', true, 'state', a.state, 'reference', a.reference,
      'note', format('Payment %s was already %s.', a.reference, a.state));
  end if;

  /* A financier that approved somebody has to say on what. Refused here, in
     words, rather than leaving the trigger to raise a constraint message at a
     customer who is looking at a confirmation screen. */
  if p_outcome = 'succeeded' and m.financed and p_tenure is null then
    raise exception
      '% came back approved without saying over how long. A plan with no tenure cannot be put on an order.',
      m.label;
  end if;

  if p_outcome <> 'succeeded' then
    update payment_attempts
       set state = p_outcome,
           decided_at = now(),
           gateway_ref = coalesce(p_gateway_ref, gateway_ref),
           instrument = coalesce(p_instrument, instrument),
           failure_reason = case when p_outcome = 'failed'
                                 then coalesce(nullif(trim(p_reason), ''), 'The provider refused the payment and gave no reason.')
                                 else p_reason end
     where id = a.id;
    return jsonb_build_object('already', false, 'state', p_outcome, 'reference', a.reference);
  end if;

  /* ------------------------------------------------------------- an order */
  if a.purpose = 'order' then
    /* Bought whole. A shopper's bundle arrives as one order per seller, so no
       single order can hold it; this payment's orders together must. Each
       selection on them is locked first, so two payments for the same bundle
       settle one after the other and the second sees the first's orders. */
    perform 1 from bundle_selections bs
     where bs.id in (select oi.bundle_selection_id
                       from order_items oi join orders o on o.id = oi.order_id
                      where o.payment_ref = a.reference and o.status = 'awaiting_payment'
                        and oi.bundle_selection_id is not null)
     order by bs.id
       for update;

    select string_agg(distinct t.name, ', ') into v_broken
      from bundle_selections bs
      join bundle_templates t on t.id = bs.template_id
     where bs.id in (select oi.bundle_selection_id
                       from order_items oi join orders o on o.id = oi.order_id
                      where o.payment_ref = a.reference and o.status = 'awaiting_payment'
                        and oi.bundle_selection_id is not null)
       and (
         /* A part that is not on this payment's orders, at its quantity. */
         exists (select 1 from bundle_selection_lines l
                  where l.selection_id = bs.id
                    and not exists (select 1 from order_items oi join orders o on o.id = oi.order_id
                                     where o.payment_ref = a.reference and o.status = 'awaiting_payment'
                                       and oi.bundle_selection_id = bs.id
                                       and oi.product_id = l.product_id
                                       and oi.quantity = l.quantity))
         /* Or a part already ordered on an order that is not waiting to be paid. */
         or exists (select 1 from order_items oi join orders o on o.id = oi.order_id
                     where oi.bundle_selection_id = bs.id
                       and o.status <> 'awaiting_payment'));

    if v_broken is not null then
      update payment_attempts
         set state = 'failed', decided_at = now(),
             gateway_ref = coalesce(p_gateway_ref, gateway_ref),
             instrument = coalesce(p_instrument, instrument),
             failure_reason = v_why
       where id = a.id;

      select array_agg(o.order_ref) into v_refs
        from orders o
       where o.payment_ref = a.reference and o.status = 'awaiting_payment';

      /* Nothing was charged, so there is nothing to keep: as
         `expire_stale_payments` does for a payment nobody answered. */
      delete from order_items oi
       using orders o
       where oi.order_id = o.id
         and o.payment_ref = a.reference
         and o.status = 'awaiting_payment';

      delete from orders
       where payment_ref = a.reference
         and status = 'awaiting_payment';

      /* Checkout writes a monthly part's subscription with its order. One that
         has never been charged goes with the order, or it would renew a
         purchase that did not happen, and block the retry as a duplicate. */
      if v_refs is not null then
        delete from subscriptions sb
         where sb.ref = any(v_refs)
           and sb.user_id is not distinct from a.user_id
           and not exists (select 1 from subscription_charge c where c.subscription_id = sb.id);
      end if;

      return jsonb_build_object('already', false, 'state', 'failed', 'reference', a.reference,
        'note', v_why, 'reason', v_why, 'bundles', v_broken);
    end if;

    /* What was charged is what the orders come to (20261128100000). Orders
       in another money, or a total more than a cent away from the payment,
       are refused before anything is placed: the attempt is failed and
       marked `refund_due` (the provider took the money), and its unpaid
       orders are removed, as on the bundle refusal above. */
    select coalesce(sum(o.total), 0), count(*), count(*) filter (where o.currency is distinct from a.currency)
      into v_owed, v_count, v_odd
      from orders o
     where o.payment_ref = a.reference and o.status = 'awaiting_payment';
    if v_count > 0 and (v_odd > 0 or abs(v_owed - a.amount) > 0.01) then
      if v_odd > 0 then
        v_short := format('Paid amount %s %s differs from the orders'' total: %s of the orders on it are in another currency. Nothing was placed; the payment is to be refunded at the provider.',
                          round(a.amount, 2), a.currency, v_odd);
      else
        /* Both to two places: an order total stored as 25 reads "25.00". */
        v_short := format('Paid amount %s %s differs from the orders'' total %s %s. Nothing was placed; the payment is to be refunded at the provider.',
                          round(a.amount, 2), a.currency, round(v_owed, 2), a.currency);
      end if;

      update payment_attempts
         set state = 'failed', decided_at = now(),
             gateway_ref = coalesce(p_gateway_ref, gateway_ref),
             instrument = coalesce(p_instrument, instrument),
             failure_reason = v_short,
             refund_due = true
       where id = a.id;

      select array_agg(o.order_ref) into v_refs
        from orders o
       where o.payment_ref = a.reference and o.status = 'awaiting_payment';

      delete from order_items oi
       using orders o
       where oi.order_id = o.id
         and o.payment_ref = a.reference
         and o.status = 'awaiting_payment';

      delete from orders
       where payment_ref = a.reference
         and status = 'awaiting_payment';

      if v_refs is not null then
        delete from subscriptions sb
         where sb.ref = any(v_refs)
           and sb.user_id is not distinct from a.user_id
           and not exists (select 1 from subscription_charge c where c.subscription_id = sb.id);
      end if;

      return jsonb_build_object('already', false, 'state', 'failed', 'reference', a.reference,
        'note', v_short, 'reason', v_short, 'refund_due', true);
    end if;

    update orders
       set status = 'placed',
           payment_method = a.method_id
     where payment_ref = a.reference
       and status = 'awaiting_payment';
    get diagnostics n_orders = row_count;

    if n_orders = 0 then
      update payment_attempts
         set state = 'failed', decided_at = now(),
             gateway_ref = coalesce(p_gateway_ref, gateway_ref),
             instrument = coalesce(p_instrument, instrument),
             failure_reason = 'The basket this paid for is no longer waiting to be paid. Nothing was charged.'
       where id = a.id;
      return jsonb_build_object('already', false, 'state', 'failed', 'reference', a.reference,
        'note', 'There was nothing left to pay for.');
    end if;

    /* Scored, and held where the band is `hold`: each shopper order on this
       payment. One order's scoring fault is caught on its own, so it rolls
       back only that order's score and hold; the order stays placed. */
    <<risk>>
    declare
      v_o  record;
      v_s  jsonb;
    begin
      for v_o in
        select o.id, o.order_ref
          from orders o
         where o.payment_ref = a.reference and o.status = 'placed' and o.account_id is null
         order by o.order_ref
      loop
        begin
          v_s := public.score_order(v_o.id);
          insert into public.order_risk (order_id, score, band, reasons, scored_at)
          values (v_o.id, (v_s ->> 'score')::integer, v_s ->> 'band', coalesce(v_s -> 'reasons', '[]'::jsonb), now())
          on conflict (order_id) do update
            set score = excluded.score, band = excluded.band, reasons = excluded.reasons, scored_at = excluded.scored_at;
          if v_s ->> 'band' = 'hold' then
            /* The one write allowed to put an order on hold. */
            perform set_config('aventa.risk_decision', 'on', true);
            update public.orders set status = 'held' where id = v_o.id and status = 'placed';
            perform set_config('aventa.risk_decision', 'off', true);
            v_held := v_held || v_o.order_ref::text;
          end if;
        exception when others then
          raise warning 'Order % was placed without a risk score: % (%)', v_o.order_ref, sqlerrm, sqlstate;
          /* The trace (20261128100000): a row saying the scoring failed and
             why, for the Risk screen. In its own block, so a fault writing
             the trace still never fails a paid checkout. */
          <<trace>>
          declare
            v_fault text := left(format('%s (%s)', sqlerrm, sqlstate), 500);
          begin
            insert into public.order_risk (order_id, score, band, reasons, scored_at, status, fault)
            values (v_o.id, null, null, '[]'::jsonb, now(), 'score_failed', v_fault)
            on conflict (order_id) do nothing;
          exception when others then
            raise warning 'Order % has no trace of its scoring fault: %', v_o.order_ref, sqlerrm;
          end trace;
        end;
      end loop;
    end risk;

    update payment_attempts
       set state = 'succeeded', decided_at = now(),
           gateway_ref = coalesce(p_gateway_ref, gateway_ref),
           instrument = coalesce(p_instrument, instrument),
           tenure_months = p_tenure,
           /* Divided here only where the financier did not say. A plan that
              carries interest states its own instalment, and computing one
              would under-report what the customer agreed to. */
           instalment = case when p_tenure is null then null
                             else coalesce(p_instalment, round(a.amount / p_tenure, 2)) end,
           financier = p_financier
     where id = a.id;

    return jsonb_build_object('already', false, 'state', 'succeeded',
                              'reference', a.reference, 'orders', n_orders,
                              'tenure_months', p_tenure, 'held', to_jsonb(v_held));
  end if;

  /* -------------------------------------------------------------- a wallet */
  /* The ceiling is checked here and not only when the form opened. A customer
     can be away at the provider for two minutes, and a refund landing in that
     window is exactly how a wallet ends up over its limit. */
  select max_balance into ceiling from wallet_limits where currency = w.currency;
  if ceiling is not null and w.balance + a.amount > ceiling then
    update payment_attempts
       set state = 'failed', decided_at = now(),
           gateway_ref = coalesce(p_gateway_ref, gateway_ref),
           instrument = coalesce(p_instrument, instrument),
           failure_reason = format(
             'The wallet reached %s while this payment was with the provider, and crediting it would pass the %s ceiling. Nothing was charged.',
             w.balance, ceiling)
     where id = a.id;
    return jsonb_build_object('already', false, 'state', 'failed', 'reference', a.reference,
      'note', 'The payment was not applied — the wallet would have passed its ceiling.');
  end if;

  led := 'W' || a.id;

  insert into wallet_ledger (id, wallet_id, when_date, source, what, amount, pot, ref, sort_order)
  values (led, w.id, current_date, 'topup',
          format('Top-up by %s', coalesce(p_instrument, a.instrument, 'card')),
          a.amount, 'cash', a.reference, 999);

  update wallets
     set cash = cash + a.amount,
         last_move = current_date
   where id = w.id;

  update payment_attempts
     set state = 'succeeded', decided_at = now(), ledger_id = led,
         gateway_ref = coalesce(p_gateway_ref, gateway_ref),
         instrument = coalesce(p_instrument, instrument)
   where id = a.id;

  return jsonb_build_object('already', false, 'state', 'succeeded',
                            'reference', a.reference, 'ledger_id', led);
end $function$;

grant execute on function public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text)
  to authenticated;

/* The operator marks a refund done at the provider: the payment leaves the
   "Refund at the provider" list, with who, when and how kept on it and in
   the audit trail. Operator only; a note is required; only a payment with a
   refund due. */
create or replace function public.mark_provider_refund_done(p_attempt_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<mr>>
declare
  a      public.payment_attempts%rowtype;
  v_note text := nullif(trim(coalesce(p_note, '')), '');
  v_by   text;
  v_at   timestamptz := now();
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace marks a refund done at the provider.';
  end if;
  if v_note is null then
    raise exception 'Say how it was refunded. Marking a refund done at the provider needs a note.';
  end if;

  select * into a from public.payment_attempts pa where pa.id = p_attempt_id for update;
  if not found then
    raise exception 'There is no payment %.', coalesce(p_attempt_id, '(no id)');
  end if;
  if a.refunded_at is not null then
    raise exception 'Payment % was already marked refunded at the provider on %.',
      a.reference, to_char(a.refunded_at, 'DD Mon YYYY');
  end if;
  if not a.refund_due then
    raise exception 'Payment % has no refund due at the provider.', a.reference;
  end if;

  v_by := public.risk_operator_name();

  update public.payment_attempts pa
     set refund_due = false, refunded_at = mr.v_at, refunded_by = mr.v_by, refund_note = mr.v_note
   where pa.id = a.id;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    (format('AUD-%s-%s', to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS'), substr(md5(random()::text), 1, 6)),
     v_at, v_by, 'Marketplace operations', 'Marked a refund done at the provider', a.reference, 'Settlement', 'info',
     format('Refund due at the provider: %s %s', a.amount, a.currency),
     format('Refunded at the provider — %s', v_note), 'success');

  return jsonb_build_object('id', a.id, 'reference', a.reference,
                            'refunded_at', v_at, 'refunded_by', v_by, 'note', v_note);
end $$;

comment on function public.mark_provider_refund_done(text, text) is
  'The operator marks a refused payment as refunded at the provider (refund_due off; who, when and the note kept; audited). A note is required.';

revoke all on function public.mark_provider_refund_done(text, text) from public, anon;
grant execute on function public.mark_provider_refund_done(text, text) to authenticated;

/* ============================================ 2. the header follows -- */

/* `restate_order`, copied from 20260810000000 (its latest definition).
   Changed: security definer, with the guard described above. A seller has no
   update policy on orders (since 20260810000000), so the old update, run as
   the seller, matched nothing and the header stayed stale. */
create or replace function public.restate_order()
returns trigger language plpgsql security definer set search_path = public as $$
<<ro>>
declare
  v_order   uuid := coalesce(new.order_id, old.order_id);
  v_partner text := coalesce(new.partner_id, old.partner_id);
  v_persona text := public.current_persona();
  v_status  text;
  v_derived text;
begin
  if v_persona is distinct from 'partner' then
    /* The operator (whose policy lets them write the header anyway) and a
       session with nobody signed in (a seed, a data fix), as before. Anybody
       else cannot write a part, and restated nothing before either. */
    if v_persona is null or v_persona = 'operator' then
      update public.orders
         set status = public.order_state_from_parts(ro.v_order)
       where id = ro.v_order;
    end if;
    return null;
  end if;

  /* A seller: a move of their own part, where it already was, or nothing. */
  if tg_op <> 'UPDATE'
     or new.order_id is distinct from old.order_id
     or new.partner_id is distinct from old.partner_id then
    raise exception 'A seller moves their part along; it stays on its order and with its seller.';
  end if;
  if v_partner is null or v_partner is distinct from public.current_partner_id() then
    raise exception 'Only a seller''s own part moves the order it is on.';
  end if;

  select o.status into v_status from public.orders o where o.id = ro.v_order for update;
  if not found or v_status in ('awaiting_payment', 'held', 'cancelled') then
    /* Not paid, being checked, or cancelled: none of these is the parts' to say. */
    return null;
  end if;

  v_derived := public.order_state_from_parts(ro.v_order);
  if v_derived is distinct from v_status then
    perform set_config('aventa.restate_order', 'on', true);
    update public.orders o set status = ro.v_derived where o.id = ro.v_order;
    perform set_config('aventa.restate_order', 'off', true);
  end if;
  return null;
end $$;

revoke all on function public.restate_order() from public, anon, authenticated;

drop trigger if exists zz_restate_order on public.order_part;
create trigger zz_restate_order
  after insert or update or delete on public.order_part
  for each row execute function public.restate_order();

/* What a part may have changed, by anyone but the operator and the schedule:
   its state and its carriage (what `movePart` writes: state, carrier,
   tracking_ref, despatched_on, delivered_on). `partner_move_own_part`
   (20260810000000) keeps the part the seller's own; this keeps it on its
   order and the rest of it as it was. New; nothing replaced. */
create or replace function public.guard_order_part_edit()
returns trigger language plpgsql security definer set search_path = public as $$
<<gp>>
declare
  v_persona text := public.current_persona();
  v_moves   text[] := array['state', 'carrier', 'tracking_ref', 'despatched_on', 'delivered_on'];
begin
  if v_persona is null or v_persona = 'operator' then
    return new;
  end if;
  if new.order_id is distinct from old.order_id or new.partner_id is distinct from old.partner_id then
    raise exception 'Part % stays on its order and with its seller. Only how far it has got, and how it travels, may change.',
      old.id;
  end if;
  if (to_jsonb(new) - gp.v_moves) is distinct from (to_jsonb(old) - gp.v_moves) then
    raise exception 'Only how far part % has got, and how it travels, are the seller''s to change.', old.id;
  end if;
  return new;
end $$;

revoke all on function public.guard_order_part_edit() from public, anon, authenticated;

drop trigger if exists a_guard_order_part_edit on public.order_part;
create trigger a_guard_order_part_edit
  before update on public.order_part
  for each row execute function public.guard_order_part_edit();

/* `guard_order_fulfilment`, copied from 20261113600000 (its latest
   definition). Changed only: the restatement above passes, and only when it
   changes nothing but the status, to what the parts say. */
create or replace function guard_order_fulfilment() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  /* `is distinct from` rather than `<>`: with no signed-in user this is null,
     and `null <> 'partner'` is null, which is not true, which means the early
     return never happens and a job with no persona is told it does not supply
     anything. */
  if current_persona() is distinct from 'partner' then
    return new;
  end if;

  /* The header restated from the seller's own part (`restate_order` sets the
     flag around that one update): the status alone, to what the parts say,
     and nothing else changed. Anything else under the flag is refused. */
  if coalesce(current_setting('aventa.restate_order', true), '') = 'on' then
    if (to_jsonb(new) - 'status') = (to_jsonb(old) - 'status')
       and new.status is not distinct from public.order_state_from_parts(new.id) then
      return new;
    end if;
    raise exception 'An order''s header is restated from its parts: only its status, to what the parts say.';
  end if;

  if old.status = 'held'
     and (new.status is distinct from old.status
          or new.stage is distinct from old.stage
          or new.failed is distinct from old.failed)
     and coalesce(current_setting('aventa.risk_decision', true), '') <> 'on' then
    raise exception '% is not ready to be fulfilled yet. The marketplace will release it to you.', old.order_ref;
  end if;

  if not partner_supplies_order(new.id) then
    raise exception 'You supply nothing on %, so it is not yours to fulfil.', old.order_ref;
  end if;
  if not partner_alone_on_order(new.id) then
    raise exception '% carries another seller''s lines as well as yours. Marking the whole order would speak for them too — the marketplace moves a shared order on when every seller has.',
      old.order_ref;
  end if;

  if new.total is distinct from old.total
     or new.subtotal is distinct from old.subtotal
     or new.tax is distinct from old.tax
     or new.discount is distinct from old.discount
     or new.currency is distinct from old.currency
     or new.market is distinct from old.market
     or new.tax_rate is distinct from old.tax_rate
     or new.buyer_name is distinct from old.buyer_name
     or new.buyer_email is distinct from old.buyer_email
     or new.shipping_address is distinct from old.shipping_address
     or new.account_id is distinct from old.account_id
     or new.user_id is distinct from old.user_id
     or new.order_ref is distinct from old.order_ref
     or new.stages is distinct from old.stages
     or new.payment_method is distinct from old.payment_method
     or new.requisition_id is distinct from old.requisition_id
     or new.invoice_id is distinct from old.invoice_id
  then
    raise exception 'Only how far % has got is yours to change. The money and the buyer are what was agreed at checkout.',
      old.order_ref;
  end if;

  if new.stage < old.stage then
    raise exception '% is already at "%". A stage is not moved backwards — ask the marketplace, which records who did it and why.',
      old.order_ref, old.stages[old.stage + 1];
  end if;
  if new.stage > array_length(new.stages, 1) - 1 then
    raise exception '% has % stages and cannot go past the last of them.',
      old.order_ref, array_length(new.stages, 1);
  end if;

  if new.failed and not old.failed and coalesce(trim(new.failed_reason), '') = '' then
    raise exception 'Say what went wrong with %. "Failed" on its own cannot be acted on by anybody.', old.order_ref;
  end if;

  return new;
end $$;

/* `guard_order_currency`, copied from 20261127100000 (its latest
   definition). Changed only: the restatement passes, on the same terms. A
   status the parts derive is not a new sale. */
create or replace function public.guard_order_currency()
returns trigger language plpgsql security definer set search_path = public as $$
declare home text;
begin
  if tg_op = 'UPDATE' and coalesce(current_setting('aventa.restate_order', true), '') = 'on' then
    if (to_jsonb(new) - 'status') = (to_jsonb(old) - 'status')
       and new.status is not distinct from public.order_state_from_parts(new.id) then
      return new;
    end if;
    raise exception 'An order''s header is restated from its parts: only its status, to what the parts say.';
  end if;

  if tg_op = 'UPDATE'
     and coalesce(current_setting('aventa.risk_decision', true), '') = 'on'
     and new.market is not distinct from old.market
     and new.currency is not distinct from old.currency
     and new.account_id is not distinct from old.account_id
     and new.user_id is not distinct from old.user_id then
    return new;
  end if;

  if current_persona() is null then return new; end if;

  if new.account_id is not null then
    select a.market into home from enterprise_accounts a where a.id = new.account_id;

    /* Where it contracts is not a choice — the invoice is raised under that
       market's tax by an entity registered there. */
    if home is not null and new.market is distinct from home then
      raise exception 'This account contracts in %, so an order cannot be placed in the % market.', home, new.market;
    end if;

    /* Within it, whatever that market trades in. The same question asked of a
       consumer three lines down, and deliberately the same answer: a business
       in Nairobi has the choice a shopper in Nairobi has. */
    if home is not null and not market_takes(home, new.currency) then
      raise exception 'The % market does not trade in %. It takes %.',
        home, new.currency,
        (select string_agg(mc.currency, ' or ' order by mc.sort_order)
           from market_currencies mc where mc.market_code = home);
    end if;
    return new;
  end if;

  if new.market is null then return new; end if;

  select p.market into home from consumer_profile p where p.user_id = new.user_id;

  if home is not null and new.market is distinct from home then
    raise exception 'This customer is registered in %, so an order cannot be placed in the % market.', home, new.market;
  end if;

  if not market_takes(new.market, new.currency) then
    raise exception 'The % market does not trade in %. It takes %.',
      new.market, new.currency,
      (select string_agg(mc.currency, ' or ' order by mc.sort_order)
         from market_currencies mc where mc.market_code = new.market);
  end if;
  return new;
end $$;

revoke all on function public.guard_order_currency() from public, anon, authenticated;

/* ============================ 8. what a seller never saw stays unseen -- */

/* Whether an order was cancelled by the marketplace after a fraud review.
   Such an order was held from the moment it was paid until it was cancelled
   (an order is decided once), so its seller never saw it. Security definer so
   the seller policies can ask without reading order_risk themselves. */
create or replace function public.order_fraud_cancelled(p_order uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.order_risk r where r.order_id = p_order and r.decision = 'cancelled')
$$;

create or replace function public.order_ref_fraud_cancelled(p_order_ref text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.orders o join public.order_risk r on r.order_id = o.id
                  where o.order_ref = p_order_ref and r.decision = 'cancelled')
$$;

revoke all on function public.order_fraud_cancelled(uuid) from public, anon;
revoke all on function public.order_ref_fraud_cancelled(text) from public, anon;
grant execute on function public.order_fraud_cancelled(uuid) to authenticated;
grant execute on function public.order_ref_fraud_cancelled(text) to authenticated;

/* The seller read policies, copied from 20261113600000 (orders, lines,
   parts) and 20260731190000 (refunds), plus: not an order cancelled after a
   fraud review. */
drop policy if exists partner_read_own_orders on orders;
create policy partner_read_own_orders on orders
  for select to authenticated
  using (partner_supplies_order(id) and status <> 'held' and not public.order_fraud_cancelled(id));

drop policy if exists partner_read_own_order_items on order_items;
create policy partner_read_own_order_items on order_items
  for select to authenticated
  using (partner_supplies_order(order_id) and not public.order_is_held(order_id)
         and not public.order_fraud_cancelled(order_id));

drop policy if exists partner_read_order_part on order_part;
create policy partner_read_order_part on order_part for select
  using (public.partner_supplies_order(order_id) and not public.order_is_held(order_id)
         and not public.order_fraud_cancelled(order_id));

drop policy if exists "partner_read_own_refunds" on refunds;
create policy "partner_read_own_refunds" on refunds
  for select to authenticated
  using (partner_id = current_partner_id() and not public.order_ref_fraud_cancelled(order_ref));

drop policy if exists "partner_decide_own_refunds" on refunds;
create policy "partner_decide_own_refunds" on refunds
  for update to authenticated
  using (partner_id = current_partner_id() and not public.order_ref_fraud_cancelled(order_ref))
  with check (partner_id = current_partner_id() and not public.order_ref_fraud_cancelled(order_ref));

/* ==================================== 4 and 5. months billed once each -- */

/* Which month a subscription line bills. Null on the lines written before
   this migration, which bill their invoice's period. */
alter table public.enterprise_invoice_lines add column if not exists covers_month date;

comment on column public.enterprise_invoice_lines.covers_month is
  'The month a subscription line bills (first day). Null on lines written before 20261128100000: those bill their invoice''s period.';

/* Whether a subscription is already billed for a month, on any invoice. */
create or replace function public.subscription_billed_for(p_sub text, p_month date)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1
      from public.enterprise_invoice_lines l
      join public.enterprise_invoices i on i.id = l.invoice_id
     where l.subscription_id = p_sub
       and (l.covers_month = p_month
            or (l.covers_month is null and i.kind = 'recurring' and i.period = to_char(p_month, 'Mon YYYY'))))
$$;

revoke all on function public.subscription_billed_for(text, date) from public, anon, authenticated;

/* The header of a subscription invoice, as `bill_account_subscriptions`
   (20261126100000) wrote it, moved here unchanged so the regular invoice and
   the supplementary one share it. Returns {rate} once the header is written,
   or {skip: reason} with nothing written. */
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
  v_days := coalesce(nullif(substring(coalesce(a.terms, '') from '(\d+)'), '')::integer, 30);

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

/* The totals, as `bill_account_subscriptions` (20261126100000) wrote them. */
create or replace function public.close_subscription_invoice(p_id text, p_rate numeric)
returns void language plpgsql security definer set search_path = public as $$
<<ci>>
declare
  v_net numeric;
begin
  select coalesce(sum(l.amount), 0) into v_net from public.enterprise_invoice_lines l where l.invoice_id = p_id;
  update public.enterprise_invoices i
     set recurring = ci.v_net, tax = round(ci.v_net * p_rate / 100, 2), total = ci.v_net + round(ci.v_net * p_rate / 100, 2)
   where i.id = p_id;
end $$;

revoke all on function public.close_subscription_invoice(text, numeric) from public, anon, authenticated;

/* `bill_account_subscriptions`, copied from 20261126100000 (its latest
   definition). Changed: the header and totals through the two functions
   above (same code); each regular line records its month; the part-month
   lines (4) on each regular invoice raised; the supplementary invoices (5)
   after them; and the result gains `supplementary` and `part_months`. */
create or replace function public.bill_account_subscriptions(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<bs>>
declare
  v_period date := (date_trunc('month', p_as_of) - interval '1 month')::date;
  v_last   date := (date_trunc('month', p_as_of) - interval '1 day')::date;
  g        record;
  k        record;
  v_id     text;
  v_h      jsonb;
  v_rate   numeric;
  v_n      integer;
  n_inv    integer := 0;
  n_subs   integer := 0;
  n_s2     integer := 0;
  n_part   integer := 0;
  skips    jsonb := '[]'::jsonb;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the schedule, or the marketplace, bills subscriptions.';
  end if;
  if p_as_of is null or p_as_of > current_date then
    raise exception 'A subscription invoice cannot be raised on %. A month that has not ended has not been used.',
      coalesce(p_as_of::text, 'no date');
  end if;

  /* Months before August 2026 are on file already. */
  if v_period < date '2026-08-01' then
    return jsonb_build_object('ran_on', p_as_of, 'period', to_char(v_period, 'Mon YYYY'),
                              'invoices', 0, 'subscriptions', 0, 'supplementary', 0, 'part_months', 0,
                              'skipped', skips);
  end if;

  for g in
    select s.account_id, coalesce(s.currency, ea.currency) as currency
      from public.enterprise_subscriptions s
      join public.enterprise_accounts ea on ea.id = s.account_id
     where s.status in ('active', 'suspended') and s.started <= bs.v_last
     group by s.account_id, coalesce(s.currency, ea.currency)
     order by s.account_id, coalesce(s.currency, ea.currency)
  loop
    v_id := format('INV-%s-%s-%s-S', replace(g.account_id, 'ENT-', ''), to_char(v_period, 'YYYYMM'), g.currency);
    if exists (select 1 from public.enterprise_invoices i where i.id = v_id) then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('%s is already raised for %s.', v_id, to_char(v_period, 'Mon YYYY')));
      continue;
    end if;
    /* A back-dated run: the month already has its supplementary invoice. */
    if exists (select 1 from public.enterprise_invoices i where i.id = v_id || '2') then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('%s2 is already raised for %s.', v_id, to_char(v_period, 'Mon YYYY')));
      continue;
    end if;
    if not exists (select 1 from public.enterprise_subscriptions s
                     join public.enterprise_accounts ea on ea.id = s.account_id
                    where s.account_id = g.account_id and coalesce(s.currency, ea.currency) = g.currency
                      and s.status in ('active', 'suspended') and s.started <= bs.v_last
                      and not public.subscription_billed_for(s.id, bs.v_period)) then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('Every subscription is already billed for %s.', to_char(v_period, 'Mon YYYY')));
      continue;
    end if;

    v_h := public.open_subscription_invoice(g.account_id, g.currency, v_period, p_as_of, v_id, false);
    if v_h ? 'skip' then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency, 'reason', v_h ->> 'skip');
      continue;
    end if;
    v_rate := (v_h ->> 'rate')::numeric;

    /* One line per subscription, its monthly amount net. */
    insert into public.enterprise_invoice_lines
      (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
       requisition_id, quantity, unit_price, amount, sort_order, vertical, covers_month)
    select format('%s-L%s', v_id, x.n), v_id, 'subscription', x.name, x.seller, x.partner_id,
           x.cost_centre, x.id, null, x.quantity, x.unit_price, x.monthly, x.n, x.vertical, bs.v_period
      from (
        select s.id, s.name, s.seller, s.partner_id, s.cost_centre, s.quantity, s.unit_price, s.monthly, s.vertical,
               row_number() over (order by s.sort_order, s.started, s.id) as n
          from public.enterprise_subscriptions s
          join public.enterprise_accounts ea on ea.id = s.account_id
         where s.account_id = g.account_id and coalesce(s.currency, ea.currency) = g.currency
           and s.status in ('active', 'suspended') and s.started <= bs.v_last
           and not public.subscription_billed_for(s.id, bs.v_period)
      ) x;
    get diagnostics v_n = row_count;
    n_subs := n_subs + v_n;

    /* Part months (4): the month before, when its subscription invoice (-S
       or -S2) was raised without this subscription. Pro rata by days from
       the day it started (the unit price rounded, times the quantity, so the
       line is exact); a whole month missed is the whole month. An older
       missed month is not billed automatically. */
    insert into public.enterprise_invoice_lines
      (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
       requisition_id, quantity, unit_price, amount, sort_order, vertical, covers_month)
    select format('%s-P%s', v_id, y.n), v_id, 'subscription',
           case when y.days = y.dim
                then format('%s — Month not billed at the time: %s', y.name, to_char(y.month, 'Mon YYYY'))
                else format('%s — Part month %s–%s %s', y.name, to_char(y.first_day, 'FMDD'),
                            to_char(y.last_day, 'FMDD'), to_char(y.month, 'Mon YYYY')) end,
           y.seller, y.partner_id, y.cost_centre, y.id, null, y.quantity,
           round(y.unit_price * y.days / y.dim, 2), round(y.unit_price * y.days / y.dim, 2) * y.quantity,
           v_n + y.n, y.vertical, y.month
      from (
        select z.*, (z.last_day - z.first_day + 1) as days,
               extract(day from z.last_day)::integer as dim,
               row_number() over (order by z.month, z.sort_order, z.started, z.id) as n
          from (
            select s.id, s.name, s.seller, s.partner_id, s.cost_centre, s.quantity, s.unit_price, s.monthly,
                   s.vertical, s.sort_order, s.started, mo.m::date as month,
                   greatest(s.started, mo.m::date) as first_day,
                   (mo.m + interval '1 month' - interval '1 day')::date as last_day
              from public.enterprise_subscriptions s
              join public.enterprise_accounts ea on ea.id = s.account_id
             cross join lateral generate_series(
                     greatest(date_trunc('month', s.started)::date, date '2026-08-01',
                              (bs.v_period - interval '1 month')::date)::timestamp,
                     (bs.v_period - interval '1 month')::timestamp,
                     interval '1 month') mo(m)
             where s.account_id = g.account_id and coalesce(s.currency, ea.currency) = g.currency
               and s.status in ('active', 'suspended')
          ) z
         where exists (select 1 from public.enterprise_invoices i
                        where i.id in (format('INV-%s-%s-%s-S', replace(g.account_id, 'ENT-', ''), to_char(z.month, 'YYYYMM'), g.currency),
                                       format('INV-%s-%s-%s-S2', replace(g.account_id, 'ENT-', ''), to_char(z.month, 'YYYYMM'), g.currency)))
           and not public.subscription_billed_for(z.id, z.month)
      ) y;
    get diagnostics v_n = row_count;
    n_part := n_part + v_n;

    perform public.close_subscription_invoice(v_id, v_rate);
    n_inv := n_inv + 1;
  end loop;

  /* Supplementary invoices (5): the month before, from August 2026, with a
     subscription billable in it and no subscription invoice for the account
     and currency at all. Raised once: its id is the month's. */
  for k in
    select s.account_id, coalesce(s.currency, ea.currency) as currency, mo.m::date as month
      from public.enterprise_subscriptions s
      join public.enterprise_accounts ea on ea.id = s.account_id
     cross join lateral generate_series(
             greatest(date_trunc('month', s.started)::date, date '2026-08-01',
                      (bs.v_period - interval '1 month')::date)::timestamp,
             (bs.v_period - interval '1 month')::timestamp,
             interval '1 month') mo(m)
     where s.status in ('active', 'suspended')
       and not public.subscription_billed_for(s.id, mo.m::date)
     group by s.account_id, coalesce(s.currency, ea.currency), mo.m::date
     order by s.account_id, coalesce(s.currency, ea.currency), mo.m::date
  loop
    continue when exists (
      select 1 from public.enterprise_invoices i
       where i.id in (format('INV-%s-%s-%s-S', replace(k.account_id, 'ENT-', ''), to_char(k.month, 'YYYYMM'), k.currency),
                      format('INV-%s-%s-%s-S2', replace(k.account_id, 'ENT-', ''), to_char(k.month, 'YYYYMM'), k.currency)));

    v_id := format('INV-%s-%s-%s-S2', replace(k.account_id, 'ENT-', ''), to_char(k.month, 'YYYYMM'), k.currency);
    v_h := public.open_subscription_invoice(k.account_id, k.currency, k.month, p_as_of, v_id, true);
    if v_h ? 'skip' then
      skips := skips || jsonb_build_object('account', k.account_id, 'currency', k.currency,
        'month', to_char(k.month, 'Mon YYYY'), 'reason', v_h ->> 'skip');
      continue;
    end if;
    v_rate := (v_h ->> 'rate')::numeric;

    /* As the month's regular invoice would have read. */
    insert into public.enterprise_invoice_lines
      (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
       requisition_id, quantity, unit_price, amount, sort_order, vertical, covers_month)
    select format('%s-L%s', v_id, x.n), v_id, 'subscription', x.name, x.seller, x.partner_id,
           x.cost_centre, x.id, null, x.quantity, x.unit_price, x.monthly, x.n, x.vertical, k.month
      from (
        select s.id, s.name, s.seller, s.partner_id, s.cost_centre, s.quantity, s.unit_price, s.monthly, s.vertical,
               row_number() over (order by s.sort_order, s.started, s.id) as n
          from public.enterprise_subscriptions s
          join public.enterprise_accounts ea on ea.id = s.account_id
         where s.account_id = k.account_id and coalesce(s.currency, ea.currency) = k.currency
           and s.status in ('active', 'suspended')
           and s.started <= (k.month + interval '1 month' - interval '1 day')::date
           and not public.subscription_billed_for(s.id, k.month)
      ) x;
    get diagnostics v_n = row_count;
    n_subs := n_subs + v_n;

    perform public.close_subscription_invoice(v_id, v_rate);
    n_s2 := n_s2 + 1;
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'period', to_char(v_period, 'Mon YYYY'),
                            'invoices', n_inv, 'subscriptions', n_subs,
                            'supplementary', n_s2, 'part_months', n_part, 'skipped', skips);
end $$;

comment on function public.bill_account_subscriptions(date) is
  'Raises last month''s recurring invoice for each business account and currency from its active and suspended subscriptions, with part-month lines for earlier months raised without a subscription, and a supplementary -S2 invoice for an earlier month that has none. Run by the night (job "invoices") or the operator.';

revoke all on function public.bill_account_subscriptions(date) from public, anon, authenticated;

/* ================================================ the Risk help article -- */

/* The `op-risk` article (20261113600000) told the operator the seller reads
   the cancel note, and that Flagged counts 30 days from scoring. */
update public.kb_articles
   set body = replace(replace(body::text,
                'and the buyer and the seller both read it there, so write it for them',
                'and the buyer reads it there (the seller never sees an order cancelled after a fraud review, nor its refunds), so write it for the buyer'),
                'they went through, and are worth a look.',
                'they went through, and are worth a look. Held orders decided in the last 30 days are listed there too, counted from the decision. Not scored lists the orders whose scoring failed when they were paid for, with the fault: they were placed without a check.')::jsonb,
       updated = to_char(current_date, 'DD Mon YYYY')
 where view = 'op-risk'
   and body::text not like '%counted from the decision%';

/* The Scheduled jobs article: what the invoices job does with a subscription
   a month's invoice missed. Appended as its own section, once. */
update public.kb_articles
   set body = body || jsonb_build_array(jsonb_build_object('kind', 'prose',
                'heading', 'Subscriptions an invoice missed',
                'text', 'A business subscription put on file after its month''s invoice was raised is billed on the next month''s invoice, as a separate "Part month" line for the days it was on, pro rata. If that month had no subscription invoice at all, the invoices job raises a supplementary one, numbered like the month''s with S2 at the end. A raised invoice is never changed. Only the month before the month being billed is caught up this way: a missed month older than that is not billed automatically, and needs an invoice raised by hand.')),
       updated = to_char(current_date, 'DD Mon YYYY')
 where view = 'op-jobs'
   and jsonb_typeof(body) = 'array'
   and body::text not like '%Subscriptions an invoice missed%';

/* ============================================================ self-check */

do $$
<<sc>>
declare
  v_n       integer;
  v_res     jsonb;
  v_user    uuid;
  v_cur     text;
  v_mkt     text;
  v_taxr    numeric;
  v_op      uuid;
  v_seller  uuid;
  v_dev     record;
  v_oth     record;
  v_stages  text[] := array['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered'];
  v_mis     uuid := gen_random_uuid();
  v_ok      uuid := gen_random_uuid();
  v_two     uuid := gen_random_uuid();
  v_fr      uuid := gen_random_uuid();
  v_p       date := (date_trunc('month', current_date) - interval '1 month')::date;
  v_prev    date := (date_trunc('month', current_date) - interval '2 months')::date;
  v_dim     integer;
  v_a       record;
  v_b       record;
  v_id      text;
  v_prev_id text;
  v_s2      text;
  v_total   numeric;
  v_lines   integer;
  v_status  text;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if not (select p.prosecdef from pg_proc p where p.oid = 'public.restate_order()'::regprocedure) then
    raise exception 'restate_order does not run as security definer, so a seller''s move still leaves the header stale';
  end if;
  if not exists (select 1 from pg_trigger t where t.tgrelid = 'public.order_part'::regclass
                    and t.tgname = 'zz_restate_order' and not t.tgisinternal) then
    raise exception 'zz_restate_order is not on order_part';
  end if;
  if not exists (select 1 from pg_trigger t where t.tgrelid = 'public.order_part'::regclass
                    and t.tgname = 'a_guard_order_part_edit' and not t.tgisinternal) then
    raise exception 'a_guard_order_part_edit is not on order_part, so a seller could move a part onto another order';
  end if;
  if not exists (select 1 from information_schema.columns c
                  where c.table_schema = 'public' and c.table_name = 'payment_attempts' and c.column_name = 'refund_due')
     or not exists (select 1 from pg_constraint c where c.conrelid = 'public.payment_attempts'::regclass
                       and c.conname = 'payment_attempts_refund_due_check') then
    raise exception 'payment_attempts cannot say a refund is due at the provider';
  end if;
  if has_function_privilege('anon', 'public.mark_provider_refund_done(text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.mark_provider_refund_done(text,text)', 'execute') then
    raise exception 'who may call mark_provider_refund_done is wrong';
  end if;
  if pg_get_functiondef('public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text)'::regprocedure)
       not like '%abs(v_owed - a.amount) > 0.01%' then
    raise exception 'settle_payment_attempt does not check the orders'' total against the payment';
  end if;
  if pg_get_functiondef('public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text)'::regprocedure)
       not like '%score_failed%' then
    raise exception 'settle_payment_attempt leaves no trace of a scoring fault';
  end if;
  if pg_get_functiondef('public.guard_order_fulfilment()'::regprocedure) not like '%aventa.restate_order%'
     or pg_get_functiondef('public.guard_order_currency()'::regprocedure) not like '%aventa.restate_order%' then
    raise exception 'a guard on orders does not know the restatement';
  end if;
  if not exists (select 1 from pg_constraint c where c.conrelid = 'public.order_risk'::regclass
                    and c.conname = 'order_risk_status_check')
     or not exists (select 1 from pg_constraint c where c.conrelid = 'public.order_risk'::regclass
                       and c.conname = 'order_risk_scored_check') then
    raise exception 'order_risk does not check its status';
  end if;
  select count(*) into v_n from pg_policies p
   where p.schemaname = 'public'
     and ((p.tablename = 'orders' and p.policyname = 'partner_read_own_orders')
          or (p.tablename = 'order_items' and p.policyname = 'partner_read_own_order_items')
          or (p.tablename = 'order_part' and p.policyname = 'partner_read_order_part')
          or (p.tablename = 'refunds' and p.policyname in ('partner_read_own_refunds', 'partner_decide_own_refunds')))
     and coalesce(p.qual, '') like '%fraud_cancelled%';
  if v_n <> 5 then raise exception 'only % of the 5 seller policies hide a fraud-cancelled order', v_n; end if;
  if has_function_privilege('authenticated', 'public.bill_account_subscriptions(date)', 'execute')
     or has_function_privilege('authenticated', 'public.open_subscription_invoice(text,text,date,date,text,boolean)', 'execute')
     or has_function_privilege('authenticated', 'public.close_subscription_invoice(text,numeric)', 'execute')
     or has_function_privilege('authenticated', 'public.subscription_billed_for(text,date)', 'execute') then
    raise exception 'a buyer may call a billing function';
  end if;

  /* ---- orders: rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);

    select o.user_id, o.currency, o.market, o.tax_rate into v_user, v_cur, v_mkt, v_taxr
      from public.orders o
      join public.profiles pr on pr.id = o.user_id and pr.persona = 'consumer'
      join public.consumer_profile cp on cp.user_id = o.user_id and cp.market = o.market
     where o.account_id is null and public.market_takes(o.market, o.currency)
     order by o.created_at desc
     limit 1;
    if v_user is null then raise exception 'no shopper with an order in their home market to check with'; end if;

    select p.id, p.name, p.partner_id, coalesce(p.seller, 'Seller') as seller, pr.id as seller_uid into v_dev
      from public.products p
      join public.profiles pr on pr.persona = 'partner' and pr.partner_id = p.partner_id
      left join public.categories c on c.id = p.category_id
     where p.fulfil = 'shipped'
       and concat_ws(' ', c.id, c.name, p.sub_category, p.name) !~* '\m(e-?)?sims?\M'
     order by p.id, pr.id
     limit 1;
    if not found then raise exception 'no seller''s shipped product to check a seller''s move with'; end if;
    v_seller := v_dev.seller_uid;

    select p.id, p.name, p.partner_id, coalesce(p.seller, 'Seller') as seller into v_oth
      from public.products p
      left join public.categories c on c.id = p.category_id
     where p.fulfil = 'shipped' and p.partner_id is not null and p.partner_id <> v_dev.partner_id
       and coalesce(p.seller, 'Seller') <> v_dev.seller
       and concat_ws(' ', c.id, c.name, p.sub_category, p.name) !~* '\m(e-?)?sims?\M'
     order by p.id
     limit 1;
    if not found then raise exception 'no second seller''s shipped product to share an order with'; end if;

    select pr.id into v_op
      from public.profiles pr join auth.users u on u.id = pr.id
     where pr.persona = 'operator'
     order by (lower(u.email) = 'anika.sharma@aventa.com') desc, pr.id
     limit 1;
    if v_op is null then raise exception 'no operator to check with'; end if;

    insert into public.orders
      (id, order_ref, status, total, subtotal, tax, discount, payment_method, buyer_name,
       created_at, placed_date, seller, vertical, failed, stage, stages,
       user_id, account_id, currency, market, tax_rate, shipping_address, payment_ref)
    values
      (v_mis, 'ORD-SELFCHECK-FU-MIS', 'awaiting_payment', 25, 25, 0, 0, 'card', 'Self-check',
       now(), to_char(current_date, 'DD Mon YYYY'), null, 'device', false, 0, v_stages,
       v_user, null, v_cur, v_mkt, v_taxr, jsonb_build_object('line1', 'Self-check'), 'PAY-SELFCHECK-FU-MIS'),
      (v_ok,  'ORD-SELFCHECK-FU-OK',  'awaiting_payment', 10.01, 10.01, 0, 0, 'card', 'Self-check',
       now(), to_char(current_date, 'DD Mon YYYY'), null, 'device', false, 0, v_stages,
       v_user, null, v_cur, v_mkt, v_taxr, jsonb_build_object('line1', 'Self-check'), 'PAY-SELFCHECK-FU-OK'),
      (v_two, 'ORD-SELFCHECK-FU-TWO', 'placed', 20, 20, 0, 0, 'card', 'Self-check',
       now(), to_char(current_date, 'DD Mon YYYY'), null, 'device', false, 0, v_stages,
       v_user, null, v_cur, v_mkt, v_taxr, jsonb_build_object('line1', 'Self-check'), null),
      (v_fr,  'ORD-SELFCHECK-FU-FR',  'held', 10, 10, 0, 0, 'card', 'Self-check',
       now(), to_char(current_date, 'DD Mon YYYY'), null, 'device', false, 0, v_stages,
       v_user, null, v_cur, v_mkt, v_taxr, jsonb_build_object('line1', 'Self-check'), null);

    insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status) values
      (gen_random_uuid(), v_mis, v_dev.id, v_dev.name, 25, 1, 'shipped', 'placed'),
      (gen_random_uuid(), v_ok,  v_dev.id, v_dev.name, 10.01, 1, 'shipped', 'placed'),
      (gen_random_uuid(), v_two, v_dev.id, v_dev.name, 10, 1, 'shipped', 'placed'),
      (gen_random_uuid(), v_two, v_oth.id, v_oth.name, 10, 1, 'shipped', 'placed'),
      (gen_random_uuid(), v_fr,  v_dev.id, v_dev.name, 10, 1, 'shipped', 'placed');

    insert into public.payment_attempts
      (id, reference, user_id, purpose, amount, currency, method_id, market_code, order_ref, state)
    values
      ('PA-SELFCHECK-FU-MIS', 'PAY-SELFCHECK-FU-MIS', v_user, 'order', 10, v_cur, 'card', v_mkt,
       'ORD-SELFCHECK-FU-MIS', 'initiated'),
      ('PA-SELFCHECK-FU-OK', 'PAY-SELFCHECK-FU-OK', v_user, 'order', 10, v_cur, 'card', v_mkt,
       'ORD-SELFCHECK-FU-OK', 'initiated');

    /* ---- 1: a payment for less than its orders is refused, failed and
       marked for a refund at the provider, its orders removed ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
    set local role authenticated;
    begin
      v_res := public.settle_payment_attempt('PA-SELFCHECK-FU-MIS', 'succeeded', 'card 4242', 'GW-SELFCHECK-FU');
    exception when others then
      reset role;
      raise exception 'a payment that does not match its orders raised instead of failing: %', sqlerrm;
    end;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if v_res ->> 'state' is distinct from 'failed' or not coalesce((v_res ->> 'refund_due')::boolean, false)
       or coalesce(v_res ->> 'note', '') not like 'Paid amount 10.00 % differs from the orders'' total 25.00 %' then
      raise exception 'a payment of 10 for orders of 25 did not come back failed with its refund due (%)', v_res;
    end if;
    if not exists (select 1 from public.payment_attempts pa
                    where pa.id = 'PA-SELFCHECK-FU-MIS' and pa.state = 'failed' and pa.refund_due
                      and pa.gateway_ref = 'GW-SELFCHECK-FU' and pa.instrument = 'card 4242'
                      and pa.failure_reason like 'Paid amount 10.00 % differs from the orders'' total 25.00 %') then
      raise exception 'the refused payment does not keep what the provider said, or is not marked for a refund';
    end if;
    if exists (select 1 from public.orders o where o.id = v_mis)
       or exists (select 1 from public.order_items i where i.order_id = v_mis) then
      raise exception 'the refused payment left its unpaid order behind';
    end if;

    /* The provider calls back again: the same refund-due answer. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
    set local role authenticated;
    v_res := public.settle_payment_attempt('PA-SELFCHECK-FU-MIS', 'succeeded', 'card 4242', 'GW-SELFCHECK-FU');
    /* And the shopper cannot mark it refunded. */
    begin
      perform public.mark_provider_refund_done('PA-SELFCHECK-FU-MIS', 'Self-check: refunded.');
      reset role;
      raise exception 'a shopper marked a provider refund done';
    exception when raise_exception then
      if sqlerrm not like 'Only the marketplace marks a refund done%' then reset role; raise; end if;
    end;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if not coalesce((v_res ->> 'already')::boolean, false) or v_res ->> 'state' is distinct from 'failed'
       or not coalesce((v_res ->> 'refund_due')::boolean, false)
       or coalesce(v_res ->> 'note', '') not like 'Paid amount 10.00 %' then
      raise exception 'a provider retry of a refund-due payment was not told the refund is due (%)', v_res;
    end if;

    /* ---- the operator marks it refunded at the provider ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    set local role authenticated;
    begin
      perform public.mark_provider_refund_done('PA-SELFCHECK-FU-MIS', '   ');
      reset role;
      raise exception 'a provider refund was marked done with no note';
    exception when raise_exception then
      if sqlerrm not like 'Say how it was refunded%' then reset role; raise; end if;
    end;
    begin
      perform public.mark_provider_refund_done('PA-SELFCHECK-FU-OK', 'Self-check: nothing to refund.');
      reset role;
      raise exception 'a payment with no refund due was marked refunded';
    exception when raise_exception then
      if sqlerrm not like '%has no refund due at the provider%' then reset role; raise; end if;
    end;
    begin
      v_res := public.mark_provider_refund_done('PA-SELFCHECK-FU-MIS', 'Self-check: refunded at the provider.');
    exception when others then
      reset role;
      raise exception 'the operator could not mark a provider refund done: %', sqlerrm;
    end;
    begin
      perform public.mark_provider_refund_done('PA-SELFCHECK-FU-MIS', 'Self-check: twice.');
      reset role;
      raise exception 'a provider refund was marked done twice';
    exception when raise_exception then
      if sqlerrm not like '%was already marked refunded at the provider%' then reset role; raise; end if;
    end;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if not exists (select 1 from public.payment_attempts pa
                    where pa.id = 'PA-SELFCHECK-FU-MIS' and not pa.refund_due and pa.refunded_at is not null
                      and pa.refunded_by is not null and pa.refund_note = 'Self-check: refunded at the provider.')
       or not exists (select 1 from public.operator_audit_log l
                       where l.object = 'PAY-SELFCHECK-FU-MIS' and l.action = 'Marked a refund done at the provider'
                         and l.after_val like '%Self-check: refunded at the provider.%') then
      raise exception 'marking a provider refund done did not keep who, when and how, or was not audited (%)', v_res;
    end if;

    /* ---- 1 and 6: within a cent it settles; a scoring fault leaves its trace ---- */
    create or replace function public.zz_selfcheck_fu_fault()
    returns trigger language plpgsql as $f$
    begin
      if new.order_id::text = current_setting('aventa.selfcheck_fault', true) and new.status = 'scored' then
        raise exception 'self-check fault on %', new.order_id;
      end if;
      return new;
    end $f$;
    create trigger zz_selfcheck_fu_fault
      before insert or update on public.order_risk
      for each row execute function public.zz_selfcheck_fu_fault();
    perform set_config('aventa.selfcheck_fault', v_ok::text, true);

    perform set_config('request.jwt.claims', json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
    set local role authenticated;
    begin
      v_res := public.settle_payment_attempt('PA-SELFCHECK-FU-OK', 'succeeded');
    exception when others then
      reset role;
      raise exception 'a payment within a cent of its orders was refused: %', sqlerrm;
    end;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if v_res ->> 'state' is distinct from 'succeeded'
       or (select o.status from public.orders o where o.id = v_ok) is distinct from 'placed' then
      raise exception 'a payment within a cent did not place its order (%)', v_res;
    end if;
    if not exists (select 1 from public.order_risk r
                    where r.order_id = v_ok and r.status = 'score_failed' and r.score is null and r.band is null
                      and r.fault like 'self-check fault on%') then
      raise exception 'a scoring fault left no trace on the order';
    end if;
    drop trigger zz_selfcheck_fu_fault on public.order_risk;
    drop function public.zz_selfcheck_fu_fault();
    perform set_config('aventa.selfcheck_fault', '', true);

    /* ---- 2: a seller's move restates the header, and only that ---- */
    insert into public.order_part (id, order_id, seller, partner_id, kind, state, sort_order) values
      ('PART-SELFCHECK-FU-A', v_two, v_dev.seller, v_dev.partner_id, 'shipped', 'placed', 0),
      ('PART-SELFCHECK-FU-B', v_two, v_oth.seller, v_oth.partner_id, 'shipped', 'placed', 1);
    if (select o.status from public.orders o where o.id = v_two) is distinct from 'placed' then
      raise exception 'two placed parts do not read as a placed order';
    end if;

    perform set_config('request.jwt.claims', json_build_object('sub', v_seller, 'role', 'authenticated')::text, true);
    set local role authenticated;
    update public.order_part p set state = 'packed' where p.id = 'PART-SELFCHECK-FU-A';
    get diagnostics v_n = row_count;
    if v_n <> 1 then reset role; raise exception 'a seller could not move their own part of a shared order'; end if;
    /* Another seller's part is not theirs to move (the policy). */
    update public.order_part p set state = 'packed' where p.id = 'PART-SELFCHECK-FU-B';
    get diagnostics v_n = row_count;
    reset role;
    if v_n <> 0 then raise exception 'a seller moved another seller''s part'; end if;

    if (select o.status from public.orders o where o.id = v_two) is distinct from 'packed'
       or public.order_state_from_parts(v_two) is distinct from 'packed' then
      raise exception 'a seller''s move left the header at %, not what the parts say',
        (select o.status from public.orders o where o.id = v_two);
    end if;
    if (select p.state from public.order_part p where p.id = 'PART-SELFCHECK-FU-B') is distinct from 'placed' then
      raise exception 'the other seller''s part moved';
    end if;
    if coalesce(current_setting('aventa.restate_order', true), '') = 'on' then
      raise exception 'restating the header left the flag on';
    end if;

    /* Past the policy (as the table's owner, the seller's claims), the
       restatement itself refuses a part that is not the seller's. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_seller, 'role', 'authenticated')::text, true);
    begin
      update public.order_part p set state = 'packed' where p.id = 'PART-SELFCHECK-FU-B';
      raise exception 'the restatement ran for a part that was not the seller''s';
    exception when raise_exception then
      if sqlerrm not like 'Only a seller''s own part%' then raise; end if;
    end;

    /* And the flag lets through the derived status alone: not the money,
       not another status. */
    perform set_config('aventa.restate_order', 'on', true);
    begin
      update public.orders o set total = total + 1 where o.id = v_two;
      raise exception 'the restate flag let a seller change the total';
    exception when raise_exception then
      if sqlerrm not like 'An order''s header is restated from its parts%' then raise; end if;
    end;
    begin
      update public.orders o set status = 'delivered' where o.id = v_two;
      raise exception 'the restate flag let a seller set a status the parts do not say';
    exception when raise_exception then
      if sqlerrm not like 'An order''s header is restated from its parts%' then raise; end if;
    end;
    perform set_config('aventa.restate_order', 'off', true);

    /* A seller cannot move their part onto another order (whose header the
       restatement would then rewrite), nor change what it is. */
    v_status := (select o.status from public.orders o where o.id = v_ok);
    set local role authenticated;
    begin
      update public.order_part p set order_id = v_ok where p.id = 'PART-SELFCHECK-FU-A';
      reset role;
      raise exception 'a seller moved their part onto another order';
    exception when raise_exception then
      if sqlerrm not like 'Part % stays on its order and with its seller%' then reset role; raise; end if;
    end;
    begin
      update public.order_part p set kind = 'instant' where p.id = 'PART-SELFCHECK-FU-A';
      reset role;
      raise exception 'a seller changed what their part is';
    exception when raise_exception then
      if sqlerrm not like 'Only how far part % has got%' then reset role; raise; end if;
    end;
    reset role;
    if (select o.status from public.orders o where o.id = v_ok) is distinct from v_status
       or (select p.order_id from public.order_part p where p.id = 'PART-SELFCHECK-FU-A') is distinct from v_two
       or (select o.status from public.orders o where o.id = v_two) is distinct from 'packed' then
      raise exception 'a refused part move changed an order';
    end if;
    perform set_config('request.jwt.claims', null, true);
    if (select o.total from public.orders o where o.id = v_two) <> 20
       or (select o.status from public.orders o where o.id = v_two) is distinct from 'packed' then
      raise exception 'a refused write under the flag changed the order';
    end if;

    /* ---- 8: a fraud-cancelled order and its refunds are not the seller's to see ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.decide_held_order('ORD-SELFCHECK-FU-FR', 'cancel', 'Self-check: the card was reported stolen.');
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.refunds f
     where f.order_ref = 'ORD-SELFCHECK-FU-FR' and f.partner_id = v_dev.partner_id;
    if v_n < 1 then raise exception 'cancelling the held order raised no refund against the seller (%)', v_res; end if;

    insert into public.refunds
      (id, order_ref, product_id, item, partner_id, seller, first_party, customer, buyer_type, user_id,
       amount, currency, reason, requested, decider, sla_due, state)
    values
      ('RFN-SELFCHECK-FU-CTL', 'ORD-SELFCHECK-FU-TWO', v_dev.id, v_dev.name, v_dev.partner_id, v_dev.seller, false,
       'Self-check', 'consumer', v_user, 1, v_cur, 'changed-mind', current_date, 'seller', current_date + 3, 'requested');

    perform set_config('request.jwt.claims', json_build_object('sub', v_seller, 'role', 'authenticated')::text, true);
    set local role authenticated;
    if (select count(*) from public.refunds f where f.id = 'RFN-SELFCHECK-FU-CTL') <> 1
       or (select count(*) from public.orders o where o.id = v_two) <> 1 then
      reset role;
      raise exception 'the seller cannot read their own order and refund, so the refusals below prove nothing';
    end if;
    if (select count(*) from public.refunds f where f.order_ref = 'ORD-SELFCHECK-FU-FR') <> 0
       or (select count(*) from public.orders o where o.id = v_fr) <> 0
       or (select count(*) from public.order_items i where i.order_id = v_fr) <> 0 then
      reset role;
      raise exception 'a seller can see an order cancelled after a fraud review, or its refunds';
    end if;
    update public.refunds f set state = 'declined' where f.order_ref = 'ORD-SELFCHECK-FU-FR';
    get diagnostics v_n = row_count;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if v_n <> 0 then raise exception 'a seller decided a refund of an order they never saw'; end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the orders check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- 4 and 5: part months and the supplementary invoice, rolled back ----
     On two account-currencies that have never been billed (a business in a
     market that also takes a second currency), so no real invoice is
     touched. */
  begin
    select ea.id, mc.currency into v_a
      from public.enterprise_accounts ea
      join public.market_currencies mc on mc.market_code = ea.market
     where not exists (select 1 from public.enterprise_subscriptions s
                        where s.account_id = ea.id and coalesce(s.currency, ea.currency) = mc.currency)
       and not exists (select 1 from public.enterprise_invoices i
                        where i.account_id = ea.id and i.currency = mc.currency and i.kind = 'recurring')
       and (mc.currency = 'USD'
            or exists (select 1 from public.fx_rates f where f.base = 'USD' and f.quote = mc.currency
                         and f.as_of <= (date_trunc('month', current_date) - interval '1 month')::date))
     order by ea.id, mc.currency
     limit 1;
    select ea.id, mc.currency into v_b
      from public.enterprise_accounts ea
      join public.market_currencies mc on mc.market_code = ea.market
     where ea.id <> coalesce(v_a.id, '')
       and not exists (select 1 from public.enterprise_subscriptions s
                        where s.account_id = ea.id and coalesce(s.currency, ea.currency) = mc.currency)
       and not exists (select 1 from public.enterprise_invoices i
                        where i.account_id = ea.id and i.currency = mc.currency and i.kind = 'recurring')
       and (mc.currency = 'USD'
            or exists (select 1 from public.fx_rates f where f.base = 'USD' and f.quote = mc.currency
                         and f.as_of <= (date_trunc('month', current_date) - interval '1 month')::date))
     order by ea.id, mc.currency
     limit 1;

    if v_a.id is null or v_b.id is null or v_prev < date '2026-08-01' then
      raise notice 'BILLING SELF-CHECK SKIPPED: the part-month and supplementary (-S2) checks did not run, because there are no two business account-currencies that have never been billed to run them on.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    v_dim := extract(day from (v_p - 1))::integer;
    v_prev_id := format('INV-%s-%s-%s-S', replace(v_a.id, 'ENT-', ''), to_char(v_prev, 'YYYYMM'), v_a.currency);
    v_id := format('INV-%s-%s-%s-S', replace(v_a.id, 'ENT-', ''), to_char(v_p, 'YYYYMM'), v_a.currency);
    v_s2 := format('INV-%s-%s-%s-S2', replace(v_b.id, 'ENT-', ''), to_char(v_prev, 'YYYYMM'), v_b.currency);

    /* The month before last is billed with one subscription on it. */
    insert into public.enterprise_subscriptions
      (id, account_id, name, seller, vertical, quantity, seats_used, unit_price, unit, monthly,
       started, renews, status, auto_renew, sort_order, currency)
    values ('ESUB-SELFCHECK-FU-X', v_a.id, 'Self-check seats', 'Aventa Telecom', 'iot', 2, 0, 50.00, 'per seat/mo', 100.00,
            v_prev + 9, v_prev + 365, 'active', true, 998, v_a.currency);
    v_res := public.bill_account_subscriptions(v_p);
    if not exists (select 1 from public.enterprise_invoice_lines l
                    where l.invoice_id = v_prev_id and l.subscription_id = 'ESUB-SELFCHECK-FU-X'
                      and l.amount = 100.00 and l.covers_month = v_prev) then
      raise exception 'the month before last was not billed with its subscription (%)', v_res;
    end if;
    select i.total, (select count(*) from public.enterprise_invoice_lines l where l.invoice_id = i.id)
      into v_total, v_lines
      from public.enterprise_invoices i where i.id = v_prev_id;

    /* Then a subscription that started on the 20th of that month turns up,
       and B's month before last has no invoice at all. */
    insert into public.enterprise_subscriptions
      (id, account_id, name, seller, vertical, quantity, seats_used, unit_price, unit, monthly,
       started, renews, status, auto_renew, sort_order, currency)
    values
      ('ESUB-SELFCHECK-FU-Y', v_a.id, 'Self-check late seats', 'Aventa Telecom', 'iot', 3, 0, 30.00, 'per seat/mo', 90.00,
       v_prev + 19, v_prev + 365, 'active', true, 999, v_a.currency),
      ('ESUB-SELFCHECK-FU-Z', v_b.id, 'Self-check backfilled seats', 'Aventa Telecom', 'iot', 1, 0, 40.00, 'per seat/mo', 40.00,
       v_prev, v_prev + 365, 'active', true, 999, v_b.currency),
      /* Started three months before the month billed: caught up one month at most. */
      ('ESUB-SELFCHECK-FU-W', v_a.id, 'Self-check old seats', 'Aventa Telecom', 'iot', 1, 0, 25.00, 'per seat/mo', 25.00,
       (v_p - interval '3 months')::date, v_p + 365, 'active', true, 1000, v_a.currency);

    v_res := public.bill_account_subscriptions(current_date);

    /* 4: the part month is on last month's invoice, pro rata, named for its days. */
    if not exists (select 1 from public.enterprise_invoice_lines l
                    where l.invoice_id = v_id and l.subscription_id = 'ESUB-SELFCHECK-FU-Y'
                      and l.covers_month = v_prev
                      and l.unit_price = round(30.00 * (v_dim - 19) / v_dim, 2)
                      and l.amount = round(30.00 * (v_dim - 19) / v_dim, 2) * 3
                      and l.description = format('Self-check late seats — Part month 20–%s %s', v_dim, to_char(v_prev, 'Mon YYYY'))) then
      raise exception 'the late subscription''s part month is not on % (%)', v_id, v_res;
    end if;
    if not exists (select 1 from public.enterprise_invoice_lines l
                    where l.invoice_id = v_id and l.subscription_id = 'ESUB-SELFCHECK-FU-Y'
                      and l.covers_month = v_p and l.amount = 90.00) then
      raise exception 'the late subscription''s own month is not on %', v_id;
    end if;
    if exists (select 1 from public.enterprise_invoice_lines l
                where l.invoice_id = v_id and l.subscription_id = 'ESUB-SELFCHECK-FU-X' and l.covers_month = v_prev) then
      raise exception 'a subscription already billed for a month was billed for it again';
    end if;
    if (select i.total from public.enterprise_invoices i where i.id = v_prev_id) is distinct from v_total
       or (select count(*) from public.enterprise_invoice_lines l where l.invoice_id = v_prev_id) <> v_lines then
      raise exception 'the raised invoice % was changed', v_prev_id;
    end if;
    if (select i.recurring from public.enterprise_invoices i where i.id = v_id)
       is distinct from (select sum(l.amount) from public.enterprise_invoice_lines l where l.invoice_id = v_id) then
      raise exception 'the invoice with a part month does not add up';
    end if;

    /* 5: B's missed month gets its supplementary invoice, and no -S. */
    if not exists (select 1 from public.enterprise_invoices i
                    where i.id = v_s2 and i.kind = 'recurring' and i.period = to_char(v_prev, 'Mon YYYY')
                      and i.issued = current_date and i.note like '%Supplementary%')
       or not exists (select 1 from public.enterprise_invoice_lines l
                       where l.invoice_id = v_s2 and l.subscription_id = 'ESUB-SELFCHECK-FU-Z'
                         and l.amount = 40.00 and l.covers_month = v_prev)
       or exists (select 1 from public.enterprise_invoices i
                   where i.id = format('INV-%s-%s-%s-S', replace(v_b.id, 'ENT-', ''), to_char(v_prev, 'YYYYMM'), v_b.currency)) then
      raise exception 'the missed month did not get its supplementary invoice % (%)', v_s2, v_res;
    end if;
    if coalesce((v_res ->> 'supplementary')::integer, 0) < 1 or coalesce((v_res ->> 'part_months')::integer, 0) < 1 then
      raise exception 'the run does not report its supplementary invoices and part months (%)', v_res;
    end if;

    /* Never twice. */
    select count(*) into v_lines from public.enterprise_invoice_lines l
     where l.subscription_id in ('ESUB-SELFCHECK-FU-X', 'ESUB-SELFCHECK-FU-Y', 'ESUB-SELFCHECK-FU-Z');
    v_res := public.bill_account_subscriptions(current_date);
    if (v_res ->> 'invoices')::integer <> 0 or (v_res ->> 'supplementary')::integer <> 0
       or (v_res ->> 'part_months')::integer <> 0 then
      raise exception 'a second run raised something again (%)', v_res;
    end if;
    if (select count(*) from public.enterprise_invoice_lines l
         where l.subscription_id in ('ESUB-SELFCHECK-FU-X', 'ESUB-SELFCHECK-FU-Y', 'ESUB-SELFCHECK-FU-Z')) <> v_lines then
      raise exception 'a second run billed a self-check subscription again';
    end if;

    /* One month of catch-up at most: the subscription started three months
       before the month billed has one line for an earlier month (the month
       before), and no supplementary invoice is raised for anything older. */
    if (select count(*) from public.enterprise_invoice_lines l
         where l.subscription_id = 'ESUB-SELFCHECK-FU-W' and l.covers_month < v_p) <> 1
       or not exists (select 1 from public.enterprise_invoice_lines l
                       where l.subscription_id = 'ESUB-SELFCHECK-FU-W' and l.covers_month = v_prev
                         and l.invoice_id = v_id and l.amount = 25.00)
       or exists (select 1 from public.enterprise_invoices i
                   where i.account_id = v_a.id and i.currency = v_a.currency and i.kind = 'recurring'
                     and i.id not in (v_prev_id, v_id)) then
      raise exception 'a subscription started three months back was caught up more than one month';
    end if;

    /* A back-dated run for the month before: B's month has its -S2, so no -S
       is raised on top of it, and nothing is billed twice. (W may be caught
       up for the month before that one, which is that run's one month.) */
    select count(*) into v_lines from public.enterprise_invoice_lines l
     where l.subscription_id in ('ESUB-SELFCHECK-FU-X', 'ESUB-SELFCHECK-FU-Y', 'ESUB-SELFCHECK-FU-Z');
    v_res := public.bill_account_subscriptions(v_p);
    if exists (select 1 from public.enterprise_invoices i
                where i.id = format('INV-%s-%s-%s-S', replace(v_b.id, 'ENT-', ''), to_char(v_prev, 'YYYYMM'), v_b.currency)) then
      raise exception 'a back-dated run raised a -S on top of the month''s -S2 (%)', v_res;
    end if;
    if (select count(*) from public.enterprise_invoice_lines l
         where l.subscription_id in ('ESUB-SELFCHECK-FU-X', 'ESUB-SELFCHECK-FU-Y', 'ESUB-SELFCHECK-FU-Z')) <> v_lines then
      raise exception 'a back-dated run billed a self-check subscription again (%)', v_res;
    end if;

    /* The night's invoices job still runs it, and says so. */
    v_res := public.run_invoicing(current_date);
    if not (v_res -> 'subscriptions' ? 'supplementary') then
      raise exception 'the invoicing run does not report supplementary invoices (%)', v_res;
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the billing check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
end $$;

commit;
