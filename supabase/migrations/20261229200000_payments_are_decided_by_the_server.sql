/*
 * Payments are decided by the server (spec 38 part 2, security hardening).
 *
 * Spec: docs/superpowers/specs/2026-12-29-security-hardening-design.md,
 * sections 3 and 4 and "Part 2" under "Migration". Findings SEC-01, SEC-06,
 * SEC-13 (server side) and SEC-30 (server side) of
 * docs/security/2026-12-29-security-assessment.md.
 *
 * 20261229200000: applies after 20261229100000 (spec 38 part 1: has_capability,
 * require_capability, default privileges that give no one EXECUTE on a new
 * function).
 *
 *   1. `payment_settings`: one row, `mode` sandbox or live. Starts in sandbox.
 *      Live to sandbox is always refused; sandbox to live is refused while any
 *      sandbox payment exists, and while no provider is verified (a trigger
 *      says so for every writer, `save_payment_mode` for the operator, which
 *      needs billing at full).
 *   2. `payment_providers` (the PSPs: label, hosted origin, https-only hosts,
 *      signature scheme, verified_at) with the signed sandbox PSP of the
 *      tests; no live PSP is seeded. `payment_events` (service role only, no
 *      personal or card data): one row per provider event, unique by
 *      (psp, event_id).
 *   3. `payment_attempts` gains `sandbox` (every existing attempt is marked
 *      sandbox: the demo project has only ever played), `psp` and
 *      `psp_payment_id` (unique per psp). `purpose` already exists
 *      (20260805080000) and keeps its values. UPI IDs and M-Pesa numbers on
 *      existing attempts are masked (SEC-30), then the PAN-shaped guard
 *      `instrument !~ '[0-9]{12,}'` is added (NOT VALID, with a NOTICE, if
 *      any row still matched).
 *   4. Attempts are created only by `start_payment(purpose, ref, method,
 *      expected, topup)`: the amount, owner, currency, market, provider and
 *      sandbox flag come from the server; an expected amount more than 0.005
 *      away is refused ("The price changed..."). `owner_start_payment_attempts`
 *      is dropped and INSERT, UPDATE and DELETE are revoked from the client
 *      roles.
 *   5. Only two paths settle as succeeded or failed: `ingest_payment_event`
 *      (service role; the payment-webhook Edge Function after it checks the
 *      PSP's signature), with dedup, a stale refusal and an amount and
 *      currency match, and `payment_sandbox_simulate` (sandbox mode, sandbox
 *      attempt, its owner). `settle_payment_attempt`, the public wrapper,
 *      keeps its signature and refuses everything but `cancelled` with 42501.
 *      The instrument label is built on the server (card ending 1234,
 *      UPI pri…@okhdfcbank, M-Pesa •••• 1234).
 *   6. Saved cards are PSP tokens: `consumer_payment_methods` gains psp,
 *      brand, last4, exp_month and exp_year (the token itself in the
 *      service-only consumer_payment_tokens), and the PAN-shaped
 *      guard on kind and detail. Owner INSERT, UPDATE and DELETE go; writes
 *      are `save_payment_method` (service role, or the sandbox tokeniser),
 *      `payment_sandbox_tokenise` (no card number), `set_primary_payment_method`
 *      and `remove_payment_method`. `payment_secret` reads
 *      `payment_webhook_<psp>` from Vault for the Edge Function.
 *   7. Repricing (section 4): a basket order (no account, awaiting payment)
 *      is written with subtotal, tax, total and discount 0 and the market's
 *      rate (`zz_zero_basket_order_totals`); each of its lines is priced from
 *      `product_prices` for the order's currency, or the base row when it is
 *      in that currency (`zz_reprice_order_item`); the order is totalled from
 *      its lines by the client's own rule, `basketMoney` in src/lib/basket.ts
 *      (`zz_total_order`). Bundle lines keep `guard_bundle_order_line`.
 *      Business orders (`place_requisition_order`) are priced by
 *      `guard_requisition_line_price` and are not touched.
 *   8. `owner_insert_orders` (latest copy) lets checkout write its orders
 *      before `start_payment` prices them: a payment reference is either not
 *      started yet or the shopper's own open one (`payment_ref_open`).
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
    raise exception 'Spec 38 part 2: apply 20261229100000 (spec 38 part 1, signed out runs nothing it should not) first.';
  end if;
  if to_regprocedure('public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text)') is null
     or to_regprocedure('public.financing_is_service()') is null
     or to_regprocedure('public.financing_attempt_closed(text)') is null then
    raise exception 'Spec 38 part 2: apply 20261220200000 (device financing: settle_payment_attempt_core) first.';
  end if;
  if to_regprocedure('public.order_tax_basis(text)') is null then
    raise exception 'Spec 38 part 2: apply 20261220100000 (reverse charge and exempt: order_tax_basis) first.';
  end if;
  if to_regprocedure('public.pii_build_view(text)') is null
     or to_regclass('public.consumer_payment_methods_protected') is null then
    raise exception 'Spec 38 part 2: apply 20261215100000 (spec 25, personal data masked by role) first.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'vault' and p.proname = 'create_secret') then
    raise exception 'Spec 38 part 2: Vault is not installed here: apply this where vault.create_secret exists (Supabase Vault).';
  end if;
  if to_regrole('service_role') is null then
    raise exception 'Spec 38 part 2: the service_role role is missing. This migration is for a Supabase project.';
  end if;
end pre $$;

/* ============================================ 1. the payment mode === */

create table if not exists public.payment_settings (
  id          boolean primary key default true check (id),
  mode        text not null default 'sandbox' check (mode in ('sandbox', 'live')),
  live_since  timestamptz,
  updated_at  timestamptz not null default now(),
  updated_by  uuid,
  constraint payment_settings_live_since check ((mode = 'live') = (live_since is not null))
);

comment on table public.payment_settings is
  'Spec 38: one row. sandbox: payments are played (payment_sandbox_simulate) and no money moves. live: only a signed provider webhook decides a payment. Live never goes back to sandbox.';

insert into public.payment_settings (id, mode) values (true, 'sandbox') on conflict (id) do nothing;

alter table public.payment_settings enable row level security;
revoke all on table public.payment_settings from public, anon, authenticated;
grant select on table public.payment_settings to authenticated, service_role;
drop policy if exists signed_in_read_payment_settings on public.payment_settings;
create policy signed_in_read_payment_settings on public.payment_settings
  for select to authenticated using (true);

/* The mode, for the functions below. */
create or replace function public.payment_mode_now()
returns text language sql stable security definer set search_path = public as $$
  /* No row reads as live (fix round 1, M4): a missing row must never
     re-open the sandbox, so the sandbox is refused rather than allowed. */
  select coalesce((select ps.mode from public.payment_settings ps where ps.id), 'live')
$$;

revoke all on function public.payment_mode_now() from public, anon, authenticated; -- internal: no client role

/* ======================================= 2. providers and events === */

create table if not exists public.payment_providers (
  psp               text primary key check (psp ~ '^[a-z][a-z0-9_]{1,31}$'),
  label             text not null check (length(btrim(label)) between 2 and 80),
  /* The origin the hosted fields or the hosted page are served from, for the
     CSP (script-src, frame-src, form-action). https only. */
  hosted_origin     text check (hosted_origin is null or hosted_origin ~ '^https://[a-z0-9.-]+(:[0-9]{1,5})?$'),
  /* Hosts the integration may call or be redirected to: https origins only. */
  allowed_hosts     text[] not null default '{}'
                      check (array_position(allowed_hosts, null) is null
                             and array_to_string(allowed_hosts, ' ') ~ '^(https://[a-z0-9.-]+(:[0-9]{1,5})?( |$))*$'),
  signature_scheme  text not null default 'hmac-sha256' check (signature_scheme in ('hmac-sha256')),
  /* Set when the adapter and its webhook were checked end to end. Live mode
     needs a verified provider that is not the sandbox. */
  verified_at       timestamptz,
  added_at          timestamptz not null default now()
);

comment on table public.payment_providers is
  'Spec 38: the payment service providers. Their webhook secret is in Vault as payment_webhook_<psp>. No live PSP is seeded: the product owner chooses one.';

insert into public.payment_providers (psp, label, hosted_origin, allowed_hosts, signature_scheme, verified_at)
values ('sandbox', 'Sandbox PSP (tests only, no money moves)', null, '{}', 'hmac-sha256', null)
on conflict (psp) do nothing;

alter table public.payment_providers enable row level security;
revoke all on table public.payment_providers from public, anon, authenticated;
grant select on table public.payment_providers to authenticated, service_role;
drop policy if exists signed_in_read_payment_providers on public.payment_providers;
create policy signed_in_read_payment_providers on public.payment_providers
  for select to authenticated using (true);

/* One row per provider event, kept to answer a repeat with "duplicate".
   No personal data and no card data: the instrument is not kept here. */
create table if not exists public.payment_events (
  id              bigint generated always as identity primary key,
  psp             text not null references public.payment_providers(psp),
  event_id        text not null check (length(event_id) between 1 and 200),
  attempt_id      text references public.payment_attempts(id) on delete set null,
  kind            text not null check (kind in ('payment', 'setup')),
  outcome         text check (outcome is null or outcome in ('succeeded', 'failed', 'cancelled', 'expired')),
  amount          numeric(12,2),
  currency        text,
  psp_payment_id  text check (psp_payment_id is null or length(psp_payment_id) <= 200),
  received_at     timestamptz not null default now(),
  occurred_at     timestamptz,
  source          text not null check (source in ('webhook', 'sandbox')),
  result          text check (result is null or length(result) <= 40),
  constraint payment_events_once unique (psp, event_id)
);

comment on table public.payment_events is
  'Spec 38: what each provider event was and what became of it. Service role only; holds no personal or card data.';

create index if not exists payment_events_attempt_idx on public.payment_events (attempt_id);

alter table public.payment_events enable row level security;
revoke all on table public.payment_events from public, anon, authenticated;
grant select, insert, update on table public.payment_events to service_role;

/* ============================================= 3. the attempts === */

/* Every attempt that exists now was played on the demo project: sandbox.
   Added with the default true, which fills the existing rows without an
   UPDATE (and so without the attempt triggers), then the default is false. */
alter table public.payment_attempts add column if not exists sandbox boolean not null default true;
alter table public.payment_attempts alter column sandbox set default false;
alter table public.payment_attempts add column if not exists psp text;
alter table public.payment_attempts add column if not exists psp_payment_id text;
/* When the provider said it took the money after the attempt was already
   decided otherwise (cancelled, expired, failed): to be refunded at the
   provider, and the operators told (fix round 1, I1). */
alter table public.payment_attempts add column if not exists late_capture_at timestamptz;

alter table public.payment_attempts drop constraint if exists payment_attempts_psp_check;
alter table public.payment_attempts add constraint payment_attempts_psp_check
  check ((psp is null or psp ~ '^[a-z][a-z0-9_]{1,31}$')
         and (psp_payment_id is null or (psp is not null and length(psp_payment_id) between 1 and 200)));

create unique index if not exists payment_attempts_psp_payment_key
  on public.payment_attempts (psp, psp_payment_id) where psp_payment_id is not null;

comment on column public.payment_attempts.sandbox is
  'Spec 38: played in sandbox mode (payment_sandbox_simulate may decide it). Set from payment_settings when the attempt starts and never changed.';

/* An attempt is sandbox exactly when the project is, and stays so. */
create or replace function public.stamp_attempt_sandbox()
returns trigger language plpgsql security definer set search_path = public as $$
<<sas>>
begin
  if tg_op = 'INSERT' then
    new.sandbox := public.payment_mode_now() = 'sandbox';
    return new;
  end if;
  if new.sandbox is distinct from old.sandbox then
    raise exception using errcode = '42501',
      message = 'Whether a payment was played in the sandbox is fixed when it starts.';
  end if;
  return new;
end sas $$;

revoke all on function public.stamp_attempt_sandbox() from public, anon, authenticated; -- internal: no client role

drop trigger if exists zz_stamp_attempt_sandbox on public.payment_attempts;
create trigger zz_stamp_attempt_sandbox
  before insert or update on public.payment_attempts
  for each row execute function public.stamp_attempt_sandbox();

/* ================================================ the labels (SEC-30) === */

/* Mirrored by src/lib/payments/labels.ts (maskUpi, maskMsisdn,
   instrumentLabelFor) and pinned by the same table in its test. */
create or replace function public.payment_mask_upi(p_vpa text)
returns text language sql immutable set search_path = public as $$
  select case
    when p_vpa is null or position('@' in btrim(p_vpa)) = 0 then '…'
    else left(split_part(btrim(p_vpa), '@', 1), 3) || '…@' || split_part(btrim(p_vpa), '@', 2)
  end
$$;

create or replace function public.payment_mask_msisdn(p_number text)
returns text language sql immutable set search_path = public as $$
  select case
    when length(regexp_replace(coalesce(p_number, ''), '\D', '', 'g')) < 4 then '••••'
    else '•••• ' || right(regexp_replace(p_number, '\D', '', 'g'), 4)
  end
$$;

/* What the provider charged, as the server writes it. Never a whole card
   number, UPI ID or mobile number; a run of twelve digits is blanked. */
create or replace function public.payment_instrument_label(
  p_kind text, p_method_label text, p_brand text, p_last4 text, p_handle text)
returns text language sql immutable set search_path = public as $$
  select regexp_replace(
    case p_kind
      when 'card' then case when p_last4 ~ '^[0-9]{4}$' then 'card ending ' || p_last4 else 'card' end
      when 'emi' then case when p_last4 ~ '^[0-9]{4}$' then 'EMI on the card ending ' || p_last4 else 'EMI' end
      when 'upi' then 'UPI ' || public.payment_mask_upi(p_handle)
      when 'mobile_money' then 'M-Pesa ' || public.payment_mask_msisdn(p_handle)
      when 'netbanking' then coalesce(nullif(btrim(p_handle), ''), 'your bank') || ' net banking'
      when 'bank_transfer' then case when p_last4 ~ '^[0-9]{4}$' then 'bank transfer from ' || p_last4 else 'bank transfer' end
      when 'mobile_wallet' then coalesce(nullif(btrim(p_brand), ''), p_method_label, 'mobile') || ' wallet ' || public.payment_mask_msisdn(p_handle)
      when 'carrier_billing' then 'the Aventa bill for ' || public.payment_mask_msisdn(p_handle)
      when 'bnpl' then 'instalments on ' || public.payment_mask_msisdn(p_handle)
      when 'financing' then 'a device plan with the financier'
      else coalesce(nullif(btrim(p_method_label), ''), 'the provider')
    end,
    '[0-9]{12,}', '••••', 'g')
$$;

revoke all on function public.payment_mask_upi(text) from public, anon, authenticated; -- internal: no client role
revoke all on function public.payment_mask_msisdn(text) from public, anon, authenticated; -- internal: no client role
revoke all on function public.payment_instrument_label(text, text, text, text, text) from public, anon, authenticated; -- internal: no client role

/* The UPI IDs and M-Pesa numbers already written in full by the browser
   (gateway.ts wrote "UPI <vpa>" and "M-Pesa <number>"), masked. */
update public.payment_attempts pa
   set instrument = 'UPI ' || public.payment_mask_upi(substr(pa.instrument, 5))
 where pa.instrument like 'UPI %' and position('…' in pa.instrument) = 0 and position('@' in pa.instrument) > 0;

update public.payment_attempts pa
   set instrument = 'M-Pesa ' || public.payment_mask_msisdn(substr(pa.instrument, 8))
 where pa.instrument like 'M-Pesa %' and position('•' in pa.instrument) = 0;

/* ============================================ 4. the PAN-shaped guards === */

alter table public.consumer_payment_methods add column if not exists psp text;
alter table public.consumer_payment_methods add column if not exists brand text;
alter table public.consumer_payment_methods add column if not exists last4 text;
alter table public.consumer_payment_methods add column if not exists exp_month integer;
alter table public.consumer_payment_methods add column if not exists exp_year integer;

alter table public.consumer_payment_methods drop constraint if exists consumer_payment_methods_token_check;
alter table public.consumer_payment_methods drop constraint if exists consumer_payment_methods_psp_check;
alter table public.consumer_payment_methods add constraint consumer_payment_methods_psp_check
  check (psp is null or psp ~ '^[a-z][a-z0-9_]{1,31}$');
alter table public.consumer_payment_methods drop constraint if exists consumer_payment_methods_card_check;
alter table public.consumer_payment_methods add constraint consumer_payment_methods_card_check
  check ((last4 is null or last4 ~ '^[0-9]{4}$')
         and (brand is null or length(btrim(brand)) between 2 and 32)
         and (exp_month is null or exp_month between 1 and 12)
         and (exp_year is null or exp_year between 2000 and 2100));

/* The provider's token for a saved card, apart from the card's description
   (fix round 1, M6): no browser, the owner's included, needs it, so it is
   kept in a table only the service role reads. The card itself is held by
   the provider; the marketplace never sees or keeps its number. */
create table if not exists public.consumer_payment_tokens (
  method_id  text primary key references public.consumer_payment_methods(id) on delete cascade,
  psp        text not null check (psp ~ '^[a-z][a-z0-9_]{1,31}$'),
  psp_token  text not null check (psp_token ~ '^[A-Za-z0-9_-]{6,200}$' and psp_token !~ '[0-9]{12,}'),
  saved_at   timestamptz not null default now(),
  constraint consumer_payment_tokens_once unique (psp, psp_token)
);

comment on table public.consumer_payment_tokens is
  'Spec 38: the provider token of each saved card. Service role only: no client role reads it.';

alter table public.consumer_payment_tokens enable row level security;
revoke all on table public.consumer_payment_tokens from public, anon, authenticated;
grant select on table public.consumer_payment_tokens to service_role;

/* SEC-30 on saved methods (fix round 1, M7): a "Bill to mobile" method kept
   the whole number in its detail. Masked as the labels are. */
update public.consumer_payment_methods c
   set detail = public.payment_mask_msisdn(c.detail)
 where c.kind !~* '^(visa|mastercard|amex|rupay|discover|diners)'
   and length(regexp_replace(c.detail, '\D', '', 'g')) >= 8
   and position('•' in c.detail) = 0;

/* Existing rows are validated first: a guard that matches a row already
   there is added NOT VALID (new rows are checked; those are not) and named
   in a NOTICE. `holder` (spec 25, class pi) is not read. */
do $$
<<pan>>
declare
  v_n integer;
begin
  alter table public.payment_attempts drop constraint if exists payment_attempts_instrument_not_pan;
  select count(*)::integer into v_n from public.payment_attempts pa where pa.instrument ~ '[0-9]{12,}';
  if v_n = 0 then
    alter table public.payment_attempts add constraint payment_attempts_instrument_not_pan
      check (instrument is null or instrument !~ '[0-9]{12,}');
  else
    alter table public.payment_attempts add constraint payment_attempts_instrument_not_pan
      check (instrument is null or instrument !~ '[0-9]{12,}') not valid;
    raise notice 'SPEC 38 PART 2: % payment attempts carry a PAN-shaped instrument, so payment_attempts_instrument_not_pan is NOT VALID (new rows are checked).', v_n;
  end if;

  alter table public.consumer_payment_methods drop constraint if exists consumer_payment_methods_not_pan;
  select count(*)::integer into v_n from public.consumer_payment_methods c
   where c.kind ~ '[0-9]{12,}' or c.detail ~ '[0-9]{12,}';
  if v_n = 0 then
    alter table public.consumer_payment_methods add constraint consumer_payment_methods_not_pan
      check (kind !~ '[0-9]{12,}' and detail !~ '[0-9]{12,}');
  else
    alter table public.consumer_payment_methods add constraint consumer_payment_methods_not_pan
      check (kind !~ '[0-9]{12,}' and detail !~ '[0-9]{12,}') not valid;
    raise notice 'SPEC 38 PART 2: % saved payment methods carry a PAN-shaped label or detail, so consumer_payment_methods_not_pan is NOT VALID (new rows are checked).', v_n;
  end if;

  /* No order line of none or fewer (fix round 1, C2). */
  alter table public.order_items drop constraint if exists order_items_quantity_positive;
  select count(*)::integer into v_n from public.order_items i where i.quantity <= 0;
  if v_n = 0 then
    alter table public.order_items add constraint order_items_quantity_positive check (quantity > 0);
  else
    alter table public.order_items add constraint order_items_quantity_positive check (quantity > 0) not valid;
    raise notice 'SPEC 38 PART 2: % order lines have a quantity of zero or less, so order_items_quantity_positive is NOT VALID (new rows are checked).', v_n;
  end if;
end pan $$;

/* Writes go through the functions below. */
drop policy if exists "owner_insert_consumer_payment_methods" on public.consumer_payment_methods;
drop policy if exists "owner_update_consumer_payment_methods" on public.consumer_payment_methods;
drop policy if exists "owner_delete_consumer_payment_methods" on public.consumer_payment_methods;
revoke insert, update, delete on table public.consumer_payment_methods from anon, authenticated;

/* The protected view takes the new columns in (spec 25: call it after adding
   a column to a tagged table). It grants the untagged columns to anon too;
   nobody signed out reads a saved card, so anon loses the table again. */
select public.pii_build_view('consumer_payment_methods');
revoke select on table public.consumer_payment_methods from anon;

/* ============================================== 5. the repricing === */

/* What one line comes to: `basketMoney` in src/lib/basket.ts, line by line.
   Inclusive: the shelf price holds the tax, worked back out of it. Exclusive:
   the tax goes on top. Each figure to two places, half away from zero, as
   round2 does. Pinned against basketMoney by the same table in
   src/lib/payments/repricing.test.ts and in the self-check below. */
create or replace function public.basket_line_figures(p_price numeric, p_quantity integer, p_rate numeric, p_inclusive boolean,
  out o_net numeric, out o_tax numeric, out o_total numeric)
language plpgsql immutable set search_path = public as $$
<<blf>>
declare
  v_r      numeric := coalesce(p_rate, 0) / 100;
  v_shelf  numeric := round(coalesce(p_price, 0) * coalesce(p_quantity, 0), 2);
  v_before numeric;
  v_added  numeric;
begin
  if coalesce(p_inclusive, true) then
    v_before := round(v_shelf / (1 + v_r), 2);
    o_net := v_before;
    o_tax := round(v_shelf - v_before, 2);
    o_total := v_shelf;
  else
    v_added := round(v_shelf * v_r, 2);
    o_net := v_shelf;
    o_tax := v_added;
    o_total := round(v_shelf + v_added, 2);
  end if;
end blf $$;

revoke all on function public.basket_line_figures(numeric, integer, numeric, boolean) from public, anon, authenticated; -- internal: no client role

/* The shelf price of a product in a currency: the price book's row, else the
   base row when it is in that money (as guard_requisition_line_price). */
create or replace function public.basket_line_price(p_product text, p_currency text)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(
    (select pp.price from public.product_prices pp where pp.product_id = p_product and pp.currency = p_currency),
    (select p.price from public.products p where p.id = p_product and p.currency = p_currency))
$$;

revoke all on function public.basket_line_price(text, text) from public, anon, authenticated; -- internal: no client role

/* An order's figures from its lines, at its market's rate (0 on a basis
   other than standard, through order_tax_basis). No promotion: checkout
   applies none today (Checkout.tsx writes discount 0 and no order names a
   promotion), so the discount is 0. */
create or replace function public.basket_order_figures(p_order uuid,
  out o_net numeric, out o_tax numeric, out o_total numeric, out o_rate numeric)
language plpgsql stable security definer set search_path = public as $$
<<bof>>
declare
  v_market text;
  v_ref    text;
  v_l      record;
  v_f      record;
begin
  o_net := 0;
  o_tax := 0;
  o_total := 0;
  select o.market, o.order_ref into v_market, v_ref from public.orders o where o.id = p_order;
  select m.tax_rate into o_rate from public.markets m where m.code = v_market;
  o_rate := coalesce(o_rate, 0);
  if v_ref is not null and public.order_tax_basis(v_ref) is distinct from 'standard' then
    o_rate := 0;
  end if;
  for v_l in
    select i.price, i.quantity, coalesce(p.price_includes_tax, true) as inclusive
      from public.order_items i
      left join public.products p on p.id = i.product_id
     where i.order_id = p_order
  loop
    select * into v_f from public.basket_line_figures(v_l.price, v_l.quantity, o_rate, v_l.inclusive);
    o_net := o_net + v_f.o_net;
    o_tax := o_tax + v_f.o_tax;
    o_total := o_total + v_f.o_total;
  end loop;
  o_net := round(o_net, 2);
  o_tax := round(o_tax, 2);
  o_total := round(o_total, 2);
end bof $$;

revoke all on function public.basket_order_figures(uuid) from public, anon, authenticated; -- internal: no client role

/* Writes a basket order's figures from its lines. Only a basket order: no
   account and still awaiting payment. Anything else was priced elsewhere. */
create or replace function public.basket_order_retotal(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
<<bor>>
declare
  v_o record;
  v_f record;
begin
  select o.id, o.account_id, o.status into v_o from public.orders o where o.id = p_order;
  if v_o.id is null or v_o.account_id is not null or v_o.status is distinct from 'awaiting_payment' then
    return;
  end if;
  select * into v_f from public.basket_order_figures(p_order);
  update public.orders o
     set subtotal = v_f.o_net, tax = v_f.o_tax, total = v_f.o_total, discount = 0, tax_rate = v_f.o_rate
   where o.id = p_order
     and (o.subtotal, o.tax, o.total, o.discount, o.tax_rate)
         is distinct from (v_f.o_net, v_f.o_tax, v_f.o_total, 0::numeric, v_f.o_rate);
end bor $$;

revoke all on function public.basket_order_retotal(uuid) from public, anon, authenticated; -- internal: no client role

/* BEFORE INSERT on orders: a basket order starts at nothing; its lines fill it. */
create or replace function public.zero_basket_order_totals()
returns trigger language plpgsql security definer set search_path = public as $$
<<zbt>>
declare
  v_rate numeric;
begin
  if new.account_id is not null or new.status is distinct from 'awaiting_payment' then
    return new;
  end if;
  select m.tax_rate into v_rate from public.markets m where m.code = new.market;
  new.subtotal := 0;
  new.tax := 0;
  new.total := 0;
  new.discount := 0;
  new.tax_rate := coalesce(v_rate, 0);
  return new;
end zbt $$;

revoke all on function public.zero_basket_order_totals() from public, anon, authenticated; -- internal: no client role

drop trigger if exists zz_zero_basket_order_totals on public.orders;
create trigger zz_zero_basket_order_totals
  before insert on public.orders
  for each row execute function public.zero_basket_order_totals();

/* BEFORE INSERT OR UPDATE on order_items: a basket line at the catalogue's
   price. The accepted quote line and the account's price (sources 1 and 2
   of the spec) belong to business orders, which a basket order is not. */
create or replace function public.reprice_order_item()
returns trigger language plpgsql security definer set search_path = public as $$
<<roi>>
declare
  v_o     record;
  v_price numeric;
begin
  /* A bundle part is held to its selection's price by guard_bundle_order_line. */
  if new.bundle_selection_id is not null then
    return new;
  end if;
  if tg_op = 'UPDATE'
     and new.product_id is not distinct from old.product_id
     and new.quantity is not distinct from old.quantity
     and new.price is not distinct from old.price
     and new.order_id is not distinct from old.order_id then
    return new;
  end if;
  select o.id, o.account_id, o.status, o.currency, o.market into v_o from public.orders o where o.id = new.order_id;
  if v_o.id is null or v_o.account_id is not null or v_o.status is distinct from 'awaiting_payment' then
    return new;
  end if;
  /* The quantity is the shopper's to choose, within reason (fix round 1, C2):
     a line of none or fewer would take its price off the order's total. */
  if new.quantity is null or new.quantity < 1 or new.quantity > 999 then
    raise exception using errcode = '22023', message = 'A basket line is for at least one, and at most 999.';
  end if;
  v_price := public.basket_line_price(new.product_id, v_o.currency);
  if v_price is null then
    raise exception 'This product has no price in %.', coalesce(v_o.market, v_o.currency, 'this market');
  end if;
  new.price := v_price;
  return new;
end roi $$;

revoke all on function public.reprice_order_item() from public, anon, authenticated; -- internal: no client role

drop trigger if exists zz_reprice_order_item on public.order_items;
create trigger zz_reprice_order_item
  before insert or update of product_id, quantity, price, order_id on public.order_items
  for each row execute function public.reprice_order_item();

/* AFTER INSERT, UPDATE or DELETE on order_items: the order's figures again.
   A delete that leaves the order with no lines is the clean-up of an unpaid
   basket (settle's refusal, expire_stale_payments, the cascade from the
   order), which removes the order next: nothing to total, and an operator
   running a clean-up must not be refused by the guard on order figures. */
create or replace function public.total_order_from_lines()
returns trigger language plpgsql security definer set search_path = public as $$
<<tol>>
begin
  if tg_op = 'DELETE' then
    if exists (select 1 from public.order_items i where i.order_id = old.order_id) then
      perform public.basket_order_retotal(old.order_id);
    end if;
    return old;
  end if;
  perform public.basket_order_retotal(new.order_id);
  if tg_op = 'UPDATE' and old.order_id is distinct from new.order_id then
    perform public.basket_order_retotal(old.order_id);
  end if;
  return new;
end tol $$;

revoke all on function public.total_order_from_lines() from public, anon, authenticated; -- internal: no client role

drop trigger if exists zz_total_order on public.order_items;
create trigger zz_total_order
  after insert or delete or update of product_id, quantity, price, order_id on public.order_items
  for each row execute function public.total_order_from_lines();

/* ================================= 6. who may change the payment mode === */

create or replace function public.guard_payment_settings()
returns trigger language plpgsql security definer set search_path = public as $$
<<gps>>
declare
  v_n integer;
begin
  if tg_op = 'DELETE' then
    raise exception using errcode = '42501', message = 'The payment mode is changed, never removed.';
  end if;
  if tg_op = 'UPDATE' then
    if old.mode = 'live' and new.mode = 'sandbox' then
      raise exception using errcode = '42501',
        message = 'A live project never goes back to sandbox: play money must never meet real money.';
    end if;
    if old.mode = 'sandbox' and new.mode = 'live' then
      /* No attempt may start while the count is taken (fix round 1, M5). */
      lock table public.payment_attempts in share mode;
      select count(*)::integer into v_n from public.payment_attempts pa where pa.sandbox;
      if v_n > 0 then
        raise exception using errcode = '42501',
          message = format('This project has %s sandbox payments, so it cannot go live. A production project is created in live mode and never plays in the sandbox.', v_n);
      end if;
      new.live_since := coalesce(new.live_since, now());
    end if;
    new.updated_at := now();
  end if;
  return new;
end gps $$;

revoke all on function public.guard_payment_settings() from public, anon, authenticated; -- internal: no client role

drop trigger if exists guard_payment_settings on public.payment_settings;
create trigger guard_payment_settings
  before insert or update or delete on public.payment_settings
  for each row execute function public.guard_payment_settings();

/* TRUNCATE skips row triggers (fix round 1, M4). */
create or replace function public.refuse_payment_settings_truncate()
returns trigger language plpgsql security definer set search_path = public as $$
<<rpt>>
begin
  raise exception using errcode = '42501', message = 'The payment mode is changed, never removed.';
end rpt $$;

revoke all on function public.refuse_payment_settings_truncate() from public, anon, authenticated; -- internal: no client role

drop trigger if exists refuse_payment_settings_truncate on public.payment_settings;
create trigger refuse_payment_settings_truncate
  before truncate on public.payment_settings
  for each statement execute function public.refuse_payment_settings_truncate();

create or replace function public.save_payment_mode(p_mode text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<spm>>
declare
  v_cur text;
  v_n   integer;
begin
  perform public.require_capability('billing', 'full');
  if p_mode is null or p_mode not in ('sandbox', 'live') then
    raise exception using errcode = '22023', message = 'The payment mode is sandbox or live.';
  end if;
  select ps.mode into v_cur from public.payment_settings ps where ps.id for update;
  if v_cur is null then
    raise exception 'The payment settings are missing: apply 20261229200000 again.';
  end if;
  if v_cur = p_mode then
    return jsonb_build_object('mode', v_cur, 'changed', false);
  end if;
  if v_cur = 'live' then
    raise exception using errcode = '42501',
      message = 'A live project never goes back to sandbox: play money must never meet real money.';
  end if;
  select count(*)::integer into v_n from public.payment_attempts pa where pa.sandbox;
  if v_n > 0 then
    raise exception using errcode = '42501',
      message = format('This project has %s sandbox payments, so it cannot go live. A production project is created in live mode and never plays in the sandbox.', v_n);
  end if;
  if not exists (select 1 from public.payment_providers pp where pp.verified_at is not null and pp.psp <> 'sandbox') then
    raise exception using errcode = '42501',
      message = 'No payment provider is verified yet, so live mode cannot be switched on.';
  end if;
  update public.payment_settings ps
     set mode = 'live', live_since = now(), updated_at = now(), updated_by = auth.uid()
   where ps.id;
  return jsonb_build_object('mode', 'live', 'changed', true);
end spm $$;

comment on function public.save_payment_mode(text) is
  'Spec 38: billing at full. Sandbox to live only with no sandbox payment and a verified provider; live to sandbox never.';

revoke all on function public.save_payment_mode(text) from public, anon;
grant execute on function public.save_payment_mode(text) to authenticated;

/* ========================================= 7. the provider's secret === */

/* For the payment-webhook Edge Function: Vault's payment_webhook_<psp>. */
create or replace function public.payment_secret(p_name text)
returns text language plpgsql stable security definer set search_path = public as $$
<<psec>>
declare
  v_s text;
begin
  if not public.financing_is_service() then
    raise exception using errcode = '42501', message = 'Only the payment webhook reads a provider secret.';
  end if;
  if p_name is null or p_name !~ '^payment_webhook_[a-z][a-z0-9_]{1,31}$' then
    raise exception 'That is not a payment secret name.';
  end if;
  if to_regclass('vault.decrypted_secrets') is null then
    return null;
  end if;
  execute 'select decrypted_secret from vault.decrypted_secrets where name = $1 limit 1' into v_s using p_name;
  return v_s;
end psec $$;

revoke all on function public.payment_secret(text) from public, anon, authenticated;
grant execute on function public.payment_secret(text) to service_role;

/* The operators are told when a provider's figures do not match. */
create or replace function public.payment_alert(p_ref text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
<<pal>>
begin
  begin
    insert into public.notification_log
      (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id,
       subject, body, sent_at, state, detail, cost, ref)
    values
      ('NL-PAY-' || replace(gen_random_uuid()::text, '-', ''), null, 'inapp', null, 'operator', 'Payments', null, null,
       'A payment did not match what was asked', left(coalesce(p_body, ''), 240), now(), 'delivered', null, 0,
       left(p_ref, 200));
  exception when others then
    raise warning 'Payments: the operators were not alerted about %: % (%)', p_ref, sqlerrm, sqlstate;
  end;
end pal $$;

revoke all on function public.payment_alert(text, text) from public, anon, authenticated; -- internal: no client role

/* ============================================== 8. saved cards === */

/* A saved card: the provider's token, the brand, the last four and the
   expiry. Never a card number. Called by ingest_payment_event (a provider's
   "setup completed" event) and, in sandbox mode, by payment_sandbox_tokenise. */
create or replace function public.save_payment_method(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<spmt>>
declare
  v_psp    text := lower(btrim(p ->> 'psp'));
  v_user   uuid;
  v_token  text := btrim(p ->> 'token');
  v_brand  text := btrim(p ->> 'brand');
  v_last4  text := btrim(p ->> 'last4');
  v_month  integer;
  v_year   integer;
  v_id     text;
  v_first  boolean;
  v_live   boolean;
begin
  begin
    v_user  := (p ->> 'user_id')::uuid;
    v_month := (p ->> 'exp_month')::integer;
    v_year  := (p ->> 'exp_year')::integer;
  exception when others then
    raise exception using errcode = '22023', message = 'A saved card needs its owner, and an expiry as a month and a year.';
  end;
  if v_psp = 'sandbox' then
    if public.payment_mode_now() <> 'sandbox' or coalesce(current_setting('aventa.payment_tokenise', true), '') <> 'on' then
      raise exception using errcode = '42501', message = 'A sandbox card is saved only by the sandbox, in sandbox mode.';
    end if;
  elsif v_psp is null or not exists (select 1 from public.payment_providers pp where pp.psp = v_psp) then
    raise exception using errcode = '22023', message = 'There is no such payment provider.';
  end if;
  if v_user is null or not exists (select 1 from public.profiles pr where pr.id = v_user and pr.persona = 'consumer') then
    raise exception using errcode = '22023', message = 'A card is saved for a shopper.';
  end if;
  if v_token is null or v_token !~ '^[A-Za-z0-9_-]{6,200}$' or v_token ~ '[0-9]{12,}' then
    raise exception using errcode = '22023', message = 'That is not a provider token.';
  end if;
  if v_brand is null or length(v_brand) not between 2 and 32 or v_brand ~ '[0-9]' then
    raise exception using errcode = '22023', message = 'Say which card it is: Visa, Mastercard, Amex or RuPay.';
  end if;
  if v_last4 is null or v_last4 !~ '^[0-9]{4}$' then
    raise exception using errcode = '22023', message = 'The last four digits are four digits.';
  end if;
  if v_month is null or v_month not between 1 and 12 or v_year is null or v_year not between 2000 and 2100 then
    raise exception using errcode = '22023', message = 'The expiry is a month from 1 to 12 and a four-digit year.';
  end if;

  select t.method_id into v_id from public.consumer_payment_tokens t where t.psp = v_psp and t.psp_token = v_token;
  if v_id is not null then
    return jsonb_build_object('id', v_id, 'already', true);
  end if;

  v_live := (v_year * 12 + v_month) >= (extract(year from current_date)::integer * 12 + extract(month from current_date)::integer);
  v_first := not exists (select 1 from public.consumer_payment_methods c
                          where c.user_id = v_user and c.is_primary and c.status = 'active');
  v_id := 'PM-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.consumer_payment_methods
    (id, user_id, kind, detail, holder, expires, is_primary, status, added,
     psp, brand, last4, exp_month, exp_year)
  values
    (v_id, v_user, v_brand, '•••• ' || v_last4, '', lpad(v_month::text, 2, '0') || '/' || v_year::text,
     v_first and v_live, case when v_live then 'active' else 'expired' end, to_char(current_date, 'DD Mon YYYY'),
     v_psp, v_brand, v_last4, v_month, v_year);
  insert into public.consumer_payment_tokens (method_id, psp, psp_token)
  values (v_id, v_psp, v_token);
  return jsonb_build_object('id', v_id, 'already', false, 'brand', v_brand, 'last4', v_last4,
                            'exp_month', v_month, 'exp_year', v_year, 'is_primary', v_first and v_live);
end spmt $$;

revoke all on function public.save_payment_method(jsonb) from public, anon, authenticated;
grant execute on function public.save_payment_method(jsonb) to service_role;

/* Sandbox only: a token for a card described by its brand, last four and
   expiry. There is no card number to give it. */
create or replace function public.payment_sandbox_tokenise(p_brand text, p_last4 text, p_exp_month integer, p_exp_year integer)
returns jsonb language plpgsql security definer set search_path = public as $$
<<pst>>
declare
  v_token text;
  v_res   jsonb;
begin
  if auth.uid() is null or public.current_persona() is distinct from 'consumer' then
    raise exception using errcode = '42501', message = 'Only a shopper saves a card here.';
  end if;
  if public.payment_mode_now() <> 'sandbox' then
    raise exception using errcode = '42501', message = 'Sandbox only: refused in live mode. Cards are saved on the provider''s page.';
  end if;
  if p_brand is null or p_brand not in ('Visa', 'Mastercard', 'Amex', 'RuPay') then
    raise exception using errcode = '22023', message = 'Say which card it is: Visa, Mastercard, Amex or RuPay.';
  end if;
  if p_last4 is null or p_last4 !~ '^[0-9]{4}$' then
    raise exception using errcode = '22023', message = 'The last four digits are four digits.';
  end if;
  if p_exp_month is null or p_exp_month not between 1 and 12 or p_exp_year is null
     or p_exp_year not between extract(year from current_date)::integer and extract(year from current_date)::integer + 20 then
    raise exception using errcode = '22023', message = 'The expiry is a month from 1 to 12 and a year from this one on.';
  end if;
  if (p_exp_year * 12 + p_exp_month) < (extract(year from current_date)::integer * 12 + extract(month from current_date)::integer) then
    raise exception using errcode = '22023', message = 'That card has expired.';
  end if;
  /* Letters only, so a token never looks like a card number. */
  v_token := 'sbx_' || translate(md5(gen_random_uuid()::text), '0123456789', 'ghijklmnop');
  perform set_config('aventa.payment_tokenise', 'on', true);
  v_res := public.save_payment_method(jsonb_build_object(
    'psp', 'sandbox', 'user_id', auth.uid(), 'token', v_token, 'brand', p_brand,
    'last4', p_last4, 'exp_month', p_exp_month, 'exp_year', p_exp_year));
  perform set_config('aventa.payment_tokenise', 'off', true);
  return v_res;
end pst $$;

comment on function public.payment_sandbox_tokenise(text, text, integer, integer) is
  'Sandbox only: stands in for the provider''s save-card page. Takes no card number. Refused in live mode.';

revoke all on function public.payment_sandbox_tokenise(text, text, integer, integer) from public, anon;
grant execute on function public.payment_sandbox_tokenise(text, text, integer, integer) to authenticated;

/* The owner's primary card. Replaces the browser's two updates
   (`update({is_primary:false}).neq('id','')`). */
create or replace function public.set_primary_payment_method(p_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<spp>>
declare
  v_owner  uuid;
  v_status text;
begin
  if auth.uid() is null then
    raise exception using errcode = '42501', message = 'Sign in to change your payment methods.';
  end if;
  select c.user_id, c.status into v_owner, v_status from public.consumer_payment_methods c where c.id = p_id;
  if v_owner is null or v_owner is distinct from auth.uid() then
    raise exception using errcode = '42501', message = 'That payment method is not yours.';
  end if;
  if v_status is distinct from 'active' then
    raise exception 'An expired payment method cannot be the primary one.';
  end if;
  update public.consumer_payment_methods c
     set is_primary = (c.id = p_id)
   where c.user_id = auth.uid() and c.is_primary is distinct from (c.id = p_id);
  return jsonb_build_object('id', p_id, 'is_primary', true);
end spp $$;

revoke all on function public.set_primary_payment_method(text) from public, anon;
grant execute on function public.set_primary_payment_method(text) to authenticated;

create or replace function public.remove_payment_method(p_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rpm>>
declare
  v_owner uuid;
begin
  if auth.uid() is null then
    raise exception using errcode = '42501', message = 'Sign in to change your payment methods.';
  end if;
  select c.user_id into v_owner from public.consumer_payment_methods c where c.id = p_id;
  if v_owner is null or v_owner is distinct from auth.uid() then
    raise exception using errcode = '42501', message = 'That payment method is not yours.';
  end if;
  delete from public.consumer_payment_methods c where c.id = p_id and c.user_id = auth.uid();
  return jsonb_build_object('id', p_id, 'removed', true);
end rpm $$;

revoke all on function public.remove_payment_method(text) from public, anon;
grant execute on function public.remove_payment_method(text) to authenticated;

/* ======================================== 9. starting a payment === */

/* For owner_insert_orders: a payment reference not started yet, or the
   shopper's own payment still open. */
create or replace function public.payment_ref_open(p_ref text)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.payment_attempts pa
                      where pa.reference = p_ref
                        and (pa.user_id is distinct from auth.uid() or pa.state <> 'initiated'))
$$;

revoke all on function public.payment_ref_open(text) from public, anon;
grant execute on function public.payment_ref_open(text) to authenticated;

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
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to pay.';
  end if;
  if p_purpose is null or p_purpose not in ('order', 'topup', 'bill', 'invoice') then
    raise exception using errcode = '22023',
      message = format('A payment is for an order or a wallet top-up, not %s.', coalesce(p_purpose, 'nothing'));
  end if;
  if p_purpose in ('bill', 'invoice') then
    raise exception using errcode = '0A000', message = 'Bills and invoices are not paid on this page yet.';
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

  if exists (select 1 from public.payment_attempts pa where pa.reference = v_ref) then
    raise exception 'That payment has already been started. Refresh the basket and try again.';
  end if;

  v_id := 'PA-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  begin
    insert into public.payment_attempts
      (id, reference, user_id, wallet_id, order_ref, purpose, amount, currency,
       method_id, market_code, provider, state, psp)
    values
      (v_id, v_ref, v_uid, v_wallet, v_order, v_purpose, round(v_amount, 2), v_currency,
       m.id, v_market, v_provider, 'initiated', v_psp)
    returning * into v_row;
  exception when unique_violation then
    /* Two clicks at once (fix round 1, M9): the second is told, in words. */
    raise exception 'That payment has already been started. Refresh the basket and try again.';
  end;

  return to_jsonb(v_row);
end sp $$;

comment on function public.start_payment(text, text, text, numeric, numeric) is
  'Spec 38: the only way an attempt starts. The amount, owner, currency, market, provider and sandbox flag come from the server; an expected amount more than 0.005 away is refused.';

revoke all on function public.start_payment(text, text, text, numeric, numeric) from public, anon;
grant execute on function public.start_payment(text, text, text, numeric, numeric) to authenticated;

/* ============================================ 10. the sandbox PSP === */

create or replace function public.payment_sandbox_simulate(p_attempt text, p_outcome text, p_tenure integer default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<pss>>
declare
  a        payment_attempts%rowtype;
  w        wallets%rowtype;
  m        payment_methods%rowtype;
  v_mine   boolean;
  v_tenure integer;
  v_label  text;
  v_reason text;
  v_event  text;
  v_res    jsonb;
begin
  if auth.uid() is null then
    raise exception using errcode = '42501', message = 'Sign in to pay.';
  end if;
  if public.payment_mode_now() is distinct from 'sandbox' then
    raise exception using errcode = '42501', message = 'Sandbox only: stands in for the payment provider. Refused in live mode.';
  end if;
  if p_outcome is null or p_outcome not in ('succeeded', 'failed') then
    raise exception using errcode = '22023', message = 'The sandbox says succeeded or failed.';
  end if;
  select * into a from public.payment_attempts pa where pa.id = p_attempt;
  if not found then
    raise exception using errcode = '42501', message = 'That payment is not yours.';
  end if;
  if a.purpose = 'wallet_topup' then
    select * into w from public.wallets x where x.id = a.wallet_id;
    v_mine := found and ((w.user_id is not distinct from auth.uid())
                         or (w.account_id is not null and w.account_id = public.current_account_id()));
  else
    v_mine := a.user_id is not distinct from auth.uid();
  end if;
  if not coalesce(v_mine, false) then
    raise exception using errcode = '42501', message = 'That payment is not yours.';
  end if;
  if not a.sandbox then
    raise exception using errcode = '42501', message = 'Sandbox only: that payment is with the provider, which decides it.';
  end if;
  select * into m from public.payment_methods pm where pm.id = a.method_id;
  if m.kind = 'financing' then
    raise exception 'A device plan is approved by the financier, not on this page. Accept the financier''s offer to complete it.';
  end if;
  if m.financed and p_outcome = 'succeeded' then
    v_tenure := case when p_tenure is not null and p_tenure = any (m.tenures) then p_tenure
                     else (select max(t.x) from unnest(m.tenures) as t(x)) end;
  end if;

  v_label := public.payment_instrument_label(m.kind, m.label, null, '4242',
               case m.kind when 'upi' then 'sandbox@okaxis' when 'netbanking' then 'Sandbox Bank' else '0700000000' end);
  v_reason := case when p_outcome = 'failed' then 'The sandbox declined the payment, as asked.' end;
  v_event := 'SANDBOX-' || a.id || '-' || p_outcome;

  insert into public.payment_events (psp, event_id, attempt_id, kind, outcome, amount, currency, psp_payment_id, occurred_at, source)
  values ('sandbox', v_event, a.id, 'payment', p_outcome, a.amount, a.currency, 'SANDBOX-' || a.id, now(), 'sandbox')
  on conflict (psp, event_id) do nothing;

  update public.payment_attempts pa
     set psp = coalesce(pa.psp, 'sandbox'), psp_payment_id = coalesce(pa.psp_payment_id, 'SANDBOX-' || pa.id)
   where pa.id = a.id and (pa.psp is null or pa.psp_payment_id is null) and coalesce(pa.psp, 'sandbox') = 'sandbox';

  v_res := public.settle_payment_attempt_core(a.id, p_outcome, v_label, 'SANDBOX-' || a.id, v_reason,
                                              v_tenure, null, case when v_tenure is not null then a.provider end);

  update public.payment_events e set result = left(coalesce(v_res ->> 'state', 'applied'), 40)
   where e.psp = 'sandbox' and e.event_id = v_event and e.result is null;
  return v_res;
end pss $$;

comment on function public.payment_sandbox_simulate(text, text, integer) is
  'Sandbox only: stands in for the payment provider. Refused in live mode.';

revoke all on function public.payment_sandbox_simulate(text, text, integer) from public, anon;
grant execute on function public.payment_sandbox_simulate(text, text, integer) to authenticated;

/* ========================================= 11. the provider's events === */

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
     whatever the event's date (fix round 1, I1). An order's attempt is
     failed with a refund due; every one is stamped and the operators told. */
  if v_outcome = 'succeeded' and a.state not in ('initiated', 'succeeded') then
    update public.payment_attempts pa
       set state = 'failed',
           failure_reason = format('The provider reported the payment succeeded after it was %s (late capture). Refund it at the provider.', a.state),
           refund_due = (pa.purpose = 'order' and pa.refunded_at is null) or pa.refund_due,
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
      if v_outcome = 'succeeded' and a.purpose = 'order' then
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
  'Spec 38: a provider''s signed event, from the payment-webhook Edge Function as the service role. Deduplicated on (psp, event_id); refused when stale; an amount or currency that differs fails the attempt and alerts the operators.';

revoke all on function public.ingest_payment_event(jsonb) from public, anon, authenticated;
grant execute on function public.ingest_payment_event(jsonb) to service_role;

/* ========================================= 12a. the core: no outcome is none === */

/* Latest copy: 20261220200000_device_financing.sql. Changed: a null outcome
   is refused with the others (`p_outcome not in (...)` is null for a null,
   and every later test of it was null too, so a null fell through to the
   success branch). Still granted to nobody: the wrapper, the sandbox and the
   provider's events call it as its owner. */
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
begin
  if p_outcome is null or p_outcome not in ('succeeded', 'failed', 'cancelled', 'expired') then
    raise exception 'A payment is not %.', coalesce(p_outcome, 'without an outcome');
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

revoke all on function public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text) from public, anon, authenticated; -- internal: no client role

/* ============================== 12. the public door: cancel only === */

/* Latest copy: 20261220200000_device_financing.sql. Changed: for any outcome
   but `cancelled`, a null one included, it raises 42501 ("A payment's result comes from the
   provider, not the browser."), right after the outcome is read. The rest,
   the financing branch included, is unchanged. */
create or replace function public.settle_payment_attempt(
  p_attempt text, p_outcome text,
  p_instrument text default null, p_gateway_ref text default null, p_reason text default null,
  p_tenure integer default null, p_instalment numeric default null, p_financier text default null
) returns jsonb language plpgsql security definer set search_path to 'public' as $function$
<<spa>>
declare
  a       payment_attempts%rowtype;
  w       wallets%rowtype;
  m       payment_methods%rowtype;
  mine    boolean;
  v_res   jsonb;
  v_close text;
begin
  if p_outcome not in ('succeeded', 'failed', 'cancelled', 'expired') then
    raise exception 'A payment is not %.', p_outcome;
  end if;

  /* Spec 38 part 2: the browser may only cancel. A null outcome is not
     cancelled (fix round 1, C1): `<>` would be null for it, and pass. */
  if p_outcome is distinct from 'cancelled' then
    raise exception using errcode = '42501', message = 'A payment''s result comes from the provider, not the browser.';
  end if;

  select * into a from payment_attempts where id = p_attempt;
  if not found then
    raise exception 'There is no payment %.', p_attempt;
  end if;

  select * into m from payment_methods where id = a.method_id;

  if a.purpose = 'wallet_topup' then
    select * into w from wallets where id = a.wallet_id;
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

  if m.kind = 'financing' and p_outcome = 'succeeded' and a.state = 'initiated' then
    raise exception 'A device plan is approved by the financier, not on this page. Accept the financier''s offer to complete it.';
  end if;

  v_res := public.settle_payment_attempt_core(p_attempt, p_outcome, p_instrument, p_gateway_ref, p_reason,
                                              p_tenure, p_instalment, p_financier);

  if m.kind = 'financing' and p_outcome <> 'succeeded' then
    v_close := public.financing_attempt_closed(p_attempt);
  end if;
  return v_res;
end spa $function$;

revoke all on function public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text) from public, anon;
grant execute on function public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text)
  to authenticated;

/* ===================================== 13. attempts start on the server === */

drop policy if exists owner_start_payment_attempts on public.payment_attempts;
revoke insert, update, delete on table public.payment_attempts from anon, authenticated;

/* Latest copy: 20261127100000_orders_are_records_once_paid.sql. Changed: the
   payment clause. Checkout now writes its orders first and then asks
   start_payment, which prices them, so the reference is either not started
   yet or the shopper's own open payment (`payment_ref_open`), and never
   anybody else's. */
drop policy if exists "owner_insert_orders" on public.orders;
create policy "owner_insert_orders" on public.orders for insert to authenticated
  with check (user_id = auth.uid() and current_persona() = 'consumer'
              and status = 'awaiting_payment' and account_id is null
              and (payment_ref is null or public.payment_ref_open(payment_ref)));

/* ======================================================= 14. self-check === */

do $$
<<chk>>
declare
  v_case     record;
  v_fig      record;
  v_sig      text;
  v_client   text[] := array[
    'public.start_payment(text,text,text,numeric,numeric)',
    'public.payment_sandbox_simulate(text,text,integer)',
    'public.payment_sandbox_tokenise(text,text,integer,integer)',
    'public.set_primary_payment_method(text)',
    'public.remove_payment_method(text)',
    'public.save_payment_mode(text)',
    'public.payment_ref_open(text)',
    'public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text)'];
  v_service  text[] := array[
    'public.ingest_payment_event(jsonb)',
    'public.payment_secret(text)',
    'public.save_payment_method(jsonb)'];
  v_internal text[] := array[
    'public.payment_mode_now()', 'public.stamp_attempt_sandbox()',
    'public.payment_mask_upi(text)', 'public.payment_mask_msisdn(text)',
    'public.payment_instrument_label(text,text,text,text,text)',
    'public.basket_line_figures(numeric,integer,numeric,boolean)',
    'public.basket_line_price(text,text)', 'public.basket_order_figures(uuid)',
    'public.basket_order_retotal(uuid)', 'public.zero_basket_order_totals()',
    'public.reprice_order_item()', 'public.total_order_from_lines()',
    'public.guard_payment_settings()', 'public.payment_alert(text,text)',
    'public.refuse_payment_settings_truncate()',
    'public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text)'];
  v_anon_calls text[] := array[
    'select public.start_payment(''order'', ''PAY-ZZ999-P2'', ''card'', 1)',
    'select public.payment_sandbox_simulate(''PA-ZZ999-I1'', ''succeeded'')',
    'select public.payment_sandbox_tokenise(''Visa'', ''4242'', 12, 2030)',
    'select public.set_primary_payment_method(''PM-ZZ999'')',
    'select public.remove_payment_method(''PM-ZZ999'')',
    'select public.save_payment_mode(''live'')',
    'select public.ingest_payment_event(''{}''::jsonb)',
    'select public.payment_secret(''payment_webhook_sandbox'')',
    'select public.save_payment_method(''{}''::jsonb)',
    'select public.settle_payment_attempt(''PA-ZZ999-I1'', ''succeeded'')'];
  v_call     text;
  v_bad      text[] := '{}';
  v_skipped  integer := 0;
  v_who      uuid;
  v_other    uuid;
  v_biz      uuid;
  v_nobody   uuid := gen_random_uuid();
  v_mkt      text;
  v_cur      text;
  v_prod     text;
  v_meth     text;
  v_rate     numeric;
  v_oid      uuid := gen_random_uuid();
  v_lined    boolean := false;
  v_t        numeric;
  v_s        numeric;
  v_x        numeric;
  v_d        numeric;
  v_r        numeric;
  v_lp       numeric;
  v_exp      numeric;
  v_res      jsonb;
  v_att      text;
  v_state    text;
  v_reason   text;
  v_due      boolean;
  v_sb       boolean;
  v_psp      text;
  v_amt      numeric;
  v_user     uuid;
  v_pm       text;
  v_n        integer;
  v_r1       jsonb;
  v_r2       jsonb;
  v_r3       jsonb;
  v_r4       jsonb;
  v_r5       jsonb;
  v_late     timestamptz;
  v_q        integer;
  v_icur     text;
  v_imeth    text;
begin
  /* ---- 1. the repricing figures, pinned (src/lib/payments/repricing.test.ts) ---- */
  for v_case in
    select * from (values
      (549::numeric,    1, 18::numeric, true,  465.25::numeric,    83.75::numeric,    549.00::numeric),
      (64999::numeric,  2, 18::numeric, true,  110167.80::numeric, 19830.20::numeric, 129998.00::numeric),
      (1299::numeric,   3, 16::numeric, true,  3359.48::numeric,   537.52::numeric,   3897.00::numeric),
      (49.99::numeric,  1,  5::numeric, true,  47.61::numeric,     2.38::numeric,     49.99::numeric),
      (0.25::numeric,   1, 18::numeric, false, 0.25::numeric,      0.05::numeric,     0.30::numeric),
      (100::numeric,    1,  0::numeric, true,  100.00::numeric,    0.00::numeric,     100.00::numeric),
      (12.5::numeric,   3, 16::numeric, false, 37.50::numeric,     6.00::numeric,     43.50::numeric),
      (799::numeric,    1, 18::numeric, true,  677.12::numeric,    121.88::numeric,   799.00::numeric)
    ) as t(price, qty, rate, inclusive, net, tax, total)
  loop
    select * into v_fig from public.basket_line_figures(v_case.price, v_case.qty, v_case.rate, v_case.inclusive);
    if v_fig.o_net is distinct from v_case.net or v_fig.o_tax is distinct from v_case.tax
       or v_fig.o_total is distinct from v_case.total then
      raise exception 'SPEC 38 PART 2 SELF-CHECK: % x % at % %% (inclusive %) came to % / % / %, not % / % / % as basketMoney does',
        v_case.price, v_case.qty, v_case.rate, v_case.inclusive, v_fig.o_net, v_fig.o_tax, v_fig.o_total,
        v_case.net, v_case.tax, v_case.total;
    end if;
  end loop;

  /* ---- 2. the labels (src/lib/payments/labels.test.ts) ---- */
  if public.payment_instrument_label('upi', 'UPI', null, null, 'priya@okhdfcbank') is distinct from 'UPI pri…@okhdfcbank'
     or public.payment_instrument_label('mobile_money', 'M-Pesa', null, null, '254722000123') is distinct from 'M-Pesa •••• 0123'
     or public.payment_instrument_label('card', 'Card', 'Visa', '1234', null) is distinct from 'card ending 1234'
     or public.payment_instrument_label('netbanking', 'Net banking', null, null, '4111111111111111') is distinct from '•••• net banking' then
    raise exception 'SPEC 38 PART 2 SELF-CHECK: the instrument labels are not the masked ones';
  end if;

  /* ---- 3. the grants: no anon, the client functions to authenticated, the
          service ones to the service role only, the rest to nobody ---- */
  foreach v_sig in array v_client || v_service || v_internal loop
    if to_regprocedure(v_sig) is null then
      raise exception 'SPEC 38 PART 2 SELF-CHECK: % is missing', v_sig;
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
    if has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': authenticated can execute it');
    end if;
    if not has_function_privilege('service_role', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': the service role cannot execute it');
    end if;
  end loop;
  foreach v_sig in array v_internal loop
    if has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': authenticated can execute it');
    end if;
  end loop;
  if has_table_privilege('authenticated', 'public.payment_attempts', 'insert')
     or has_table_privilege('authenticated', 'public.consumer_payment_methods', 'insert')
     or has_table_privilege('authenticated', 'public.consumer_payment_methods', 'update')
     or has_table_privilege('authenticated', 'public.payment_events', 'select')
     or has_table_privilege('anon', 'public.payment_events', 'select')
     or has_table_privilege('anon', 'public.payment_settings', 'select')
     or has_table_privilege('authenticated', 'public.payment_settings', 'update') then
    v_bad := v_bad || 'a client role can still write attempts or saved cards, or read the events'::text;
  end if;
  if exists (select 1 from pg_policy pol where pol.polrelid = 'public.payment_attempts'::regclass
              and pol.polname = 'owner_start_payment_attempts') then
    v_bad := v_bad || 'owner_start_payment_attempts is still there'::text;
  end if;
  if exists (select 1 from public.payment_attempts pa where not pa.sandbox and pa.started_at < now()
              and public.payment_mode_now() = 'sandbox') then
    v_bad := v_bad || 'an attempt made before this migration is not marked sandbox'::text;
  end if;
  if array_length(v_bad, 1) is not null then
    raise exception 'SPEC 38 PART 2 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 4. the behaviour, on live data, rolled back ---- */
  begin
    select pr.id, cp.market into v_who, v_mkt
      from public.profiles pr join public.consumer_profile cp on cp.user_id = pr.id
     where pr.persona = 'consumer' and cp.market is not null
     order by pr.id limit 1;
    select mc.currency into v_cur from public.market_currencies mc
     where mc.market_code = v_mkt order by mc.is_default desc, mc.sort_order limit 1;
    select pp.product_id into v_prod from public.product_prices pp join public.products p on p.id = pp.product_id
     where pp.currency = v_cur and pp.price > 0 order by pp.product_id limit 1;
    select pm.id into v_meth from public.payment_methods pm
      join public.payment_method_markets pmm on pmm.method_id = pm.id and pmm.market_code = v_mkt
     where pm.kind = 'card' and not coalesce(pm.financed, false)
     order by pm.sort_order, pm.id limit 1;
    select pr.id into v_other from public.profiles pr
     where pr.persona = 'consumer' and pr.id is distinct from v_who order by pr.id limit 1;
    select pr.id into v_biz from public.profiles pr where pr.persona = 'enterprise' order by pr.id limit 1;
    select m.tax_rate into v_rate from public.markets m where m.code = v_mkt;

    if v_who is null or v_cur is null or v_prod is null or v_meth is null then
      raise notice 'SPEC 38 PART 2 SELF-CHECK: no live shopper with a market, a priced product and a card method there, so the checkout cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      /* a basket order keeps none of the figures it was written with */
      insert into public.orders (id, order_ref, status, user_id, account_id, currency, market, tax_rate,
                                 total, subtotal, tax, discount, payment_ref, payment_method)
      values (v_oid, 'ORD-ZZ999-P2', 'awaiting_payment', v_who, null, v_cur, v_mkt, 99,
              1, 1, 0, 5, 'PAY-ZZ999-P2', v_meth);
      select o.total, o.subtotal, o.tax, o.discount, o.tax_rate into v_t, v_s, v_x, v_d, v_r
        from public.orders o where o.id = v_oid;
      if v_t <> 0 or v_s <> 0 or v_x <> 0 or v_d <> 0 or v_r is distinct from coalesce(v_rate, 0) then
        raise exception 'SPEC 38 PART 2 SELF-CHECK: a basket order kept the figures it was written with (% % % % at %)',
          v_t, v_s, v_x, v_d, v_r;
      end if;

      /* a line written at price 1 is repriced, and the order totalled */
      begin
        insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id)
        values (gen_random_uuid(), v_oid, v_prod, 'ZZ999 self-check line', 1, 2, 'instant', 'placed', v_who);
        v_lined := true;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then
          raise;
        when others then
          raise notice 'SPEC 38 PART 2 SELF-CHECK: a line could not be written on live data (%), so the repricing and payment cases were skipped.', sqlerrm;
          v_skipped := v_skipped + 1;
      end;

      if v_lined then
        select i.price into v_lp from public.order_items i where i.order_id = v_oid;
        v_exp := public.basket_line_price(v_prod, v_cur);
        if v_lp is distinct from v_exp then
          raise exception 'SPEC 38 PART 2 SELF-CHECK: a line written at 1 stayed at % (the catalogue says %)', v_lp, v_exp;
        end if;
        select * into v_fig from public.basket_order_figures(v_oid);
        select o.total, o.subtotal, o.tax into v_t, v_s, v_x from public.orders o where o.id = v_oid;
        if v_t is distinct from v_fig.o_total or v_s is distinct from v_fig.o_net or v_x is distinct from v_fig.o_tax
           or v_t <= 0 then
          raise exception 'SPEC 38 PART 2 SELF-CHECK: the basket order was not totalled from its line (% % %, the line says % % %)',
            v_t, v_s, v_x, v_fig.o_total, v_fig.o_net, v_fig.o_tax;
        end if;

        /* a line of none or fewer is refused (C2) */
        foreach v_q in array array[-1, 0] loop
          begin
            insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id)
            values (gen_random_uuid(), v_oid, v_prod, 'ZZ999 self-check line', 1, v_q, 'instant', 'placed', v_who);
            v_bad := v_bad || ('a basket line of ' || v_q || ' was written');
          exception
            when check_violation then null;
            when others then
              if sqlerrm not like 'A basket line is for at least one%' then
                v_bad := v_bad || ('a basket line of ' || v_q || ': ' || sqlerrm);
              end if;
          end;
        end loop;
        select o.total into v_x from public.orders o where o.id = v_oid;
        if v_x is distinct from v_t then
          raise exception 'SPEC 38 PART 2 SELF-CHECK: a refused line changed the basket total from % to %', v_t, v_x;
        end if;

        /* start_payment, as the shopper: a wrong expected amount is refused */
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        set local role authenticated;
        begin
          v_res := public.start_payment('order', 'PAY-ZZ999-P2', v_meth, v_t + 1);
          v_bad := v_bad || 'start_payment took an expected amount 1 away from the total'::text;
        exception
          when others then
            if sqlerrm not like 'The price changed%' then
              v_bad := v_bad || ('start_payment with a wrong expected amount: ' || sqlerrm);
            end if;
        end;
        begin
          v_res := public.start_payment('order', 'PAY-ZZ999-P2', v_meth, v_t);
          v_att := v_res ->> 'id';
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then
            raise;
          when others then
            raise notice 'SPEC 38 PART 2 SELF-CHECK: start_payment stopped on live data (%), so the attempt cases were skipped.', sqlerrm;
            v_skipped := v_skipped + 1;
        end;
        reset role;

        if v_att is not null then
          select pa.amount, pa.sandbox, pa.psp, pa.user_id, pa.state into v_amt, v_sb, v_psp, v_user, v_state
            from public.payment_attempts pa where pa.id = v_att;
          if v_amt is distinct from v_t or v_sb is distinct from true or v_psp is distinct from 'sandbox'
             or v_user is distinct from v_who or v_state is distinct from 'initiated' then
            raise exception 'SPEC 38 PART 2 SELF-CHECK: start_payment wrote % sandbox % psp % for % (%), not % for the shopper in the sandbox',
              v_amt, v_sb, v_psp, v_user, v_state, v_t;
          end if;

          /* the wrapper refuses succeeded, even from the owner */
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          set local role authenticated;
          foreach v_call in array array[
              format('select public.settle_payment_attempt(%L, ''succeeded'', ''card ending 4242'', ''ZZ999'')', v_att),
              format('select public.settle_payment_attempt(%L, null)', v_att),
              format('select public.settle_payment_attempt(%L, null, null, null, null, 6, 100, ''ZZ999'')', v_att),
              format('select public.settle_payment_attempt(%L, ''succeeded'', null, null, null, 6, 100, ''ZZ999'')', v_att),
              format('select public.settle_payment_attempt(%L, ''failed'')', v_att),
              format('select public.settle_payment_attempt(%L, ''expired'')', v_att)] loop
            begin
              execute v_call;
              v_bad := v_bad || ('the wrapper: ' || v_call || ': it ran');
            exception
              when sqlstate '42501' then null;
              when others then v_bad := v_bad || ('the wrapper: ' || v_call || ': ' || sqlerrm);
            end;
          end loop;
          begin
            v_res := public.settle_payment_attempt(v_att, 'bogus');
            v_bad := v_bad || 'settle_payment_attempt took an outcome that is not one'::text;
          exception when others then
            if sqlerrm not like 'A payment is not %' then
              v_bad := v_bad || ('settle_payment_attempt bogus: ' || sqlerrm);
            end if;
          end;
          reset role;
          select pa.state into v_state from public.payment_attempts pa where pa.id = v_att;
          if v_state is distinct from 'initiated' then
            raise exception 'SPEC 38 PART 2 SELF-CHECK: the browser moved the attempt to %', v_state;
          end if;

          /* another shopper may neither simulate it nor pay for the basket */
          if v_other is null then
            raise notice 'SPEC 38 PART 2 SELF-CHECK: no second live shopper, so the other-shopper cases were skipped.';
            v_skipped := v_skipped + 1;
          else
            perform set_config('request.jwt.claims',
              json_build_object('sub', v_other, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
            set local role authenticated;
            foreach v_call in array array[
                format('select public.payment_sandbox_simulate(%L, ''succeeded'')', v_att),
                format('select public.start_payment(''order'', ''PAY-ZZ999-P2'', %L, %s)', v_meth, v_t)] loop
              begin
                execute v_call;
                v_bad := v_bad || ('another shopper: ' || v_call || ': it ran');
              exception
                when sqlstate '42501' then null;
                when others then v_bad := v_bad || ('another shopper: ' || v_call || ': ' || sqlerrm);
              end;
            end loop;
            reset role;
          end if;

          /* the wrong persona: a business user */
          if v_biz is not null then
            perform set_config('request.jwt.claims',
              json_build_object('sub', v_biz, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
            set local role authenticated;
            foreach v_call in array array[
                format('select public.payment_sandbox_simulate(%L, ''succeeded'')', v_att),
                'select public.payment_sandbox_tokenise(''Visa'', ''4242'', 12, 2099)',
                'select public.save_payment_mode(''live'')'] loop
              begin
                execute v_call;
                v_bad := v_bad || ('a business user: ' || v_call || ': it ran');
              exception
                when sqlstate '42501' then null;
                when others then v_bad := v_bad || ('a business user: ' || v_call || ': ' || sqlerrm);
              end;
            end loop;
            reset role;
          end if;

          /* the owner plays a decline; the sandbox records its event */
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          set local role authenticated;
          v_res := public.payment_sandbox_simulate(v_att, 'failed');
          reset role;
          select pa.state into v_state from public.payment_attempts pa where pa.id = v_att;
          if v_state is distinct from 'failed' then
            raise exception 'SPEC 38 PART 2 SELF-CHECK: the sandbox decline left the attempt %', v_state;
          end if;
          if not exists (select 1 from public.payment_events e where e.attempt_id = v_att and e.source = 'sandbox') then
            raise exception 'SPEC 38 PART 2 SELF-CHECK: the sandbox decline wrote no payment event';
          end if;
        end if;
      end if;

      /* saved cards: a sandbox token for the shopper, changed by nobody else */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      set local role authenticated;
      begin
        v_res := public.payment_sandbox_tokenise('Visa', '4242', 12, extract(year from current_date)::integer + 3);
        v_pm := v_res ->> 'id';
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then
          raise;
        when others then
          raise notice 'SPEC 38 PART 2 SELF-CHECK: a sandbox card could not be saved on live data (%), so the saved-card cases were skipped.', sqlerrm;
          v_skipped := v_skipped + 1;
      end;
      reset role;
      if v_pm is not null then
        select count(*)::integer into v_n from public.consumer_payment_methods c
          join public.consumer_payment_tokens t on t.method_id = c.id
         where c.id = v_pm and c.user_id = v_who and c.last4 = '4242' and c.brand = 'Visa' and c.psp = 'sandbox'
           and t.psp = 'sandbox' and t.psp_token like 'sbx\_%' and t.psp_token !~ '[0-9]' and c.detail = '•••• 4242';
        if v_n <> 1 then
          raise exception 'SPEC 38 PART 2 SELF-CHECK: the sandbox card was not saved as a token with its last four';
        end if;
        if v_other is not null then
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_other, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          set local role authenticated;
          foreach v_call in array array[
              format('select public.set_primary_payment_method(%L)', v_pm),
              format('select public.remove_payment_method(%L)', v_pm)] loop
            begin
              execute v_call;
              v_bad := v_bad || ('another shopper: ' || v_call || ': it ran');
            exception
              when sqlstate '42501' then null;
              when others then v_bad := v_bad || ('another shopper: ' || v_call || ': ' || sqlerrm);
            end;
          end loop;
          reset role;
        end if;
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        set local role authenticated;
        v_res := public.remove_payment_method(v_pm);
        reset role;
        if exists (select 1 from public.consumer_payment_methods c where c.id = v_pm) then
          raise exception 'SPEC 38 PART 2 SELF-CHECK: the owner could not remove their sandbox card';
        end if;
      end if;
    end if;

    /* signed out: none of it runs */
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    set local role anon;
    foreach v_call in array v_anon_calls loop
      begin
        execute v_call;
        v_bad := v_bad || ('anon: ' || v_call || ': it ran');
      exception
        when sqlstate '42501' then null;
        when others then v_bad := v_bad || ('anon: ' || v_call || ': ' || sqlerrm);
      end;
    end loop;
    reset role;

    /* a signed-in user with no persona cannot change the payment mode */
    perform set_config('request.jwt.claims',
      json_build_object('sub', v_nobody, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    set local role authenticated;
    foreach v_call in array array['select public.save_payment_mode(''live'')',
                                  'select public.payment_sandbox_tokenise(''Visa'', ''4242'', 12, 2099)'] loop
      begin
        execute v_call;
        v_bad := v_bad || ('no persona: ' || v_call || ': it ran');
      exception
        when sqlstate '42501' then null;
        when others then v_bad := v_bad || ('no persona: ' || v_call || ': ' || sqlerrm);
      end;
    end loop;
    reset role;
    perform set_config('request.jwt.claims', null, true);

    /* the provider's events, on ZZ999 attempts written here */
    select pm.id into v_imeth from public.payment_methods pm
     where pm.kind = 'card' and not coalesce(pm.financed, false) order by pm.sort_order, pm.id limit 1;
    select cu.code into v_icur from public.currencies cu order by (cu.code = 'USD') desc, cu.code limit 1;
    if v_imeth is null or v_icur is null then
      raise notice 'SPEC 38 PART 2 SELF-CHECK: no card method or currency, so the provider event cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      insert into public.payment_attempts (id, reference, user_id, purpose, order_ref, amount, currency,
                                           method_id, market_code, provider, state, psp)
      values ('PA-ZZ999-I1', 'PAY-ZZ999-I1', null, 'order', 'ORD-ZZ999-I1', 10, v_icur, v_imeth, null, 'Sandbox PSP', 'initiated', 'sandbox'),
             ('PA-ZZ999-I2', 'PAY-ZZ999-I2', null, 'order', 'ORD-ZZ999-I2', 10, v_icur, v_imeth, null, 'Sandbox PSP', 'initiated', 'sandbox');

      /* A third, cancelled before the provider's success arrives (I1). */
      insert into public.payment_attempts (id, reference, user_id, purpose, order_ref, amount, currency,
                                           method_id, market_code, provider, state, psp)
      values ('PA-ZZ999-I3', 'PAY-ZZ999-I3', null, 'order', 'ORD-ZZ999-I3', 10, v_icur, v_imeth, null, 'Sandbox PSP', 'initiated', 'sandbox');
      v_res := public.settle_payment_attempt_core('PA-ZZ999-I3', 'cancelled');

      perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
      v_r1 := public.ingest_payment_event(jsonb_build_object(
        'psp', 'sandbox', 'event_id', 'evt_ZZ999_1', 'kind', 'payment', 'outcome', 'failed',
        'attempt_id', 'PA-ZZ999-I1', 'amount', 10, 'currency', v_icur, 'psp_payment_id', 'pay_ZZ999_1',
        'occurred_at', now(), 'reason', 'Declined in the self-check'));
      v_r2 := public.ingest_payment_event(jsonb_build_object(
        'psp', 'sandbox', 'event_id', 'evt_ZZ999_1', 'kind', 'payment', 'outcome', 'failed',
        'attempt_id', 'PA-ZZ999-I1', 'amount', 10, 'currency', v_icur, 'psp_payment_id', 'pay_ZZ999_1',
        'occurred_at', now(), 'reason', 'Declined in the self-check'));
      v_r3 := public.ingest_payment_event(jsonb_build_object(
        'psp', 'sandbox', 'event_id', 'evt_ZZ999_2', 'kind', 'payment', 'outcome', 'succeeded',
        'attempt_id', 'PA-ZZ999-I2', 'amount', 11, 'currency', v_icur, 'psp_payment_id', 'pay_ZZ999_2',
        'occurred_at', now(), 'instrument', jsonb_build_object('brand', 'Visa', 'last4', '4242')));
      v_r4 := public.ingest_payment_event(jsonb_build_object(
        'psp', 'sandbox', 'event_id', 'evt_ZZ999_3', 'kind', 'payment', 'outcome', 'failed',
        'attempt_id', 'PA-ZZ999-I1', 'amount', 10, 'currency', v_icur, 'psp_payment_id', 'pay_ZZ999_1',
        'occurred_at', now() - interval '1 hour'));
      v_r5 := public.ingest_payment_event(jsonb_build_object(
        'psp', 'sandbox', 'event_id', 'evt_ZZ999_4', 'kind', 'payment', 'outcome', 'succeeded',
        'attempt_id', 'PA-ZZ999-I3', 'amount', 10, 'currency', v_icur, 'psp_payment_id', 'pay_ZZ999_3',
        'occurred_at', now() - interval '1 hour'));
      perform set_config('request.jwt.claims', null, true);

      select pa.state, pa.refund_due, pa.late_capture_at into v_state, v_due, v_late
        from public.payment_attempts pa where pa.id = 'PA-ZZ999-I3';
      if v_r5 ->> 'result' is distinct from 'late_success' or v_state is distinct from 'failed'
         or v_due is distinct from true or v_late is null then
        raise exception 'SPEC 38 PART 2 SELF-CHECK: a success after a cancel was % and left the attempt % refund due % late %',
          v_r5, v_state, v_due, v_late;
      end if;

      /* The core takes no outcome that is not one (C1). */
      foreach v_call in array array[
          'select public.settle_payment_attempt_core(''PA-ZZ999-I2'', null)',
          'select public.settle_payment_attempt_core(''PA-ZZ999-I2'', ''bogus'')'] loop
        begin
          execute v_call;
          v_bad := v_bad || ('the core: ' || v_call || ': it ran');
        exception when others then
          if sqlerrm not like 'A payment is not %' then
            v_bad := v_bad || ('the core: ' || v_call || ': ' || sqlerrm);
          end if;
        end;
      end loop;

      select pa.state into v_state from public.payment_attempts pa where pa.id = 'PA-ZZ999-I1';
      if v_r1 ->> 'result' is distinct from 'applied' or v_state is distinct from 'failed' then
        raise exception 'SPEC 38 PART 2 SELF-CHECK: a provider decline was % and left the attempt %', v_r1, v_state;
      end if;
      if v_r2 ->> 'result' is distinct from 'duplicate' then
        raise exception 'SPEC 38 PART 2 SELF-CHECK: a repeated event was % rather than a duplicate', v_r2;
      end if;
      select pa.state, pa.failure_reason, pa.refund_due into v_state, v_reason, v_due
        from public.payment_attempts pa where pa.id = 'PA-ZZ999-I2';
      if v_r3 ->> 'result' is distinct from 'mismatch' or v_state is distinct from 'failed'
         or coalesce(v_reason, '') not like '%amount mismatch%' or v_due is distinct from true then
        raise exception 'SPEC 38 PART 2 SELF-CHECK: an amount mismatch was % and left the attempt % (%) refund due %',
          v_r3, v_state, v_reason, v_due;
      end if;
      if v_r4 ->> 'result' is distinct from 'stale' then
        raise exception 'SPEC 38 PART 2 SELF-CHECK: an event older than the decision was % rather than stale', v_r4;
      end if;
      if (select count(*) from public.payment_events e where e.psp = 'sandbox' and e.event_id like 'evt\_ZZ999\_%') <> 4 then
        raise exception 'SPEC 38 PART 2 SELF-CHECK: the provider events were not each kept once';
      end if;

      /* the PAN-shaped guard */
      begin
        insert into public.payment_attempts (id, reference, user_id, purpose, order_ref, amount, currency,
                                             method_id, state, instrument)
        values ('PA-ZZ999-PAN', 'PAY-ZZ999-PAN', null, 'order', 'ORD-ZZ999-PAN', 10, v_icur, v_imeth,
                'initiated', 'card 4111111111111111');
        v_bad := v_bad || 'an attempt took a card number as its instrument'::text;
      exception when check_violation then null;
      end;
    end if;

    /* the mode: never live while a sandbox payment exists, whoever asks */
    begin
      update public.payment_settings ps set mode = 'live' where ps.id;
      if exists (select 1 from public.payment_attempts pa where pa.sandbox) then
        v_bad := v_bad || 'the project went live with sandbox payments on it'::text;
      end if;
    exception when sqlstate '42501' then null;
    end;

    if array_length(v_bad, 1) is not null then
      raise exception 'SPEC 38 PART 2 SELF-CHECK: %', array_to_string(v_bad, '; ');
    end if;

    raise notice 'SPEC 38 PART 2 SELF-CHECK: the behaviour checks passed (% cases skipped on live data).', v_skipped;
    raise exception using errcode = 'ZZ999', message = 'rolling the spec 38 part 2 checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  raise notice 'SPEC 38 PART 2 SELF-CHECK: passed. Payment mode %; % attempts marked sandbox.',
    public.payment_mode_now(), (select count(*) from public.payment_attempts pa where pa.sandbox);
end chk $$;

notify pgrst, 'reload schema';

commit;
