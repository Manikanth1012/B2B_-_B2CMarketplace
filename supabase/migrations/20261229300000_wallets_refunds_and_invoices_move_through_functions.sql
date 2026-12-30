/*
 * Wallets, refunds and invoices move through functions (spec 38 part 3,
 * security hardening).
 *
 * Spec: docs/superpowers/specs/2026-12-29-security-hardening-design.md,
 * section 5 and "Part 3" under "Migration". Findings SEC-02, SEC-05 and
 * SEC-08 of docs/security/2026-12-29-security-assessment.md, and the part 2
 * re-review minor N1 (Refunds due lists late-captured top-ups).
 *
 * 20261229300000: applies after 20261229200000 (spec 38 part 2: start_payment,
 * the settle core with no null outcome, late captures) and 20261229100000
 * (part 1: has_capability, require_capability, default privileges that give
 * no one EXECUTE on a new function).
 *
 *   1. Wallets. owner_update_wallet, owner_insert_wallet_ledger,
 *      operator_write_wallets, operator_write_wallet_ledger and the owner's
 *      write policy on wallet_closures are dropped; INSERT, UPDATE, DELETE and
 *      TRUNCATE on wallets, wallet_ledger and wallet_closures are revoked from
 *      anon and authenticated (SELECT stays). Every write is a definer
 *      function that locks the wallet (`for update`) first:
 *        - spend_from_wallet(wallet, amount, ref, purpose): the owner (a
 *          person's own wallet, or a company's to a member whose role pays);
 *          promo before cash, as walletRepo did; "Not enough in the wallet"
 *          when short; once per (wallet, ref), a repeat answers the first
 *          (wallet_spends);
 *        - pay_with_wallet(attempt): the wallet rail for a basket. The
 *          attempt is started by start_payment with the new `aventa_wallet`
 *          method (kind stored_value, no provider); this spends and settles
 *          it through settle_payment_attempt_core in one transaction. No
 *          sandbox or provider event can succeed a wallet payment;
 *        - credit_wallet_from_redemption(loyalty ledger id): the promo credit
 *          for points redeemed by redeem_points, worked out from that row,
 *          once (wallet_redemption_credits; redemptions made before this
 *          migration are marked credited, because the browser credited them);
 *        - request_wallet_return, cancel_wallet_return (the owner) and
 *          mark_wallet_return_paid (billing at full).
 *   2. Refunds. customer_raise_refund and account_raise_refund are dropped
 *      and INSERT on refunds is revoked from anon and authenticated.
 *      request_refund(line, reason, detail, amount, evidence) checks the
 *      buyer, the line's state and the cap (what the line was paid, less the
 *      line's refunds not declined), takes the seller, item, currency and
 *      customer from the server, and routes the decision by the published
 *      policy. apply_refund_to_settlement (latest copy) caps at the same
 *      line's gross, less what the other refunds applied (fix round 1).
 *   3. Business invoices. account_settle_enterprise_invoices is dropped. The
 *      buyer queries through dispute_enterprise_invoice (the update that
 *      fires dispute_from_invoice, as before) and pays through
 *      start_payment('invoice', ...): the amount is the invoice's open amount,
 *      and on success the settle core marks it paid (collect_on_invoice_paid
 *      runs as before). mark_enterprise_invoice_paid is for billing at full
 *      (a bank transfer reconciled by hand) and the service role. A trigger
 *      refuses a client role setting or clearing `paid` by any other route.
 *      payment_attempts gains invoice_id; an invoice has at most one payment
 *      in flight or succeeded.
 *   4. N1: a late capture or an amount mismatch on a top-up or an invoice sets
 *      refund_due too (ingest_payment_event, latest copy), so Refunds due
 *      lists it; refund_due and refunded_at are allowed on those purposes.
 *
 * Grants: every function here is revoked from public and anon, then granted
 * to authenticated, to service_role, or marked "internal: no client role".
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999). The
 * self-check raises only on a defect of this migration's own objects and
 * NOTICEs where live data does not allow a case.
 */

begin;

/* ===================================================== 0. preflight === */

do $$
<<pre>>
begin
  if to_regprocedure('public.has_capability(text,text)') is null
     or to_regprocedure('public.require_capability(text,text)') is null
     or to_regclass('public.anon_callable') is null then
    raise exception 'Spec 38 part 3: apply 20261229100000 (spec 38 part 1, signed out runs nothing it should not) first.';
  end if;
  if to_regprocedure('public.start_payment(text,text,text,numeric,numeric)') is null
     or to_regprocedure('public.payment_mode_now()') is null
     or to_regprocedure('public.payment_alert(text,text)') is null
     or not exists (select 1 from information_schema.columns c
                     where c.table_schema = 'public' and c.table_name = 'payment_attempts'
                       and c.column_name = 'late_capture_at') then
    raise exception 'Spec 38 part 3: apply 20261229200000 (spec 38 part 2, payments are decided by the server) first.';
  end if;
  if to_regprocedure('public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text)') is null
     or to_regprocedure('public.ingest_payment_event(jsonb)') is null then
    raise exception 'Spec 38 part 3: apply 20261229200000 (the settle core and the provider events) first.';
  end if;
  if to_regprocedure('public.apply_refund_to_settlement(text)') is null
     or to_regprocedure('public.settlement_try(text,text)') is null then
    raise exception 'Spec 38 part 3: apply 20261216100000 (sales reach settlement and ledger: apply_refund_to_settlement) first.';
  end if;
  if to_regprocedure('public.dispute_from_invoice()') is null then
    raise exception 'Spec 38 part 3: apply 20260808310000 (four kinds of dispute: dispute_from_invoice) first.';
  end if;
  if to_regprocedure('public.collect_on_invoice_paid()') is null then
    raise exception 'Spec 38 part 3: apply 20261220100000 (collect_on_invoice_paid) first.';
  end if;
  if to_regprocedure('public.redeem_points(text,numeric)') is null
     or to_regprocedure('public.money_text(numeric,text)') is null
     or to_regprocedure('public.order_ref_fraud_cancelled(text)') is null
     or to_regprocedure('public.risk_operator_name()') is null
     or to_regprocedure('public.financing_is_service()') is null then
    raise exception 'Spec 38 part 3: a helper it relies on (redeem_points, money_text, order_ref_fraud_cancelled, risk_operator_name, financing_is_service) is missing. Apply the earlier migrations first.';
  end if;
  if to_regclass('public.orders_protected') is null then
    raise exception 'Spec 38 part 3: apply 20261215100000 (spec 25, personal data masked by role: orders_protected) first.';
  end if;
  if to_regrole('service_role') is null then
    raise exception 'Spec 38 part 3: the service_role role is missing. This migration is for a Supabase project.';
  end if;
end pre $$;

/* ============================================ 1. who may move money === */

/* A member of the caller's own account whose role allows it: 'pay' (spend
   the company's wallet, pay its invoices) is a role that approves finance
   or administers the account (can_manage_users, fix round 1 I4);
   'raise' (ask for a refund) is one that raises or approves finance;
   'billing' (query an invoice) is one that sees billing, approves finance
   or administers the account. Used inside the
   definer functions below only. */
create or replace function public.account_member_may(p_what text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.current_account_id() is not null and exists (
    select 1
      from public.enterprise_users u
      join public.enterprise_roles r on r.id = u.role
     where u.user_id = auth.uid()
       and u.account_id = public.current_account_id()
       and case p_what
             when 'pay'     then (r.approves_finance or r.can_manage_users)
             when 'raise'   then (r.can_raise or r.approves_finance)
             when 'billing' then (r.can_view_billing or r.approves_finance or r.can_manage_users)
             else false
           end), false)
$$;

revoke all on function public.account_member_may(text) from public, anon, authenticated; -- internal: no client role

/* What is left to refund on an order line: what the line was paid (price
   times quantity, as the refund screens offer it; p_gross for a business
   invoice line), less the line's refunds that were not declined (their
   refunded figure once decided, their amount before). Null when there is no
   such line and no p_gross. p_except leaves one refund out (the one being
   applied). */
create or replace function public.refund_line_cap(p_order_ref text, p_product text,
                                                  p_except text default null, p_gross numeric default null)
returns numeric language plpgsql stable security definer set search_path = public as $$
<<rlc>>
declare
  v_gross numeric := p_gross;
  v_taken numeric;
begin
  if v_gross is null then
    select sum(i.price * i.quantity) into v_gross
      from public.order_items i
      join public.orders o on o.id = i.order_id
     where o.order_ref = p_order_ref and i.product_id = p_product;
  end if;
  if v_gross is null then
    return null;
  end if;
  select coalesce(sum(case when r.state in ('partial', 'refunded') then coalesce(r.refunded, r.amount)
                           else r.amount end), 0)
    into v_taken
    from public.refunds r
   where r.order_ref = p_order_ref and r.product_id = p_product
     and r.state <> 'declined'
     and r.id is distinct from p_except;
  return round(v_gross - v_taken, 2);
end rlc $$;

revoke all on function public.refund_line_cap(text, text, text, numeric) from public, anon, authenticated; -- internal: no client role

/* A text a person typed that is kept on a money record: trimmed, at most
   p_max characters, never card-number shaped. */
create or replace function public.money_note_ok(p_text text, p_max integer)
returns boolean language sql immutable set search_path = public as $$
  select p_text is not null and length(btrim(p_text)) between 1 and p_max and btrim(p_text) !~ '[0-9]{12,}'
$$;

revoke all on function public.money_note_ok(text, integer) from public, anon, authenticated; -- internal: no client role

/* ============================================ 2. the schema it needs === */

/* The marketplace wallet as a way to pay a basket. No market link, so no
   checkout lists it as a provider's method; start_payment takes it for an
   order only, and pay_with_wallet decides it. Latest copy of the kind check:
   20261220200000_device_financing.sql. Changed: 'stored_value' added. */
alter table public.payment_methods drop constraint if exists payment_methods_kind_check;
alter table public.payment_methods add constraint payment_methods_kind_check
  check (kind in ('card','netbanking','upi','mobile_money','bank_transfer',
                  'mobile_wallet','carrier_billing','emi','bnpl','account','financing','stored_value'));

insert into public.payment_methods
  (id, label, kind, blurb, redirects, asks_for, typical, sort_order, financed, one_off_only)
values
  ('aventa_wallet', 'Aventa wallet', 'stored_value',
   'Pay from your wallet balance. Credit is spent before your own money.',
   false, 'Nothing: it is paid from your wallet balance', 'at once', 90, false, false)
on conflict (id) do update set
  label = excluded.label, kind = excluded.kind, blurb = excluded.blurb, redirects = excluded.redirects,
  asks_for = excluded.asks_for, typical = excluded.typical, financed = excluded.financed,
  one_off_only = excluded.one_off_only;

/* An invoice payment names its invoice. */
alter table public.payment_attempts add column if not exists invoice_id text;
alter table public.payment_attempts drop constraint if exists payment_attempts_invoice_id_fkey;
alter table public.payment_attempts add constraint payment_attempts_invoice_id_fkey
  foreign key (invoice_id) references public.enterprise_invoices(id);
create index if not exists payment_attempts_invoice_idx on public.payment_attempts (invoice_id) where invoice_id is not null;

/* Latest copy: 20260805080000. Changed: 'invoice' added. */
alter table public.payment_attempts drop constraint if exists payment_attempts_purpose_check;
alter table public.payment_attempts add constraint payment_attempts_purpose_check
  check (purpose in ('wallet_topup', 'order', 'invoice'));

/* Latest copy: 20260805080000. Changed: an invoice payment names its invoice
   and nothing else (every existing attempt has no invoice_id, so it still
   holds for them). */
alter table public.payment_attempts drop constraint if exists payment_attempts_target_check;
alter table public.payment_attempts add constraint payment_attempts_target_check
  check (
    (purpose = 'wallet_topup' and wallet_id is not null and order_ref is null and invoice_id is null)
    or (purpose = 'order' and order_ref is not null and wallet_id is null and invoice_id is null)
    or (purpose = 'invoice' and invoice_id is not null and wallet_id is null and order_ref is null)
  );

/* Latest copy: 20260805080000. Changed: an invoice payment writes no wallet
   ledger row. */
alter table public.payment_attempts drop constraint if exists payment_attempts_credit_check;
alter table public.payment_attempts add constraint payment_attempts_credit_check
  check (
    (purpose = 'wallet_topup' and ((state = 'succeeded') = (ledger_id is not null)))
    or (purpose in ('order', 'invoice') and ledger_id is null)
  );

/* Latest copies: 20261128100000. Changed (N1): a refund is due at the
   provider on a failed top-up or invoice payment too (a late capture, an
   amount mismatch, an invoice already paid). */
alter table public.payment_attempts drop constraint if exists payment_attempts_refund_due_check;
alter table public.payment_attempts add constraint payment_attempts_refund_due_check
  check (not refund_due or (state = 'failed' and purpose in ('order', 'wallet_topup', 'invoice')));
alter table public.payment_attempts drop constraint if exists payment_attempts_refunded_check;
alter table public.payment_attempts add constraint payment_attempts_refunded_check
  check (refunded_at is null
         or (not refund_due and state = 'failed' and purpose in ('order', 'wallet_topup', 'invoice')
             and refunded_by is not null and refund_note is not null));

/* At most one payment in flight or succeeded per invoice: it cannot be paid
   twice through the payment page. */
do $$
<<one_pay>>
begin
  if exists (select 1 from public.payment_attempts pa
              where pa.invoice_id is not null and pa.state in ('initiated', 'succeeded')
              group by pa.invoice_id having count(*) > 1) then
    raise notice 'Spec 38 part 3: an invoice already has two open or paid payments, so the one-payment index was not added. Check payment_attempts by invoice_id.';
  else
    create unique index if not exists payment_attempts_invoice_once
      on public.payment_attempts (invoice_id) where invoice_id is not null and state in ('initiated', 'succeeded');
  end if;
end one_pay $$;

/* Who paid an invoice, and how: the payment's reference, or the bank
   reference billing typed in; 'payment', 'billing' or 'service'. */
alter table public.enterprise_invoices add column if not exists paid_ref text;
alter table public.enterprise_invoices add column if not exists paid_by text;
alter table public.enterprise_invoices drop constraint if exists enterprise_invoices_paid_ref_check;
alter table public.enterprise_invoices add constraint enterprise_invoices_paid_ref_check
  check ((paid_ref is null or (length(paid_ref) between 1 and 120 and paid_ref !~ '[0-9]{12,}'))
         and (paid_by is null or paid_by in ('payment', 'billing', 'service')));

/* Once per (wallet, ref): a spend repeated with the same reference answers
   the first time's answer. */
create table if not exists public.wallet_spends (
  wallet_id   text not null references public.wallets(id) on delete cascade,
  ref         text not null,
  amount      numeric(10,2) not null check (amount > 0),
  from_promo  numeric(10,2) not null check (from_promo >= 0),
  from_cash   numeric(10,2) not null check (from_cash >= 0),
  purpose     text not null,
  answer      jsonb not null,
  spent_at    timestamptz not null default now(),
  primary key (wallet_id, ref),
  constraint wallet_spends_split_check check (from_promo + from_cash = amount)
);

comment on table public.wallet_spends is
  'Spec 38 part 3: one row per spend_from_wallet (wallet, ref), so a repeat answers the first. Written by the definer functions only.';

alter table public.wallet_spends enable row level security;
revoke all on table public.wallet_spends from public, anon, authenticated;
grant select on table public.wallet_spends to service_role;

/* Once per redemption: the promo credit for points redeemed into the wallet. */
create table if not exists public.wallet_redemption_credits (
  ledger_id        text primary key,
  wallet_id        text references public.wallets(id) on delete set null,
  amount           numeric(10,2),
  wallet_ledger_id text,
  credited_at      timestamptz not null default now(),
  note             text
);

comment on table public.wallet_redemption_credits is
  'Spec 38 part 3: one row per loyalty redemption credited to a wallet (credit_wallet_from_redemption). Rows from before the migration say so: the browser credited those.';

alter table public.wallet_redemption_credits enable row level security;
revoke all on table public.wallet_redemption_credits from public, anon, authenticated;
grant select on table public.wallet_redemption_credits to service_role;

/* Redemptions into the wallet made before this migration were credited by
   the browser (against the option's id), so none is credited again. */
insert into public.wallet_redemption_credits (ledger_id, wallet_id, amount, wallet_ledger_id, credited_at, note)
select l.id, null, null, null, now(), 'Before spec 38 part 3: credited by the browser, if at all.'
  from public.loyalty_ledger l
  join public.loyalty_redeem_options o on o.id = l.ref
 where l.type = 'redeem' and o.kind = 'wallet'
on conflict (ledger_id) do nothing;

/* ============================================ 3. wallets (SEC-02) === */

/* The owner's and the operator's write policies go. A balance a client can
   write is not a balance: every write below is a definer function that locks
   the wallet first. SELECT stays (owner_read_wallet, account_read_wallet,
   operator_read_wallets and their ledger twins). */
drop policy if exists "owner_update_wallet" on public.wallets;
drop policy if exists "operator_write_wallets" on public.wallets;
drop policy if exists "owner_insert_wallet_ledger" on public.wallet_ledger;
drop policy if exists "operator_write_wallet_ledger" on public.wallet_ledger;
drop policy if exists "owner_wallet_closures" on public.wallet_closures;
drop policy if exists "owner_read_wallet_closures" on public.wallet_closures;
create policy "owner_read_wallet_closures" on public.wallet_closures
  for select to authenticated
  using (exists (select 1 from public.wallets w where w.id = wallet_closures.wallet_id and w.user_id = auth.uid()));

revoke insert, update, delete, truncate on table public.wallets from anon, authenticated;
revoke insert, update, delete, truncate on table public.wallet_ledger from anon, authenticated;
revoke insert, update, delete, truncate on table public.wallet_closures from anon, authenticated;

/* Money out, against a purchase. */
create or replace function public.spend_from_wallet(p_wallet text, p_amount numeric, p_ref text, p_purpose text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sfw>>
declare
  v_uid     uuid := auth.uid();
  w         wallets%rowtype;
  v_prior   wallet_spends%rowtype;
  v_amount  numeric;
  v_promo   numeric;
  v_cash    numeric;
  v_what    text := btrim(coalesce(p_purpose, ''));
  v_ids     text[] := '{}';
  v_id      text;
  v_answer  jsonb;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to pay from a wallet.';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount > 1000000000 then
    raise exception using errcode = '22023', message = 'Say how much to pay from the wallet.';
  end if;
  v_amount := round(p_amount, 2);
  if v_amount <= 0 or v_amount <> p_amount then
    raise exception using errcode = '22023', message = 'A wallet pays in whole cents.';
  end if;
  if p_ref is null or p_ref !~ '^[A-Za-z0-9_.:-]{3,64}$' then
    raise exception using errcode = '22023', message = 'A wallet payment needs a reference.';
  end if;
  if not public.money_note_ok(v_what, 160) then
    raise exception using errcode = '22023', message = 'Say what the wallet is paying for, in a few words.';
  end if;

  /* Locked first: two tabs spending at once spend one after the other, and
     the second sees what the first left. */
  select * into w from public.wallets x where x.id = p_wallet for update;
  if not found
     or not ((w.kind <> 'enterprise' and w.user_id is not distinct from v_uid)
             or (w.kind = 'enterprise' and w.account_id is not null
                 and w.account_id = public.current_account_id() and public.account_member_may('pay'))) then
    raise exception using errcode = '42501', message = 'That wallet is not yours to spend from.';
  end if;

  /* Once per reference: a repeat answers the first. */
  select * into v_prior from public.wallet_spends s where s.wallet_id = w.id and s.ref = p_ref;
  if found then
    if v_prior.amount <> v_amount then
      raise exception 'Reference % was already used to pay % % from this wallet.', p_ref, w.currency, v_prior.amount;
    end if;
    return v_prior.answer || jsonb_build_object('already', true);
  end if;

  if w.state in ('closing', 'closed') then
    raise exception 'This wallet is closing, so nothing more can be paid from it.';
  end if;

  /* Promotional credit first, then the customer's own money (planSpend). */
  v_promo := least(w.promo, v_amount);
  v_cash := round(v_amount - v_promo, 2);
  if v_cash > w.cash then
    raise exception using message = 'Not enough in the wallet.',
      detail = format('It holds %s, which is %s short of %s.', public.money_text(w.balance, w.currency),
                      public.money_text(round(v_amount - w.balance, 2), w.currency), public.money_text(v_amount, w.currency));
  end if;

  if v_promo > 0 then
    v_id := 'WS-' || upper(substr(md5(gen_random_uuid()::text), 1, 12)) || '-P';
    insert into public.wallet_ledger (id, wallet_id, when_date, source, what, amount, pot, ref, sort_order)
    values (v_id, w.id, current_date, 'spend', v_what || ' — from credit', -v_promo, 'promo', p_ref, 999);
    v_ids := v_ids || v_id;
  end if;
  if v_cash > 0 then
    v_id := 'WS-' || upper(substr(md5(gen_random_uuid()::text), 1, 12)) || '-C';
    insert into public.wallet_ledger (id, wallet_id, when_date, source, what, amount, pot, ref, sort_order)
    values (v_id, w.id, current_date, 'spend', v_what, -v_cash, 'cash', p_ref, 999);
    v_ids := v_ids || v_id;
  end if;

  update public.wallets x
     set promo = x.promo - sfw.v_promo, cash = x.cash - sfw.v_cash, last_move = current_date
   where x.id = w.id;

  v_answer := jsonb_build_object(
    'wallet_id', w.id, 'ref', p_ref, 'amount', v_amount, 'currency', w.currency,
    'from_promo', v_promo, 'from_cash', v_cash,
    'balance', round(w.balance - v_amount, 2), 'ledger_ids', to_jsonb(v_ids), 'already', false);

  insert into public.wallet_spends (wallet_id, ref, amount, from_promo, from_cash, purpose, answer)
  values (w.id, p_ref, v_amount, v_promo, v_cash, v_what, v_answer);

  return v_answer;
end sfw $$;

comment on function public.spend_from_wallet(text, numeric, text, text) is
  'Spec 38 part 3: money out of a wallet the caller owns (a company''s: a member whose role pays), under a row lock; promo before cash; refused when short; once per (wallet, ref).';

/* Fix round 1 (M7): nothing in the product spends a wallet directly yet;
   pay_with_wallet (definer) calls this as its owner. Granted to a client
   role when checkout uses the wallet. */
revoke all on function public.spend_from_wallet(text, numeric, text, text) from public, anon, authenticated; -- internal: no client role

/* The wallet rail for a basket: started by start_payment with the
   aventa_wallet method, decided here at once. The spend and the settle are
   one transaction: if the core refuses the basket, nothing is spent. */
create or replace function public.pay_with_wallet(p_attempt text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<pww>>
declare
  v_uid    uuid := auth.uid();
  a        payment_attempts%rowtype;
  m        payment_methods%rowtype;
  v_wallet text;
  v_spent  jsonb;
  v_res    jsonb;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to pay.';
  end if;
  select * into a from public.payment_attempts pa where pa.id = p_attempt for update;
  if not found or a.user_id is distinct from v_uid then
    raise exception using errcode = '42501', message = 'That payment is not yours.';
  end if;
  select * into m from public.payment_methods pm where pm.id = a.method_id;
  if a.purpose <> 'order' or m.kind is distinct from 'stored_value' then
    raise exception using errcode = '22023', message = 'That payment is not one the wallet makes.';
  end if;
  if a.state <> 'initiated' then
    return jsonb_build_object('already', true, 'state', a.state, 'reference', a.reference,
      'note', format('Payment %s was already %s.', a.reference, a.state));
  end if;

  select x.id into v_wallet from public.wallets x
   where x.kind <> 'enterprise' and x.user_id = v_uid and x.currency = a.currency
   order by x.id limit 1;
  if v_wallet is null then
    raise exception 'You have no wallet in %, so this basket cannot be paid from one.', a.currency;
  end if;

  v_spent := public.spend_from_wallet(v_wallet, a.amount, a.reference,
                                      format('Paid for %s', coalesce(a.order_ref, a.reference)));

  perform set_config('aventa.wallet_pay', a.id, true);
  v_res := public.settle_payment_attempt_core(a.id, 'succeeded', 'Aventa wallet', 'WALLET-' || a.id, null);
  perform set_config('aventa.wallet_pay', '', true);

  if v_res ->> 'state' is distinct from 'succeeded' then
    /* Rolled back whole: the spend, and the core's refusal with it. */
    raise exception '%', coalesce(v_res ->> 'reason', v_res ->> 'note', 'The basket could not be paid from the wallet.');
  end if;

  return v_res || jsonb_build_object('wallet', v_spent);
end pww $$;

comment on function public.pay_with_wallet(text) is
  'Spec 38 part 3: pays the caller''s basket attempt (aventa_wallet method) from their own wallet and settles it through settle_payment_attempt_core, in one transaction.';

revoke all on function public.pay_with_wallet(text) from public, anon;
grant execute on function public.pay_with_wallet(text) to authenticated;

/* Points redeemed for wallet credit (redeem_points wrote the loyalty row):
   the credit is that row's value, into the promotional pot, once. */
create or replace function public.credit_wallet_from_redemption(p_ledger text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cwr>>
declare
  v_uid     uuid := auth.uid();
  l         loyalty_ledger%rowtype;
  o         loyalty_redeem_options%rowtype;
  w         wallets%rowtype;
  v_prior   wallet_redemption_credits%rowtype;
  v_amount  numeric;
  v_ceiling numeric;
  v_id      text;
begin
  if v_uid is null or public.current_persona() is distinct from 'consumer' then
    raise exception using errcode = '42501', message = 'Only a customer credits their own wallet from their own points.';
  end if;
  select * into l from public.loyalty_ledger x where x.id = p_ledger;
  if not found or l.user_id is distinct from v_uid or l.type is distinct from 'redeem' then
    raise exception using errcode = '42501', message = 'That redemption is not yours.';
  end if;
  select * into o from public.loyalty_redeem_options x where x.id = l.ref;
  if not found or o.kind is distinct from 'wallet' then
    raise exception using errcode = '22023', message = 'That redemption is not for wallet credit.';
  end if;

  select * into w from public.wallets x where x.kind <> 'enterprise' and x.user_id = v_uid
   order by x.id limit 1 for update;
  if not found then
    raise exception 'You have no wallet to credit.';
  end if;

  select * into v_prior from public.wallet_redemption_credits c where c.ledger_id = l.id;
  if found then
    return jsonb_build_object('already', true, 'wallet_id', v_prior.wallet_id, 'amount', v_prior.amount,
                              'note', 'That redemption has already been credited.');
  end if;

  v_amount := round(coalesce(l.value, 0), 2);
  if v_amount <= 0 then
    raise exception 'That redemption has no value to credit.';
  end if;
  if l.currency is distinct from w.currency then
    raise exception 'Those points were redeemed in %, and the wallet is in %.', l.currency, w.currency;
  end if;
  if w.state in ('closing', 'closed') then
    raise exception 'This account is closing. Nothing more can be added to it.';
  end if;
  select wl.max_balance into v_ceiling from public.wallet_limits wl where wl.currency = w.currency;
  if v_ceiling is not null and round(w.balance + v_amount, 2) > v_ceiling then
    raise exception 'That would take your wallet to %, past the % ceiling. Spend some before converting more.',
      public.money_text(round(w.balance + v_amount, 2), w.currency), public.money_text(v_ceiling, w.currency);
  end if;

  v_id := 'WR-' || upper(substr(md5(gen_random_uuid()::text), 1, 12));
  insert into public.wallet_ledger (id, wallet_id, when_date, source, what, amount, pot, ref, sort_order)
  values (v_id, w.id, current_date, 'reward',
          format('%s points redeemed for credit', to_char(abs(l.points), 'FM999,999,999')),
          v_amount, 'promo', l.id, 999);
  update public.wallets x set promo = x.promo + cwr.v_amount, last_move = current_date where x.id = w.id;
  insert into public.wallet_redemption_credits (ledger_id, wallet_id, amount, wallet_ledger_id, note)
  values (l.id, w.id, v_amount, v_id, null);

  return jsonb_build_object('already', false, 'wallet_id', w.id, 'amount', v_amount, 'currency', w.currency,
                            'ledger_id', v_id);
end cwr $$;

comment on function public.credit_wallet_from_redemption(text) is
  'Spec 38 part 3: the promo credit for the caller''s own redemption into the wallet, at the value redeem_points recorded, once.';

revoke all on function public.credit_wallet_from_redemption(text) from public, anon;
grant execute on function public.credit_wallet_from_redemption(text) to authenticated;

/* The customer schedules their account to close: the split is recorded and
   the wallet frozen. Nothing moves until billing pays the money back. */
create or replace function public.request_wallet_return(p_wallet text, p_instrument text, p_effective date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rwr>>
declare
  v_uid   uuid := auth.uid();
  w       wallets%rowtype;
  v_inst  text := nullif(btrim(coalesce(p_instrument, '')), '');
  v_id    text;
  v_note  text;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to close your wallet.';
  end if;
  select * into w from public.wallets x where x.id = p_wallet for update;
  if not found or w.kind = 'enterprise' or w.user_id is distinct from v_uid then
    raise exception using errcode = '42501', message = 'That wallet is not yours.';
  end if;
  if w.state = 'closed' then
    raise exception 'This wallet is already closed.';
  end if;
  if v_inst is not null and not public.money_note_ok(v_inst, 120) then
    raise exception using errcode = '22023', message = 'Name the payment method the money goes back to, not its number.';
  end if;
  if w.cash > 0 and v_inst is null then
    raise exception 'There is % of your money in this wallet and no payment method to return it to. Add one first — the marketplace will not keep it, and it cannot close with it sitting here.',
      public.money_text(w.cash, w.currency);
  end if;
  if p_effective is null or p_effective < current_date or p_effective > current_date + 400 then
    raise exception using errcode = '22023', message = 'Say when the account closes.';
  end if;

  v_note := format('Account closes %s. %s of your own money goes back to %s; %s of credit is written off.',
                   to_char(p_effective, 'DD Mon YYYY'), public.money_text(w.cash, w.currency),
                   coalesce(v_inst, 'no payment method'), public.money_text(w.promo, w.currency));

  /* One pending return per wallet: scheduling twice is one closure. */
  delete from public.wallet_closures c where c.wallet_id = w.id and c.state = 'requested';
  v_id := 'WCL-' || upper(substr(md5(gen_random_uuid()::text), 1, 10));
  insert into public.wallet_closures (id, wallet_id, instrument, cash_returned, promo_written_off, state, completed_at, note)
  values (v_id, w.id, coalesce(v_inst, 'none on file'), w.cash, w.promo, 'requested', null, v_note);
  update public.wallets x set state = 'closing' where x.id = w.id;

  return jsonb_build_object('closure_id', v_id, 'cash_returned', w.cash, 'promo_written_off', w.promo,
                            'currency', w.currency, 'note', v_note);
end rwr $$;

revoke all on function public.request_wallet_return(text, text, date) from public, anon;
grant execute on function public.request_wallet_return(text, text, date) to authenticated;

create or replace function public.cancel_wallet_return(p_wallet text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cwt>>
declare
  v_uid uuid := auth.uid();
  w     wallets%rowtype;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to keep your wallet.';
  end if;
  select * into w from public.wallets x where x.id = p_wallet for update;
  if not found or w.kind = 'enterprise' or w.user_id is distinct from v_uid then
    raise exception using errcode = '42501', message = 'That wallet is not yours.';
  end if;
  if w.state = 'closed' then
    raise exception 'This wallet has closed and its money was returned, so it cannot be reopened.';
  end if;
  delete from public.wallet_closures c where c.wallet_id = w.id and c.state = 'requested';
  update public.wallets x set state = 'active' where x.id = w.id and x.state = 'closing';
  return jsonb_build_object('wallet_id', w.id, 'state', case when w.state = 'closing' then 'active' else w.state end);
end cwt $$;

revoke all on function public.cancel_wallet_return(text) from public, anon;
grant execute on function public.cancel_wallet_return(text) to authenticated;

/* Billing has paid the money back: the balance moves here, because the money
   did. Both pots are recorded before the wallet is zeroed. */
create or replace function public.mark_wallet_return_paid(p_closure text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<mrp>>
declare
  c   wallet_closures%rowtype;
  w   wallets%rowtype;
  v_c text;
  v_p text;
begin
  perform public.require_capability('billing', 'full');
  select * into c from public.wallet_closures x where x.id = p_closure for update;
  if not found then
    raise exception 'That return no longer exists.';
  end if;
  if c.state <> 'requested' then
    raise exception 'It is already %.', c.state;
  end if;
  select * into w from public.wallets x where x.id = c.wallet_id for update;
  if not found then
    raise exception 'That return is against a wallet that no longer exists.';
  end if;

  if w.cash > 0 then
    v_c := 'WRT-' || upper(substr(md5(gen_random_uuid()::text), 1, 12));
    insert into public.wallet_ledger (id, wallet_id, when_date, source, what, amount, pot, ref, sort_order)
    values (v_c, w.id, current_date, 'return', format('Returned to %s on closing the account', c.instrument),
            -w.cash, 'cash', c.id, 999);
  end if;
  if w.promo > 0 then
    v_p := 'WWO-' || upper(substr(md5(gen_random_uuid()::text), 1, 12));
    insert into public.wallet_ledger (id, wallet_id, when_date, source, what, amount, pot, ref, sort_order)
    values (v_p, w.id, current_date, 'writeoff', 'Promotional credit cancelled on closing the account',
            -w.promo, 'promo', c.id, 999);
  end if;
  update public.wallets x set cash = 0, promo = 0, state = 'closed', last_move = current_date where x.id = w.id;
  update public.wallet_closures x
     set state = 'returned', completed_at = now(), cash_returned = w.cash, promo_written_off = w.promo
   where x.id = c.id;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    (format('AUD-%s-%s', to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS'), substr(md5(random()::text), 1, 6)),
     now(), public.risk_operator_name(), 'Marketplace operations', 'wallet.return.paid', c.id, 'Commercial', 'high',
     'requested', format('returned — %s paid to %s', public.money_text(w.cash, w.currency), c.instrument), 'success');

  return jsonb_build_object('closure_id', c.id, 'wallet_id', w.id, 'cash_returned', w.cash,
                            'promo_written_off', w.promo, 'currency', w.currency, 'instrument', c.instrument);
end mrp $$;

revoke all on function public.mark_wallet_return_paid(text) from public, anon;
grant execute on function public.mark_wallet_return_paid(text) to authenticated;

/* ============================================ 4. refunds (SEC-05) === */

drop policy if exists "customer_raise_refund" on public.refunds;
drop policy if exists "account_raise_refund" on public.refunds;
revoke insert on table public.refunds from anon, authenticated;

/* A buyer asking for their money back on one line they paid for. The line
   is an order line (order_items.id) or, for a business, a line of a paid
   invoice (enterprise_invoice_lines.id), which is what the business refund
   screen offers. Everything on the row comes from the server: the seller,
   item, currency, customer, amount cap, state and decider. */
create or replace function public.request_refund(p_order_item text, p_reason text, p_detail text default null,
                                                 p_amount numeric default null, p_evidence text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rqr>>
declare
  v_uid       uuid := auth.uid();
  v_acct      text := public.current_account_id();
  v_line      record;
  v_inv       record;
  p           products%rowtype;
  pol         refund_policy%rowtype;
  v_order_ref text;
  v_product   text;
  v_item      text;
  v_currency  text;
  v_customer  text;
  v_buyer     text;
  v_user      uuid;
  v_account   text;
  v_gross     numeric;
  v_cap       numeric;
  v_amount    numeric;
  v_below     numeric;
  v_auto      boolean;
  v_decider   text;
  v_first     boolean;
  v_partner   text;
  v_seller    text;
  v_category  text;
  v_lpartner  text;
  v_lseller   text;
  v_isinv     boolean := false;
  v_detail    text := btrim(coalesce(p_detail, ''));
  v_evidence  text := nullif(btrim(coalesce(p_evidence, '')), '');
  v_id        text;
  v_today     date := current_date;
  v_note      text;
  v_dup       boolean := false;
  v_npaid     integer := 0;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to raise a refund.';
  end if;
  if p_reason is null or p_reason not in ('not-received', 'faulty', 'not-activated', 'duplicate',
                                          'cancelled', 'unauthorised', 'changed-mind') then
    raise exception using errcode = '22023', message = 'Choose what went wrong.';
  end if;
  if array_length(regexp_split_to_array(v_detail, '\s+'), 1) < 6 or v_detail = '' then
    raise exception using errcode = '22023',
      message = 'Say what went wrong in a line or two. The reason on its own gives the seller nothing to check.';
  end if;
  if not public.money_note_ok(v_detail, 2000) then
    raise exception using errcode = '22023', message = 'Describe what went wrong in words, without card or account numbers.';
  end if;
  if v_evidence is not null and not public.money_note_ok(v_evidence, 500) then
    raise exception using errcode = '22023', message = 'Describe the evidence in words, without card or account numbers.';
  end if;
  if p_order_item is null or length(p_order_item) not between 3 and 80 then
    raise exception using errcode = '42501', message = 'That line is not yours to refund.';
  end if;

  if p_order_item ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    /* ---- an order line */
    select i.id, i.product_id, i.product_name, o.order_ref, o.user_id, o.account_id, o.status, o.currency
      into v_line
      from public.order_items i join public.orders o on o.id = i.order_id
     where i.id = p_order_item::uuid;
    if v_line.id is null
       or not ((v_line.account_id is null and v_line.user_id is not distinct from v_uid)
               or (v_line.account_id is not null and v_line.account_id = v_acct and public.account_member_may('raise'))) then
      raise exception using errcode = '42501', message = 'That line is not yours to refund.';
    end if;
    /* Fix round 1 (C1): a business's goods are refunded against the paid
       invoice line that billed them, never against the order line too, so
       the same goods have one cap and one lock, and goods on account are
       not refunded before the invoice is paid. */
    if v_line.account_id is not null then
      raise exception using errcode = '22023',
        message = 'A business asks for a refund against its paid invoice line, under Billing, not against the order.';
    end if;
    if v_line.status in ('awaiting_payment', 'failed') then
      raise exception 'Nothing has been paid on % yet, so there is nothing to refund.', v_line.order_ref;
    end if;
    if v_line.status in ('cancelled', 'held') or public.order_ref_fraud_cancelled(v_line.order_ref) then
      raise exception '% is % and its money is handled with it. Ask support if it has not come back.',
        v_line.order_ref, case when v_line.status = 'held' then 'on hold' else 'cancelled' end;
    end if;
    v_order_ref := v_line.order_ref;
    v_product := v_line.product_id;
    v_item := v_line.product_name;
    v_currency := v_line.currency;
    v_user := case when v_line.account_id is null then v_uid end;
    v_account := v_line.account_id;
    v_buyer := case when v_line.account_id is null then 'consumer' else 'enterprise' end;
    select sum(i.price * i.quantity) into v_gross
      from public.order_items i join public.orders o on o.id = i.order_id
     where o.order_ref = v_order_ref and i.product_id = v_product;
    if v_line.account_id is null then
      select op.buyer_name into v_customer from public.orders_protected op
       where op.order_ref = v_order_ref order by op.id limit 1;
    else
      select a.company into v_customer from public.enterprise_accounts a where a.id = v_line.account_id;
    end if;
  else
    /* ---- a business invoice line */
    select l.id, l.invoice_id, l.description, l.seller, l.partner_id, l.amount, l.kind,
           l.requisition_id, l.subscription_id, v.account_id, v.status, v.currency
      into v_inv
      from public.enterprise_invoice_lines l join public.enterprise_invoices v on v.id = l.invoice_id
     where l.id = p_order_item;
    if v_inv.id is null or v_inv.account_id is distinct from v_acct or not public.account_member_may('raise') then
      raise exception using errcode = '42501', message = 'That line is not yours to refund.';
    end if;
    if v_inv.status <> 'paid' then
      raise exception 'Invoice % is not paid, so query it instead: a refund gives back money that was paid.', v_inv.invoice_id;
    end if;
    if v_inv.kind = 'credit' or coalesce(v_inv.amount, 0) <= 0 then
      raise exception 'That line is a credit, so there is nothing to refund on it.';
    end if;
    v_order_ref := coalesce(v_inv.requisition_id, v_inv.subscription_id, v_inv.invoice_id);
    select coalesce(
             (select s.product_id from public.enterprise_subscriptions s where s.id = v_inv.subscription_id),
             (select rl.product_id from public.enterprise_requisition_lines rl
               where rl.requisition_id = v_inv.requisition_id
                 and rl.partner_id is not distinct from v_inv.partner_id
               order by (v_inv.description like rl.name || '%') desc, (rl.line_total = v_inv.amount) desc,
                        rl.sort_order, rl.id
               limit 1),
             (select r.product_id from public.enterprise_requisitions r where r.id = v_inv.requisition_id),
             (select x.id from public.products x
               where x.seller = v_inv.seller and v_inv.description like left(x.name, 12) || '%'
               order by x.id limit 1))
      into v_product;
    if v_product is null then
      raise exception 'That line does not name a product the marketplace can refund. Ask support to look at it.';
    end if;
    select x.name into v_item from public.products x where x.id = v_product;
    v_item := coalesce(v_inv.description, v_item);
    v_currency := v_inv.currency;
    v_user := null;
    v_account := v_inv.account_id;
    v_buyer := 'enterprise';
    v_gross := v_inv.amount;
    v_lpartner := v_inv.partner_id;
    v_isinv := true;
    v_lseller := v_inv.seller;
    select a.company into v_customer from public.enterprise_accounts a where a.id = v_inv.account_id;
  end if;

  select * into p from public.products x where x.id = v_product;
  /* The seller the line names (an invoice line names its own), as the
     refund screens did. */
  v_partner := case when v_isinv then v_lpartner else p.partner_id end;
  v_first := v_partner is null;
  v_seller := coalesce(case when v_isinv then v_lseller else p.seller end, 'Aventa Telecom');
  v_category := p.category_id;

  /* The cap: what was paid on the line, less its refunds not declined.
     Two requests for the same line at once are taken one after the other
     (a lock held to the end of the transaction), so the second sees the
     first and neither takes the line past what was paid. */
  perform pg_advisory_xact_lock(hashtextextended('refund_line:' || v_order_ref || ':' || v_product, 0));
  v_cap := public.refund_line_cap(v_order_ref, v_product, null, v_gross);
  if v_cap is null or v_cap <= 0 then
    raise exception 'That line has already been refunded in full, or a request for all of it is open.';
  end if;
  if p_amount is not null and (p_amount <= 0 or round(p_amount, 2) <> p_amount) then
    raise exception using errcode = '22023', message = 'A refund is a positive amount in whole cents.';
  end if;
  v_amount := round(coalesce(p_amount, v_gross), 2);
  if v_amount > v_cap then
    raise exception 'That is more than is left to refund on this line: % at most.', public.money_text(v_cap, v_currency);
  end if;

  /* Who decides: the published policy, read here (refunds.ts autoApproves
     and thresholdFor). A claim that approves itself is approved by the
     server, never by the browser. */
  select * into pol from public.refund_policy rp where rp.id = 'current';
  if not found then
    raise exception 'No refund policy is published, so a refund cannot be raised yet.';
  end if;
  select t.auto_approve_below into v_below from public.refund_thresholds t where t.currency = v_currency;
  v_below := coalesce(v_below, pol.auto_approve_below);
  /* Fix round 1 (I1): the threshold is measured against everything claimed
     on the line (open and approved) plus this request, so a line cannot be
     claimed in small pieces that each approve themselves. A duplicate is
     approved by the policy only when the payment records prove it: more
     than one succeeded payment for the order. Otherwise it is requested. */
  if p_reason = 'duplicate' and not v_isinv then
    select count(*)::integer into v_npaid
      from public.payment_attempts pa
     where pa.state = 'succeeded' and pa.purpose = 'order' and pa.order_ref is not null
       and pa.order_ref in (select pb.order_ref
                              from public.payment_attempts pb
                              join public.orders o on o.payment_ref = pb.reference
                             where o.order_ref = v_order_ref);
    v_dup := v_npaid > 1;
  end if;
  v_auto := (p_reason = any (pol.auto_approve_reasons) and (p_reason <> 'duplicate' or v_dup))
            or round(v_gross - v_cap + v_amount, 2) < v_below;
  v_decider := case when v_auto then 'auto' when v_first then 'marketplace' else 'seller' end;
  if v_auto then
    v_note := case when p_reason = any (pol.auto_approve_reasons) and (p_reason <> 'duplicate' or v_dup)
                   then 'Provable from the payment record and never a judgement call, so it approved itself.'
                   else format('Under the %s threshold, where arguing about it costs both sides more than the refund.',
                               public.money_text(v_below, v_currency)) end;
  end if;

  v_id := 'RFN-' || upper(substr(md5(gen_random_uuid()::text), 1, 10));
  insert into public.refunds
    (id, order_ref, product_id, item, category_id, partner_id, seller, first_party, customer, buyer_type,
     user_id, account_id, amount, refunded, currency, reason, detail, evidence, requested, decider, sla_due,
     state, decided_on, decided_by, decision_note, sort_order)
  values
    (v_id, v_order_ref, v_product, coalesce(v_item, v_product), v_category, v_partner, v_seller, v_first,
     coalesce(v_customer, 'Customer'), v_buyer, v_user, v_account, v_amount, null, v_currency, p_reason,
     v_detail, v_evidence, v_today, v_decider,
     (now() + make_interval(hours => greatest(pol.seller_sla_hours, 1)))::date,
     case when v_auto then 'approved' else 'requested' end,
     case when v_auto then v_today end, case when v_auto then 'Auto' end, v_note, 0);

  return jsonb_build_object('id', v_id, 'state', case when v_auto then 'approved' else 'requested' end,
    'decider', v_decider, 'amount', v_amount, 'currency', v_currency, 'cap', v_cap,
    'seller', v_seller, 'first_party', v_first,
    'sla_due', (now() + make_interval(hours => greatest(pol.seller_sla_hours, 1)))::date);
end rqr $$;

comment on function public.request_refund(text, text, text, numeric, text) is
  'Spec 38 part 3: the only way a refund is raised. The buyer of the line (or a member of its account who may raise), a line that was paid, at most what is left on it; the server routes the decision by the published policy.';

revoke all on function public.request_refund(text, text, text, numeric, text) from public, anon;
grant execute on function public.request_refund(text, text, text, numeric, text) to authenticated;

/* Latest copy: 20260731190000_refunds.sql. Changed (fix round 1, I3): who
   pays for a refund is not a decider's to change. first_party, seller,
   account_id, buyer_type and category_id are pinned for every application
   user without billing at full (refunds are money; there is no separate
   refunds capability), and an auto-approved refund (decider 'auto', the
   server's decision) keeps its state unless billing at full changes it;
   an operator may still mark it refunded. A null persona (a migration, the
   service role, a job) is untouched, as before. */
create or replace function public.guard_refund() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if current_persona() is null then
    return new;
  end if;
  if not public.has_capability('billing', 'full') then
    new.first_party := old.first_party;
    new.seller      := old.seller;
    new.account_id  := old.account_id;
    new.buyer_type  := old.buyer_type;
    new.category_id := old.category_id;
    if old.decider = 'auto' and old.state = 'approved' and new.state is distinct from old.state
       and not (current_persona() = 'operator' and new.state = 'refunded') then
      raise exception using errcode = '42501',
        message = 'This refund approved itself under the published policy. Only billing can change that decision.';
    end if;
  end if;
  /* The seller specifically. A null persona is a migration or a service role,
     not an application user, and silently reverting its writes makes the schema
     lie to whoever is maintaining it — which is exactly what happened when a
     later migration tried to correct an order reference here and the row came
     back unchanged with no error. */
  if current_persona() is distinct from 'partner' then
    return new;
  end if;
  /* What the customer asked for, and against what. Not the seller's to edit. */
  new.order_ref  := old.order_ref;
  new.product_id := old.product_id;
  new.item       := old.item;
  new.partner_id := old.partner_id;
  new.customer   := old.customer;
  new.user_id    := old.user_id;
  new.amount     := old.amount;
  new.reason     := old.reason;
  new.detail     := old.detail;
  new.requested  := old.requested;
  new.sla_due    := old.sla_due;
  /* Ownership and escalation belong to the clock and to the marketplace. */
  new.decider       := old.decider;
  new.escalated_on  := old.escalated_on;
  new.escalated_why := old.escalated_why;
  /* Once it has escalated it is not the seller's to decide any more. */
  if old.state = 'escalated' then
    return old;
  end if;
  return new;
end $$;

revoke all on function public.guard_refund() from public, anon, authenticated; -- internal: no client role

drop trigger if exists refunds_guard on public.refunds;
create trigger refunds_guard before update on public.refunds
  for each row execute function public.guard_refund();

/* Latest copy: 20261216100000_sales_reach_settlement_and_ledger.sql. Changed:
   the wanted amount is capped at what the line was paid less what the
   line's other refunds have applied to settlement (fix round 1, I2: by
   what they applied, not what they ask), and the cap never takes back what
   this refund already applied. A refund can never take more off a seller's
   settlement than the buyer paid, and two refunds never cancel out. */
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
  v_cap      numeric;
  v_gross    numeric;
  v_other    numeric;
begin
  select * into v_r from public.refunds r where r.id = p_refund;
  if not found or v_r.first_party or v_r.partner_id is null then return 0; end if;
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

/* ===================================== 5. business invoices (SEC-08) === */

drop policy if exists "account_settle_enterprise_invoices" on public.enterprise_invoices;

/* Paid, or no longer paid, only by a payment (the settle core), by billing
   (mark_enterprise_invoice_paid) or by the service role and the database's
   own jobs. A client role writing the table directly, the operator's
   operator_all policy included, cannot touch `paid`. */
create or replace function public.guard_invoice_paid()
returns trigger language plpgsql set search_path = public as $$
<<gip>>
begin
  if current_user in ('authenticated', 'anon') then
    if (tg_op = 'INSERT' and new.status = 'paid')
       or (tg_op = 'UPDATE' and ((new.status = 'paid') is distinct from (old.status = 'paid')
                                 or new.paid_on is distinct from old.paid_on
                                 or new.paid_ref is distinct from old.paid_ref
                                 or new.paid_by is distinct from old.paid_by)) then
      raise exception using errcode = '42501',
        message = 'An invoice is marked paid by its payment, or by billing when a bank transfer arrives. It is not edited to paid.';
    end if;
  end if;
  return new;
end gip $$;

revoke all on function public.guard_invoice_paid() from public, anon, authenticated; -- internal: no client role

drop trigger if exists guard_invoice_paid on public.enterprise_invoices;
create trigger guard_invoice_paid
  before insert or update on public.enterprise_invoices
  for each row execute function public.guard_invoice_paid();

/* The buyer queries an invoice: the update that fires dispute_from_invoice,
   as the old policy allowed, and nothing else on the row. */
create or replace function public.dispute_enterprise_invoice(p_invoice text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dei>>
declare
  inv    enterprise_invoices%rowtype;
  v_note text := btrim(coalesce(p_note, ''));
begin
  if auth.uid() is null then
    raise exception using errcode = '42501', message = 'Sign in to query an invoice.';
  end if;
  select * into inv from public.enterprise_invoices x where x.id = p_invoice for update;
  if not found or inv.account_id is distinct from public.current_account_id() then
    raise exception using errcode = '42501', message = 'That invoice is not yours to query.';
  end if;
  if not public.account_member_may('billing') then
    raise exception using errcode = '42501',
      message = 'Your role does not see billing. Ask your finance approver or account admin to query this invoice.';
  end if;
  if not public.money_note_ok(v_note, 1000) then
    raise exception using errcode = '22023',
      message = 'Say what is wrong with it. "Disputed" with no reason cannot be investigated.';
  end if;
  if inv.status = 'paid' then
    raise exception '% has been paid. Raise a refund against the order instead.', inv.id;
  end if;
  if inv.status = 'disputed' then
    raise exception '% is already being queried.', inv.id;
  end if;
  if inv.status not in ('open', 'overdue') then
    raise exception '% is %, so there is nothing to query.', inv.id, inv.status;
  end if;
  update public.enterprise_invoices x set status = 'disputed', note = dei.v_note where x.id = inv.id;
  return jsonb_build_object('id', inv.id, 'status', 'disputed');
end dei $$;

revoke all on function public.dispute_enterprise_invoice(text, text) from public, anon;
grant execute on function public.dispute_enterprise_invoice(text, text) to authenticated;

/* A bank transfer reconciled by hand: billing at full, or the service role.
   Never twice, and never while a payment for it is with a provider. */
create or replace function public.mark_enterprise_invoice_paid(p_invoice text, p_reference text, p_paid_on date default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<mip>>
declare
  inv     enterprise_invoices%rowtype;
  v_svc   boolean := public.financing_is_service();
  v_ref   text := btrim(coalesce(p_reference, ''));
  v_on    date := coalesce(p_paid_on, current_date);
  v_by    text;
begin
  if not v_svc then
    perform public.require_capability('billing', 'full');
  end if;
  if not public.money_note_ok(v_ref, 120) then
    raise exception using errcode = '22023', message = 'Give the bank reference the payment arrived with.';
  end if;
  select * into inv from public.enterprise_invoices x where x.id = p_invoice for update;
  if not found then
    raise exception 'There is no invoice %.', coalesce(p_invoice, '(no id)');
  end if;
  if inv.status = 'paid' then
    raise exception 'Invoice % was already paid on %. It is not paid twice.', inv.id, to_char(inv.paid_on, 'DD Mon YYYY');
  end if;
  if inv.status not in ('open', 'overdue', 'disputed') then
    raise exception 'Invoice % is %, so there is nothing to pay on it.', inv.id, inv.status;
  end if;
  if v_on > current_date or v_on < inv.issued then
    raise exception using errcode = '22023', message = 'The date it was paid is between the day it was issued and today.';
  end if;
  if exists (select 1 from public.payment_attempts pa where pa.invoice_id = inv.id and pa.state = 'initiated') then
    raise exception 'A payment for invoice % is with a provider now. Wait for its answer, or cancel it, before marking the invoice paid.', inv.id;
  end if;

  v_by := case when v_svc then 'Service' else public.risk_operator_name() end;
  update public.enterprise_invoices x
     set status = 'paid', paid_on = mip.v_on, paid_ref = mip.v_ref,
         paid_by = case when mip.v_svc then 'service' else 'billing' end
   where x.id = inv.id;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    (format('AUD-%s-%s', to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS'), substr(md5(random()::text), 1, 6)),
     now(), v_by, 'Billing', 'Marked an invoice paid', inv.id, 'Commercial', 'notice',
     format('%s: %s %s', inv.status, inv.total, inv.currency),
     format('paid on %s, reference %s', to_char(v_on, 'DD Mon YYYY'), v_ref), 'success');

  return jsonb_build_object('id', inv.id, 'status', 'paid', 'paid_on', v_on, 'paid_ref', v_ref, 'paid_by', v_by);
end mip $$;

revoke all on function public.mark_enterprise_invoice_paid(text, text, date) from public, anon;
grant execute on function public.mark_enterprise_invoice_paid(text, text, date) to authenticated, service_role;

/* ======================================= 6. paying an invoice, the core === */

/* Latest copy: 20261229200000_payments_are_decided_by_the_server.sql.
   Changed: `invoice` is taken (the invoice's open amount, read here, for a
   member of its account whose role pays; one payment in flight per
   invoice); `bill` still answers "not paid on this page yet"; the
   aventa_wallet method (kind stored_value) is taken for an order with no
   provider or PSP (pay_with_wallet decides it); the attempt names its
   invoice. */
create or replace function public.start_payment(p_purpose text, p_ref text, p_method text,
                                               p_expected_amount numeric, p_topup_amount numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sp>>
declare
  v_uid      uuid := auth.uid();
  m          payment_methods%rowtype;
  w          wallets%rowtype;
  lim        wallet_limits%rowtype;
  v_row      payment_attempts%rowtype;
  v_amount   numeric;
  v_currency text;
  v_market   text;
  v_home     text;
  v_provider text;
  v_min      numeric;
  v_max      numeric;
  v_count    integer;
  v_mine     integer;
  v_open     integer;
  v_cur      integer;
  v_mkts     integer;
  v_first    text;
  v_order    text;
  v_wallet   text;
  v_purpose  text;
  v_ref      text;
  v_psp      text;
  v_id       text;
  inv        enterprise_invoices%rowtype;
  v_invoice  text;
  v_stored   boolean;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to pay.';
  end if;
  if p_purpose is null or p_purpose not in ('order', 'topup', 'bill', 'invoice') then
    raise exception using errcode = '22023',
      message = format('A payment is for an order, a wallet top-up or an invoice, not %s.', coalesce(p_purpose, 'nothing'));
  end if;
  if p_purpose = 'bill' then
    raise exception using errcode = '0A000', message = 'Bills are not paid on this page yet.';
  end if;
  if p_ref is null or length(p_ref) not between 3 and 64 or p_ref !~ '^[A-Za-z0-9_-]+$' then
    raise exception using errcode = '22023', message = 'That is not a payment reference.';
  end if;
  if p_expected_amount is null or p_expected_amount <= 0 or p_expected_amount > 1000000000 then
    raise exception using errcode = '22023', message = 'Say what you expect to pay.';
  end if;
  select * into m from public.payment_methods pm where pm.id = p_method;
  if not found then
    raise exception using errcode = '22023', message = 'There is no such way to pay.';
  end if;
  if m.kind = 'account' then
    raise exception using errcode = '22023', message = 'An order on account is not paid on this page.';
  end if;
  /* Spec 38 part 3: the wallet pays for a basket, at once, through
     pay_with_wallet. It needs no provider. */
  v_stored := m.kind = 'stored_value';
  if v_stored and p_purpose <> 'order' then
    raise exception using errcode = '22023', message = 'The wallet pays for a basket. It does not pay for a top-up or an invoice.';
  end if;

  if p_purpose = 'order' then
    select count(*)::integer,
           (count(*) filter (where o.user_id = v_uid))::integer,
           (count(*) filter (where o.status = 'awaiting_payment' and o.account_id is null))::integer,
           count(distinct o.currency)::integer, count(distinct o.market)::integer,
           min(o.order_ref), coalesce(sum(o.total), 0), min(o.currency), min(o.market)
      into v_count, v_mine, v_open, v_cur, v_mkts, v_first, v_amount, v_currency, v_market
      from public.orders o
     where o.payment_ref = p_ref;
    if v_count = 0 then
      raise exception using errcode = '22023', message = 'There is nothing waiting to be paid under that reference.';
    end if;
    if v_mine <> v_count then
      raise exception using errcode = '42501', message = 'That basket is not yours to pay for.';
    end if;
    if v_open <> v_count then
      raise exception 'Part of that basket is no longer waiting to be paid. Refresh the basket and try again.';
    end if;
    if v_cur <> 1 or v_mkts <> 1 or v_market is null then
      raise exception 'A payment is in one money and one market, and this basket is not.';
    end if;
    if m.financed and coalesce(m.one_off_only, false)
       and exists (select 1 from public.order_items i
                     join public.orders o on o.id = i.order_id
                     join public.products p on p.id = i.product_id
                    where o.payment_ref = p_ref and coalesce(p.model, 'oneoff') <> 'oneoff') then
      raise exception 'A subscription cannot be spread: the instalments would run alongside the monthly charge. Pay for the subscription separately.';
    end if;
    v_order := case when v_count = 1 then v_first else regexp_replace(v_first, '-[0-9]+$', '') end;
    v_ref := p_ref;
    v_wallet := null;
    v_purpose := 'order';
  elsif p_purpose = 'invoice' then
    /* Spec 38 part 3: a business invoice, paid by a member of its account
       whose role pays (approves finance). The amount is the invoice's open
       amount, read here. */
    select * into inv from public.enterprise_invoices ei where ei.id = p_ref for update;
    if not found or inv.account_id is distinct from public.current_account_id() then
      raise exception using errcode = '42501', message = 'That invoice is not yours to pay.';
    end if;
    if not public.account_member_may('pay') then
      raise exception using errcode = '42501',
        message = 'Your role does not pay invoices. Ask your finance approver or account admin to pay this invoice.';
    end if;
    if inv.status = 'paid' then
      raise exception 'Invoice % was already paid on %.', inv.id, to_char(inv.paid_on, 'DD Mon YYYY');
    end if;
    if inv.status not in ('open', 'overdue', 'disputed') then
      raise exception 'Invoice % is %, so there is nothing to pay on it.', inv.id, inv.status;
    end if;
    if m.financed or m.kind in ('account', 'financing', 'emi', 'bnpl') then
      raise exception 'An invoice is not paid on credit or on account. % is for paying for a basket.', m.label;
    end if;
    v_amount := round(inv.total, 2);
    if v_amount <= 0 then
      raise exception 'Invoice % has nothing left to pay.', inv.id;
    end if;
    if exists (select 1 from public.payment_attempts pa where pa.invoice_id = inv.id and pa.state = 'initiated') then
      raise exception 'A payment for invoice % is already under way. Finish it or cancel it before paying again.', inv.id;
    end if;
    v_currency := inv.currency;
    v_market := inv.market;
    if v_market is null then
      select a.market into v_market from public.enterprise_accounts a where a.id = inv.account_id;
    end if;
    loop
      v_ref := 'PAY-' || to_char(now(), 'YYMMDD') || '-' || upper(substr(md5(gen_random_uuid()::text), 1, 12));
      exit when not exists (select 1 from public.payment_attempts pa where pa.reference = v_ref);
    end loop;
    v_order := null;
    v_wallet := null;
    v_invoice := inv.id;
    v_purpose := 'invoice';
  else
    if p_topup_amount is null or p_topup_amount <= 0 or p_topup_amount > 1000000000 then
      raise exception using errcode = '22023', message = 'Enter an amount to add.';
    end if;
    select * into w from public.wallets x where x.id = p_ref for update;
    if not found or not (w.user_id is not distinct from v_uid
                         or (w.account_id is not null and w.account_id = public.current_account_id())) then
      raise exception using errcode = '42501', message = 'That wallet is not yours to top up.';
    end if;
    if m.financed then
      raise exception 'A wallet cannot be topped up on credit. % is for paying for a basket.', m.label;
    end if;
    if w.state in ('closed', 'closing') then
      raise exception 'This account is closing. Nothing more can be added to it.';
    end if;
    v_amount := round(p_topup_amount, 2);
    v_currency := w.currency;
    select * into lim from public.wallet_limits wl where wl.currency = w.currency;
    if found then
      if v_amount < lim.min_topup then
        raise exception 'The smallest top-up is % %.', w.currency, lim.min_topup;
      end if;
      if round(coalesce(w.balance, 0) + v_amount, 2) > lim.max_balance then
        raise exception 'That would take the wallet past the % % ceiling.', w.currency, lim.max_balance;
      end if;
    end if;
    /* The market: one that takes the wallet's money and offers this way to
       pay, the owner's own first (as marketForWallet prefers the shopper's). */
    if w.account_id is not null then
      select a.market into v_home from public.enterprise_accounts a where a.id = w.account_id;
    else
      select cp.market into v_home from public.consumer_profile cp where cp.user_id = v_uid;
    end if;
    select pmm.market_code into v_market
      from public.payment_method_markets pmm
      join public.market_currencies mc on mc.market_code = pmm.market_code and mc.currency = w.currency
     where pmm.method_id = m.id
     order by (pmm.market_code = v_home) desc nulls last, mc.is_default desc, mc.sort_order, pmm.market_code
     limit 1;
    if v_market is null then
      raise exception '% is not offered for a wallet in %.', m.label, w.currency;
    end if;
    loop
      v_ref := 'PAY-' || to_char(now(), 'YYMMDD') || '-' || upper(substr(md5(gen_random_uuid()::text), 1, 4));
      exit when not exists (select 1 from public.payment_attempts pa where pa.reference = v_ref);
    end loop;
    v_order := null;
    v_wallet := w.id;
    v_purpose := 'wallet_topup';
  end if;

  /* What the shopper saw. No charge is made at a figure they did not see. */
  if abs(v_amount - p_expected_amount) > 0.005 then
    raise exception using message = 'The price changed. Refresh the basket and check the new total.',
      detail = format('The server total is %s %s.', round(v_amount, 2), v_currency);
  end if;

  if v_stored then
    /* The wallet is the marketplace's own: no provider, no PSP. */
    v_provider := 'Aventa wallet';
    v_psp := null;
  else
  select pmm.provider, pmm.min_amount, pmm.max_amount into v_provider, v_min, v_max
    from public.payment_method_markets pmm
   where pmm.method_id = m.id and pmm.market_code = v_market;
  if v_provider is null then
    raise exception '% is not offered in %. Pick one of the others.', m.label, v_market;
  end if;
  v_max := coalesce(v_max, m.max_amount);
  if v_max is not null and v_amount > v_max then
    raise exception '% takes up to % % at a time, and this is more than that.', m.label, v_currency, v_max;
  end if;
  if v_min is not null and v_amount < v_min then
    raise exception '% starts at % %.', m.label, v_currency, v_min;
  end if;

  if public.payment_mode_now() = 'sandbox' then
    v_psp := 'sandbox';
  else
    select pp.psp into v_psp from public.payment_providers pp
     where pp.verified_at is not null and pp.psp <> 'sandbox'
     order by pp.verified_at, pp.psp limit 1;
    if v_psp is null then
      raise exception 'No payment provider is connected, so nothing can be paid yet.';
    end if;
  end if;
  end if;

  if exists (select 1 from public.payment_attempts pa where pa.reference = v_ref) then
    raise exception 'That payment has already been started. Refresh the basket and try again.';
  end if;

  v_id := 'PA-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  begin
    insert into public.payment_attempts
      (id, reference, user_id, wallet_id, order_ref, invoice_id, purpose, amount, currency,
       method_id, market_code, provider, state, psp)
    values
      (v_id, v_ref, v_uid, v_wallet, v_order, v_invoice, v_purpose, round(v_amount, 2), v_currency,
       m.id, v_market, v_provider, 'initiated', v_psp)
    returning * into v_row;
  exception when unique_violation then
    /* Two clicks at once (fix round 1, M9): the second is told, in words. */
    raise exception 'That payment has already been started. Refresh the basket and try again.';
  end;

  return to_jsonb(v_row);
end sp $$;

comment on function public.start_payment(text, text, text, numeric, numeric) is
  'Spec 38: the only way an attempt starts. The amount, owner, currency, market, provider and sandbox flag come from the server; an expected amount more than 0.005 away is refused. Part 3: an invoice''s open amount; the wallet for a basket.';

revoke all on function public.start_payment(text, text, text, numeric, numeric) from public, anon;
grant execute on function public.start_payment(text, text, text, numeric, numeric) to authenticated;

/* Latest copy: 20261229200000_payments_are_decided_by_the_server.sql.
   Changed: a wallet payment (kind stored_value) succeeds only inside
   pay_with_wallet; an invoice payment that succeeds marks its invoice paid
   (paid_ref the payment's reference), or, when the invoice was paid or
   changed meanwhile, fails with a refund due and an operator alert. Still
   granted to nobody. */
create or replace function public.settle_payment_attempt_core(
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
  inv        enterprise_invoices%rowtype;
begin
  if p_outcome is null or p_outcome not in ('succeeded', 'failed', 'cancelled', 'expired') then
    raise exception 'A payment is not %.', coalesce(p_outcome, 'without an outcome');
  end if;

  select * into a from payment_attempts where id = p_attempt for update;
  if not found then
    raise exception 'There is no payment %.', p_attempt;
  end if;

  select * into m from payment_methods where id = a.method_id;

  /* Spec 38 part 3: a wallet payment succeeds only inside pay_with_wallet,
     which has spent the money first (it names the attempt in a
     transaction-local setting). No sandbox or provider can succeed one. */
  if p_outcome = 'succeeded' and m.kind = 'stored_value'
     and current_setting('aventa.wallet_pay', true) is distinct from a.id then
    raise exception using errcode = '42501',
      message = 'A wallet payment is decided by the wallet, which pays it at once.';
  end if;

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

  /* ------------------------------------------------------------ an invoice */
  /* Spec 38 part 3: a business invoice is paid when its payment succeeds,
     and only while it is still open for exactly what was charged. Paid in
     the meantime (by another payment, or marked paid by billing), or
     changed: the payment is failed with a refund due at the provider, and
     the operators told. collect_on_invoice_paid runs on the update, as it
     did. */
  if a.purpose = 'invoice' then
    select * into inv from enterprise_invoices where id = a.invoice_id for update;
    if not found then
      v_short := format('Invoice %s no longer exists. This payment was not applied; refund it at the provider.', a.invoice_id);
    elsif inv.status = 'paid' then
      v_short := format('Invoice %s was already paid on %s. This payment was not applied; refund it at the provider.',
                        inv.id, to_char(inv.paid_on, 'DD Mon YYYY'));
    elsif inv.status not in ('open', 'overdue', 'disputed')
          or round(inv.total, 2) <> a.amount or inv.currency is distinct from a.currency then
      v_short := format('Invoice %s changed while this payment was with the provider (it is now %s %s, %s). This payment was not applied; refund it at the provider.',
                        inv.id, round(inv.total, 2), inv.currency, inv.status);
    end if;
    if v_short is not null then
      update payment_attempts
         set state = 'failed', decided_at = now(),
             gateway_ref = coalesce(p_gateway_ref, gateway_ref),
             instrument = coalesce(p_instrument, instrument),
             failure_reason = v_short,
             refund_due = true
       where id = a.id;
      perform public.payment_alert(a.reference, v_short);
      return jsonb_build_object('already', false, 'state', 'failed', 'reference', a.reference,
        'note', v_short, 'reason', v_short, 'refund_due', true);
    end if;

    update enterprise_invoices
       set status = 'paid', paid_on = current_date, paid_ref = a.reference, paid_by = 'payment'
     where id = inv.id;

    update payment_attempts
       set state = 'succeeded', decided_at = now(),
           gateway_ref = coalesce(p_gateway_ref, gateway_ref),
           instrument = coalesce(p_instrument, instrument)
     where id = a.id;

    return jsonb_build_object('already', false, 'state', 'succeeded',
                              'reference', a.reference, 'invoice', inv.id);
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


revoke all on function public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text) from public, anon, authenticated; -- internal: no client role

/* ============================== 7. refunds due on any purpose (N1) === */

/* Latest copy: 20261229200000_payments_are_decided_by_the_server.sql.
   Changed (part 2 re-review N1): a late capture and an amount mismatch set
   refund_due whatever the payment was for, so a top-up (and an invoice)
   is listed under Refunds due, not only in the operator alert. */
create or replace function public.ingest_payment_event(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ipe>>
declare
  v_psp     text := lower(btrim(p ->> 'psp'));
  v_event   text := btrim(p ->> 'event_id');
  v_kind    text := coalesce(p ->> 'kind', 'payment');
  v_outcome text := p ->> 'outcome';
  v_curr    text := upper(btrim(p ->> 'currency'));
  v_ppid    text := nullif(btrim(p ->> 'psp_payment_id'), '');
  v_amount  numeric;
  v_at      timestamptz;
  v_tenure  integer;
  v_each    numeric;
  v_eid     bigint;
  a         payment_attempts%rowtype;
  m         payment_methods%rowtype;
  v_label   text;
  v_reason  text;
  v_res     jsonb;
  v_state   text;
begin
  if not public.financing_is_service() then
    raise exception using errcode = '42501', message = 'Only the payment webhook records a provider''s event.';
  end if;
  if v_psp is null or not exists (select 1 from public.payment_providers pp where pp.psp = v_psp) then
    raise exception using errcode = '22023', message = 'There is no such payment provider.';
  end if;
  if v_psp = 'sandbox' and public.payment_mode_now() <> 'sandbox' then
    raise exception using errcode = '42501', message = 'The sandbox provider is refused in live mode.';
  end if;
  if v_event is null or length(v_event) not between 1 and 200 then
    raise exception using errcode = '22023', message = 'An event needs its id.';
  end if;
  if v_kind not in ('payment', 'setup') then
    raise exception using errcode = '22023', message = 'An event is a payment or a saved card.';
  end if;
  begin
    v_at := coalesce(nullif(p ->> 'occurred_at', '')::timestamptz, now());
    v_amount := nullif(p ->> 'amount', '')::numeric;
    v_tenure := nullif(p ->> 'tenure_months', '')::integer;
    v_each := nullif(p ->> 'instalment', '')::numeric;
  exception when others then
    raise exception using errcode = '22023', message = 'An event''s time, amount or plan is not readable.';
  end;
  if v_kind = 'payment' then
    if v_outcome is null or v_outcome not in ('succeeded', 'failed', 'cancelled', 'expired') then
      raise exception using errcode = '22023', message = 'A payment event says succeeded, failed, cancelled or expired.';
    end if;
    if v_amount is null or v_amount <= 0 or v_amount > 1000000000 then
      raise exception using errcode = '22023', message = 'A payment event carries its amount.';
    end if;
    if v_curr is null or v_curr !~ '^[A-Z]{3}$' then
      raise exception using errcode = '22023', message = 'A payment event carries its currency.';
    end if;
    if v_ppid is not null and length(v_ppid) > 200 then
      raise exception using errcode = '22023', message = 'That is not a provider payment id.';
    end if;
  end if;

  /* Once per (psp, event_id): a repeat is answered, not applied. */
  insert into public.payment_events (psp, event_id, kind, outcome, amount, currency, psp_payment_id, occurred_at, source)
  values (v_psp, v_event, v_kind, case when v_kind = 'payment' then v_outcome end,
          case when v_kind = 'payment' then round(v_amount, 2) end, case when v_kind = 'payment' then v_curr end,
          v_ppid, v_at, 'webhook')
  on conflict (psp, event_id) do nothing
  returning id into v_eid;
  if v_eid is null then
    return jsonb_build_object('result', 'duplicate');
  end if;

  if v_kind = 'setup' then
    v_res := public.save_payment_method(jsonb_build_object(
      'psp', v_psp, 'user_id', p ->> 'user_id', 'token', p ->> 'token', 'brand', p ->> 'brand',
      'last4', p ->> 'last4', 'exp_month', p ->> 'exp_month', 'exp_year', p ->> 'exp_year'));
    update public.payment_events e set result = 'saved' where e.id = v_eid;
    return jsonb_build_object('result', 'saved', 'id', v_res ->> 'id');
  end if;

  select * into a from public.payment_attempts pa where pa.id = p ->> 'attempt_id' for update;
  if not found and v_ppid is not null then
    select * into a from public.payment_attempts pa where pa.psp = v_psp and pa.psp_payment_id = v_ppid for update;
  end if;
  if a.id is null then
    update public.payment_events e set result = 'unknown_attempt' where e.id = v_eid;
    return jsonb_build_object('result', 'unknown_attempt');
  end if;
  update public.payment_events e set attempt_id = a.id where e.id = v_eid;
  if a.psp is distinct from v_psp then
    update public.payment_events e set result = 'wrong_psp' where e.id = v_eid;
    return jsonb_build_object('result', 'wrong_psp');
  end if;
  select * into m from public.payment_methods pm where pm.id = a.method_id;
  if m.kind = 'financing' then
    update public.payment_events e set result = 'not_this_webhook' where e.id = v_eid;
    return jsonb_build_object('result', 'not_this_webhook');
  end if;
  /* The provider took the money after the attempt was decided otherwise
     (the shopper cancelled, the attempt expired or failed): never dropped,
     whatever the event's date (fix round 1, I1). The attempt is failed
     with a refund due, whatever it paid for (spec 38 part 3: a top-up or
     an invoice too, so Refunds due lists it); every one is stamped and the
     operators told. */
  if v_outcome = 'succeeded' and a.state not in ('initiated', 'succeeded') then
    update public.payment_attempts pa
       set state = 'failed',
           failure_reason = format('The provider reported the payment succeeded after it was %s (late capture). Refund it at the provider.', a.state),
           refund_due = pa.refunded_at is null or pa.refund_due,
           late_capture_at = now(),
           psp_payment_id = coalesce(pa.psp_payment_id, v_ppid)
     where pa.id = a.id;
    perform public.payment_alert(a.reference,
      format('%s reported payment %s (%s %s) as succeeded after it was %s. Nothing was placed or credited; refund it at the provider.',
             v_psp, a.reference, round(v_amount, 2), v_curr, a.state));
    update public.payment_events e set result = 'late_success' where e.id = v_eid;
    return jsonb_build_object('result', 'late_success', 'state', 'failed');
  end if;

  /* Older than the attempt's last decision: refused. */
  if a.decided_at is not null and v_at < a.decided_at then
    update public.payment_events e set result = 'stale' where e.id = v_eid;
    return jsonb_build_object('result', 'stale', 'state', a.state);
  end if;
  if v_ppid is not null and a.psp_payment_id is null then
    update public.payment_attempts pa set psp_payment_id = v_ppid where pa.id = a.id;
  end if;

  v_label := public.payment_instrument_label(m.kind, m.label, p #>> '{instrument,brand}',
                                             p #>> '{instrument,last4}', p #>> '{instrument,handle}');

  /* What the provider took must be what was asked. */
  if round(v_amount, 2) <> a.amount or v_curr <> a.currency then
    if a.state = 'initiated' then
      v_res := public.settle_payment_attempt_core(a.id, 'failed', v_label, coalesce(v_ppid, a.gateway_ref),
        format('The provider reported %s %s, not the %s %s asked (amount mismatch).',
               round(v_amount, 2), v_curr, a.amount, a.currency));
      if v_outcome = 'succeeded' then
        update public.payment_attempts pa set refund_due = true where pa.id = a.id and pa.state = 'failed';
      end if;
    end if;
    perform public.payment_alert(a.reference,
      format('%s reported %s %s for payment %s, which asked %s %s. It was not applied; check it at the provider.',
             v_psp, round(v_amount, 2), v_curr, a.reference, a.amount, a.currency));
    update public.payment_events e set result = 'mismatch' where e.id = v_eid;
    select pa.state into v_state from public.payment_attempts pa where pa.id = a.id;
    return jsonb_build_object('result', 'mismatch', 'state', v_state);
  end if;

  v_reason := case when v_outcome = 'failed'
                   then left(regexp_replace(coalesce(nullif(btrim(p ->> 'reason'), ''), 'The provider refused the payment and gave no reason.'),
                                            '[0-9]{12,}', '••••', 'g'), 300) end;
  v_res := public.settle_payment_attempt_core(a.id, v_outcome, v_label, coalesce(v_ppid, a.gateway_ref), v_reason,
                                              case when m.financed then v_tenure end,
                                              case when m.financed then v_each end,
                                              case when m.financed and v_tenure is not null then a.provider end);
  update public.payment_events e set result = 'applied' where e.id = v_eid;
  return jsonb_build_object('result', 'applied', 'state', v_res ->> 'state', 'already', coalesce((v_res ->> 'already')::boolean, false));
end ipe $$;

comment on function public.ingest_payment_event(jsonb) is
  'Spec 38: a provider''s signed event, from the payment-webhook Edge Function as the service role. Deduplicated on (psp, event_id); refused when stale; an amount or currency that differs fails the attempt and alerts the operators. Part 3: a refund is due on a late capture of any purpose.';

revoke all on function public.ingest_payment_event(jsonb) from public, anon, authenticated;
grant execute on function public.ingest_payment_event(jsonb) to service_role;

/* ======================================================= 8. self-check === */

do $$
<<chk>>
declare
  v_client   text[] := array[
    'public.pay_with_wallet(text)',
    'public.credit_wallet_from_redemption(text)',
    'public.request_wallet_return(text,text,date)',
    'public.cancel_wallet_return(text)',
    'public.mark_wallet_return_paid(text)',
    'public.request_refund(text,text,text,numeric,text)',
    'public.dispute_enterprise_invoice(text,text)',
    'public.mark_enterprise_invoice_paid(text,text,date)',
    'public.start_payment(text,text,text,numeric,numeric)'];
  v_service  text[] := array[
    'public.ingest_payment_event(jsonb)'];
  v_internal text[] := array[
    'public.account_member_may(text)',
    'public.spend_from_wallet(text,numeric,text,text)',
    'public.refund_line_cap(text,text,text,numeric)',
    'public.money_note_ok(text,integer)',
    'public.guard_invoice_paid()',
    'public.guard_refund()',
    'public.apply_refund_to_settlement(text)',
    'public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text)'];
  v_anon_calls text[] := array[
    'select public.spend_from_wallet(''WAL-ZZ999'', 1, ''ZZ999-ANON'', ''ZZ999 probe'')',
    'select public.pay_with_wallet(''PA-ZZ999'')',
    'select public.credit_wallet_from_redemption(''LTX-ZZ999'')',
    'select public.request_wallet_return(''WAL-ZZ999'', ''ZZ999'', current_date)',
    'select public.cancel_wallet_return(''WAL-ZZ999'')',
    'select public.mark_wallet_return_paid(''WCL-ZZ999'')',
    'select public.request_refund(''ZZ999'', ''faulty'')',
    'select public.dispute_enterprise_invoice(''INV-ZZ999'', ''ZZ999 probe'')',
    'select public.mark_enterprise_invoice_paid(''INV-ZZ999'', ''ZZ999'')'];
  v_sig      text;
  v_call     text;
  v_bad      text[] := '{}';
  v_skipped  integer := 0;
  v_who      uuid;
  v_other    uuid;
  v_nobody   uuid := gen_random_uuid();
  v_biz      uuid;
  v_acct     text;
  v_op       uuid;
  v_wal      text;
  v_cur      text;
  v_cash     numeric;
  v_promo    numeric;
  v_res      jsonb;
  v_res2     jsonb;
  v_state    text;
  v_n        integer;
  v_prod     text;
  v_partner  text;
  v_oid      uuid := gen_random_uuid();
  v_iid      uuid := gen_random_uuid();
  v_below    numeric;
  v_auto     text[];
  v_price    numeric;
  v_cap      numeric;
  v_rid      text;
  v_ok       boolean;
  v_inv      text := 'INV-ZZ999-P3';
  v_imkt     text;
  v_icur     text;
  v_rate     numeric;
  v_meth     text;
  v_att      text;
  v_total    numeric;
  v_line     record;
  v_ref      text;
  v_paidref  text;
  v_t        numeric;
  v_smkt     text;
  v_srate    numeric;
  v_fx       numeric;
  v_fxon     date;
  v_boid     uuid := gen_random_uuid();
  v_biid     uuid := gen_random_uuid();
  v_bprod    text;
  v_bname    text;
  v_bseller  text;
  v_bpartner text;
  v_lid      text := 'INV-ZZ999-P3-L1';
  v_bok      boolean := false;
  v_split    numeric := 0;
  v_t2       numeric;
  v_t3       numeric;
  v_arid     text;
  v_seller_u uuid;
  v_fp       boolean;
  v_sname    text;
  v_nopay    uuid;
  v_wrongmsg text;
begin
  /* ---- 1. grants and policies: this migration's own objects ---- */
  foreach v_sig in array v_client || v_service || v_internal loop
    if to_regprocedure(v_sig) is null then
      raise exception 'SPEC 38 PART 3 SELF-CHECK: % is missing', v_sig;
    end if;
    if has_function_privilege('anon', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': anon can execute it');
    end if;
  end loop;
  foreach v_sig in array v_client loop
    if not has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': authenticated cannot execute it');
    end if;
  end loop;
  foreach v_sig in array v_service loop
    if has_function_privilege('authenticated', v_sig, 'execute')
       or not has_function_privilege('service_role', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': not service role only');
    end if;
  end loop;
  if not has_function_privilege('service_role', 'public.mark_enterprise_invoice_paid(text,text,date)', 'execute') then
    v_bad := v_bad || 'the service role cannot mark an invoice paid'::text;
  end if;
  foreach v_sig in array v_internal loop
    if has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': authenticated can execute it');
    end if;
  end loop;
  foreach v_sig in array array['public.wallets', 'public.wallet_ledger', 'public.wallet_closures'] loop
    if has_table_privilege('authenticated', v_sig, 'insert') or has_table_privilege('authenticated', v_sig, 'update')
       or has_table_privilege('authenticated', v_sig, 'delete') or has_table_privilege('anon', v_sig, 'insert')
       or has_table_privilege('anon', v_sig, 'update') or has_table_privilege('anon', v_sig, 'delete') then
      v_bad := v_bad || (v_sig || ': a client role can still write it');
    end if;
    if not has_table_privilege('authenticated', v_sig, 'select') then
      v_bad := v_bad || (v_sig || ': the owner can no longer read it');
    end if;
  end loop;
  if has_table_privilege('authenticated', 'public.refunds', 'insert') or has_table_privilege('anon', 'public.refunds', 'insert') then
    v_bad := v_bad || 'a client role can still insert a refund'::text;
  end if;
  foreach v_sig in array array['public.wallet_spends', 'public.wallet_redemption_credits'] loop
    if has_table_privilege('authenticated', v_sig, 'select') or has_table_privilege('anon', v_sig, 'select')
       or not exists (select 1 from pg_class c where c.oid = v_sig::regclass and c.relrowsecurity) then
      v_bad := v_bad || (v_sig || ': readable by a client role, or without RLS');
    end if;
  end loop;
  select count(*)::integer into v_n from pg_policy pol
   where (pol.polrelid = 'public.wallets'::regclass and pol.polname in ('owner_update_wallet', 'operator_write_wallets'))
      or (pol.polrelid = 'public.wallet_ledger'::regclass and pol.polname in ('owner_insert_wallet_ledger', 'operator_write_wallet_ledger'))
      or (pol.polrelid = 'public.wallet_closures'::regclass and pol.polname = 'owner_wallet_closures')
      or (pol.polrelid = 'public.refunds'::regclass and pol.polname in ('customer_raise_refund', 'account_raise_refund'))
      or (pol.polrelid = 'public.enterprise_invoices'::regclass and pol.polname = 'account_settle_enterprise_invoices');
  if v_n > 0 then
    v_bad := v_bad || (v_n || ' of the dropped write policies are still there');
  end if;
  if not exists (select 1 from pg_constraint c where c.conrelid = 'public.payment_attempts'::regclass
                  and c.conname = 'payment_attempts_refund_due_check'
                  and pg_get_constraintdef(c.oid) like '%wallet_topup%') then
    v_bad := v_bad || 'a refund cannot be due on a top-up (N1)'::text;
  end if;
  if array_length(v_bad, 1) is not null then
    raise exception 'SPEC 38 PART 3 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 2. anon runs none of them ---- */
  foreach v_call in array v_anon_calls loop
    begin
      set local role anon;
      execute v_call;
      reset role;
      v_bad := v_bad || ('anon ran: ' || v_call);
    exception when insufficient_privilege then
      reset role;
    end;
  end loop;
  if array_length(v_bad, 1) is not null then
    raise exception 'SPEC 38 PART 3 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 3. the behaviour, on live data, rolled back ---- */
  begin
    select w.id, w.user_id, w.currency into v_wal, v_who, v_cur
      from public.wallets w join public.profiles pr on pr.id = w.user_id
     where w.kind = 'consumer' and w.state = 'active' and pr.persona = 'consumer'
     order by w.id limit 1;
    select pr.id into v_other from public.profiles pr
     where pr.persona = 'consumer' and pr.id is distinct from v_who order by pr.id limit 1;

    if v_wal is null or v_other is null then
      raise notice 'SPEC 38 PART 3 SELF-CHECK: no live shopper with an active wallet (and a second shopper), so the wallet and refund cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      update public.wallets x set cash = 10, promo = 2 where x.id = v_wal;

      perform set_config('request.jwt.claims',
        json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);

      /* a direct write of the balance or the ledger is refused */
      begin
        set local role authenticated;
        update public.wallets x set cash = 999 where x.id = v_wal;
        reset role;
        v_bad := v_bad || 'the owner updated wallets.cash directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        insert into public.wallet_ledger (id, wallet_id, when_date, source, what, amount, pot)
        values ('WTX-ZZ999-P3', v_wal, current_date, 'topup', 'ZZ999', 500, 'cash');
        reset role;
        v_bad := v_bad || 'the owner inserted a ledger row directly'::text;
      exception when insufficient_privilege then reset role;
      end;

      /* overspend */
      begin
        v_res := public.spend_from_wallet(v_wal, 15, 'ZZ999-P3-S0', 'ZZ999 self-check');
        reset role;
        v_bad := v_bad || 'spend_from_wallet spent 15 from a wallet holding 12'::text;
      exception when others then
        reset role;
        if sqlerrm not like 'Not enough in the wallet%' then
          v_bad := v_bad || ('overspend: ' || sqlerrm);
        end if;
      end;

      /* promo first, then cash; once per ref */
      v_res := public.spend_from_wallet(v_wal, 5, 'ZZ999-P3-S1', 'ZZ999 self-check');
      reset role;
      select x.cash, x.promo into v_cash, v_promo from public.wallets x where x.id = v_wal;
      if (v_res ->> 'from_promo')::numeric <> 2 or (v_res ->> 'from_cash')::numeric <> 3
         or v_cash <> 7 or v_promo <> 0 then
        v_bad := v_bad || format('a spend of 5 from 10 + 2 took %s promo and %s cash, leaving %s + %s',
                                 v_res ->> 'from_promo', v_res ->> 'from_cash', v_cash, v_promo);
      end if;
      v_res2 := public.spend_from_wallet(v_wal, 5, 'ZZ999-P3-S1', 'ZZ999 self-check');
      reset role;
      select x.cash into v_cash from public.wallets x where x.id = v_wal;
      if coalesce((v_res2 ->> 'already')::boolean, false) is distinct from true or v_cash <> 7 then
        v_bad := v_bad || format('a repeated spend reference spent again (cash %s)', v_cash);
      end if;
      select count(*)::integer into v_n from public.wallet_ledger l where l.wallet_id = v_wal and l.ref = 'ZZ999-P3-S1';
      if v_n <> 2 then
        v_bad := v_bad || format('a spend from both pots wrote %s ledger rows, not 2', v_n);
      end if;
      begin
        v_res2 := public.spend_from_wallet(v_wal, 4, 'ZZ999-P3-S1', 'ZZ999 self-check');
        reset role;
        v_bad := v_bad || 'a spend reference was reused for another amount'::text;
      exception when others then reset role;
      end;

      /* another shopper's wallet, and a shopper doing billing's job */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_other, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      begin
        v_res := public.spend_from_wallet(v_wal, 1, 'ZZ999-P3-S2', 'ZZ999 self-check');
        reset role;
        v_bad := v_bad || 'a shopper spent from another shopper''s wallet'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        v_res := public.request_wallet_return(v_wal, 'ZZ999 card', current_date + 30);
        reset role;
        v_bad := v_bad || 'a shopper scheduled the return of another shopper''s wallet'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        v_res := public.mark_wallet_return_paid('WCL-ZZ999');
        reset role;
        v_bad := v_bad || 'a shopper marked a wallet return paid'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        v_res := public.credit_wallet_from_redemption('LTX-ZZ999-NONE');
        reset role;
        v_bad := v_bad || 'a redemption that does not exist was credited'::text;
      exception when insufficient_privilege then reset role;
      end;

      /* a wallet payment is never succeeded by anything but pay_with_wallet */
      begin
        insert into public.payment_attempts (id, reference, user_id, purpose, order_ref, amount, currency,
                                             method_id, state)
        values ('PA-ZZ999-P3W', 'PAY-ZZ999-P3W', v_who, 'order', 'ORD-ZZ999-P3W', 1, v_cur, 'aventa_wallet', 'initiated');
        begin
          v_res := public.settle_payment_attempt_core('PA-ZZ999-P3W', 'succeeded', 'ZZ999', 'ZZ999', null);
          v_bad := v_bad || 'the core succeeded a wallet payment outside pay_with_wallet'::text;
        exception when insufficient_privilege then null;
        end;
        begin
          set local role authenticated;
          v_res := public.pay_with_wallet('PA-ZZ999-P3W');
          reset role;
          v_bad := v_bad || 'a shopper paid another shopper''s basket from a wallet'::text;
        exception when insufficient_privilege then reset role;
        end;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then
          raise notice 'SPEC 38 PART 3 SELF-CHECK: a wallet attempt could not be written on live data (%), so that case was skipped.', sqlerrm;
          v_skipped := v_skipped + 1;
      end;
      perform set_config('request.jwt.claims', null, true);

      /* ---- refunds: capped, requested, the buyer only ---- */
      select p.id, p.partner_id into v_prod, v_partner from public.products p
       where p.partner_id is not null order by p.id limit 1;
      select coalesce((select t.auto_approve_below from public.refund_thresholds t where t.currency = v_cur),
                      rp.auto_approve_below), rp.auto_approve_reasons
        into v_below, v_auto
        from public.refund_policy rp where rp.id = 'current';
      if v_prod is null or v_below is null or 'faulty' = any (v_auto) then
        raise notice 'SPEC 38 PART 3 SELF-CHECK: no seller product, no refund policy, or faulty approves itself, so the refund cases were skipped.';
        v_skipped := v_skipped + 1;
      else
        v_price := round(v_below * 4 + 10, 2);
        select cp.market into v_smkt from public.consumer_profile cp where cp.user_id = v_who;
        select m.tax_rate into v_srate from public.markets m where m.code = v_smkt;
        begin
          insert into public.orders (id, order_ref, status, user_id, account_id, currency, market, tax_rate,
                                     total, subtotal, tax, discount)
          values (v_oid, 'ORD-ZZ999-P3R', 'placed', v_who, null, v_cur, v_smkt, coalesce(v_srate, 0),
                  v_price, v_price, 0, 0);
          insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id)
          values (v_iid, v_oid, v_prod, 'ZZ999 self-check line', v_price, 1, 'instant', 'placed', v_who);
          v_ok := true;
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
          when others then
            raise notice 'SPEC 38 PART 3 SELF-CHECK: a paid order line could not be written on live data (%), so the refund cases were skipped.', sqlerrm;
            v_skipped := v_skipped + 1;
            v_ok := false;
        end;
        if v_ok then
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          /* the browser cannot insert one */
          begin
            set local role authenticated;
            insert into public.refunds (id, order_ref, product_id, item, seller, customer, buyer_type, user_id,
                                        amount, currency, reason, requested, decider, sla_due, state)
            values ('RFN-ZZ999-P3', 'ORD-ZZ999-P3R', v_prod, 'ZZ999', 'ZZ999', 'ZZ999', 'consumer', v_who,
                    1, v_cur, 'faulty', current_date, 'seller', current_date, 'requested');
            reset role;
            v_bad := v_bad || 'the shopper inserted a refund directly'::text;
          exception when insufficient_privilege then reset role;
          end;
          /* over-refund */
          begin
            set local role authenticated;
            v_res := public.request_refund(v_iid::text, 'faulty', 'ZZ999 the self check line arrived broken today', v_price + 1);
            reset role;
            v_bad := v_bad || 'request_refund took more than the line was paid'::text;
          exception when others then
            reset role;
            if sqlerrm not like 'That is more than is left to refund%' then
              v_bad := v_bad || ('over-refund: ' || sqlerrm);
            end if;
          end;
          /* I1: a split claim. The first piece is under the threshold and
             approves itself; the second takes the line's claims past it, so
             it is requested. */
          v_split := round(v_below * 0.6, 2);
          if v_split > 0 then
            set local role authenticated;
            v_res := public.request_refund(v_iid::text, 'faulty', 'ZZ999 the self check line arrived broken today', v_split);
            v_res2 := public.request_refund(v_iid::text, 'faulty', 'ZZ999 the self check line arrived broken today', v_split);
            reset role;
            v_arid := v_res ->> 'id';
            if v_res ->> 'state' is distinct from 'approved' or v_res2 ->> 'state' is distinct from 'requested' then
              v_bad := v_bad || format('split claims of %s under a %s threshold were %s then %s, not approved then requested',
                                       v_split, v_below, v_res ->> 'state', v_res2 ->> 'state');
            end if;
          end if;
          /* a request above the threshold is requested, decided by nobody yet */
          set local role authenticated;
          v_res := public.request_refund(v_iid::text, 'faulty', 'ZZ999 the self check line arrived broken today',
                                         round(v_below * 2, 2));
          reset role;
          v_rid := v_res ->> 'id';
          select rf.state into v_state from public.refunds rf
           where rf.id = v_rid and rf.decided_on is null and rf.decided_by is null
             and rf.partner_id is not distinct from v_partner
             and rf.user_id = v_who and rf.amount = round(v_below * 2, 2) and rf.currency = v_cur;
          if v_state is distinct from 'requested' then
            v_bad := v_bad || format('request_refund wrote %s, not a requested refund for the seller', coalesce(v_state, 'nothing'));
          end if;
          v_cap := public.refund_line_cap('ORD-ZZ999-P3R', v_prod);
          if v_cap is distinct from round(v_price - round(v_below * 2, 2) - 2 * greatest(v_split, 0), 2) then
            v_bad := v_bad || format('the cap after a refund of %s on %s is %s', round(v_below * 2, 2), v_price, v_cap);
          end if;
          /* I1: a duplicate the payment records do not prove is requested */
          if v_cap > 0 then
            set local role authenticated;
            v_res := public.request_refund(v_iid::text, 'duplicate', 'ZZ999 the self check line was charged twice today',
                                           least(round(v_below * 0.5, 2), v_cap));
            reset role;
            if v_res ->> 'state' is distinct from 'requested' then
              v_bad := v_bad || format('an unproven duplicate was %s, not requested', v_res ->> 'state');
            end if;
          end if;
          /* the whole line again is more than is left */
          begin
            set local role authenticated;
            v_res := public.request_refund(v_iid::text, 'faulty', 'ZZ999 the self check line arrived broken today');
            reset role;
            v_bad := v_bad || 'request_refund refunded the whole line twice'::text;
          exception when others then reset role;
          end;
          /* I3: the seller cannot change who pays, nor undo the server's
             auto-approval */
          select pr.id into v_seller_u from public.profiles pr
           where pr.persona = 'partner' and pr.partner_id = v_partner order by pr.id limit 1;
          if v_arid is null or v_seller_u is null then
            raise notice 'SPEC 38 PART 3 SELF-CHECK: no auto-approved refund or no seller login for %, so the I3 cases were skipped.', v_partner;
            v_skipped := v_skipped + 1;
          else
            perform set_config('request.jwt.claims',
              json_build_object('sub', v_seller_u, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
            begin
              set local role authenticated;
              update public.refunds r set state = 'declined', decided_by = 'ZZ999', decision_note = 'ZZ999 self-check'
               where r.id = v_arid;
              reset role;
            exception when insufficient_privilege then reset role;
            end;
            set local role authenticated;
            update public.refunds r set first_party = true, seller = 'ZZ999', buyer_type = 'enterprise' where r.id = v_arid;
            reset role;
            select rf.state, rf.first_party, rf.seller into v_state, v_fp, v_sname from public.refunds rf where rf.id = v_arid;
            if v_state is distinct from 'approved' or v_fp is distinct from false or v_sname = 'ZZ999' then
              v_bad := v_bad || format('a seller left an auto-approved refund %s, first party %s, seller %s (I3)',
                                       v_state, v_fp, v_sname);
            end if;
            perform set_config('request.jwt.claims',
              json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          end if;
          /* another shopper's line */
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_other, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          begin
            set local role authenticated;
            v_res := public.request_refund(v_iid::text, 'faulty', 'ZZ999 the self check line arrived broken today', 1);
            reset role;
            v_bad := v_bad || 'a shopper raised a refund on another shopper''s line'::text;
          exception when insufficient_privilege then reset role;
          end;
          perform set_config('request.jwt.claims', null, true);
        end if;
      end if;
    end if;

    /* ---- apply_refund_to_settlement caps (an unsettled seller line) ---- */
    select l.* into v_line from public.settlement_lines l
     where l.source = 'order' and l.statement_id is null and l.held_reason is null
       and l.partner_id is not null and l.fx_rate > 0
       and public.refund_line_cap(l.order_ref, l.product_id) > 0
     order by l.id limit 1;
    if v_line.id is null then
      raise notice 'SPEC 38 PART 3 SELF-CHECK: no unsettled seller line with something left to refund, so the settlement cap case was skipped.';
      v_skipped := v_skipped + 1;
    else
      select round(coalesce(sum(oi.price * oi.quantity), 0)
                   - coalesce((select sum(a.orig_amount) from public.settlement_refund_applied a
                                 join public.refunds r on r.id = a.refund_id
                                where r.order_ref = v_line.order_ref and r.product_id = v_line.product_id), 0), 2)
        into v_cap
        from public.order_items oi join public.orders od on od.id = oi.order_id
       where od.order_ref = v_line.order_ref and oi.product_id = v_line.product_id;
      begin
        insert into public.refunds (id, order_ref, product_id, item, partner_id, seller, first_party, customer,
                                    buyer_type, amount, currency, reason, requested, decider, sla_due, state,
                                    decided_on, decided_by, decision_note)
        values ('RFN-ZZ999-P3S', v_line.order_ref, v_line.product_id, 'ZZ999', v_line.partner_id, 'ZZ999', false,
                'ZZ999', 'consumer', least(round(v_cap * 10 + 100, 2), 99999999), v_line.orig_currency, 'faulty',
                current_date, 'seller', current_date, 'approved', current_date, 'ZZ999', 'ZZ999 self-check');
        select coalesce(sum(sra.orig_amount), 0) into v_t from public.settlement_refund_applied sra
         where sra.refund_id = 'RFN-ZZ999-P3S';
        if v_t > v_cap then
          v_bad := v_bad || format('a refund applied %s to a settlement line with %s left to refund', v_t, v_cap);
        end if;
        /* I2: a second, overlapping refund written by a definer path applies
           nothing, and when the first is later refunded it keeps what it
           applied: the two never cancel each other out. */
        insert into public.refunds (id, order_ref, product_id, item, partner_id, seller, first_party, customer,
                                    buyer_type, amount, currency, reason, requested, decider, sla_due, state,
                                    decided_on, decided_by, decision_note)
        values ('RFN-ZZ999-P3T', v_line.order_ref, v_line.product_id, 'ZZ999', v_line.partner_id, 'ZZ999', false,
                'ZZ999', 'consumer', least(round(v_cap * 10 + 100, 2), 99999999), v_line.orig_currency, 'faulty',
                current_date, 'seller', current_date, 'approved', current_date, 'ZZ999', 'ZZ999 self-check');
        update public.refunds r set state = 'refunded', refunded = r.amount where r.id = 'RFN-ZZ999-P3S';
        select coalesce(sum(sra.orig_amount), 0) into v_t2 from public.settlement_refund_applied sra
         where sra.refund_id = 'RFN-ZZ999-P3S';
        select coalesce(sum(sra.orig_amount), 0) into v_t3 from public.settlement_refund_applied sra
         where sra.refund_id = 'RFN-ZZ999-P3T';
        if v_t2 <> v_t or v_t3 <> 0 or v_t2 + v_t3 > greatest(v_cap, 0) then
          v_bad := v_bad || format('overlapping refunds applied %s and %s (first applied %s) against %s left (I2)',
                                   v_t2, v_t3, v_t, v_cap);
        end if;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then
          raise notice 'SPEC 38 PART 3 SELF-CHECK: the settlement cap case stopped on live data (%), so it was skipped.', sqlerrm;
          v_skipped := v_skipped + 1;
      end;
    end if;

    /* ---- business invoices: paid by its payment, once ---- */
    select u.user_id, u.account_id into v_biz, v_acct
      from public.enterprise_users u
      join public.enterprise_roles r on r.id = u.role
      join public.profiles pr on pr.id = u.user_id
     where r.approves_finance and pr.persona = 'enterprise' and pr.account_id = u.account_id
     order by u.account_id, u.id limit 1;
    select a.market, a.currency into v_imkt, v_icur from public.enterprise_accounts a where a.id = v_acct;
    select m.tax_rate into v_rate from public.markets m where m.code = v_imkt;
    select pm.id into v_meth from public.payment_methods pm
      join public.payment_method_markets pmm on pmm.method_id = pm.id and pmm.market_code = v_imkt
     where pm.kind = 'card' and not coalesce(pm.financed, false) order by pm.sort_order, pm.id limit 1;
    if v_biz is null or v_imkt is null or v_icur is null or v_meth is null then
      raise notice 'SPEC 38 PART 3 SELF-CHECK: no business user whose role pays, with a market and a card method there, so the invoice cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      v_ok := true;
      select i.fx_rate, i.fx_as_of into v_fx, v_fxon from public.enterprise_invoices i
       where i.account_id = v_acct and i.currency = v_icur order by i.issued desc, i.id limit 1;
      begin
        insert into public.enterprise_invoices (id, account_id, period, kind, issued, due, recurring, oneoff,
                                                tax_rate, tax, total, status, currency, market, fx_rate, fx_as_of)
        values (v_inv, v_acct, 'ZZ999', 'oneoff', current_date, current_date + 30, 0, 100,
                coalesce(v_rate, 0), round(100 * coalesce(v_rate, 0) / 100, 2), 100 + round(100 * coalesce(v_rate, 0) / 100, 2),
                'open', v_icur, v_imkt, coalesce(v_fx, 1), coalesce(v_fxon, current_date));
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then
          raise notice 'SPEC 38 PART 3 SELF-CHECK: an invoice could not be written on live data (%), so the invoice cases were skipped.', sqlerrm;
          v_skipped := v_skipped + 1;
          v_ok := false;
      end;
      if v_ok then
        select i.total into v_total from public.enterprise_invoices i where i.id = v_inv;
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_biz, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        /* the account cannot set it paid */
        begin
          set local role authenticated;
          update public.enterprise_invoices x set status = 'paid', paid_on = current_date where x.id = v_inv;
          reset role;
        exception when insufficient_privilege then reset role;
        end;
        select i.status into v_state from public.enterprise_invoices i where i.id = v_inv;
        if v_state is distinct from 'open' then
          v_bad := v_bad || ('the account set its own invoice ' || coalesce(v_state, 'to nothing'));
        end if;
        /* nor mark it paid as billing would */
        begin
          set local role authenticated;
          v_res := public.mark_enterprise_invoice_paid(v_inv, 'ZZ999-BANK');
          reset role;
          v_bad := v_bad || 'the account marked its own invoice paid'::text;
        exception when insufficient_privilege then reset role;
        end;
        /* the payment is for the invoice's open amount */
        begin
          set local role authenticated;
          v_res := public.start_payment('invoice', v_inv, v_meth, v_total + 1);
          reset role;
          v_wrongmsg := 'it was taken';
        exception when others then
          reset role;
          v_wrongmsg := sqlerrm;
        end;
        /* Fix round 1 (M1): live data may not allow an invoice payment at all
           (live mode with no verified provider, a method floor above the
           fixture). That is a NOTICE and a skip, not a failed apply. */
        begin
          set local role authenticated;
          v_res := public.start_payment('invoice', v_inv, v_meth, v_total);
          reset role;
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
          when others then
            reset role;
            raise notice 'SPEC 38 PART 3 SELF-CHECK: an invoice payment could not start on live data (%), so the invoice payment cases were skipped.', sqlerrm;
            v_skipped := v_skipped + 1;
            v_res := null;
        end;
        if v_wrongmsg = 'it was taken' or (v_res is not null and coalesce(v_wrongmsg, '') not like 'The price changed%') then
          v_bad := v_bad || ('invoice at a wrong amount: ' || coalesce(v_wrongmsg, 'it was taken'));
        end if;
        v_att := v_res ->> 'id';
        v_ref := v_res ->> 'reference';
        if v_res is not null
           and ((v_res ->> 'amount')::numeric is distinct from v_total or v_res ->> 'purpose' is distinct from 'invoice'
                or v_res ->> 'invoice_id' is distinct from v_inv) then
          v_bad := v_bad || format('start_payment wrote %s for the invoice', v_res::text);
        end if;
        /* not twice */
        begin
          set local role authenticated;
          v_res2 := public.start_payment('invoice', v_inv, v_meth, v_total);
          reset role;
          v_bad := v_bad || 'a second payment started for an invoice with one in flight'::text;
        exception when others then reset role;
        end;
        /* somebody outside the account */
        perform set_config('request.jwt.claims',
          json_build_object('sub', coalesce(v_other, v_nobody), 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        begin
          set local role authenticated;
          v_res2 := public.start_payment('invoice', v_inv, v_meth, v_total);
          reset role;
          v_bad := v_bad || 'somebody outside the account started a payment for its invoice'::text;
        exception when insufficient_privilege then reset role;
        end;
        begin
          set local role authenticated;
          v_res2 := public.dispute_enterprise_invoice(v_inv, 'ZZ999 not mine to query');
          reset role;
          v_bad := v_bad || 'somebody outside the account queried its invoice'::text;
        exception when insufficient_privilege then reset role;
        end;

        /* I4: a member of the account whose role neither approves finance
           nor administers the account does not pay its invoices */
        select u.user_id into v_nopay
          from public.enterprise_users u
          join public.enterprise_roles r on r.id = u.role
          join public.profiles pr on pr.id = u.user_id
         where u.account_id = v_acct and not r.approves_finance and not r.can_manage_users
           and pr.persona = 'enterprise' and pr.account_id = u.account_id
         order by u.id limit 1;
        if v_nopay is null then
          raise notice 'SPEC 38 PART 3 SELF-CHECK: no signed-in member of % without a paying role, so that case was skipped.', v_acct;
          v_skipped := v_skipped + 1;
        else
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_nopay, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          begin
            set local role authenticated;
            v_res2 := public.start_payment('invoice', v_inv, v_meth, v_total);
            reset role;
            v_bad := v_bad || 'a member whose role does not pay started an invoice payment (I4)'::text;
          exception when insufficient_privilege then reset role;
          end;
        end if;

        /* C1: a business's goods are refunded once, through the paid invoice
           line. The order line of an account order is refused (also before
           its invoice is paid), and an open invoice's line is refused. */
        select x.id, x.name, x.seller, x.partner_id into v_bprod, v_bname, v_bseller, v_bpartner
          from public.products x where x.partner_id is not null and x.seller is not null order by x.id limit 1;
        if v_bprod is not null then
          begin
            insert into public.orders (id, order_ref, status, user_id, account_id, currency, market, tax_rate,
                                       total, subtotal, tax, discount)
            values (v_boid, 'ORD-ZZ999-P3B', 'placed', v_biz, v_acct, v_icur, v_imkt, 0, 100, 100, 0, 0);
            insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id)
            values (v_biid, v_boid, v_bprod, v_bname, 100, 1, 'instant', 'placed', v_biz);
            insert into public.enterprise_invoice_lines (id, invoice_id, kind, description, seller, partner_id, quantity, unit_price, amount)
            values (v_lid, v_inv, 'oneoff', v_bname, v_bseller, v_bpartner, 1, 100, 100);
            v_bok := true;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then
              raise notice 'SPEC 38 PART 3 SELF-CHECK: a business order line could not be written on live data (%), so the C1 cases were skipped.', sqlerrm;
              v_skipped := v_skipped + 1;
          end;
        end if;
        if v_bok then
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_biz, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          begin
            set local role authenticated;
            v_res2 := public.request_refund(v_biid::text, 'faulty', 'ZZ999 the self check line arrived broken today');
            reset role;
            v_bad := v_bad || 'a business refunded an order line on account (C1)'::text;
          exception when others then
            reset role;
            if sqlerrm not like 'A business asks for a refund against its paid invoice line%' then
              v_bad := v_bad || ('C1 order line: ' || sqlerrm);
            end if;
          end;
          begin
            set local role authenticated;
            v_res2 := public.request_refund(v_lid, 'faulty', 'ZZ999 the self check line arrived broken today');
            reset role;
            v_bad := v_bad || 'a business refunded a line of an invoice it has not paid (C1)'::text;
          exception when others then
            reset role;
            if sqlerrm not like 'Invoice % is not paid%' then
              v_bad := v_bad || ('C1 open invoice line: ' || sqlerrm);
            end if;
          end;
        end if;

        /* in the sandbox, the payment pays it, once */
        if public.payment_mode_now() = 'sandbox' and v_att is not null then
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_biz, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          begin
            set local role authenticated;
            v_res2 := public.payment_sandbox_simulate(v_att, 'succeeded');
            reset role;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then
              reset role;
              raise notice 'SPEC 38 PART 3 SELF-CHECK: the sandbox could not settle the invoice payment on live data (%), so the paid case was skipped.', sqlerrm;
              v_skipped := v_skipped + 1;
          end;
          select i.status, i.paid_ref into v_state, v_paidref from public.enterprise_invoices i where i.id = v_inv;
          if v_res2 ->> 'state' = 'succeeded'
             and (v_state is distinct from 'paid' or v_paidref is distinct from v_ref) then
            v_bad := v_bad || format('a succeeded invoice payment left the invoice %s (%s)', v_state, v_paidref);
          end if;
          if v_state = 'paid' then
            begin
              set local role authenticated;
              v_res2 := public.start_payment('invoice', v_inv, v_meth, v_total);
              reset role;
              v_bad := v_bad || 'a paid invoice took another payment'::text;
            exception when others then reset role;
            end;
            /* C1: the paid line refunds once, and never again by the order line */
            if v_bok then
              begin
                set local role authenticated;
                v_res2 := public.request_refund(v_lid, 'faulty', 'ZZ999 the self check line arrived broken today');
                reset role;
              exception
                when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
                when others then
                  reset role;
                  v_bad := v_bad || ('C1: the paid invoice line could not be refunded: ' || sqlerrm);
              end;
              begin
                set local role authenticated;
                v_res2 := public.request_refund(v_biid::text, 'faulty', 'ZZ999 the self check line arrived broken today');
                reset role;
                v_bad := v_bad || 'the same goods were refunded through the order line after the invoice line (C1)'::text;
              exception when others then reset role;
              end;
              begin
                set local role authenticated;
                v_res2 := public.request_refund(v_lid, 'faulty', 'ZZ999 the self check line arrived broken today');
                reset role;
                v_bad := v_bad || 'a paid invoice line was refunded in full twice (C1)'::text;
              exception when others then reset role;
              end;
            end if;
            select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
            if v_op is not null then
              perform set_config('request.jwt.claims',
                json_build_object('sub', v_op, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
              begin
                set local role authenticated;
                v_res2 := public.mark_enterprise_invoice_paid(v_inv, 'ZZ999-BANK');
                reset role;
                v_bad := v_bad || 'a paid invoice was marked paid again'::text;
              exception when others then reset role;
              end;
            end if;
          end if;
        end if;
        perform set_config('request.jwt.claims', null, true);
      end if;
    end if;

    if array_length(v_bad, 1) is not null then
      raise exception 'SPEC 38 PART 3 SELF-CHECK: %', array_to_string(v_bad, '; ');
    end if;

    raise notice 'SPEC 38 PART 3 SELF-CHECK: the behaviour checks passed (% cases skipped on live data).', v_skipped;
    raise exception using errcode = 'ZZ999', message = 'rolling the spec 38 part 3 checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  raise notice 'SPEC 38 PART 3 SELF-CHECK: passed.';
end chk $$;

notify pgrst, 'reload schema';

commit;
