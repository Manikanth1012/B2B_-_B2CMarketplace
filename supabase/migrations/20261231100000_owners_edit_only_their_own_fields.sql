/*
 * Owners edit only their own fields (spec 38 part 4, security hardening).
 *
 * Spec: docs/superpowers/specs/2026-12-29-security-hardening-design.md,
 * section 6 and "Part 4" under "Migration". Findings SEC-07, SEC-09 and
 * SEC-22 of docs/security/2026-12-29-security-assessment.md, and the part 2
 * deferral "checkout's subscriptions still carry the client's price".
 *
 * 20261231100000, not the spec's 20261229400000: it must sort after the
 * applied December demo data (20261230100000). It applies after parts 1, 2
 * and 3 (20261229100000, 20261229200000, 20261229300000).
 *
 *   1. The blanket owner policies go. owner_update_% and owner_delete_% are
 *      dropped from subscriptions, consumer_profile, consumer_bills,
 *      consumer_household, consumer_notifications and cart_items, and so are
 *      owner_insert_consumer_bills and owner_insert_consumer_profile (bills
 *      are raised by the nightly job, a profile by registration and SSO,
 *      both definer functions). A narrower owner UPDATE policy is recreated
 *      for the row check (owner_edit_%); owner DELETE is recreated only on
 *      cart_items, consumer_household (not your own row) and
 *      consumer_notifications (not a mandatory one) (owner_remove_%).
 *   2. Column grants from a pinned list. UPDATE is revoked from anon and
 *      authenticated on the eight tables, and a DO block grants UPDATE to
 *      authenticated on every column information_schema lists at apply time
 *      except the pinned ones (public.owner_pinned_columns). A column a later
 *      migration adds is therefore not client-writable unless that migration
 *      grants it. consumer_bills gets no column at all. anon loses every
 *      write and TRUNCATE on the eight tables; authenticated loses DELETE on
 *      subscriptions, consumer_bills and consumer_profile, INSERT on
 *      consumer_bills and consumer_profile, and TRUNCATE everywhere.
 *   3. Subscriptions are priced by the server. A BEFORE INSERT trigger takes
 *      a shopper's subscription from its basket order (no account, still
 *      awaiting payment, the shopper's own, with this product on it): the
 *      price of the order line (repriced by part 2, or held to the bundle
 *      price by guard_bundle_order_line), the order's currency, the product's
 *      name and seller, active, auto-renewing, renewing a month from today,
 *      and on a bundle part the bundle price for 12 months. A shopper's
 *      subscription with no such order is refused. Status changes go through
 *      cancel_my_subscription, pause_my_subscription and
 *      resume_my_subscription; checkout's clean-up through
 *      discard_unpaid_subscriptions. auto_renew is the one self-service
 *      column, on an active subscription.
 *   4. The profile. change_my_market(p_market) moves a shopper to another
 *      market under the existing rules: one account is billed in one
 *      currency, so it refuses while subscriptions bill in a currency the new
 *      market does not take, or a bill is open; it keeps the currency when the
 *      new market takes it, else the market's default; the tax regime is the
 *      market's. Account closure goes through request_account_closure and
 *      cancel_account_closure (30 days' notice, worked out here). KYC
 *      provenance, the MFA flag and the session count are pinned (part 7
 *      owns the flags); a date of birth typed in by the shopper is marked
 *      self-declared by a trigger.
 *   5. Partners. partner_update_partners is dropped; partner_edit_own_partner
 *      keeps the row check, and the column grant leaves plan_id, tier,
 *      tier_id, status, rating, market and requirement_version_id (and the
 *      id and dates) to the marketplace. guard_partner_commercials refuses a
 *      non-operator changing them on any path, a definer one included, except
 *      a first plan the seller has accepted (accept_category_plan). Status
 *      moves go through set_partner_status (onboarding at full), which holds
 *      the lifecycle's transitions and the all-gates rule on the server.
 *   6. API applications. partner_own_applications (for all) becomes three
 *      policies: select, insert (active, unsuspended, the seller's own) and
 *      update, with a column grant on name, description, contact_name and
 *      contact_email. Status changes go through set_application_status
 *      (developer_portal at full). Spec 34's tmf_may_manage_application and
 *      its account and desk applications are unchanged.
 *
 *   7. Fix round 1 (review I1, I2, minors). A checkout subscription is
 *      written `pending`: subscriptions_follow_their_order (AFTER UPDATE OF
 *      status OR DELETE on orders) activates it when its basket order is
 *      paid, and removes it, uncharged, with an order that is deleted
 *      (checkout's undo, the settle core's refusal, expire_stale_payments,
 *      the shopper) or fails. guard_onboarding_gate_decision: clearing,
 *      reviewing or removing an onboarding gate needs onboarding at full, so
 *      set_partner_status's all-gates rule no longer trusts a row the seller
 *      writes. guard_mandatory_notification: a mandatory notice stays on.
 *      Household is_you, status and spent, and partners.country, are
 *      pinned. change_my_market names the currencies its rule compares.
 *
 * Grants: every function here is revoked from public and anon, then granted
 * to authenticated or marked "internal: no client role".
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
    raise exception 'Spec 38 part 4: apply 20261229100000 (spec 38 part 1, signed out runs nothing it should not) first.';
  end if;
  if to_regprocedure('public.reprice_order_item()') is null
     or to_regprocedure('public.basket_line_price(text,text)') is null then
    raise exception 'Spec 38 part 4: apply 20261229200000 (spec 38 part 2, payments are decided by the server) first.';
  end if;
  if to_regprocedure('public.request_wallet_return(text,text,date)') is null then
    raise exception 'Spec 38 part 4: apply 20261229300000 (spec 38 part 3, wallets, refunds and invoices move through functions) first.';
  end if;
  if to_regprocedure('public.tmf_guard_application_identity()') is null
     or to_regprocedure('public.tmf_may_manage_application(text)') is null then
    raise exception 'Spec 38 part 4: apply 20261222100000 (spec 34, TMF Open APIs) first.';
  end if;
  if to_regprocedure('public.current_persona()') is null
     or to_regprocedure('public.current_partner_id()') is null then
    raise exception 'Spec 38 part 4: apply 20260729130000 (auth profiles: current_persona, current_partner_id) first.';
  end if;
  if not exists (select 1 from information_schema.columns c
                  where c.table_schema = 'public' and c.table_name = 'subscriptions' and c.column_name = 'bundle_price_until')
     or not exists (select 1 from information_schema.columns c
                     where c.table_schema = 'public' and c.table_name = 'consumer_profile' and c.column_name = 'closure_effective')
     or not exists (select 1 from information_schema.columns c
                     where c.table_schema = 'public' and c.table_name = 'partners' and c.column_name = 'requirement_version_id')
     or not exists (select 1 from information_schema.columns c
                     where c.table_schema = 'public' and c.table_name = 'api_applications' and c.column_name = 'integration_user_id') then
    raise exception 'Spec 38 part 4: a column it pins is missing (subscriptions.bundle_price_until, consumer_profile.closure_effective, partners.requirement_version_id, api_applications.integration_user_id). Apply the earlier migrations first.';
  end if;
  if to_regclass('public.subscription_charge') is null
     or to_regclass('public.partner_category_plans') is null
     or to_regclass('public.onboarding_gates') is null
     or to_regclass('public.market_currencies') is null then
    raise exception 'Spec 38 part 4: a table it reads is missing (subscription_charge, partner_category_plans, onboarding_gates, market_currencies). Apply the earlier migrations first.';
  end if;
end pre $$;

/* ============================================ 1. the pinned columns === */

/* What no client may change, table by table. The column grants below are
   worked out from this list at apply time: every column information_schema
   lists, except these. A table whose every column is pinned is named with
   the column '*'. */
create table if not exists public.owner_pinned_columns (
  table_name  text not null,
  column_name text not null,
  why         text not null,
  added_at    timestamptz not null default now(),
  primary key (table_name, column_name)
);

comment on table public.owner_pinned_columns is
  'Spec 38 part 4: the columns of the owner-written tables that no client role may UPDATE. 20261231100000 grants UPDATE on every other column at apply time; a later column is granted only by its own migration.';

alter table public.owner_pinned_columns enable row level security;
revoke all on table public.owner_pinned_columns from public, anon, authenticated;
grant select on table public.owner_pinned_columns to service_role;

insert into public.owner_pinned_columns (table_name, column_name, why) values
  ('subscriptions', 'id', 'identity'),
  ('subscriptions', 'user_id', 'the owner'),
  ('subscriptions', 'product_id', 'what was bought'),
  ('subscriptions', 'product_name', 'what was bought, from the catalogue'),
  ('subscriptions', 'status', 'cancel, pause and resume functions'),
  ('subscriptions', 'started_at', 'when it was bought'),
  ('subscriptions', 'next_renewal', 'the renewal run and the status functions (the spec''s renews)'),
  ('subscriptions', 'price', 'priced from the order line (the spec''s unit_price and monthly)'),
  ('subscriptions', 'ref', 'the order it was bought in'),
  ('subscriptions', 'seller', 'from the catalogue'),
  ('subscriptions', 'cycle', 'the billing cycle'),
  ('subscriptions', 'ends_at', 'cancel_my_subscription'),
  ('subscriptions', 'resumes_at', 'pause and resume functions'),
  ('subscriptions', 'currency', 'the order''s currency'),
  ('subscriptions', 'bundle_selection_id', 'the bundle it was bought in'),
  ('subscriptions', 'bundle_price_until', 'the bundle price hold, worked out on insert'),
  ('consumer_bills', '*', 'a bill is raised and paid by the server; disputes have their own function'),
  ('consumer_profile', 'id', 'identity'),
  ('consumer_profile', 'user_id', 'the owner'),
  ('consumer_profile', 'customer_id', 'identity'),
  ('consumer_profile', 'market', 'change_my_market'),
  ('consumer_profile', 'currency', 'change_my_market'),
  ('consumer_profile', 'identity_source', 'KYC provenance: sso_provision and the operator'),
  ('consumer_profile', 'verified_by', 'KYC provenance: sso_provision and the operator'),
  ('consumer_profile', 'verified_at', 'KYC provenance: sso_provision and the operator'),
  ('consumer_profile', 'dob_source', 'KYC provenance: a date typed in is self-declared (trigger)'),
  ('consumer_profile', 'mfa_enabled', 'spec 38 part 7 syncs it from the real factors'),
  ('consumer_profile', 'active_sessions', 'spec 38 part 7 reads the real sessions'),
  ('consumer_profile', 'closure_requested_at', 'request_account_closure and cancel_account_closure'),
  ('consumer_profile', 'closure_effective', 'request_account_closure works out the notice'),
  ('consumer_profile', 'closure_reason', 'request_account_closure'),
  ('consumer_profile', 'wallet', 'sync_profile_wallet'),
  ('consumer_profile', 'payment_method', 'the saved-card functions'),
  ('consumer_profile', 'since', 'when the account opened'),
  ('consumer_profile', 'requirement_version_id', 'stamped on registration'),
  ('consumer_household', 'id', 'identity'),
  ('consumer_household', 'user_id', 'the owner'),
  ('consumer_household', 'role_id', 'an id column'),
  ('consumer_household', 'is_you', 'which row is the account holder (owner_remove_consumer_household keeps it)'),
  ('consumer_household', 'status', 'an invite is accepted by the member, not set active by the holder'),
  ('consumer_household', 'spent', 'what the member has spent against the cap'),
  ('consumer_notifications', 'id', 'identity'),
  ('consumer_notifications', 'user_id', 'the owner'),
  ('consumer_notifications', 'mandatory', 'a notice the shopper may not switch off'),
  ('cart_items', 'id', 'identity'),
  ('cart_items', 'user_id', 'the owner'),
  ('cart_items', 'product_id', 'an id column: a different product is a different line'),
  ('cart_items', 'bundle_selection_id', 'an id column: the bundle a part belongs to'),
  ('partners', 'id', 'identity'),
  ('partners', 'plan_id', 'commission: accept_category_plan and the operator'),
  ('partners', 'tier', 'the marketplace''s'),
  ('partners', 'tier_id', 'the marketplace''s'),
  ('partners', 'status', 'set_partner_status'),
  ('partners', 'rating', 'the marketplace''s'),
  ('partners', 'market', 'the marketplace''s'),
  ('partners', 'requirement_version_id', 'stamped on registration'),
  ('partners', 'created_at', 'when the record was made'),
  ('partners', 'joined', 'when the seller joined'),
  ('partners', 'country', 'tax residency: withholding and the market fallback'),
  ('api_applications', 'id', 'identity'),
  ('api_applications', 'partner_id', 'the owner'),
  ('api_applications', 'account_id', 'the owner (spec 34)'),
  ('api_applications', 'owner_kind', 'the owner (spec 34)'),
  ('api_applications', 'status', 'set_application_status'),
  ('api_applications', 'suspended_at', 'set_application_status'),
  ('api_applications', 'suspended_why', 'set_application_status'),
  ('api_applications', 'created_at', 'when it was registered'),
  ('api_applications', 'created_by', 'who registered it'),
  ('api_applications', 'integration_user_id', 'who it acts as (spec 34)'),
  ('api_applications', 'integration_can_raise', 'what it may do (spec 34)')
on conflict (table_name, column_name) do update set why = excluded.why;

/* ============================================ 2. the owner policies === */

drop policy if exists "owner_update_subscriptions" on public.subscriptions;
drop policy if exists "owner_delete_subscriptions" on public.subscriptions;
drop policy if exists "owner_update_consumer_profile" on public.consumer_profile;
drop policy if exists "owner_delete_consumer_profile" on public.consumer_profile;
drop policy if exists "owner_insert_consumer_profile" on public.consumer_profile;
drop policy if exists "owner_update_consumer_bills" on public.consumer_bills;
drop policy if exists "owner_delete_consumer_bills" on public.consumer_bills;
drop policy if exists "owner_insert_consumer_bills" on public.consumer_bills;
drop policy if exists "owner_update_consumer_household" on public.consumer_household;
drop policy if exists "owner_delete_consumer_household" on public.consumer_household;
drop policy if exists "owner_update_consumer_notifications" on public.consumer_notifications;
drop policy if exists "owner_delete_consumer_notifications" on public.consumer_notifications;
drop policy if exists "owner_update_cart_items" on public.cart_items;
drop policy if exists "owner_delete_cart_items" on public.cart_items;
drop policy if exists "partner_update_partners" on public.partners;
drop policy if exists "partner_own_applications" on public.api_applications;

/* The row checks, recreated narrowly. Which columns may change is the
   column grant's business; these say whose row. */
drop policy if exists "owner_edit_subscriptions" on public.subscriptions;
create policy "owner_edit_subscriptions" on public.subscriptions for update to authenticated
  using (user_id = auth.uid() and public.current_persona() = 'consumer' and status = 'active')
  with check (user_id = auth.uid() and public.current_persona() = 'consumer' and status = 'active');

drop policy if exists "owner_edit_consumer_profile" on public.consumer_profile;
create policy "owner_edit_consumer_profile" on public.consumer_profile for update to authenticated
  using (user_id = auth.uid() and public.current_persona() = 'consumer')
  with check (user_id = auth.uid() and public.current_persona() = 'consumer');

drop policy if exists "owner_edit_consumer_household" on public.consumer_household;
create policy "owner_edit_consumer_household" on public.consumer_household for update to authenticated
  using (user_id = auth.uid() and public.current_persona() = 'consumer')
  with check (user_id = auth.uid() and public.current_persona() = 'consumer');

drop policy if exists "owner_remove_consumer_household" on public.consumer_household;
create policy "owner_remove_consumer_household" on public.consumer_household for delete to authenticated
  using (user_id = auth.uid() and public.current_persona() = 'consumer' and not coalesce(is_you, false));

drop policy if exists "owner_edit_consumer_notifications" on public.consumer_notifications;
create policy "owner_edit_consumer_notifications" on public.consumer_notifications for update to authenticated
  using (user_id = auth.uid() and public.current_persona() = 'consumer')
  with check (user_id = auth.uid() and public.current_persona() = 'consumer');

drop policy if exists "owner_remove_consumer_notifications" on public.consumer_notifications;
create policy "owner_remove_consumer_notifications" on public.consumer_notifications for delete to authenticated
  using (user_id = auth.uid() and public.current_persona() = 'consumer' and not coalesce(mandatory, false));

drop policy if exists "owner_edit_cart_items" on public.cart_items;
create policy "owner_edit_cart_items" on public.cart_items for update to authenticated
  using (user_id = auth.uid() and public.current_persona() = 'consumer')
  with check (user_id = auth.uid() and public.current_persona() = 'consumer');

drop policy if exists "owner_remove_cart_items" on public.cart_items;
create policy "owner_remove_cart_items" on public.cart_items for delete to authenticated
  using (user_id = auth.uid() and public.current_persona() = 'consumer');

drop policy if exists "partner_edit_own_partner" on public.partners;
create policy "partner_edit_own_partner" on public.partners for update to authenticated
  using (id = public.current_partner_id())
  with check (id = public.current_partner_id());

drop policy if exists "partner_read_own_applications" on public.api_applications;
create policy "partner_read_own_applications" on public.api_applications for select to authenticated
  using (partner_id = public.current_partner_id());

drop policy if exists "partner_register_own_applications" on public.api_applications;
create policy "partner_register_own_applications" on public.api_applications for insert to authenticated
  with check (partner_id = public.current_partner_id() and owner_kind = 'partner' and status = 'active'
              and suspended_at is null and suspended_why is null);

drop policy if exists "partner_edit_own_applications" on public.api_applications;
create policy "partner_edit_own_applications" on public.api_applications for update to authenticated
  using (partner_id = public.current_partner_id())
  with check (partner_id = public.current_partner_id());

/* ============================================= 3. the column grants === */

revoke insert, update, delete, truncate, references, trigger on table
  public.subscriptions, public.consumer_profile, public.consumer_bills, public.consumer_household,
  public.consumer_notifications, public.cart_items, public.partners, public.api_applications
  from anon;
revoke update, truncate, references, trigger on table
  public.subscriptions, public.consumer_profile, public.consumer_bills, public.consumer_household,
  public.consumer_notifications, public.cart_items, public.partners, public.api_applications
  from authenticated;
revoke delete on table public.subscriptions, public.consumer_bills, public.consumer_profile from authenticated;
revoke insert on table public.consumer_bills, public.consumer_profile from authenticated;

/* UPDATE on every column but the pinned ones, as the columns are today.
   Revoking UPDATE on a table takes its column grants with it, so a second
   run starts from the same place. */
do $$
<<cols>>
declare
  v_t    text;
  v_cols text;
  v_n    integer := 0;
begin
  foreach v_t in array array['subscriptions', 'consumer_profile', 'consumer_bills', 'consumer_household',
                             'consumer_notifications', 'cart_items', 'partners', 'api_applications'] loop
    if exists (select 1 from public.owner_pinned_columns p where p.table_name = v_t and p.column_name = '*') then
      continue;
    end if;
    select string_agg(quote_ident(c.column_name::text), ', ' order by c.ordinal_position) into v_cols
      from information_schema.columns c
     where c.table_schema = 'public' and c.table_name = v_t
       and not exists (select 1 from public.owner_pinned_columns p
                        where p.table_name = v_t and p.column_name = c.column_name::text);
    if v_cols is not null then
      execute format('grant update (%s) on table public.%I to authenticated', v_cols, v_t);
      v_n := v_n + 1;
    end if;
  end loop;
  raise notice 'SPEC 38 PART 4: column UPDATE granted on % tables.', v_n;
end cols $$;

/* ================================== 4. subscriptions, server-priced === */

/* BEFORE INSERT on subscriptions: a shopper's subscription is the order's.
   Named to fire first, so the currency and duplicate guards check the
   server's values. A definer path, a seed or the scheduler (no shopper
   signed in) is left as it is: only checkout inserts as a shopper. */
create or replace function public.checkout_subscription_terms()
returns trigger language plpgsql security definer set search_path = public as $$
<<cst>>
declare
  v_uid  uuid := auth.uid();
  v_o    record;
  v_line record;
  v_p    record;
  v_lines integer;
  v_have  integer;
  v_dup   record;
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'consumer' then
    return new;
  end if;
  select o.id, o.currency into v_o
    from public.orders o
   where o.order_ref = new.ref and o.user_id = v_uid
     and o.account_id is null and o.status = 'awaiting_payment'
   order by o.created_at desc nulls last
   limit 1
   for update;
  if v_o.id is null then
    raise exception using errcode = '42501',
      message = 'A subscription starts with the order it was bought in. Check out again.';
  end if;
  select i.price, i.bundle_selection_id into v_line
    from public.order_items i
   where i.order_id = v_o.id and i.product_id = new.product_id
   order by (i.bundle_selection_id is not distinct from new.bundle_selection_id) desc, i.id
   limit 1;
  if not found then
    raise exception using errcode = '42501',
      message = 'That subscription is not on its order. Check out again.';
  end if;
  /* One subscription per line of the product: a second one would renew a
     purchase nobody made. */
  select count(*)::integer into v_lines from public.order_items i
   where i.order_id = v_o.id and i.product_id = new.product_id;
  select count(*)::integer into v_have from public.subscriptions s
   where s.ref = new.ref and s.user_id = v_uid and s.product_id = new.product_id;
  if v_have >= v_lines then
    raise exception using errcode = '42501', message = 'That subscription is already on its order.';
  end if;
  select p.name, p.seller, p.model into v_p from public.products p where p.id = new.product_id;
  /* As guard_duplicate_subscription would at activation: refused now, while
     the shopper can still be told, not when the payment settles. */
  select s.ref, s.next_renewal into v_dup from public.subscriptions s
   where s.user_id = v_uid and s.product_id = new.product_id and s.status = 'active'
     and s.ref is distinct from new.ref
   limit 1;
  if v_dup.ref is not null then
    raise exception 'You already subscribe to % (%), which renews on %. Change that subscription rather than taking a second one.',
      coalesce(v_p.name, new.product_name), v_dup.ref, coalesce(v_dup.next_renewal::text, 'its next cycle');
  end if;
  if v_p.model is distinct from 'monthly' then
    raise exception using errcode = '22023', message = 'Only a monthly product is bought as a subscription.';
  end if;
  new.user_id := v_uid;
  new.product_name := coalesce(v_p.name, new.product_name, '');
  new.seller := v_p.seller;
  new.price := v_line.price;
  new.currency := v_o.currency;
  /* Pending until its order is paid: subscriptions_follow_their_order
     activates it when the order leaves awaiting_payment for a placed state,
     and removes it with an order that is deleted, expired or failed. */
  new.status := 'pending';
  new.auto_renew := true;
  new.started_at := now();
  new.next_renewal := (current_date + interval '1 month')::date;
  new.cycle := 'Monthly';
  new.ends_at := null;
  new.resumes_at := null;
  new.bundle_selection_id := v_line.bundle_selection_id;
  new.bundle_price_until := case when v_line.bundle_selection_id is not null
                                 then (current_date + interval '12 months')::date end;
  return new;
end cst $$;

revoke all on function public.checkout_subscription_terms() from public, anon, authenticated; -- internal: no client role

drop trigger if exists a_checkout_subscription_terms on public.subscriptions;
create trigger a_checkout_subscription_terms
  before insert on public.subscriptions
  for each row execute function public.checkout_subscription_terms();

/* The shopper's own subscription, locked. The same refusal for one that does
   not exist, so a caller learns nothing about anybody else's. */
create or replace function public.my_subscription_for_update(p_id uuid)
returns public.subscriptions language plpgsql security definer set search_path = public as $$
<<msu>>
declare
  v_s public.subscriptions%rowtype;
begin
  if auth.uid() is null or coalesce(public.current_persona(), '') <> 'consumer' then
    raise exception using errcode = '42501', message = 'Sign in as the shopper to change a subscription.';
  end if;
  select * into v_s from public.subscriptions s where s.id = p_id for update;
  if v_s.id is null or v_s.user_id is distinct from auth.uid() then
    raise exception using errcode = '42501', message = 'That subscription is not yours.';
  end if;
  return v_s;
end msu $$;

revoke all on function public.my_subscription_for_update(uuid) from public, anon, authenticated; -- internal: no client role

/* Cancelling keeps the access already paid for: it ends on the renewal
   date that will now not happen (today for a paused one). */
create or replace function public.cancel_my_subscription(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cms>>
declare
  v_s   public.subscriptions%rowtype;
  v_end date;
begin
  v_s := public.my_subscription_for_update(p_id);
  if v_s.status is distinct from 'active' and v_s.status is distinct from 'paused' then
    raise exception using errcode = '22023', message = 'This subscription is already cancelled.';
  end if;
  v_end := coalesce(v_s.next_renewal, current_date);
  update public.subscriptions s
     set status = 'cancelled', auto_renew = false, ends_at = v_end, next_renewal = null, resumes_at = null
   where s.id = v_s.id;
  return jsonb_build_object('id', v_s.id, 'status', 'cancelled', 'auto_renew', false, 'ends_at', v_end,
                            'next_renewal', null, 'resumes_at', null);
end cms $$;

revoke all on function public.cancel_my_subscription(uuid) from public, anon;
grant execute on function public.cancel_my_subscription(uuid) to authenticated;

/* A pause stops billing until a day within three months. */
create or replace function public.pause_my_subscription(p_id uuid, p_resumes date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<pms>>
declare
  v_s public.subscriptions%rowtype;
begin
  v_s := public.my_subscription_for_update(p_id);
  if v_s.status is distinct from 'active' then
    raise exception using errcode = '22023', message = 'Only an active subscription can be paused.';
  end if;
  if p_resumes is null or p_resumes <= current_date or p_resumes > (current_date + interval '3 months')::date then
    raise exception using errcode = '22023', message = 'Choose a day to resume after today and within three months.';
  end if;
  update public.subscriptions s
     set status = 'paused', auto_renew = false, resumes_at = p_resumes, next_renewal = null
   where s.id = v_s.id;
  return jsonb_build_object('id', v_s.id, 'status', 'paused', 'auto_renew', false, 'resumes_at', p_resumes,
                            'next_renewal', null);
end pms $$;

revoke all on function public.pause_my_subscription(uuid, date) from public, anon;
grant execute on function public.pause_my_subscription(uuid, date) to authenticated;

/* Resuming renews on the day the pause was to end, or today, never in the
   past (so nothing is charged for the paused months). */
create or replace function public.resume_my_subscription(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rms>>
declare
  v_s    public.subscriptions%rowtype;
  v_next date;
begin
  v_s := public.my_subscription_for_update(p_id);
  if v_s.status is distinct from 'paused' then
    raise exception using errcode = '22023', message = 'Only a paused subscription can be resumed.';
  end if;
  v_next := greatest(coalesce(v_s.resumes_at, current_date), current_date);
  update public.subscriptions s
     set status = 'active', auto_renew = true, next_renewal = v_next, resumes_at = null
   where s.id = v_s.id;
  return jsonb_build_object('id', v_s.id, 'status', 'active', 'auto_renew', true, 'next_renewal', v_next,
                            'resumes_at', null);
end rms $$;

revoke all on function public.resume_my_subscription(uuid) from public, anon;
grant execute on function public.resume_my_subscription(uuid) to authenticated;

/* Checkout's clean-up: the subscriptions written with orders that were never
   paid. Only while the shopper's own basket order with that reference is
   still awaiting payment (checkout removes the subscriptions first, then the
   orders), and never one that has been charged. A subscription with no order
   at all (the older seeded ones) is not checkout's to remove. */
create or replace function public.discard_unpaid_subscriptions(p_refs text[])
returns integer language plpgsql security definer set search_path = public as $$
<<dus>>
declare
  v_n integer;
begin
  if auth.uid() is null or coalesce(public.current_persona(), '') <> 'consumer' then
    raise exception using errcode = '42501', message = 'Sign in as the shopper to change a subscription.';
  end if;
  delete from public.subscriptions sb
   where sb.user_id = auth.uid()
     and sb.ref = any (coalesce(p_refs, '{}'::text[]))
     and sb.status = 'pending'
     and not exists (select 1 from public.subscription_charge sc where sc.subscription_id = sb.id)
     and exists (select 1 from public.orders o
                  where o.order_ref = sb.ref and o.user_id = auth.uid()
                    and o.account_id is null and o.status = 'awaiting_payment')
     and not exists (select 1 from public.orders o
                      where o.order_ref = sb.ref and o.status is distinct from 'awaiting_payment');
  get diagnostics v_n = row_count;
  return v_n;
end dus $$;

revoke all on function public.discard_unpaid_subscriptions(text[]) from public, anon;
grant execute on function public.discard_unpaid_subscriptions(text[]) to authenticated;

/* A checkout subscription follows its order. Paid (the order leaves
   awaiting_payment for anything but failed or cancelled, which only the
   settle core does): it becomes active and renews a month from the day it
   was paid for. Not paid (the order is deleted, by checkout's undo, the
   settle core's refusal, expire_stale_payments or the shopper; or it fails):
   it goes, if it was never charged. Only pending rows: a subscription that
   was already active is never touched. A pending row whose product the
   shopper meanwhile subscribed to on another order stays pending (the
   one-active index would refuse it), for the desk to see. */
create or replace function public.subscriptions_follow_their_order()
returns trigger language plpgsql security definer set search_path = public as $$
<<sfo>>
begin
  if tg_op = 'DELETE' then
    if old.status = 'awaiting_payment' and old.order_ref is not null and old.account_id is null then
      delete from public.subscriptions sb
       where sb.ref = old.order_ref and sb.user_id is not distinct from old.user_id and sb.status = 'pending'
         and not exists (select 1 from public.subscription_charge sc where sc.subscription_id = sb.id);
    end if;
    return old;
  end if;
  if old.status is distinct from 'awaiting_payment' or new.status is not distinct from old.status
     or new.order_ref is null or new.account_id is not null then
    return new;
  end if;
  if new.status in ('failed', 'cancelled') then
    delete from public.subscriptions sb
     where sb.ref = new.order_ref and sb.user_id is not distinct from new.user_id and sb.status = 'pending'
       and not exists (select 1 from public.subscription_charge sc where sc.subscription_id = sb.id);
    return new;
  end if;
  update public.subscriptions sb
     set status = 'active', started_at = now(), next_renewal = (current_date + interval '1 month')::date,
         bundle_price_until = case when sb.bundle_selection_id is not null
                                   then (current_date + interval '12 months')::date end
   where sb.ref = new.order_ref and sb.user_id is not distinct from new.user_id and sb.status = 'pending'
     and not exists (select 1 from public.subscriptions a
                      where a.user_id = sb.user_id and a.product_id = sb.product_id
                        and a.status = 'active' and a.id <> sb.id);
  return new;
end sfo $$;

revoke all on function public.subscriptions_follow_their_order() from public, anon, authenticated; -- internal: no client role

drop trigger if exists zz_subscriptions_follow_their_order on public.orders;
create trigger zz_subscriptions_follow_their_order
  after update of status or delete on public.orders
  for each row execute function public.subscriptions_follow_their_order();

/* A notice the marketplace must send cannot be switched off by the shopper:
   not off, and not with no channel. An invoker trigger: a definer path (the
   marketplace's own) is left alone. */
create or replace function public.guard_mandatory_notification()
returns trigger language plpgsql set search_path = public as $$
<<gmn>>
begin
  if current_user::text in ('authenticated', 'anon') and coalesce(old.mandatory, false)
     and (not coalesce(new.on_state, false) or coalesce(cardinality(new.channels), 0) = 0) then
    raise exception using errcode = '42501',
      message = 'This notice is one the marketplace has to send. It cannot be switched off.';
  end if;
  return new;
end gmn $$;

revoke all on function public.guard_mandatory_notification() from public, anon, authenticated; -- internal: no client role

drop trigger if exists guard_mandatory_notification on public.consumer_notifications;
create trigger guard_mandatory_notification
  before update of on_state, channels on public.consumer_notifications
  for each row execute function public.guard_mandatory_notification();

/* ============================================= 5. the profile ======== */

/* A date of birth the shopper types in is self-declared: only a KYC check
   may say more. An invoker trigger, so a definer path (KYC, an import) is
   left to say what it knows. */
create or replace function public.dob_source_from_client()
returns trigger language plpgsql set search_path = public as $$
<<dsc>>
begin
  if current_user::text in ('authenticated', 'anon') and new.dob is distinct from old.dob then
    new.dob_source := case when new.dob is null then null else 'self' end;
  end if;
  return new;
end dsc $$;

revoke all on function public.dob_source_from_client() from public, anon, authenticated; -- internal: no client role

drop trigger if exists zz_dob_source_from_client on public.consumer_profile;
create trigger zz_dob_source_from_client
  before update of dob on public.consumer_profile
  for each row execute function public.dob_source_from_client();

/* Moving market. One account is billed in one currency, so a shopper with
   subscriptions billing in money the new market does not take, or a bill
   still open, settles those first. The currency stays when the new market
   takes it, else it is the market's own; the tax regime is the market's. */
create or replace function public.change_my_market(p_market text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cmm>>
declare
  v_uid  uuid := auth.uid();
  v_prof record;
  v_m    record;
  v_cur  text;
  v_subs integer;
  v_subcur text;
  v_bills integer;
  v_was  text;
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'consumer' then
    raise exception using errcode = '42501', message = 'Sign in as the shopper to change your market.';
  end if;
  select cp.id, cp.market, cp.currency into v_prof
    from public.consumer_profile cp where cp.user_id = v_uid
   order by cp.id limit 1 for update;
  if v_prof.id is null then
    raise exception using errcode = '42501', message = 'There is no shopper profile for this sign-in.';
  end if;
  select m.code, m.name, m.currency, m.tax_rate, m.tax_label into v_m
    from public.markets m where m.code = upper(btrim(coalesce(p_market, '')));
  if v_m.code is null then
    raise exception using errcode = '22023', message = 'The marketplace does not trade in that market.';
  end if;
  if v_m.code = v_prof.market then
    return jsonb_build_object('market', v_m.code, 'currency', v_prof.currency, 'changed', false,
                              'tax_rate', v_m.tax_rate, 'tax_label', v_m.tax_label);
  end if;

  if exists (select 1 from public.market_currencies mc
              where mc.market_code = v_m.code and mc.currency = v_prof.currency) then
    v_cur := v_prof.currency;
  else
    select mc.currency into v_cur from public.market_currencies mc
     where mc.market_code = v_m.code
     order by mc.is_default desc, mc.sort_order, mc.currency
     limit 1;
    v_cur := coalesce(v_cur, v_m.currency);
  end if;

  /* A checkout still waiting for its payment would activate a subscription
     in the old money after the move (re-review N4). */
  select count(*)::integer, string_agg(distinct s.currency, ', ') into v_subs, v_subcur
    from public.subscriptions s
   where s.user_id = v_uid and s.status = 'pending' and s.currency is distinct from v_cur;
  if v_subs > 0 then
    raise exception using errcode = '22023',
      message = format('You have %s %s waiting for payment in %s, and in %s you would be billed in %s. Let that payment finish, or the unpaid order expire, before you move: one account is billed in one currency.',
                       v_subs, case when v_subs = 1 then 'subscription' else 'subscriptions' end, v_subcur,
                       v_m.name, v_cur);
  end if;
  select count(*)::integer, string_agg(distinct s.currency, ', ') into v_subs, v_subcur
    from public.subscriptions s
   where s.user_id = v_uid and s.status in ('active', 'paused') and s.currency is distinct from v_cur;
  if v_subs > 0 then
    raise exception using errcode = '22023',
      message = format('You have %s %s billed in %s, and in %s you would be billed in %s. Cancel %s, or let %s end, before you move: one account is billed in one currency.',
                       v_subs, case when v_subs = 1 then 'subscription' else 'subscriptions' end, v_subcur,
                       v_m.name, v_cur,
                       case when v_subs = 1 then 'it' else 'them' end, case when v_subs = 1 then 'it' else 'them' end);
  end if;
  select count(*)::integer into v_bills from public.consumer_bills b
   where b.user_id = v_uid and b.status is distinct from 'paid';
  if v_bills > 0 then
    raise exception using errcode = '22023',
      message = format('Pay your open %s first: %s raised in the market you are in now.',
                       case when v_bills = 1 then 'bill' else 'bills' end,
                       case when v_bills = 1 then 'it was' else 'they were' end);
  end if;

  v_was := v_prof.market;
  update public.consumer_profile cp set market = v_m.code, currency = v_cur where cp.id = v_prof.id;

  insert into public.consumer_audit_log (id, when_date, action, label, category, severity, detail, user_id)
  values ('AUD-CU-MKT-' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS') || '-' || substr(md5(random()::text), 1, 6),
          to_char(now(), 'DD Mon YYYY HH24:MI'), 'profile.market', 'Market changed', 'Account', 'warning',
          format('%s to %s, billed in %s', coalesce(v_was, 'none'), v_m.code, v_cur), v_uid);

  return jsonb_build_object('market', v_m.code, 'currency', v_cur, 'changed', true, 'was', v_was,
                            'tax_rate', v_m.tax_rate, 'tax_label', v_m.tax_label);
end cmm $$;

revoke all on function public.change_my_market(text) from public, anon;
grant execute on function public.change_my_market(text) to authenticated;

/* Closing the account: 30 days' notice (CLOSURE_NOTICE_DAYS in
   src/lib/privacy.ts), worked out here. A second request answers the first. */
create or replace function public.request_account_closure(p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rac>>
declare
  v_uid  uuid := auth.uid();
  v_prof record;
  v_why  text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'consumer' then
    raise exception using errcode = '42501', message = 'Sign in as the shopper to close your account.';
  end if;
  if v_why is null or length(v_why) > 200 then
    raise exception using errcode = '22023', message = 'Say why the account is closing, in a few words.';
  end if;
  select cp.id, cp.closure_requested_at, cp.closure_effective into v_prof
    from public.consumer_profile cp where cp.user_id = v_uid
   order by cp.id limit 1 for update;
  if v_prof.id is null then
    raise exception using errcode = '42501', message = 'There is no shopper profile for this sign-in.';
  end if;
  if v_prof.closure_effective is not null then
    return jsonb_build_object('requested', v_prof.closure_requested_at, 'effective', v_prof.closure_effective,
                              'already', true);
  end if;
  update public.consumer_profile cp
     set closure_requested_at = current_date, closure_effective = current_date + 30, closure_reason = v_why
   where cp.id = v_prof.id;
  return jsonb_build_object('requested', current_date, 'effective', current_date + 30, 'already', false);
end rac $$;

revoke all on function public.request_account_closure(text) from public, anon;
grant execute on function public.request_account_closure(text) to authenticated;

create or replace function public.cancel_account_closure()
returns jsonb language plpgsql security definer set search_path = public as $$
<<cac>>
declare
  v_uid  uuid := auth.uid();
  v_prof record;
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'consumer' then
    raise exception using errcode = '42501', message = 'Sign in as the shopper to keep your account open.';
  end if;
  select cp.id, cp.closure_effective into v_prof
    from public.consumer_profile cp where cp.user_id = v_uid
   order by cp.id limit 1 for update;
  if v_prof.id is null then
    raise exception using errcode = '42501', message = 'There is no shopper profile for this sign-in.';
  end if;
  if v_prof.closure_effective is not null and v_prof.closure_effective <= current_date then
    raise exception using errcode = '22023',
      message = format('The account closed on %s, so the closure cannot be withdrawn.', v_prof.closure_effective);
  end if;
  update public.consumer_profile cp
     set closure_requested_at = null, closure_effective = null, closure_reason = null
   where cp.id = v_prof.id;
  return jsonb_build_object('cancelled', v_prof.closure_effective is not null);
end cac $$;

revoke all on function public.cancel_account_closure() from public, anon;
grant execute on function public.cancel_account_closure() to authenticated;

/* ================================================= 6. partners ======= */

/* Belt and braces for the column grant: a path that runs as the table's
   owner (a definer function a seller calls) still may not change what the
   marketplace decides. The one change a seller's own path makes is the
   first plan, the one the seller has accepted (accept_category_plan). The
   operator, the scheduler and the service role are not refused here: their
   writes come through set_partner_status, the operator's grants and the
   jobs. */
create or replace function public.guard_partner_commercials()
returns trigger language plpgsql security definer set search_path = public as $$
<<gpc>>
begin
  if auth.uid() is null or coalesce(public.current_persona(), '') = 'operator' then
    return new;
  end if;
  if new.plan_id is distinct from old.plan_id
     and not (old.plan_id is null and new.plan_id is not null
              and exists (select 1 from public.partner_category_plans q
                           where q.partner_id = new.id and q.plan_id = new.plan_id and q.state = 'accepted')) then
    raise exception using errcode = '42501', message = 'A seller''s commission plan is agreed with the marketplace, not set here.';
  end if;
  if new.tier is distinct from old.tier or new.tier_id is distinct from old.tier_id
     or new.status is distinct from old.status or new.rating is distinct from old.rating
     or new.market is distinct from old.market
     or new.requirement_version_id is distinct from old.requirement_version_id
     or new.id is distinct from old.id then
    raise exception using errcode = '42501',
      message = 'A seller''s tier, status, rating and market are the marketplace''s to change.';
  end if;
  return new;
end gpc $$;

revoke all on function public.guard_partner_commercials() from public, anon, authenticated; -- internal: no client role

drop trigger if exists guard_partner_commercials on public.partners;
create trigger guard_partner_commercials
  before update on public.partners
  for each row execute function public.guard_partner_commercials();

/* The lifecycle's moves (src/lib/partnerLifecycle.ts TRANSITIONS), held on
   the server: going live needs every onboarding gate cleared. */
create or replace function public.set_partner_status(p_partner text, p_status text, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sps>>
declare
  v_p        record;
  v_to       text := lower(btrim(coalesce(p_status, '')));
  v_gates    integer;
  v_open     integer;
  v_allowed  boolean;
begin
  perform public.require_capability('onboarding', 'full');
  if coalesce(btrim(p_reason), '') = '' then
    raise exception using errcode = '22023',
      message = 'A reason is required. A status change nobody stated a ground for is one the seller cannot answer.';
  end if;
  select pt.id, pt.status into v_p from public.partners pt where pt.id = p_partner for update;
  if v_p.id is null then
    raise exception using errcode = '22023', message = format('There is no partner %s.', coalesce(p_partner, '(none)'));
  end if;
  if v_to = v_p.status then
    return jsonb_build_object('partner', v_p.id, 'from', v_p.status, 'to', v_to, 'changed', false);
  end if;
  v_allowed := (v_p.status, v_to) in (
    ('onboarding', 'review'), ('onboarding', 'live'), ('onboarding', 'rejected'),
    ('review', 'onboarding'), ('review', 'live'), ('review', 'rejected'),
    ('live', 'suspended'), ('suspended', 'live'), ('rejected', 'onboarding'));
  if not coalesce(v_allowed, false) then
    raise exception using errcode = '22023',
      message = format('A partner cannot go from %s to %s.', coalesce(v_p.status, 'no status'), v_to);
  end if;
  if v_to = 'live' and v_p.status in ('onboarding', 'review') then
    select count(*)::integer, count(*) filter (where g.status is distinct from 'cleared')::integer
      into v_gates, v_open
      from public.onboarding_gates g where g.partner_id = v_p.id;
    if v_gates = 0 then
      raise exception using errcode = '22023',
        message = 'This partner has no onboarding record, so there is nothing to say the gates were cleared.';
    end if;
    if v_open > 0 then
      raise exception using errcode = '22023',
        message = format('%s of %s gates are not cleared.', v_open, v_gates);
    end if;
  end if;
  update public.partners pt set status = v_to where pt.id = v_p.id;
  return jsonb_build_object('partner', v_p.id, 'from', v_p.status, 'to', v_to, 'changed', true);
end sps $$;

revoke all on function public.set_partner_status(text, text, text) from public, anon;
grant execute on function public.set_partner_status(text, text, text) to authenticated;

/* A seller may not decide its own onboarding (review I2): the seller's
   policy on onboarding_gates is FOR ALL, and set_partner_status counts the
   cleared gates. Clearing, reviewing, re-assigning or removing a gate, or
   writing one already cleared, needs onboarding at full; the scheduler, the
   service role and a signed-out applicant (no uid) are not refused, and
   open_partner_journey writes only current and pending gates. */
create or replace function public.guard_onboarding_gate_decision()
returns trigger language plpgsql security definer set search_path = public as $$
<<gog>>
begin
  if auth.uid() is null or public.has_capability('onboarding', 'full') then
    return coalesce(new, old);
  end if;
  if tg_op = 'DELETE' then
    raise exception using errcode = '42501', message = 'Only the marketplace''s onboarding desk removes an onboarding gate.';
  end if;
  if tg_op = 'INSERT' then
    if new.status = 'cleared' or new.reviewed_by is not null or new.reviewed_at is not null then
      raise exception using errcode = '42501', message = 'A gate is cleared by the marketplace''s onboarding desk, not by the seller.';
    end if;
    return new;
  end if;
  if new.status is distinct from old.status or new.reviewed_by is distinct from old.reviewed_by
     or new.reviewed_at is distinct from old.reviewed_at or new.partner_id is distinct from old.partner_id
     or new.gate_order is distinct from old.gate_order or new.dual_control is distinct from old.dual_control
     or new.waivable is distinct from old.waivable or new.owner is distinct from old.owner then
    raise exception using errcode = '42501', message = 'A gate is cleared by the marketplace''s onboarding desk, not by the seller.';
  end if;
  return new;
end gog $$;

revoke all on function public.guard_onboarding_gate_decision() from public, anon, authenticated; -- internal: no client role

drop trigger if exists a_guard_onboarding_gate_decision on public.onboarding_gates;
create trigger a_guard_onboarding_gate_decision
  before insert or update or delete on public.onboarding_gates
  for each row execute function public.guard_onboarding_gate_decision();

/* ========================================== 7. API applications ====== */

create or replace function public.set_application_status(p_id text, p_status text, p_why text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sas>>
declare
  v_a   record;
  v_to  text := lower(btrim(coalesce(p_status, '')));
  v_why text := nullif(btrim(coalesce(p_why, '')), '');
  v_at  timestamptz;
begin
  perform public.require_capability('developer_portal', 'full');
  if v_to not in ('active', 'suspended') then
    raise exception using errcode = '22023', message = 'An application is active or suspended.';
  end if;
  if v_to = 'suspended' and v_why is null then
    raise exception using errcode = '22023', message = 'Say why the application is suspended. The seller is shown it.';
  end if;
  select a.id, a.status, a.suspended_at into v_a from public.api_applications a where a.id = p_id for update;
  if v_a.id is null then
    raise exception using errcode = '22023', message = format('There is no application %s.', coalesce(p_id, '(none)'));
  end if;
  v_at := case when v_to = 'suspended' then
              case when v_a.status = 'suspended' then coalesce(v_a.suspended_at, now()) else now() end end;
  update public.api_applications a
     set status = v_to, suspended_at = v_at, suspended_why = case when v_to = 'suspended' then v_why end
   where a.id = v_a.id;
  return jsonb_build_object('id', v_a.id, 'from', v_a.status, 'status', v_to, 'suspended_at', v_at);
end sas $$;

revoke all on function public.set_application_status(text, text, text) from public, anon;
grant execute on function public.set_application_status(text, text, text) to authenticated;

/* ======================================================= 8. self-check === */

do $$
<<chk>>
declare
  v_client   text[] := array[
    'public.cancel_my_subscription(uuid)',
    'public.pause_my_subscription(uuid,date)',
    'public.resume_my_subscription(uuid)',
    'public.discard_unpaid_subscriptions(text[])',
    'public.change_my_market(text)',
    'public.request_account_closure(text)',
    'public.cancel_account_closure()',
    'public.set_partner_status(text,text,text)',
    'public.set_application_status(text,text,text)'];
  v_internal text[] := array[
    'public.checkout_subscription_terms()',
    'public.my_subscription_for_update(uuid)',
    'public.dob_source_from_client()',
    'public.guard_partner_commercials()',
    'public.subscriptions_follow_their_order()',
    'public.guard_mandatory_notification()',
    'public.guard_onboarding_gate_decision()'];
  v_anon_calls text[] := array[
    'select public.cancel_my_subscription(gen_random_uuid())',
    'select public.pause_my_subscription(gen_random_uuid(), current_date + 7)',
    'select public.resume_my_subscription(gen_random_uuid())',
    'select public.discard_unpaid_subscriptions(array[''ORD-ZZ999''])',
    'select public.change_my_market(''KE'')',
    'select public.request_account_closure(''ZZ999'')',
    'select public.cancel_account_closure()',
    'select public.set_partner_status(''PTR-ZZ999'', ''live'', ''ZZ999'')',
    'select public.set_application_status(''APP-ZZ999'', ''active'', null)'];
  v_tables   text[] := array['subscriptions', 'consumer_profile', 'consumer_bills', 'consumer_household',
                             'consumer_notifications', 'cart_items', 'partners', 'api_applications'];
  v_open     text[] := array[
    'subscriptions.auto_renew', 'consumer_profile.name', 'consumer_profile.city',
    'consumer_profile.preferred_language', 'consumer_profile.time_zone', 'consumer_profile.dob',
    'consumer_household.cap', 'consumer_household.role_name', 'consumer_notifications.channels',
    'cart_items.quantity', 'cart_items.saved', 'partners.name', 'partners.contact',
    'api_applications.name', 'api_applications.description', 'api_applications.contact_name',
    'api_applications.contact_email'];
  v_sig      text;
  v_call     text;
  v_t        text;
  v_c        text;
  v_bad      text[] := '{}';
  v_drift    text[] := '{}';
  v_skipped  integer := 0;
  v_n        integer;
  v_who      uuid;
  v_other    uuid;
  v_op       uuid;
  v_pt_user  uuid;
  v_pt       text;
  v_pt_other text;
  v_sub      uuid;
  v_sub2     uuid;
  v_res      jsonb;
  v_state    text;
  v_price    numeric;
  v_cur      text;
  v_mkt      text;
  v_prod     text;
  v_line_price numeric;
  v_oid      uuid := gen_random_uuid();
  v_ref      text := 'ORD-ZZ999-P4';
  v_src      text;
  v_app      text;
  v_live     text;
  v_ok       boolean;
  v_land     text;
  v_oid2     uuid := gen_random_uuid();
  v_ref2     text := 'ORD-ZZ999-P4B';
  v_gate     text;
begin
  /* ---- 1. grants: this migration's own functions ---- */
  foreach v_sig in array v_client || v_internal loop
    if to_regprocedure(v_sig) is null then
      raise exception 'SPEC 38 PART 4 SELF-CHECK: % is missing', v_sig;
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
  foreach v_sig in array v_internal loop
    if has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': authenticated can execute it');
    end if;
  end loop;
  if has_table_privilege('authenticated', 'public.owner_pinned_columns', 'select')
     or has_table_privilege('anon', 'public.owner_pinned_columns', 'select')
     or not exists (select 1 from pg_class c where c.oid = 'public.owner_pinned_columns'::regclass and c.relrowsecurity) then
    v_bad := v_bad || 'owner_pinned_columns is readable by a client role, or has no RLS'::text;
  end if;

  /* ---- 2. policies ---- */
  select count(*)::integer into v_n from pg_policy pol
    join pg_class c on c.oid = pol.polrelid
    join pg_namespace ns on ns.oid = c.relnamespace and ns.nspname = 'public'
   where (c.relname = any (v_tables) and (pol.polname like 'owner\_update\_%' or pol.polname like 'owner\_delete\_%'))
      or (c.relname = 'consumer_bills' and pol.polname = 'owner_insert_consumer_bills')
      or (c.relname = 'consumer_profile' and pol.polname = 'owner_insert_consumer_profile')
      or (c.relname = 'partners' and pol.polname = 'partner_update_partners')
      or (c.relname = 'api_applications' and pol.polname = 'partner_own_applications');
  if v_n > 0 then
    v_bad := v_bad || (v_n || ' of the dropped owner policies are still there');
  end if;
  select count(*)::integer into v_n from pg_policy pol
    join pg_class c on c.oid = pol.polrelid
    join pg_namespace ns on ns.oid = c.relnamespace and ns.nspname = 'public'
   where (c.relname, pol.polname) in (
     ('subscriptions', 'owner_edit_subscriptions'), ('consumer_profile', 'owner_edit_consumer_profile'),
     ('consumer_household', 'owner_edit_consumer_household'), ('consumer_household', 'owner_remove_consumer_household'),
     ('consumer_notifications', 'owner_edit_consumer_notifications'),
     ('consumer_notifications', 'owner_remove_consumer_notifications'),
     ('cart_items', 'owner_edit_cart_items'), ('cart_items', 'owner_remove_cart_items'),
     ('partners', 'partner_edit_own_partner'), ('api_applications', 'partner_read_own_applications'),
     ('api_applications', 'partner_register_own_applications'), ('api_applications', 'partner_edit_own_applications'));
  if v_n <> 12 then
    v_bad := v_bad || (format('%s of the 12 narrow policies exist', v_n));
  end if;
  select count(*)::integer into v_n from pg_policy pol
    join pg_class c on c.oid = pol.polrelid
    join pg_namespace ns on ns.oid = c.relnamespace and ns.nspname = 'public'
   where c.relname in ('subscriptions', 'consumer_bills', 'consumer_profile') and pol.polcmd = 'd'
     and pol.polname not like 'operator%';
  if v_n > 0 then
    v_bad := v_bad || (v_n || ' delete policies remain on subscriptions, bills or the profile');
  end if;

  /* ---- 3. column grants ---- */
  foreach v_t in array v_tables loop
    if has_table_privilege('authenticated', 'public.' || v_t, 'update')
       or has_table_privilege('anon', 'public.' || v_t, 'update')
       or has_table_privilege('anon', 'public.' || v_t, 'insert')
       or has_table_privilege('anon', 'public.' || v_t, 'delete')
       or has_table_privilege('authenticated', 'public.' || v_t, 'truncate')
       or has_table_privilege('anon', 'public.' || v_t, 'truncate') then
      v_bad := v_bad || (v_t || ': a client role keeps a table-wide write');
    end if;
    for v_c in select c.column_name::text from information_schema.columns c
                where c.table_schema = 'public' and c.table_name = v_t loop
      if has_column_privilege('anon', 'public.' || v_t, v_c, 'update') then
        v_bad := v_bad || (v_t || '.' || v_c || ': anon can update it');
      end if;
      if exists (select 1 from public.owner_pinned_columns p
                  where p.table_name = v_t and (p.column_name = v_c or p.column_name = '*')) then
        if has_column_privilege('authenticated', 'public.' || v_t, v_c, 'update') then
          v_bad := v_bad || (v_t || '.' || v_c || ': pinned, and authenticated can update it');
        end if;
      elsif not has_column_privilege('authenticated', 'public.' || v_t, v_c, 'update') then
        v_bad := v_bad || (v_t || '.' || v_c || ': self-service, and authenticated cannot update it');
      elsif not ((v_t || '.' || v_c) = any (v_open)) then
        v_drift := v_drift || (v_t || '.' || v_c);
      end if;
    end loop;
  end loop;
  foreach v_c in array v_open loop
    if not has_column_privilege('authenticated', 'public.' || split_part(v_c, '.', 1), split_part(v_c, '.', 2), 'update') then
      v_bad := v_bad || (v_c || ': a self-service column is no longer updatable');
    end if;
  end loop;
  foreach v_t in array array['public.subscriptions', 'public.consumer_bills', 'public.consumer_profile'] loop
    if has_table_privilege('authenticated', v_t, 'delete') then
      v_bad := v_bad || (v_t || ': authenticated can still delete');
    end if;
  end loop;
  if has_table_privilege('authenticated', 'public.consumer_bills', 'insert')
     or has_table_privilege('authenticated', 'public.consumer_profile', 'insert') then
    v_bad := v_bad || 'authenticated can still insert a bill or a profile'::text;
  end if;
  if not has_table_privilege('authenticated', 'public.subscriptions', 'insert')
     or not has_table_privilege('authenticated', 'public.cart_items', 'delete') then
    v_bad := v_bad || 'checkout can no longer insert a subscription, or a shopper empty the basket'::text;
  end if;
  if array_length(v_drift, 1) is not null then
    raise notice 'SPEC 38 PART 4 SELF-CHECK: self-service columns beyond the expected list (granted, as designed): %', array_to_string(v_drift, ', ');
  end if;
  if array_length(v_bad, 1) is not null then
    raise exception 'SPEC 38 PART 4 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 4. anon runs none of them ---- */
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
    raise exception 'SPEC 38 PART 4 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 5. the behaviour, on live data, rolled back ---- */
  begin
    select s.user_id, s.id into v_who, v_sub
      from public.subscriptions s join public.profiles pr on pr.id = s.user_id
     where s.status = 'active' and pr.persona = 'consumer'
     order by s.user_id, s.id limit 1;
    select pr.id into v_other from public.profiles pr
     where pr.persona = 'consumer' and pr.id is distinct from v_who order by pr.id limit 1;
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    select pr.id, pr.partner_id into v_pt_user, v_pt from public.profiles pr
     where pr.persona = 'partner' and pr.partner_id is not null order by pr.id limit 1;
    select pt.id into v_pt_other from public.partners pt where pt.id is distinct from v_pt order by pt.id limit 1;

    if v_who is null or v_other is null then
      raise notice 'SPEC 38 PART 4 SELF-CHECK: no live shopper with an active subscription (and a second shopper), so the shopper cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);

      /* a pinned column is refused, a self-service one is not */
      begin
        set local role authenticated;
        update public.subscriptions s set price = 1 where s.id = v_sub;
        reset role;
        v_bad := v_bad || 'the owner changed subscriptions.price directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        update public.subscriptions s set status = 'cancelled' where s.id = v_sub;
        reset role;
        v_bad := v_bad || 'the owner changed subscriptions.status directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      set local role authenticated;
      update public.subscriptions s set auto_renew = not s.auto_renew where s.id = v_sub;
      get diagnostics v_n = row_count;
      reset role;
      if v_n <> 1 then
        v_bad := v_bad || 'the owner could not switch auto-renew on an active subscription'::text;
      end if;
      begin
        set local role authenticated;
        delete from public.subscriptions s where s.id = v_sub;
        reset role;
        v_bad := v_bad || 'the owner deleted a subscription directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        update public.consumer_profile cp set market = 'ZZ' where cp.user_id = v_who;
        reset role;
        v_bad := v_bad || 'the owner changed consumer_profile.market directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        update public.consumer_profile cp set identity_source = 'telco-sso', verified_by = 'ZZ999' where cp.user_id = v_who;
        reset role;
        v_bad := v_bad || 'the owner changed the KYC provenance directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        update public.consumer_profile cp set mfa_enabled = true where cp.user_id = v_who;
        reset role;
        v_bad := v_bad || 'the owner changed consumer_profile.mfa_enabled directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      set local role authenticated;
      update public.consumer_profile cp set city = 'ZZ999 City' where cp.user_id = v_who;
      get diagnostics v_n = row_count;
      reset role;
      if v_n < 1 then
        raise notice 'SPEC 38 PART 4 SELF-CHECK: the shopper has no profile row, so the self-service profile case was skipped.';
        v_skipped := v_skipped + 1;
      else
        /* Two dates, so at least one write changes it, whatever it was. */
        update public.consumer_profile cp set dob_source = 'kyc' where cp.user_id = v_who;
        set local role authenticated;
        update public.consumer_profile cp set dob = date '1990-01-01' where cp.user_id = v_who;
        update public.consumer_profile cp set dob = date '1990-01-02' where cp.user_id = v_who;
        reset role;
        select cp.dob_source into v_src from public.consumer_profile cp where cp.user_id = v_who order by cp.id limit 1;
        if v_src is distinct from 'self' then
          v_bad := v_bad || format('a date of birth the shopper typed in is marked %s, not self', coalesce(v_src, 'null'));
        end if;
      end if;
      begin
        set local role authenticated;
        update public.consumer_bills b set status = 'paid' where b.user_id = v_who;
        reset role;
        v_bad := v_bad || 'the owner marked a bill paid directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        delete from public.consumer_bills b where b.user_id = v_who;
        reset role;
        v_bad := v_bad || 'the owner deleted a bill directly'::text;
      exception when insufficient_privilege then reset role;
      end;

      /* another tenant: someone else's subscription */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_other, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      begin
        set local role authenticated;
        v_res := public.cancel_my_subscription(v_sub);
        reset role;
        v_bad := v_bad || 'a shopper cancelled another shopper''s subscription'::text;
      exception when insufficient_privilege then reset role;
      end;
      set local role authenticated;
      update public.subscriptions s set auto_renew = not s.auto_renew where s.id = v_sub;
      get diagnostics v_n = row_count;
      reset role;
      if v_n <> 0 then
        v_bad := v_bad || 'a shopper switched auto-renew on another shopper''s subscription'::text;
      end if;

      /* a wrong persona */
      if v_op is not null then
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_op, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        begin
          set local role authenticated;
          v_res := public.cancel_my_subscription(v_sub);
          reset role;
          v_bad := v_bad || 'an operator cancelled a shopper''s subscription through the shopper''s function'::text;
        exception when insufficient_privilege then reset role;
        end;
        begin
          set local role authenticated;
          v_res := public.change_my_market('KE');
          reset role;
          v_bad := v_bad || 'an operator changed a market through the shopper''s function'::text;
        exception when insufficient_privilege then reset role;
        end;
      end if;

      /* the owner: pause, resume, cancel */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      begin
        set local role authenticated;
        v_res := public.pause_my_subscription(v_sub, current_date - 1);
        reset role;
        v_bad := v_bad || 'a pause resumed in the past'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;
      set local role authenticated;
      v_res := public.pause_my_subscription(v_sub, current_date + 14);
      reset role;
      select s.status into v_state from public.subscriptions s where s.id = v_sub;
      if v_state is distinct from 'paused' or v_res ->> 'status' is distinct from 'paused' then
        v_bad := v_bad || format('a pause left the subscription %s', v_state);
      end if;
      set local role authenticated;
      v_res := public.resume_my_subscription(v_sub);
      reset role;
      select s.status into v_state from public.subscriptions s where s.id = v_sub;
      if v_state is distinct from 'active' or (v_res ->> 'next_renewal')::date is distinct from current_date + 14 then
        v_bad := v_bad || format('a resume left the subscription %s, renewing %s', v_state, v_res ->> 'next_renewal');
      end if;
      set local role authenticated;
      v_res := public.cancel_my_subscription(v_sub);
      reset role;
      select s.status into v_state from public.subscriptions s where s.id = v_sub;
      if v_state is distinct from 'cancelled' or v_res ->> 'ends_at' is null then
        v_bad := v_bad || format('a cancel left the subscription %s', v_state);
      end if;
      begin
        set local role authenticated;
        v_res := public.resume_my_subscription(v_sub);
        reset role;
        v_bad := v_bad || 'a cancelled subscription was resumed'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;

      /* the market: an unknown one is refused, the same one changes nothing */
      begin
        set local role authenticated;
        v_res := public.change_my_market('ZZ');
        reset role;
        v_bad := v_bad || 'change_my_market took a market that does not exist'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;
      select cp.market, cp.currency into v_mkt, v_cur from public.consumer_profile cp
       where cp.user_id = v_who order by cp.id limit 1;
      if v_mkt is not null then
        set local role authenticated;
        v_res := public.change_my_market(v_mkt);
        reset role;
        if (v_res ->> 'changed')::boolean is distinct from false or v_res ->> 'currency' is distinct from v_cur then
          v_bad := v_bad || 'moving to the market the shopper is in changed something'::text;
        end if;
        /* Another market: refused while a subscription bills in a currency
           other than the one the move lands on, or a bill is open; else
           moved, in a currency it takes. The landing currency is worked out
           as change_my_market does. */
        select m.code into v_live from public.markets m where m.code is distinct from v_mkt order by m.code limit 1;
        if v_live is not null then
          if exists (select 1 from public.market_currencies mc where mc.market_code = v_live and mc.currency = v_cur) then
            v_land := v_cur;
          else
            select mc.currency into v_land from public.market_currencies mc
             where mc.market_code = v_live order by mc.is_default desc, mc.sort_order, mc.currency limit 1;
            if v_land is null then
              select m.currency into v_land from public.markets m where m.code = v_live;
            end if;
          end if;
          select count(*)::integer into v_n from public.subscriptions s
           where s.user_id = v_who and s.status in ('active', 'paused', 'pending') and s.currency is distinct from v_land;
          select v_n + count(*)::integer into v_n from public.consumer_bills b
           where b.user_id = v_who and b.status is distinct from 'paid';
          v_ok := true;
          begin
            set local role authenticated;
            v_res := public.change_my_market(v_live);
            reset role;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then
              reset role;
              v_ok := false;
              if v_n = 0 then
                v_bad := v_bad || format('a move to %s with nothing in the way was refused: %s', v_live, sqlerrm);
              end if;
          end;
          if v_ok and v_n > 0 then
            v_bad := v_bad || format('a move to %s went ahead with %s subscriptions or bills in the way', v_live, v_n);
          end if;
          select cp.market, cp.currency into v_mkt, v_cur from public.consumer_profile cp
           where cp.user_id = v_who order by cp.id limit 1;
          if v_ok and (v_mkt is distinct from v_live
             or not exists (select 1 from public.market_currencies mc where mc.market_code = v_live and mc.currency = v_cur)) then
            v_bad := v_bad || format('a move to %s left the shopper in %s, billed in %s', v_live, v_mkt, v_cur);
          end if;
        end if;
      end if;

      /* checkout: a subscription is priced from its order */
      select p.id, public.basket_line_price(p.id, v_cur) into v_prod, v_line_price
        from public.products p
       where p.model = 'monthly' and public.basket_line_price(p.id, v_cur) is not null
         and not exists (select 1 from public.subscriptions s
                          where s.user_id = v_who and s.product_id = p.id and s.status = 'active')
       order by p.id limit 1;
      v_ok := false;
      if v_prod is not null and v_mkt is not null then
        begin
          perform set_config('request.jwt.claims', null, true);
          insert into public.orders (id, order_ref, status, user_id, account_id, currency, market, tax_rate,
                                     total, subtotal, tax, discount)
          values (v_oid, v_ref, 'awaiting_payment', v_who, null, v_cur, v_mkt, 0, 0, 0, 0, 0);
          insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id)
          values (gen_random_uuid(), v_oid, v_prod, 'ZZ999 self-check line', v_line_price, 1, 'instant', 'placed', v_who);
          v_ok := true;
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
          when others then
            raise notice 'SPEC 38 PART 4 SELF-CHECK: a basket order could not be written on live data (%), so the checkout pricing case was skipped.', sqlerrm;
            v_skipped := v_skipped + 1;
        end;
      else
        raise notice 'SPEC 38 PART 4 SELF-CHECK: no monthly product priced in the shopper''s currency, so the checkout pricing case was skipped.';
        v_skipped := v_skipped + 1;
      end if;
      if v_ok then
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        select i.price into v_line_price from public.order_items i where i.order_id = v_oid limit 1;
        set local role authenticated;
        insert into public.subscriptions (product_id, product_name, status, auto_renew, next_renewal, price, currency, ref, cycle)
        values (v_prod, 'ZZ999 free', 'active', true, current_date + 400, 0.01, v_cur, v_ref, 'Monthly')
        returning id, price, currency into v_sub2, v_price, v_state;
        reset role;
        select s.status into v_src from public.subscriptions s where s.id = v_sub2;
        if v_src is distinct from 'pending' then
          v_bad := v_bad || format('checkout''s subscription is %s before its order is paid, not pending', v_src);
        end if;
        /* A move while it waits for payment, to a market billing in other money. */
        v_land := null;
        select m.code into v_live from public.markets m
         where m.code is distinct from v_mkt
           and not exists (select 1 from public.market_currencies mc where mc.market_code = m.code and mc.currency = v_cur)
         order by m.code limit 1;
        if v_live is null then
          raise notice 'SPEC 38 PART 4 SELF-CHECK: every other market takes %, so the pending-subscription move case was skipped.', v_cur;
          v_skipped := v_skipped + 1;
        else
          begin
            set local role authenticated;
            v_res := public.change_my_market(v_live);
            reset role;
            v_bad := v_bad || format('a move to %s went ahead while a subscription waited for payment in %s', v_live, v_cur);
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then
              reset role;
              if sqlerrm not like '%waiting for payment%' then
                v_bad := v_bad || format('a move with a pending subscription was refused for another reason: %s', sqlerrm);
              end if;
          end;
        end if;
        if v_price is distinct from v_line_price or v_state is distinct from v_cur then
          v_bad := v_bad || format('checkout''s subscription carried %s %s, not the order line''s %s %s',
                                   v_price, v_state, v_line_price, v_cur);
        end if;
        select s.next_renewal::text into v_state from public.subscriptions s where s.id = v_sub2;
        if v_state is distinct from ((current_date + interval '1 month')::date)::text then
          v_bad := v_bad || format('checkout''s subscription renews on %s, not a month from today', v_state);
        end if;
        begin
          set local role authenticated;
          insert into public.subscriptions (product_id, product_name, status, auto_renew, next_renewal, price, currency, ref, cycle)
          values (v_prod, 'ZZ999 twice', 'active', true, current_date + 30, 0.01, v_cur, v_ref, 'Monthly');
          reset role;
          v_bad := v_bad || 'a shopper wrote two subscriptions for one order line'::text;
        exception when insufficient_privilege then reset role;
        end;
        begin
          set local role authenticated;
          insert into public.subscriptions (product_id, product_name, status, auto_renew, next_renewal, price, currency, ref, cycle)
          values (v_prod, 'ZZ999', 'active', true, current_date + 30, 0.01, v_cur, 'ORD-ZZ999-NONE', 'Monthly');
          reset role;
          v_bad := v_bad || 'a shopper wrote a subscription with no order'::text;
        exception when insufficient_privilege then reset role;
        end;
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_other, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        begin
          set local role authenticated;
          insert into public.subscriptions (product_id, product_name, status, auto_renew, next_renewal, price, currency, ref, cycle)
          values (v_prod, 'ZZ999', 'active', true, current_date + 30, 0.01, v_cur, v_ref, 'Monthly');
          reset role;
          v_bad := v_bad || 'a shopper wrote a subscription on another shopper''s order'::text;
        exception when insufficient_privilege then reset role;
        end;
        set local role authenticated;
        v_n := public.discard_unpaid_subscriptions(array[v_ref]);
        reset role;
        if v_n <> 0 then
          v_bad := v_bad || 'a shopper discarded another shopper''s subscription'::text;
        end if;
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        set local role authenticated;
        v_n := public.discard_unpaid_subscriptions(array[v_ref]);
        reset role;
        if v_n <> 1 then
          v_bad := v_bad || format('checkout''s clean-up discarded %s subscriptions, not 1', v_n);
        end if;

        /* An order that goes unpaid takes its subscription with it. */
        v_ok := false;
        begin
          perform set_config('request.jwt.claims', null, true);
          insert into public.orders (id, order_ref, status, user_id, account_id, currency, market, tax_rate,
                                     total, subtotal, tax, discount)
          values (v_oid2, v_ref2, 'awaiting_payment', v_who, null, v_cur, v_mkt, 0, 0, 0, 0, 0);
          insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id)
          values (gen_random_uuid(), v_oid2, v_prod, 'ZZ999 self-check line', v_line_price, 1, 'instant', 'placed', v_who);
          v_ok := true;
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
          when others then
            raise notice 'SPEC 38 PART 4 SELF-CHECK: a second basket order could not be written (%), so the deleted-order case was skipped.', sqlerrm;
            v_skipped := v_skipped + 1;
        end;
        if v_ok then
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          set local role authenticated;
          insert into public.subscriptions (product_id, product_name, status, auto_renew, next_renewal, price, currency, ref, cycle)
          values (v_prod, 'ZZ999 gone', 'active', true, current_date + 30, 0.01, v_cur, v_ref2, 'Monthly');
          reset role;
          perform set_config('request.jwt.claims', null, true);
          delete from public.orders o where o.id = v_oid2;
          select count(*)::integer into v_n from public.subscriptions s where s.ref = v_ref2;
          if v_n <> 0 then
            v_bad := v_bad || format('a deleted basket order left %s subscriptions behind', v_n);
          end if;
        end if;

        /* A paid order activates it. */
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        set local role authenticated;
        insert into public.subscriptions (product_id, product_name, status, auto_renew, next_renewal, price, currency, ref, cycle)
        values (v_prod, 'ZZ999 paid', 'active', true, current_date + 30, 0.01, v_cur, v_ref, 'Monthly')
        returning id into v_sub2;
        reset role;
        perform set_config('request.jwt.claims', null, true);
        v_ok := false;
        begin
          update public.orders o set status = 'placed' where o.id = v_oid;
          v_ok := true;
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
          when others then
            raise notice 'SPEC 38 PART 4 SELF-CHECK: the basket order could not be placed on live data (%), so the activation case was skipped.', sqlerrm;
            v_skipped := v_skipped + 1;
        end;
        if v_ok then
          select s.status into v_src from public.subscriptions s where s.id = v_sub2;
          if v_src is distinct from 'active' then
            v_bad := v_bad || format('a paid order left its subscription %s, not active', coalesce(v_src, 'gone'));
          end if;
        end if;
      end if;

      /* household and notifications (fix round 1, M1 and M2) */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      begin
        set local role authenticated;
        update public.consumer_household h set is_you = false, status = 'active', spent = 0 where h.user_id = v_who;
        reset role;
        v_bad := v_bad || 'the owner changed a household member''s is_you, status or spending directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      if exists (select 1 from public.consumer_notifications n where n.user_id = v_who and n.mandatory) then
        begin
          set local role authenticated;
          update public.consumer_notifications n set on_state = false where n.user_id = v_who and n.mandatory;
          reset role;
          v_bad := v_bad || 'the owner switched off a mandatory notification'::text;
        exception when insufficient_privilege then reset role;
        end;
      else
        raise notice 'SPEC 38 PART 4 SELF-CHECK: the shopper has no mandatory notification, so that case was skipped.';
        v_skipped := v_skipped + 1;
      end if;
    end if;

    /* partners and their applications */
    if v_pt_user is null or v_op is null then
      raise notice 'SPEC 38 PART 4 SELF-CHECK: no live seller login (or no operator), so the partner cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_pt_user, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      begin
        set local role authenticated;
        update public.partners pt set plan_id = 'ZZ999' where pt.id = v_pt;
        reset role;
        v_bad := v_bad || 'a seller changed partners.plan_id directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        update public.partners pt set status = 'live', tier = 'ZZ999' where pt.id = v_pt;
        reset role;
        v_bad := v_bad || 'a seller changed its own status or tier directly'::text;
      exception when insufficient_privilege then reset role;
      end;
      set local role authenticated;
      update public.partners pt set name = pt.name where pt.id = v_pt;
      get diagnostics v_n = row_count;
      reset role;
      if v_n <> 1 then
        v_bad := v_bad || 'a seller could not edit its own name'::text;
      end if;
      if v_pt_other is not null then
        set local role authenticated;
        update public.partners pt set name = pt.name where pt.id = v_pt_other;
        get diagnostics v_n = row_count;
        reset role;
        if v_n <> 0 then
          v_bad := v_bad || 'a seller edited another seller''s row'::text;
        end if;
      end if;
      /* a path that runs as the owner, with the seller signed in */
      begin
        update public.partners pt set plan_id = 'ZZ999-PLAN' where pt.id = v_pt;
        v_bad := v_bad || 'guard_partner_commercials let a seller''s path change its plan'::text;
      exception when insufficient_privilege then null;
      end;
      begin
        update public.partners pt set rating = coalesce(pt.rating, 0) + 1 where pt.id = v_pt;
        v_bad := v_bad || 'guard_partner_commercials let a seller''s path change its rating'::text;
      exception when insufficient_privilege then null;
      end;
      select g.id into v_gate from public.onboarding_gates g
       where g.partner_id = v_pt order by (g.status = 'cleared'), g.gate_order limit 1;
      if v_gate is null then
        raise notice 'SPEC 38 PART 4 SELF-CHECK: the seller has no onboarding gate, so the gate cases were skipped.';
        v_skipped := v_skipped + 1;
      else
        begin
          set local role authenticated;
          update public.onboarding_gates g
             set status = case when g.status = 'cleared' then 'current' else 'cleared' end,
                 reviewed_by = 'ZZ999', reviewed_at = now()
           where g.id = v_gate;
          reset role;
          v_bad := v_bad || 'a seller cleared (or reopened) its own onboarding gate'::text;
        exception when insufficient_privilege then reset role;
        end;
        begin
          set local role authenticated;
          delete from public.onboarding_gates g where g.id = v_gate;
          reset role;
          v_bad := v_bad || 'a seller removed its own onboarding gate'::text;
        exception when insufficient_privilege then reset role;
        end;
      end if;
      begin
        set local role authenticated;
        v_res := public.set_partner_status(v_pt, 'suspended', 'ZZ999');
        reset role;
        v_bad := v_bad || 'a seller set its own status'::text;
      exception when insufficient_privilege then reset role;
      end;
      begin
        set local role authenticated;
        v_res := public.set_application_status('APP-ZZ999', 'active', null);
        reset role;
        v_bad := v_bad || 'a seller set an application status'::text;
      exception when insufficient_privilege then reset role;
      end;
      select a.id into v_app from public.api_applications a where a.partner_id = v_pt order by a.id limit 1;
      if v_app is not null then
        begin
          set local role authenticated;
          update public.api_applications a set status = 'suspended', suspended_why = 'ZZ999' where a.id = v_app;
          reset role;
          v_bad := v_bad || 'a seller changed its application''s status directly'::text;
        exception when insufficient_privilege then reset role;
        end;
        set local role authenticated;
        update public.api_applications a set description = a.description where a.id = v_app;
        get diagnostics v_n = row_count;
        reset role;
        if v_n <> 1 then
          v_bad := v_bad || 'a seller could not edit its application''s description'::text;
        end if;
      end if;
      begin
        set local role authenticated;
        insert into public.api_applications (id, partner_id, name, description, contact_name, contact_email, status, suspended_why)
        values ('APP-ZZ999-P4', v_pt, 'ZZ999', 'ZZ999', 'ZZ999', 'zz999@example.invalid', 'suspended', 'ZZ999');
        reset role;
        v_bad := v_bad || 'a seller registered an application in a status of its choosing'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;

      /* the operator */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_op, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      begin
        set local role authenticated;
        update public.partners pt set status = 'suspended' where pt.id = v_pt;
        reset role;
        v_bad := v_bad || 'an operator changed partners.status around set_partner_status'::text;
      exception when insufficient_privilege then reset role;
      end;
      if not public.has_capability('onboarding', 'full') or not public.has_capability('developer_portal', 'full') then
        raise notice 'SPEC 38 PART 4 SELF-CHECK: the first operator lacks onboarding or developer_portal at full, so the operator cases were skipped.';
        v_skipped := v_skipped + 1;
      else
        select pt.id into v_live from public.partners pt where pt.status = 'live' order by pt.id limit 1;
        if v_live is null then
          raise notice 'SPEC 38 PART 4 SELF-CHECK: no live seller, so the status move case was skipped.';
          v_skipped := v_skipped + 1;
        else
          begin
            set local role authenticated;
            v_res := public.set_partner_status(v_live, 'rejected', 'ZZ999');
            reset role;
            v_bad := v_bad || 'set_partner_status took live to rejected'::text;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then reset role;
          end;
          begin
            set local role authenticated;
            v_res := public.set_partner_status(v_live, 'suspended', '  ');
            reset role;
            v_bad := v_bad || 'set_partner_status moved a seller with no reason'::text;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then reset role;
          end;
          set local role authenticated;
          v_res := public.set_partner_status(v_live, 'suspended', 'ZZ999 self-check');
          reset role;
          select pt.status into v_state from public.partners pt where pt.id = v_live;
          if v_state is distinct from 'suspended' then
            v_bad := v_bad || format('set_partner_status left the seller %s', v_state);
          end if;
        end if;
        if v_app is not null then
          begin
            set local role authenticated;
            v_res := public.set_application_status(v_app, 'suspended', '');
            reset role;
            v_bad := v_bad || 'an application was suspended with no reason'::text;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then reset role;
          end;
          set local role authenticated;
          v_res := public.set_application_status(v_app, 'suspended', 'ZZ999 self-check');
          reset role;
          select a.status into v_state from public.api_applications a where a.id = v_app;
          if v_state is distinct from 'suspended' then
            v_bad := v_bad || format('set_application_status left the application %s', v_state);
          end if;
        end if;
      end if;
      perform set_config('request.jwt.claims', null, true);
    end if;

    if array_length(v_bad, 1) is not null then
      raise exception 'SPEC 38 PART 4 SELF-CHECK: %', array_to_string(v_bad, '; ');
    end if;

    raise notice 'SPEC 38 PART 4 SELF-CHECK: the behaviour checks passed (% cases skipped on live data).', v_skipped;
    raise exception using errcode = 'ZZ999', message = 'rolling the spec 38 part 4 checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  raise notice 'SPEC 38 PART 4 SELF-CHECK: passed.';
end chk $$;

notify pgrst, 'reload schema';

commit;
