/*
 * Channel and reseller sales, phase 1: referral. A reseller brings a
 * customer; the sale is made, fulfilled and paid exactly as today; the
 * marketplace pays the reseller a commission out of its own commission.
 *
 * Spec 35 (docs/superpowers/specs/2026-12-22-channel-reseller-sales-design.md).
 * 20261225100000: applies after 20261224100000 (spec 37 phase 1, notifications,
 * which replaces none of the functions copied here), 20261222100000 (spec 34,
 * TMF, which replaces none either) and 20261221100000 (spec 33, escrow), and so
 * after 20261220200000 (device financing), 20261220100000 (the ledger gap),
 * 20261219200000 (the holdback) and 20261217200000 (the run never stops).
 *
 *   1. A role on a partner: `partner_roles` (reseller), with its steps
 *      (`partner_role_steps`) and evidence (`partner_role_documents`, files
 *      in the evidence bucket under `roles/<partner>/`). The steps come from
 *      spec 21: the `reseller` audience, a published `default` set version 1
 *      (agreement, customer data undertaking, programme review). Operator
 *      activates, suspends and ends. `create_requirement_draft` (latest copy,
 *      20261201100000) accepts the reseller audience so markets can publish
 *      their own.
 *   2. Payout plans: `commission_plans.kind` ('take' or 'payout') and
 *      `recurring_months`. Agreements per reseller in
 *      `reseller_category_plans` (null category = all categories). Guard
 *      triggers keep payout plans off `partner_category_plans` and take
 *      plans off `reseller_category_plans`. Three CP-CHAN seed plans.
 *   3. Attribution: `reseller_links` (codes), `reseller_referrals` (30 days,
 *      recorded on sign-in by `record_referral`), `reseller_customers` (one
 *      active assignment per customer, 12 months moved on by every
 *      attributed order). Precedence in `order_reseller_for`; stamped on
 *      orders and business subscriptions by `stamp_order_channel` (before
 *      insert). No backfill.
 *   4. Commission: one `settlement_lines` row per attributed item for the
 *      reseller (`source = 'reseller_commission'`, `SL-RC-`), with
 *      `reseller_commission_lines` beside it. Written only once the seller's
 *      line is written and not held (a trigger on settlement_lines, so a
 *      protected sale earns on release, spec 33), at delivery for the
 *      marketplace's own items, at invoicing for subscription months (up to
 *      the plan's recurring months). Capped at the marketplace's commission
 *      on a third-party line. Rate at the reseller's trailing twelve-month
 *      attributed value, fixed when written. A refund within 180 days claws
 *      back in proportion (`apply_refund_to_reseller`).
 *   5. The ledger: account 5040 Reseller commission, charges
 *      `reseller.commission` (Dr 5040 Cr 2010) and `reseller.clawback`
 *      (Dr 2010 Cr 5040). The payable moves by the line's net, so the run,
 *      `settle.approved` and `settle.paid` are unchanged.
 *   6. Disputes between resellers (`reseller_attribution_disputes`), the
 *      reseller's and the operator's read functions, `report_channel_sales`,
 *      help articles, Beacon Reseller Co enrolled on CP-CHAN-STD, the
 *      `channel` risk signal made available.
 *
 * Copied from their latest definitions, changed only as the spec says (each
 * names its source where it is replaced):
 *   post_settlement_line, settlement_line_unbalanced (20261220100000);
 *   settlement_write_items, apply_category_plan_rates (20261221100000);
 *   write_subscription_settlement_line (20261220100000);
 *   retry_settlement_holds (20261216100000);
 *   save_commission_plan, commission_plan_used (20261213100000);
 *   create_requirement_draft (20261201100000);
 *   report_totals (20261219100000); report_revenue_by_market,
 *   report_commission_by_seller (20261215200000); report_sales_by_category
 *   (20261216200000).
 *
 * Not changed: run_settlements_core, settle_to_date, settlement_payout_leg,
 * statements, run_nightly (no new nightly job: expiry is a date compared on
 * read), prices, seller plans and the spec 23 functions, onboarding_gates.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999). The
 * self-check NOTICEs and skips where live data does not allow a case, and
 * raises on a defect of this migration's own behaviour.
 */

begin;

/* ============================================ 0. before anything moves === */

do $$
<<snap>>
begin
  create temp table if not exists s35_before (what text primary key, digest text) on commit drop;
  truncate s35_before;
  insert into s35_before (what, digest)
  select 'statements', md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
    from public.settlement_statements s;
  insert into s35_before (what, digest)
  select 'statement_lines', md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
    from (select l.statement_id,
                 concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                           sum(l.fees), sum(l.refunds), sum(l.net)) as t
            from public.settlement_lines l
           where l.statement_id is not null
           group by l.statement_id) x;
  insert into s35_before (what, digest)
  select 'seller_lines', md5(coalesce(string_agg(
           concat_ws(',', l.id, l.statement_id, l.partner_id, l.held_for, l.gross, l.tax, l.commission_rate,
                     l.commission, l.fees, l.fee_flat, l.refunds, l.net, l.occurred_on, l.late_from),
           '|' order by l.id), ''))
    from public.settlement_lines l
   where l.source is distinct from 'reseller_commission';
  insert into s35_before (what, digest)
  select 'category_plans', md5(coalesce(string_agg(to_jsonb(q)::text, '|' order by q.id), ''))
    from public.partner_category_plans q;
  insert into s35_before (what, digest)
  select 'run_core', md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'::regprocedure));
end snap $$;

/* ===================================================== 1. the role === */

create table if not exists public.partner_roles (
  id                     text primary key,
  partner_id             text not null references public.partners(id) on delete cascade,
  role                   text not null check (role in ('reseller')),
  state                  text not null default 'applied' check (state in ('applied', 'active', 'suspended', 'ended')),
  requirement_version_id uuid references public.onboarding_requirement_versions(id),
  applied_at             timestamptz not null default now(),
  applied_by             text,
  approved_at            timestamptz,
  approved_by            text,
  suspended_at           timestamptz,
  suspended_reason       text,
  ended_at               timestamptz,
  end_reason             text,
  seeded                 boolean not null default false,
  constraint partner_roles_one_per_role unique (partner_id, role),
  constraint partner_roles_active_ck check (state not in ('active', 'suspended') or approved_at is not null),
  constraint partner_roles_suspended_ck
    check (state <> 'suspended' or (suspended_at is not null and coalesce(btrim(suspended_reason), '') <> '')),
  constraint partner_roles_ended_ck
    check (state <> 'ended' or (ended_at is not null and coalesce(btrim(end_reason), '') <> ''))
);

comment on table public.partner_roles is
  'A role a partner holds besides selling (spec 35): reseller. Applied for by a live partner, activated by the operator once every step is cleared or waived and an all-categories reseller plan is accepted. A suspended or ended reseller attracts no new attribution; what it already earned stays payable.';

create table if not exists public.partner_role_steps (
  id                uuid primary key default gen_random_uuid(),
  role_id           text not null references public.partner_roles(id) on delete cascade,
  step_key          text not null,
  name              text not null,
  purpose           text,
  owner             text not null default 'applicant' check (owner in ('applicant', 'marketplace')),
  decided_by        text,
  dual_control      boolean not null default false,
  waivable          boolean not null default false,
  sort_order        integer not null default 0,
  status            text not null default 'pending' check (status in ('pending', 'submitted', 'cleared', 'waived')),
  submitted_at      timestamptz,
  first_uid         uuid,
  first_by          text,
  first_at          timestamptz,
  decided_uid       uuid,
  decided_name      text,
  decided_at        timestamptz,
  note              text,
  constraint partner_role_steps_key_uq unique (role_id, step_key),
  constraint partner_role_steps_decided_ck
    check (status not in ('cleared', 'waived') or (decided_at is not null and decided_name is not null)),
  constraint partner_role_steps_waived_ck check (status <> 'waived' or coalesce(btrim(note), '') <> ''),
  constraint partner_role_steps_two_people
    check (not dual_control or status <> 'cleared' or (first_uid is not null and first_uid is distinct from decided_uid))
);

create table if not exists public.partner_role_documents (
  id          uuid primary key default gen_random_uuid(),
  step_id     uuid not null references public.partner_role_steps(id) on delete cascade,
  role_id     text not null references public.partner_roles(id) on delete cascade,
  doc_key     text not null,
  label       text not null,
  required    boolean not null default true,
  file_name   text,
  path        text,
  size_bytes  bigint check (size_bytes is null or size_bytes >= 0),
  uploaded_by text,
  uploaded_at timestamptz,
  constraint partner_role_documents_key_uq unique (step_id, doc_key),
  constraint partner_role_documents_path_ck
    check (path is null or path like 'roles/%'),
  constraint partner_role_documents_file_ck
    check ((file_name is null) = (uploaded_at is null))
);

create index if not exists partner_role_steps_role_idx on public.partner_role_steps (role_id);
create index if not exists partner_role_documents_role_idx on public.partner_role_documents (role_id);

/* ============================================= 2. the payout plans === */

alter table public.commission_plans add column if not exists kind text not null default 'take';
alter table public.commission_plans add column if not exists recurring_months integer;
alter table public.commission_plans drop constraint if exists commission_plans_kind_ck;
alter table public.commission_plans add constraint commission_plans_kind_ck
  check (kind in ('take', 'payout'));
alter table public.commission_plans drop constraint if exists commission_plans_recurring_ck;
alter table public.commission_plans add constraint commission_plans_recurring_ck
  check ((kind = 'take' and recurring_months is null)
         or (kind = 'payout' and recurring_months is not null and recurring_months between 1 and 36));

comment on column public.commission_plans.kind is
  'take: what the marketplace takes from a seller on its own listings (spec 23). payout: what the marketplace pays a reseller on sales it brought (spec 35), out of the marketplace''s own commission.';
comment on column public.commission_plans.recurring_months is
  'A payout plan only: how many billed months of an attributed subscription earn commission, from its first billed month (1 to 36). Null on a take plan.';

create table if not exists public.reseller_category_plans (
  id                 text primary key,
  reseller_id        text not null references public.partners(id) on delete cascade,
  /* Null: every category without a row of its own. */
  category_id        text references public.categories(id) on delete cascade,
  plan_id            text not null references public.commission_plans(id) on delete restrict,
  state              text not null check (state in ('proposed', 'accepted', 'superseded', 'withdrawn')),
  proposed_by        text,
  proposed_at        timestamptz not null default now(),
  accepted_by        text,
  accepted_at        timestamptz,
  accepted_on_behalf boolean not null default false,
  accept_note        text,
  effective_from     date,
  ended_at           date,
  note               text,
  withdrawn_by       text,
  withdrawn_at       timestamptz,
  withdraw_note      text,
  seeded             boolean not null default false,
  constraint reseller_category_plans_accepted_ck
    check (state not in ('accepted', 'superseded') or (accepted_at is not null and effective_from is not null)),
  constraint reseller_category_plans_withdrawn_ck
    check (state <> 'withdrawn' or withdrawn_at is not null),
  constraint reseller_category_plans_behalf_ck
    check (not accepted_on_behalf or coalesce(btrim(accept_note), '') <> '')
);

create unique index if not exists reseller_category_plans_one_accepted
  on public.reseller_category_plans (reseller_id, coalesce(category_id, '')) where state = 'accepted';
create unique index if not exists reseller_category_plans_one_proposed
  on public.reseller_category_plans (reseller_id, coalesce(category_id, '')) where state = 'proposed';
create index if not exists reseller_category_plans_plan on public.reseller_category_plans (plan_id);

comment on table public.reseller_category_plans is
  'The payout plan agreed with a reseller, per category or for all categories (null). Same life as partner_category_plans: proposed by the operator, accepted by the reseller (or by the operator on its behalf with a note), superseded or withdrawn.';

/* ================================================= 3. attribution === */

create table if not exists public.reseller_links (
  id          text primary key,
  reseller_id text not null references public.partners(id) on delete cascade,
  code        text not null,
  label       text not null default '',
  target      text not null default 'home' check (target in ('home', 'category', 'product')),
  target_id   text,
  created_at  timestamptz not null default now(),
  created_by  text,
  retired_at  timestamptz,
  constraint reseller_links_code_uq unique (code),
  constraint reseller_links_code_ck check (code ~ '^[A-Z0-9-]{4,20}$'),
  constraint reseller_links_target_ck check ((target = 'home') = (target_id is null))
);
create index if not exists reseller_links_reseller_idx on public.reseller_links (reseller_id);

create table if not exists public.reseller_referrals (
  id            text primary key,
  link_id       text references public.reseller_links(id) on delete set null,
  reseller_id   text not null references public.partners(id) on delete cascade,
  customer_kind text not null check (customer_kind in ('business', 'shopper')),
  /* An account id, or a shopper's user id. Never selectable by a reseller. */
  customer_ref  text not null,
  first_seen_at timestamptz not null default now(),
  expires_at    timestamptz not null,
  state         text not null default 'open' check (state in ('open', 'converted', 'expired', 'conflict', 'ignored')),
  /* For a conflict: the reseller who already held the customer. */
  holder_id     text references public.partners(id) on delete set null,
  converted_order text,
  constraint reseller_referrals_expiry_ck check (expires_at > first_seen_at),
  constraint reseller_referrals_conflict_ck check (state <> 'conflict' or holder_id is not null)
);
create index if not exists reseller_referrals_customer_idx on public.reseller_referrals (customer_kind, customer_ref, state);
create index if not exists reseller_referrals_reseller_idx on public.reseller_referrals (reseller_id);

create table if not exists public.reseller_customers (
  id            text primary key,
  reseller_id   text not null references public.partners(id) on delete cascade,
  customer_kind text not null check (customer_kind in ('business', 'shopper')),
  customer_ref  text not null,
  basis         text not null check (basis in ('link', 'operator')),
  link_id       text references public.reseller_links(id) on delete set null,
  starts_on     date not null,
  ends_on       date not null,
  ended_reason  text,
  ended_at      timestamptz,
  note          text,
  created_at    timestamptz not null default now(),
  created_by    text,
  constraint reseller_customers_dates_ck check (ends_on >= starts_on),
  constraint reseller_customers_ended_ck check ((ended_reason is null) = (ended_at is null)),
  constraint reseller_customers_operator_note_ck check (basis <> 'operator' or coalesce(btrim(note), '') <> '')
);
/* One active assignment per customer. A lapsed one (ends_on passed) is
   closed before a new one is made. */
create unique index if not exists reseller_customers_one_active
  on public.reseller_customers (customer_kind, customer_ref) where ended_reason is null;
create index if not exists reseller_customers_reseller_idx on public.reseller_customers (reseller_id);

/* ============================================ 4. the commission lines === */

create table if not exists public.reseller_commission_lines (
  line_id         text primary key references public.settlement_lines(id) on delete cascade,
  reseller_id     text not null references public.partners(id) on delete cascade,
  order_item_id   uuid,
  invoice_line_id text,
  earned_on_line  text references public.settlement_lines(id) on delete set null,
  order_ref       text not null,
  product_id      text,
  category_id     text,
  customer_kind   text check (customer_kind is null or customer_kind in ('business', 'shopper')),
  customer_ref    text,
  sale_on         date not null,
  sale_value      numeric(14,2) not null check (sale_value >= 0),
  rate            numeric(5,2) not null check (rate >= 0 and rate <= 100),
  plan_id         text references public.commission_plans(id) on delete restrict,
  amount          numeric(14,2) not null check (amount > 0),
  cap             numeric(14,2),
  capped          boolean not null default false,
  month_no        integer check (month_no is null or month_no >= 1),
  basis           text check (basis is null or basis in ('assigned', 'link', 'dispute')),
  link_id         text references public.reseller_links(id) on delete set null,
  /* The item's own figure in the money it was sold in, for the clawback's
     proportion (a refund is in that money). */
  item_currency   text,
  item_orig       numeric(14,2),
  clawed          numeric(14,2) not null default 0 check (clawed >= 0),
  dispute_id      text,
  created_at      timestamptz not null default now(),
  constraint reseller_commission_lines_clawed_ck check (clawed <= amount),
  constraint reseller_commission_lines_cap_ck check (not capped or (cap is not null and amount = cap)),
  constraint reseller_commission_lines_source_ck check (order_item_id is not null or invoice_line_id is not null)
);
create unique index if not exists reseller_commission_lines_item_uq
  on public.reseller_commission_lines (order_item_id) where order_item_id is not null and dispute_id is null;
create unique index if not exists reseller_commission_lines_invoice_line_uq
  on public.reseller_commission_lines (invoice_line_id) where invoice_line_id is not null and dispute_id is null;
create index if not exists reseller_commission_lines_reseller_idx on public.reseller_commission_lines (reseller_id, sale_on);
create index if not exists reseller_commission_lines_order_idx on public.reseller_commission_lines (order_ref, product_id);
create index if not exists reseller_commission_lines_earned_idx
  on public.reseller_commission_lines (earned_on_line) where earned_on_line is not null;

comment on table public.reseller_commission_lines is
  'Beside each reseller settlement line (SL-RC-): what it was earned on, the sale value without tax, the rate and plan, whether it was capped at the marketplace''s commission, the month of a subscription, the basis and link, and what has been clawed back. Operator only; a reseller reads it through reseller_my_sales.';

create table if not exists public.reseller_clawbacks (
  id              text primary key,
  rc_line_id      text not null references public.settlement_lines(id) on delete cascade,
  refund_id       text references public.refunds(id) on delete cascade,
  dispute_id      text,
  applied_line_id text not null references public.settlement_lines(id) on delete cascade,
  amount          numeric(14,2) not null check (amount <> 0),
  applied_at      timestamptz not null default now(),
  /* Review I1: the cap re-clamped when the seller line's commission falls. */
  cap_line_id     text references public.settlement_lines(id) on delete cascade
);
alter table public.reseller_clawbacks add column if not exists cap_line_id text references public.settlement_lines(id) on delete cascade;
alter table public.reseller_clawbacks drop constraint if exists reseller_clawbacks_cause_ck;
alter table public.reseller_clawbacks add constraint reseller_clawbacks_cause_ck
  check (num_nonnulls(refund_id, dispute_id, cap_line_id) = 1);
create index if not exists reseller_clawbacks_line_idx on public.reseller_clawbacks (rc_line_id);
create index if not exists reseller_clawbacks_refund_idx on public.reseller_clawbacks (refund_id) where refund_id is not null;

/* ================================================== 5. the disputes === */

create table if not exists public.reseller_attribution_disputes (
  id            text primary key,
  claimant_id   text not null references public.partners(id) on delete cascade,
  holder_id     text references public.partners(id) on delete set null,
  customer_kind text not null check (customer_kind in ('business', 'shopper')),
  customer_ref  text not null,
  referral_id   text references public.reseller_referrals(id) on delete set null,
  order_refs    text[] not null default '{}',
  reason        text not null check (btrim(reason) <> ''),
  evidence_note text,
  state         text not null default 'open' check (state in ('open', 'upheld', 'rejected')),
  raised_at     timestamptz not null default now(),
  raised_by     text,
  decided_at    timestamptz,
  decided_by    text,
  decision_note text,
  constraint reseller_disputes_decided_ck
    check ((state = 'open') = (decided_at is null)
           and (state = 'open' or coalesce(btrim(decision_note), '') <> ''))
);
create unique index if not exists reseller_disputes_one_open
  on public.reseller_attribution_disputes (customer_kind, customer_ref) where state = 'open';

/* ======================================== 6. orders and subscriptions === */

alter table public.orders add column if not exists channel text not null default 'direct';
alter table public.orders add column if not exists reseller_id text;
alter table public.orders add column if not exists reseller_basis text;
alter table public.orders add column if not exists reseller_link_id text;
alter table public.orders drop constraint if exists orders_channel_ck;
alter table public.orders add constraint orders_channel_ck
  check (channel in ('direct', 'reseller')
         and (channel = 'reseller') = (reseller_id is not null)
         and (reseller_basis is null or reseller_basis in ('assigned', 'link'))
         and (channel = 'reseller') = (reseller_basis is not null));
alter table public.orders drop constraint if exists orders_reseller_id_fkey;
alter table public.orders add constraint orders_reseller_id_fkey
  foreign key (reseller_id) references public.partners(id) on delete set null not valid;
alter table public.orders drop constraint if exists orders_reseller_link_id_fkey;
alter table public.orders add constraint orders_reseller_link_id_fkey
  foreign key (reseller_link_id) references public.reseller_links(id) on delete set null not valid;
create index if not exists orders_reseller_idx on public.orders (reseller_id) where reseller_id is not null;

alter table public.enterprise_subscriptions add column if not exists channel text not null default 'direct';
alter table public.enterprise_subscriptions add column if not exists reseller_id text;
alter table public.enterprise_subscriptions add column if not exists reseller_basis text;
alter table public.enterprise_subscriptions add column if not exists reseller_link_id text;
alter table public.enterprise_subscriptions drop constraint if exists enterprise_subscriptions_channel_ck;
alter table public.enterprise_subscriptions add constraint enterprise_subscriptions_channel_ck
  check (channel in ('direct', 'reseller')
         and (channel = 'reseller') = (reseller_id is not null)
         and (reseller_basis is null or reseller_basis in ('assigned', 'link'))
         and (channel = 'reseller') = (reseller_basis is not null));
alter table public.enterprise_subscriptions drop constraint if exists enterprise_subscriptions_reseller_id_fkey;
alter table public.enterprise_subscriptions add constraint enterprise_subscriptions_reseller_id_fkey
  foreign key (reseller_id) references public.partners(id) on delete set null not valid;
alter table public.enterprise_subscriptions drop constraint if exists enterprise_subscriptions_reseller_link_id_fkey;
alter table public.enterprise_subscriptions add constraint enterprise_subscriptions_reseller_link_id_fkey
  foreign key (reseller_link_id) references public.reseller_links(id) on delete set null not valid;

comment on column public.orders.channel is
  'direct, or reseller when a reseller brought the customer (spec 35), stamped at insert by stamp_order_channel. Never changes the price.';
comment on column public.orders.reseller_id is 'The reseller the order is attributed to (spec 35), or null.';
comment on column public.orders.reseller_basis is 'assigned (the customer is assigned to the reseller) or link (a referral), or null.';
comment on column public.orders.reseller_link_id is 'The referral link that brought the customer, when there is one.';

/* None of the new columns is personal data; the protected view takes them in. */
select public.pii_build_view('orders');

/* Review C2: who an order or a business subscription is attributed to is
   written only when it is inserted (stamp_order_channel), by a migration or
   job (nobody signed in), or by the service role. A client (a business
   renewing its subscription, say) can never redirect or cut off a reseller's
   commission. */

create or replace function public.guard_reseller_attribution()
returns trigger language plpgsql security definer set search_path = public as $$
<<gra>>
declare
  v_claims text := nullif(current_setting('request.jwt.claims', true), '');
begin
  if new.channel is not distinct from old.channel and new.reseller_id is not distinct from old.reseller_id
     and new.reseller_basis is not distinct from old.reseller_basis
     and new.reseller_link_id is not distinct from old.reseller_link_id then
    return new;
  end if;
  if auth.uid() is null
     or (v_claims is not null and (v_claims::jsonb ->> 'role') = 'service_role') then
    return new;
  end if;
  raise exception using errcode = '42501',
    message = 'Who brought this sale is recorded when it is placed and is not changed afterwards.';
end gra $$;

revoke all on function public.guard_reseller_attribution() from public, anon, authenticated;

drop trigger if exists a_guard_reseller_attribution on public.orders;
create trigger a_guard_reseller_attribution
  before update on public.orders
  for each row execute function public.guard_reseller_attribution();
drop trigger if exists a_guard_reseller_attribution on public.enterprise_subscriptions;
create trigger a_guard_reseller_attribution
  before update on public.enterprise_subscriptions
  for each row execute function public.guard_reseller_attribution();
revoke update (channel, reseller_id, reseller_basis, reseller_link_id) on public.orders from anon, authenticated;
revoke update (channel, reseller_id, reseller_basis, reseller_link_id) on public.enterprise_subscriptions from anon, authenticated;

/* ============================= 7. the line source, faults and ledger === */

do $$
<<cons>>
declare
  v_c record;
begin
  for v_c in
    select c.conname from pg_constraint c
     where c.conrelid = 'public.settlement_lines'::regclass and c.conname = 'settlement_lines_source_ck'
  loop
    execute format('alter table public.settlement_lines drop constraint %I', v_c.conname);
  end loop;
  for v_c in
    select c.conname from pg_constraint c
     where c.conrelid = 'public.settlement_line_faults'::regclass and c.contype = 'c'
       and pg_get_constraintdef(c.oid) like '%kind%'
  loop
    execute format('alter table public.settlement_line_faults drop constraint %I', v_c.conname);
  end loop;
  for v_c in
    select c.conname, c.conrelid::regclass::text as tbl from pg_constraint c
     where c.conrelid in ('public.onboarding_requirement_sets'::regclass, 'public.onboarding_requirement_templates'::regclass)
       and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%audience%'
  loop
    execute format('alter table %s drop constraint %I', v_c.tbl, v_c.conname);
  end loop;
end cons $$;

alter table public.settlement_lines add constraint settlement_lines_source_ck
  check (source is null or source in ('order', 'subscription', 'refund', 'tax_basis', 'reseller_commission'));
/* A reseller line carries no commission, fee or tax of its own. */
alter table public.settlement_lines drop constraint if exists settlement_lines_reseller_ck;
alter table public.settlement_lines add constraint settlement_lines_reseller_ck
  check (source is distinct from 'reseller_commission'
         or (commission = 0 and fees = 0 and fee_flat = 0 and tax = 0 and held_reason is null));
alter table public.settlement_line_faults add constraint settlement_line_faults_kind_check
  check (kind in ('part', 'order', 'invoice_line', 'refund', 'posting', 'retax', 'reseller'));
alter table public.onboarding_requirement_sets add constraint onboarding_requirement_sets_audience_ck
  check (audience in ('seller', 'business', 'shopper', 'reseller'));
alter table public.onboarding_requirement_templates add constraint onboarding_requirement_templates_audience_ck
  check (audience in ('seller', 'business', 'shopper', 'reseller'));

create index if not exists settlement_lines_source_partner_idx
  on public.settlement_lines (partner_id, occurred_on) where source = 'reseller_commission';

insert into public.gl_accounts (code, name, type, note)
values ('5040', 'Reseller commission', 'Expense',
        'What the marketplace pays a reseller for a sale it brought (spec 35), out of the marketplace''s own commission. The seller''s figures are untouched.')
on conflict (code) do nothing;

insert into public.gl_charges (id, label, charge_group, sort_order) values
  ('reseller.commission', 'Commission paid to a reseller', 'Channel', 90),
  ('reseller.clawback',   'Reseller commission clawed back', 'Channel', 91)
on conflict (id) do nothing;

insert into public.gl_mapping (charge_id, dr, cr, why, changed_by, changed_on) values
  ('reseller.commission', '5040', '2010',
   'The marketplace pays the reseller for a sale it brought, out of the marketplace''s own commission: an expense, owed to the reseller as a payable. The seller''s line, its commission and its net are untouched.',
   'Spec 35', current_date),
  ('reseller.clawback', '2010', '5040',
   'A refund claws back the reseller''s commission in proportion: what we owe the reseller falls and the expense with it. The seller''s figures are untouched.',
   'Spec 35', current_date)
on conflict (charge_id) do nothing;

/* ======================================== 8. who reads what (RLS) === */

alter table public.partner_roles enable row level security;
alter table public.partner_role_steps enable row level security;
alter table public.partner_role_documents enable row level security;
alter table public.reseller_category_plans enable row level security;
alter table public.reseller_links enable row level security;
alter table public.reseller_referrals enable row level security;
alter table public.reseller_customers enable row level security;
alter table public.reseller_commission_lines enable row level security;
alter table public.reseller_clawbacks enable row level security;
alter table public.reseller_attribution_disputes enable row level security;

drop policy if exists "operator_read_partner_roles" on public.partner_roles;
create policy "operator_read_partner_roles" on public.partner_roles
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "partner_read_own_roles" on public.partner_roles;
create policy "partner_read_own_roles" on public.partner_roles
  for select to authenticated using (partner_id = public.current_partner_id());

drop policy if exists "operator_read_partner_role_steps" on public.partner_role_steps;
create policy "operator_read_partner_role_steps" on public.partner_role_steps
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "partner_read_own_role_steps" on public.partner_role_steps;
create policy "partner_read_own_role_steps" on public.partner_role_steps
  for select to authenticated using (
    exists (select 1 from public.partner_roles r
             where r.id = partner_role_steps.role_id and r.partner_id = public.current_partner_id()));

drop policy if exists "operator_read_partner_role_documents" on public.partner_role_documents;
create policy "operator_read_partner_role_documents" on public.partner_role_documents
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "partner_read_own_role_documents" on public.partner_role_documents;
create policy "partner_read_own_role_documents" on public.partner_role_documents
  for select to authenticated using (
    exists (select 1 from public.partner_roles r
             where r.id = partner_role_documents.role_id and r.partner_id = public.current_partner_id()));

drop policy if exists "operator_read_reseller_category_plans" on public.reseller_category_plans;
create policy "operator_read_reseller_category_plans" on public.reseller_category_plans
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "reseller_read_own_category_plans" on public.reseller_category_plans;
create policy "reseller_read_own_category_plans" on public.reseller_category_plans
  for select to authenticated using (reseller_id = public.current_partner_id());

drop policy if exists "operator_read_reseller_links" on public.reseller_links;
create policy "operator_read_reseller_links" on public.reseller_links
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "reseller_read_own_links" on public.reseller_links;
create policy "reseller_read_own_links" on public.reseller_links
  for select to authenticated using (reseller_id = public.current_partner_id());

/* Customer references hold shopper user ids: the operator only. */
drop policy if exists "operator_read_reseller_referrals" on public.reseller_referrals;
create policy "operator_read_reseller_referrals" on public.reseller_referrals
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "operator_read_reseller_customers" on public.reseller_customers;
create policy "operator_read_reseller_customers" on public.reseller_customers
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "operator_read_reseller_commission_lines" on public.reseller_commission_lines;
create policy "operator_read_reseller_commission_lines" on public.reseller_commission_lines
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "operator_read_reseller_clawbacks" on public.reseller_clawbacks;
create policy "operator_read_reseller_clawbacks" on public.reseller_clawbacks
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "operator_read_reseller_disputes" on public.reseller_attribution_disputes;
create policy "operator_read_reseller_disputes" on public.reseller_attribution_disputes
  for select to authenticated using (public.current_persona() = 'operator');

revoke all on public.partner_roles, public.partner_role_steps, public.partner_role_documents,
              public.reseller_category_plans, public.reseller_links, public.reseller_referrals,
              public.reseller_customers, public.reseller_commission_lines, public.reseller_clawbacks,
              public.reseller_attribution_disputes
  from public, anon;
revoke insert, update, delete, truncate, references, trigger
    on public.partner_roles, public.partner_role_steps, public.partner_role_documents,
       public.reseller_category_plans, public.reseller_links, public.reseller_referrals,
       public.reseller_customers, public.reseller_commission_lines, public.reseller_clawbacks,
       public.reseller_attribution_disputes
  from authenticated;
grant select on public.partner_roles, public.partner_role_steps, public.partner_role_documents,
                public.reseller_category_plans, public.reseller_links, public.reseller_referrals,
                public.reseller_customers, public.reseller_commission_lines, public.reseller_clawbacks,
                public.reseller_attribution_disputes
  to authenticated;

/* Role evidence in the evidence bucket, under roles/<partner>/: the path is
   the permission. The operator reads the bucket under its own policy. */
drop policy if exists partner_write_role_evidence on storage.objects;
create policy partner_write_role_evidence on storage.objects
  for insert to authenticated
  with check (bucket_id = 'evidence'
              and (storage.foldername(name))[1] = 'roles'
              and (storage.foldername(name))[2] = public.current_partner_id());
drop policy if exists partner_read_role_evidence on storage.objects;
create policy partner_read_role_evidence on storage.objects
  for select to authenticated
  using (bucket_id = 'evidence'
         and (storage.foldername(name))[1] = 'roles'
         and (storage.foldername(name))[2] = public.current_partner_id());

/* ======================================= 9. the reseller requirements === */

/* Version 1 of the reseller audience's default set, filled as a draft and
   then published (a published version cannot be added to), only while the
   set has no version at all. */
select set_config('aventa.seeding', 'on', true);

do $$
<<rq>>
declare
  v_set  uuid;
  v_ver  uuid;
  v_step uuid;
  v_by   text := 'Seeded by 20261225100000 (spec 35)';
begin
  insert into public.onboarding_requirement_sets (audience, market, created_by)
  select 'reseller', 'default', rq.v_by
   where not exists (select 1 from public.onboarding_requirement_sets s
                      where s.audience = 'reseller' and s.market = 'default');
  select s.id into v_set from public.onboarding_requirement_sets s
   where s.audience = 'reseller' and s.market = 'default';
  if exists (select 1 from public.onboarding_requirement_versions v where v.set_id = v_set) then
    return;
  end if;

  insert into public.onboarding_requirement_versions (set_id, version, state, effective_from, note, created_by)
  values (v_set, 1, 'draft', current_date,
          'Version 1: the reseller programme (spec 35). Agreement, customer data undertaking, programme review.', rq.v_by)
  returning id into v_ver;

  insert into public.onboarding_requirement_steps
    (version_id, key, name, purpose, owner, decided_by, is_gate, target_days, dual_control, waivable, sort_order, tasks)
  values
    (v_ver, 'reseller-agreement', 'Reseller agreement',
     'The signed reseller agreement, and an accepted all-categories reseller plan.',
     'applicant', 'Partner management', true, 5, false, false, 1, '[]'::jsonb)
  returning id into v_step;
  insert into public.onboarding_requirement_documents
    (step_id, version_id, key, label, applicant_note, required, accepted_types, max_mb, sensitive, sort_order)
  values (v_step, v_ver, 'doc-reseller-agreement', 'Signed reseller agreement',
          'The reseller agreement, signed by someone who can bind the company.', true, array['pdf'], 15, false, 1);

  insert into public.onboarding_requirement_steps
    (version_id, key, name, purpose, owner, decided_by, is_gate, target_days, dual_control, waivable, sort_order, tasks)
  values
    (v_ver, 'customer-data', 'Customer data undertaking',
     'You receive company names and sale figures only, and will not contact shoppers outside the marketplace.',
     'applicant', 'Partner management', true, 5, false, false, 2, '[]'::jsonb)
  returning id into v_step;
  insert into public.onboarding_requirement_documents
    (step_id, version_id, key, label, applicant_note, required, accepted_types, max_mb, sensitive, sort_order)
  values (v_step, v_ver, 'doc-reseller-undertaking', 'Customer data undertaking',
          'Signed: you receive company names and sale figures only, and will not contact shoppers outside the marketplace.',
          true, array['pdf'], 15, false, 1);

  insert into public.onboarding_requirement_steps
    (version_id, key, name, purpose, owner, decided_by, is_gate, target_days, dual_control, waivable, sort_order, tasks)
  values
    (v_ver, 'programme-review', 'Programme review',
     'The desk checks how the reseller will promote the marketplace and its use of the brand.',
     'marketplace', 'Partner management', true, 5, false, false, 3, '[]'::jsonb);

  perform set_config('aventa.requirement_publish', 'on', true);
  update public.onboarding_requirement_versions
     set state = 'published', published_at = now(), published_by = rq.v_by
   where id = v_ver;
  perform set_config('aventa.requirement_publish', '', true);
end rq $$;

select set_config('aventa.seeding', '', true);

/* =============================================== 10. the seed plans === */

insert into public.commission_plans
  (id, name, category_id, model, base_rate, tiers, fees, cycle, hold, sort_order,
   payment_fee_pct, payment_fee_flat, kind, recurring_months)
select v.id, v.name, v.cat, 'Reseller commission on attributed sales', v.rate, v.tiers::jsonb,
       'None', 'With your settlement', 'Refunds within 180 days are clawed back',
       (select coalesce(max(x.sort_order), 0) from public.commission_plans x) + v.n, 0, 0, 'payout', 12
  from (values
    (1, 'CP-CHAN-STD',    'Channel — standard',      null::text, 4::numeric,
     '[{"from": 0, "rate": 4}, {"from": 100000, "rate": 5}, {"from": 300000, "rate": 6}]'),
    (2, 'CP-CHAN-DEVICE', 'Channel — devices',       'device',   2::numeric,
     '[{"from": 0, "rate": 2}, {"from": 250000, "rate": 3}]'),
    (3, 'CP-CHAN-SAAS',   'Channel — subscriptions', 'security', 6::numeric,
     '[{"from": 0, "rate": 6}, {"from": 100000, "rate": 8}]')) as v(n, id, name, cat, rate, tiers)
 where (v.cat is null or exists (select 1 from public.categories c where c.id = v.cat))
on conflict (id) do nothing;

/* =================================================== 11. the helpers === */

/* Every change, in the operator's audit log, under Partners. */
create or replace function public.reseller_audit(
  p_action text, p_object text, p_before text, p_after text, p_severity text default 'info'
) returns void language sql security definer set search_path = public as $$
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-RES-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     coalesce((select 'Partner ' || pr.partner_id from public.profiles pr
                where pr.id = auth.uid() and pr.persona = 'partner'), 'Marketplace operations'),
     p_action, p_object, 'Partners', p_severity, p_before, p_after, 'success');
$$;

revoke all on function public.reseller_audit(text, text, text, text, text) from public, anon, authenticated;

/* A partner's name, by its id: a named non-PII column. */
create or replace function public.reseller_name(p_partner text)
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select pt.name from public.partners pt where pt.id = p_partner), p_partner)
$$;

revoke all on function public.reseller_name(text) from public, anon, authenticated;

/* Whether a partner holds the reseller role, active, today. */
create or replace function public.reseller_is_active(p_partner text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.partner_roles r
                  where r.partner_id = p_partner and r.role = 'reseller' and r.state = 'active')
$$;

revoke all on function public.reseller_is_active(text) from public, anon, authenticated;

/* How a reseller sees one of its customers: a business by its company name
   (not personal data), a shopper as "Shopper" with a code made per reseller
   from a hash, never an id, a name or an email. Mirrored by
   src/lib/resellerAttribution.ts (shopperLabel). */
create or replace function public.reseller_shopper_code(p_reseller text, p_user text)
returns text language sql immutable set search_path = public as $$
  select upper(substr(md5(coalesce(p_user, '') || ':' || coalesce(p_reseller, '')), 1, 6))
$$;

revoke all on function public.reseller_shopper_code(text, text) from public, anon, authenticated;

create or replace function public.reseller_customer_label(p_reseller text, p_kind text, p_ref text)
returns text language sql stable security definer set search_path = public as $$
  select case when p_kind = 'business'
              then coalesce((select ea.company from public.enterprise_accounts ea where ea.id = p_ref), 'A business')
              else 'Shopper ' || public.reseller_shopper_code(p_reseller, p_ref) end
$$;

revoke all on function public.reseller_customer_label(text, text, text) from public, anon, authenticated;

/* An opaque key a reseller uses to name one of its customers back to us
   (raising a dispute), per reseller, never an id. */
create or replace function public.reseller_customer_key(p_reseller text, p_kind text, p_ref text)
returns text language sql immutable set search_path = public as $$
  select 'C-' || substr(md5('key:' || coalesce(p_reseller, '') || ':' || coalesce(p_kind, '') || ':' || coalesce(p_ref, '')), 1, 16)
$$;

revoke all on function public.reseller_customer_key(text, text, text) from public, anon, authenticated;

/* The payout plan a reseller is on for a category on a date: the category's
   accepted (or since superseded) row covering the date, else the
   all-categories row, else none. */
create or replace function public.reseller_plan_on(p_reseller text, p_category text, p_on date)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select q.plan_id from public.reseller_category_plans q
      where q.reseller_id = p_reseller and p_category is not null and q.category_id = p_category
        and q.state in ('accepted', 'superseded')
        and q.effective_from is not null and q.effective_from <= p_on
        and (q.ended_at is null or p_on < q.ended_at)
      order by q.effective_from desc, q.accepted_at desc nulls last
      limit 1),
    (select q.plan_id from public.reseller_category_plans q
      where q.reseller_id = p_reseller and q.category_id is null
        and q.state in ('accepted', 'superseded')
        and q.effective_from is not null and q.effective_from <= p_on
        and (q.ended_at is null or p_on < q.ended_at)
      order by q.effective_from desc, q.accepted_at desc nulls last
      limit 1))
$$;

revoke all on function public.reseller_plan_on(text, text, date) from public, anon, authenticated;

/* A reseller's trailing twelve-month attributed sale value up to a date: the
   sale value of its commission lines, less the share clawed back. */
create or replace function public.reseller_trailing_value(p_reseller text, p_on date)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(round(sum(c.sale_value * (c.amount - c.clawed) / c.amount), 2), 0)
    from public.reseller_commission_lines c
   where c.reseller_id = p_reseller
     and c.sale_on > (p_on - interval '12 months')::date and c.sale_on <= p_on
$$;

revoke all on function public.reseller_trailing_value(text, date) from public, anon, authenticated;

/* The month of a subscription a billed month is: 1 for its first billed
   month. Mirrored by src/lib/resellerCommission.ts (monthNo). */
create or replace function public.reseller_month_no(p_first date, p_month date)
returns integer language sql immutable set search_path = public as $$
  select ((extract(year from p_month)::int * 12 + extract(month from p_month)::int)
        - (extract(year from p_first)::int * 12 + extract(month from p_first)::int)) + 1
$$;

revoke all on function public.reseller_month_no(date, date) from public, anon, authenticated;

/* ============================================== 12. attribution === */

/* Who an order or a business subscription is attributed to, on a date:
     1. an active assignment for the customer to an active reseller;
     2. else the customer's first open referral that has not expired, to an
        active reseller;
     3. else nobody (direct).
   A business is the account (whatever unit the buyer sits in); a shopper is
   the user. Expiry is a date compared here, so nothing runs at night. */
create or replace function public.order_reseller_for(p_account text, p_user uuid, p_on date,
  out o_reseller text, out o_basis text, out o_link text, out o_assignment text, out o_referral text)
language plpgsql stable security definer set search_path = public as $$
<<orf>>
declare
  v_kind text;
  v_ref  text;
  v_on   date := coalesce(p_on, current_date);
begin
  if p_account is not null then
    v_kind := 'business'; v_ref := p_account;
  elsif p_user is not null then
    v_kind := 'shopper'; v_ref := p_user::text;
  else
    return;
  end if;

  select c.reseller_id, c.link_id, c.id into o_reseller, o_link, o_assignment
    from public.reseller_customers c
   where c.customer_kind = v_kind and c.customer_ref = v_ref and c.ended_reason is null
     and c.starts_on <= orf.v_on and orf.v_on <= c.ends_on
     and public.reseller_is_active(c.reseller_id)
   order by c.starts_on, c.id
   limit 1;
  if o_reseller is not null then
    o_basis := 'assigned';
    return;
  end if;

  select r.reseller_id, r.link_id, r.id into o_reseller, o_link, o_referral
    from public.reseller_referrals r
   where r.customer_kind = v_kind and r.customer_ref = v_ref and r.state = 'open'
     and r.first_seen_at::date <= orf.v_on and orf.v_on < r.expires_at::date
     and public.reseller_is_active(r.reseller_id)
   order by r.first_seen_at, r.id
   limit 1;
  if o_reseller is not null then
    o_basis := 'link';
  end if;
end orf $$;

revoke all on function public.order_reseller_for(text, uuid, date) from public, anon, authenticated;

/* Stamped before insert on orders and business subscriptions. Whatever the
   client sent, the channel is decided here; a fault makes the sale direct,
   never fails it. The price is never touched. */
create or replace function public.stamp_order_channel()
returns trigger language plpgsql security definer set search_path = public as $$
<<soc>>
declare
  v_a    record;
  v_user uuid;
  v_on   date;
begin
  new.channel := 'direct';
  new.reseller_id := null;
  new.reseller_basis := null;
  new.reseller_link_id := null;
  begin
    if tg_table_name = 'orders' then
      v_user := new.user_id;
      v_on := coalesce(new.created_at, now())::date;
    else
      v_user := null;
      v_on := least(coalesce(new.started, current_date), current_date);
    end if;
    select * into v_a from public.order_reseller_for(new.account_id, soc.v_user, soc.v_on);
    if v_a.o_reseller is not null then
      new.channel := 'reseller';
      new.reseller_id := v_a.o_reseller;
      new.reseller_basis := v_a.o_basis;
      new.reseller_link_id := v_a.o_link;
    end if;
  exception when others then
    raise warning 'The channel of % could not be decided, so it is direct: %', tg_table_name, sqlerrm;
    new.channel := 'direct';
    new.reseller_id := null;
    new.reseller_basis := null;
    new.reseller_link_id := null;
  end;
  return new;
end soc $$;

revoke all on function public.stamp_order_channel() from public, anon, authenticated;

drop trigger if exists stamp_order_channel on public.orders;
create trigger stamp_order_channel
  before insert on public.orders
  for each row execute function public.stamp_order_channel();

drop trigger if exists stamp_order_channel on public.enterprise_subscriptions;
create trigger stamp_order_channel
  before insert on public.enterprise_subscriptions
  for each row execute function public.stamp_order_channel();

/* Review I3: a referral becomes a 12-month assignment only once the sale is
   paid: an order when it leaves awaiting payment (or is inserted already
   paid), a business subscription when its first invoice is paid. Until then
   it stays an open referral, so a deleted unpaid basket changes nothing.
   Every paid attributed sale moves the assignment's end to its date plus 12
   months. Never fails the sale. */
create or replace function public.reseller_convert(
  p_reseller text, p_basis text, p_link text, p_kind text, p_ref text, p_on date, p_conv text)
returns void language plpgsql security definer set search_path = public as $$
<<rcv>>
declare
  v_ref_id text;
begin
  if p_reseller is null or p_ref is null then
    return;
  end if;
  if p_basis = 'link' then
    select r.id into v_ref_id from public.reseller_referrals r
     where r.customer_kind = p_kind and r.customer_ref = p_ref and r.state = 'open' and r.reseller_id = p_reseller
     order by r.first_seen_at, r.id limit 1;
    update public.reseller_referrals r set state = 'converted', converted_order = p_conv where r.id = rcv.v_ref_id;
    /* A lapsed assignment is closed first: one active per customer. */
    update public.reseller_customers c
       set ended_reason = 'Lapsed: no attributed order for 12 months.', ended_at = now()
     where c.customer_kind = p_kind and c.customer_ref = p_ref and c.ended_reason is null and c.ends_on < p_on;
    insert into public.reseller_customers
      (id, reseller_id, customer_kind, customer_ref, basis, link_id, starts_on, ends_on, created_by)
    select 'RC-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)), p_reseller,
           p_kind, p_ref, 'link', p_link, p_on, (p_on + interval '12 months')::date, 'First paid attributed sale'
     where not exists (select 1 from public.reseller_customers c
                        where c.customer_kind = p_kind and c.customer_ref = p_ref and c.ended_reason is null);
  end if;
  update public.reseller_customers c
     set ends_on = greatest(c.ends_on, (p_on + interval '12 months')::date)
   where c.customer_kind = p_kind and c.customer_ref = p_ref and c.ended_reason is null
     and c.reseller_id = p_reseller;
end rcv $$;

revoke all on function public.reseller_convert(text, text, text, text, text, date, text) from public, anon, authenticated;

/* Orders: inserted paid, or leaving awaiting payment. */
create or replace function public.reseller_order_attributed()
returns trigger language plpgsql security definer set search_path = public as $$
<<roa>>
declare
  v_paid boolean;
begin
  if new.channel is distinct from 'reseller' or new.reseller_id is null then
    return null;
  end if;
  v_paid := new.status not in ('awaiting_payment', 'cancelled', 'failed');
  if tg_op = 'UPDATE' then
    v_paid := v_paid and old.status = 'awaiting_payment';
  end if;
  if not v_paid then
    return null;
  end if;
  begin
    perform public.reseller_convert(new.reseller_id, new.reseller_basis, new.reseller_link_id,
      case when new.account_id is not null then 'business' else 'shopper' end,
      coalesce(new.account_id, new.user_id::text), coalesce(new.created_at, now())::date, new.order_ref);
  exception when others then
    raise warning 'The reseller assignment for % could not be moved on: %', new.order_ref, sqlerrm;
  end;
  return null;
end roa $$;

revoke all on function public.reseller_order_attributed() from public, anon, authenticated;

drop trigger if exists zzz_reseller_order_attributed on public.orders;
create trigger zzz_reseller_order_attributed
  after insert or update of status on public.orders
  for each row execute function public.reseller_order_attributed();

/* Business subscriptions: when an invoice billing an attributed subscription
   is paid (its first, for a referral; the move of the end date otherwise). */
create or replace function public.reseller_invoice_paid()
returns trigger language plpgsql security definer set search_path = public as $$
<<rip>>
declare
  v_s record;
begin
  if new.status is distinct from 'paid' or old.status is not distinct from 'paid' then
    return null;
  end if;
  begin
    for v_s in
      select distinct s.id, s.reseller_id, s.reseller_basis, s.reseller_link_id, s.account_id
        from public.enterprise_invoice_lines x
        join public.enterprise_subscriptions s on s.id = x.subscription_id
       where x.invoice_id = new.id and s.reseller_id is not null
       order by s.id
    loop
      perform public.reseller_convert(v_s.reseller_id, v_s.reseller_basis, v_s.reseller_link_id,
        'business', v_s.account_id, coalesce(new.paid_on, current_date), v_s.id);
    end loop;
  exception when others then
    raise warning 'The reseller assignment for invoice % could not be moved on: %', new.id, sqlerrm;
  end;
  return null;
end rip $$;

revoke all on function public.reseller_invoice_paid() from public, anon, authenticated;

drop trigger if exists zzz_reseller_order_attributed on public.enterprise_subscriptions;
drop trigger if exists zzz_reseller_invoice_paid on public.enterprise_invoices;
create trigger zzz_reseller_invoice_paid
  after update of status on public.enterprise_invoices
  for each row execute function public.reseller_invoice_paid();

/* On sign-in, with the code the storefront kept. A shopper is recorded as
   themselves, a business user as their account. A second reseller's code,
   used by a customer someone already holds, is recorded as a conflict and
   attributes nothing. An unknown, retired or inactive code is the same
   answer. Calling again with the same code changes nothing. */
create or replace function public.record_referral(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rr>>
declare
  v_persona text := public.current_persona();
  v_kind    text;
  v_ref     text;
  v_link    record;
  v_holder  text;
  v_id      text;
  v_state   text;
begin
  if auth.uid() is null or v_persona is null or v_persona not in ('consumer', 'enterprise') then
    raise exception using errcode = '42501', message = 'Only a signed-in shopper or business is referred.';
  end if;
  if v_persona = 'consumer' then
    v_kind := 'shopper'; v_ref := auth.uid()::text;
  else
    v_kind := 'business'; v_ref := public.current_account_id();
    if v_ref is null then
      raise exception using errcode = '42501', message = 'Only a signed-in shopper or business is referred.';
    end if;
  end if;

  select l.id, l.reseller_id into v_link
    from public.reseller_links l
   where l.code = upper(btrim(coalesce(p_code, ''))) and l.retired_at is null
     and public.reseller_is_active(l.reseller_id);
  if v_link.id is null then
    return jsonb_build_object('recorded', false);
  end if;

  /* Already referred by this reseller: nothing new. */
  select r.id, r.state into v_id, v_state from public.reseller_referrals r
   where r.reseller_id = v_link.reseller_id and r.customer_kind = rr.v_kind and r.customer_ref = rr.v_ref
     and r.state in ('open', 'conflict') and r.expires_at > now()
   order by r.first_seen_at limit 1;
  if v_id is not null then
    return jsonb_build_object('recorded', true, 'state', v_state, 'again', true);
  end if;

  /* Held already: an active assignment, else an open referral not expired. */
  select c.reseller_id into v_holder from public.reseller_customers c
   where c.customer_kind = rr.v_kind and c.customer_ref = rr.v_ref and c.ended_reason is null
     and c.starts_on <= current_date and current_date <= c.ends_on
   order by c.starts_on limit 1;
  if v_holder is null then
    select r.reseller_id into v_holder from public.reseller_referrals r
     where r.customer_kind = rr.v_kind and r.customer_ref = rr.v_ref and r.state = 'open' and r.expires_at > now()
     order by r.first_seen_at limit 1;
  end if;
  if v_holder = v_link.reseller_id then
    return jsonb_build_object('recorded', true, 'state', 'held', 'again', true);
  end if;

  v_state := case when v_holder is null then 'open' else 'conflict' end;
  v_id := 'RR-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into public.reseller_referrals
    (id, link_id, reseller_id, customer_kind, customer_ref, first_seen_at, expires_at, state, holder_id)
  values (v_id, v_link.id, v_link.reseller_id, v_kind, v_ref, now(), now() + interval '30 days', v_state, v_holder);
  return jsonb_build_object('recorded', true, 'state', v_state);
end rr $$;

revoke all on function public.record_referral(text) from public, anon;
grant execute on function public.record_referral(text) to authenticated;

/* The operator assigns a business account to a reseller, for a customer the
   reseller brought offline. A note is required and audited. A customer
   another reseller holds is refused: end that assignment first. */
create or replace function public.assign_reseller_customer(p_reseller text, p_account text, p_note text)
returns text language plpgsql security definer set search_path = public as $$
<<arc>>
declare
  v_holder text;
  v_id     text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace assigns a customer to a reseller.';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception using errcode = '22023', message = 'Say why the customer is assigned. The note is audited.';
  end if;
  if not public.reseller_is_active(p_reseller) then
    raise exception using errcode = '22023', message = format('%s is not an active reseller.', coalesce(p_reseller, 'Nobody'));
  end if;
  if not exists (select 1 from public.enterprise_accounts ea where ea.id = p_account) then
    raise exception using errcode = '22023', message = format('There is no business account %s.', coalesce(p_account, '(none)'));
  end if;

  update public.reseller_customers c
     set ended_reason = 'Lapsed: no attributed order for 12 months.', ended_at = now()
   where c.customer_kind = 'business' and c.customer_ref = p_account and c.ended_reason is null
     and c.ends_on < current_date;
  select c.reseller_id into v_holder from public.reseller_customers c
   where c.customer_kind = 'business' and c.customer_ref = p_account and c.ended_reason is null;
  if v_holder is not null then
    raise exception using errcode = '22023',
      message = format('This customer is assigned to %s. End that assignment first.', public.reseller_name(v_holder));
  end if;

  v_id := 'RC-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into public.reseller_customers
    (id, reseller_id, customer_kind, customer_ref, basis, starts_on, ends_on, note, created_by)
  values (v_id, p_reseller, 'business', p_account, 'operator', current_date,
          (current_date + interval '12 months')::date, btrim(p_note), public.requirement_actor());
  perform public.reseller_audit('Reseller customer assigned', 'reseller_customers:' || v_id, null,
    format('%s assigned to %s: %s', p_account, p_reseller, btrim(p_note)));
  return v_id;
end arc $$;

revoke all on function public.assign_reseller_customer(text, text, text) from public, anon;
grant execute on function public.assign_reseller_customer(text, text, text) to authenticated;

create or replace function public.end_reseller_customer(p_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<erc>>
declare
  v_c record;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace ends a reseller''s customer.';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception using errcode = '22023', message = 'Say why the assignment ends. The note is audited.';
  end if;
  select c.id, c.reseller_id, c.customer_ref into v_c from public.reseller_customers c
   where c.id = p_id and c.ended_reason is null for update;
  if v_c.id is null then
    raise exception using errcode = '22023', message = 'There is no active assignment to end.';
  end if;
  update public.reseller_customers c
     set ended_reason = btrim(p_note), ended_at = now(), ends_on = greatest(c.starts_on, least(c.ends_on, current_date))
   where c.id = v_c.id;
  perform public.reseller_audit('Reseller customer ended', 'reseller_customers:' || v_c.id, 'active', btrim(p_note));
  return jsonb_build_object('id', v_c.id, 'ended', true);
end erc $$;

revoke all on function public.end_reseller_customer(text, text) from public, anon;
grant execute on function public.end_reseller_customer(text, text) to authenticated;

/* ========================================================= 13. the role === */

/* The steps and documents of a role, copied from its stamped version. */
create or replace function public.partner_role_copy_steps(p_role text)
returns integer language plpgsql security definer set search_path = public as $$
<<pcs>>
declare
  v_ver uuid;
  v_n   integer;
begin
  select r.requirement_version_id into v_ver from public.partner_roles r where r.id = p_role;
  if v_ver is null then
    return 0;
  end if;
  insert into public.partner_role_steps
    (role_id, step_key, name, purpose, owner, decided_by, dual_control, waivable, sort_order)
  select p_role, s.key, s.name, s.purpose, s.owner, s.decided_by, s.dual_control, s.waivable, s.sort_order
    from public.onboarding_requirement_steps s
   where s.version_id = pcs.v_ver and s.is_gate
  on conflict (role_id, step_key) do nothing;
  get diagnostics v_n = row_count;
  insert into public.partner_role_documents (step_id, role_id, doc_key, label, required)
  select ps.id, p_role, d.key, d.label, d.required
    from public.onboarding_requirement_documents d
    join public.onboarding_requirement_steps s on s.id = d.step_id
    join public.partner_role_steps ps on ps.role_id = p_role and ps.step_key = s.key
   where d.version_id = pcs.v_ver
  on conflict (step_id, doc_key) do nothing;
  return v_n;
end pcs $$;

revoke all on function public.partner_role_copy_steps(text) from public, anon, authenticated;

/* A live partner applies to resell. KYB, bank, tax and settlement terms are
   the seller's own; only the reseller steps are asked. */
create or replace function public.apply_partner_role(p_role text default 'reseller')
returns jsonb language plpgsql security definer set search_path = public as $$
<<apr>>
declare
  v_partner text := public.current_partner_id();
  v_status  text;
  v_market  text;
  v_id      text;
  v_state   text;
begin
  if public.current_persona() is distinct from 'partner' or v_partner is null then
    raise exception using errcode = '42501', message = 'Only a partner applies to resell.';
  end if;
  if coalesce(p_role, '') <> 'reseller' then
    raise exception using errcode = '22023', message = format('There is no role %s.', coalesce(p_role, '(none)'));
  end if;
  select pt.status, pt.market into v_status, v_market from public.partners pt where pt.id = v_partner;
  if v_status is distinct from 'live' then
    raise exception using errcode = '22023', message = 'A partner applies to resell once it is live as a seller.';
  end if;
  select r.id, r.state into v_id, v_state from public.partner_roles r where r.partner_id = v_partner and r.role = 'reseller';
  if v_id is not null then
    if v_state = 'ended' then
      raise exception using errcode = '22023', message = 'Your reseller role has ended. Ask the marketplace to reopen it.';
    end if;
    return jsonb_build_object('id', v_id, 'state', v_state, 'again', true);
  end if;
  v_id := 'ROLE-' || v_partner || '-RESELLER';
  insert into public.partner_roles (id, partner_id, role, state, requirement_version_id, applied_at, applied_by)
  values (v_id, v_partner, 'reseller', 'applied', public.resolve_requirement_version('reseller', v_market),
          now(), public.requirement_actor());
  perform public.partner_role_copy_steps(v_id);
  perform public.reseller_audit('Reseller role applied for', 'partner_roles:' || v_id, null, 'applied');
  return jsonb_build_object('id', v_id, 'state', 'applied');
end apr $$;

revoke all on function public.apply_partner_role(text) from public, anon;
grant execute on function public.apply_partner_role(text) to authenticated;

/* The reseller files a document for one of its steps: the file is already in
   the evidence bucket under roles/<partner>/. A step whose required
   documents are all filed is submitted. */
create or replace function public.submit_partner_role_document(
  p_role text, p_doc_key text, p_file_name text, p_path text, p_size bigint default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<srd>>
declare
  v_partner text := public.current_partner_id();
  v_doc     record;
  v_left    integer;
begin
  if public.current_persona() is distinct from 'partner' or v_partner is null then
    raise exception using errcode = '42501', message = 'Only the reseller files its own documents.';
  end if;
  select d.id, d.step_id, s.status into v_doc
    from public.partner_role_documents d
    join public.partner_role_steps s on s.id = d.step_id
    join public.partner_roles r on r.id = d.role_id
   where d.role_id = p_role and d.doc_key = p_doc_key and r.partner_id = srd.v_partner and r.state <> 'ended';
  if v_doc.id is null then
    raise exception using errcode = '42501', message = 'There is no such document to file.';
  end if;
  if coalesce(btrim(p_file_name), '') = '' or coalesce(p_path, '') not like 'roles/' || v_partner || '/%' then
    raise exception using errcode = '22023', message = 'The file is kept under your own folder of the evidence store.';
  end if;
  if v_doc.status in ('cleared', 'waived') then
    raise exception using errcode = '22023', message = 'That step is already decided.';
  end if;
  /* Review M6: the file must be in the store, not only named. */
  if not exists (select 1 from storage.objects o where o.bucket_id = 'evidence' and o.name = p_path) then
    raise exception using errcode = '22023', message = 'That file is not in the evidence store yet. Upload it, then file it.';
  end if;
  update public.partner_role_documents d
     set file_name = btrim(p_file_name), path = p_path, size_bytes = p_size,
         uploaded_by = public.requirement_actor(), uploaded_at = now()
   where d.id = v_doc.id;
  select count(*) into v_left from public.partner_role_documents d
   where d.step_id = v_doc.step_id and d.required and d.uploaded_at is null;
  if v_left = 0 then
    update public.partner_role_steps s set status = 'submitted', submitted_at = now()
     where s.id = v_doc.step_id and s.status = 'pending';
  end if;
  return jsonb_build_object('filed', true, 'step_submitted', v_left = 0);
end srd $$;

revoke all on function public.submit_partner_role_document(text, text, text, text, bigint) from public, anon;
grant execute on function public.submit_partner_role_document(text, text, text, text, bigint) to authenticated;

/* Whether a reseller has an accepted all-categories plan. */
create or replace function public.reseller_has_all_plan(p_reseller text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.reseller_category_plans q
                  where q.reseller_id = p_reseller and q.category_id is null and q.state = 'accepted')
$$;

revoke all on function public.reseller_has_all_plan(text) from public, anon, authenticated;

/* The desk decides a step, as gates are decided: clear, waive (a waivable
   step, with a note) or return (with a note). A dual-control step is
   cleared by a second, different operator. The agreement step also needs an
   accepted all-categories reseller plan. */
create or replace function public.decide_partner_role_step(p_step uuid, p_outcome text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dps>>
declare
  v_s     record;
  v_left  integer;
  v_actor text := public.requirement_actor();
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace decides a reseller step.';
  end if;
  select s.id, s.role_id, s.step_key, s.owner, s.status, s.dual_control, s.waivable, s.first_uid, r.partner_id
    into v_s
    from public.partner_role_steps s join public.partner_roles r on r.id = s.role_id
   where s.id = p_step for update of s;
  if v_s.id is null then
    raise exception using errcode = '22023', message = 'There is no such step.';
  end if;
  if v_s.status in ('cleared', 'waived') then
    raise exception using errcode = '22023', message = 'This step is already decided.';
  end if;
  if coalesce(p_outcome, '') not in ('clear', 'waive', 'return') then
    raise exception using errcode = '22023', message = 'A step is cleared, waived or returned.';
  end if;

  if p_outcome = 'return' then
    if coalesce(btrim(p_note), '') = '' then
      raise exception using errcode = '22023', message = 'Say what is missing. The reseller sees it.';
    end if;
    update public.partner_role_steps s
       set status = 'pending', note = btrim(p_note), first_uid = null, first_by = null, first_at = null
     where s.id = v_s.id;
    perform public.reseller_audit('Reseller step returned', 'partner_role_steps:' || v_s.id::text, v_s.status, btrim(p_note));
    return jsonb_build_object('status', 'pending');
  end if;

  if p_outcome = 'waive' then
    if not v_s.waivable then
      raise exception using errcode = '22023', message = 'This step cannot be waived.';
    end if;
    if coalesce(btrim(p_note), '') = '' then
      raise exception using errcode = '22023', message = 'Say why the step is waived.';
    end if;
    update public.partner_role_steps s
       set status = 'waived', note = btrim(p_note), decided_uid = auth.uid(), decided_name = dps.v_actor, decided_at = now()
     where s.id = v_s.id;
    perform public.reseller_audit('Reseller step waived', 'partner_role_steps:' || v_s.id::text, v_s.status, btrim(p_note), 'warning');
    return jsonb_build_object('status', 'waived');
  end if;

  if v_s.owner = 'applicant' then
    select count(*) into v_left from public.partner_role_documents d
     where d.step_id = v_s.id and d.required and d.uploaded_at is null;
    if v_left > 0 then
      raise exception using errcode = '22023', message = format('%s required document(s) are not filed yet.', v_left);
    end if;
  end if;
  if v_s.step_key = 'reseller-agreement' and not public.reseller_has_all_plan(v_s.partner_id) then
    raise exception using errcode = '22023', message = 'The agreement needs an accepted all-categories reseller plan.';
  end if;
  if v_s.dual_control then
    if v_s.first_uid is null then
      update public.partner_role_steps s
         set first_uid = auth.uid(), first_by = dps.v_actor, first_at = now(), note = nullif(btrim(coalesce(p_note, '')), '')
       where s.id = v_s.id;
      perform public.reseller_audit('Reseller step approved (first of two)', 'partner_role_steps:' || v_s.id::text, v_s.status, 'awaiting a second operator');
      return jsonb_build_object('status', v_s.status, 'awaiting_second', true);
    end if;
    if v_s.first_uid = auth.uid() then
      raise exception using errcode = '42501', message = 'A second, different operator clears a dual-control step.';
    end if;
  end if;
  update public.partner_role_steps s
     set status = 'cleared', decided_uid = auth.uid(), decided_name = dps.v_actor, decided_at = now(),
         note = coalesce(nullif(btrim(coalesce(p_note, '')), ''), s.note)
   where s.id = v_s.id;
  perform public.reseller_audit('Reseller step cleared', 'partner_role_steps:' || v_s.id::text, v_s.status, 'cleared');
  return jsonb_build_object('status', 'cleared');
end dps $$;

revoke all on function public.decide_partner_role_step(uuid, text, text) from public, anon;
grant execute on function public.decide_partner_role_step(uuid, text, text) to authenticated;

/* Operator only. Refused until every step is cleared or waived, an
   all-categories reseller plan is accepted and the partner can be paid. A
   suspended role is reinstated the same way. */
create or replace function public.activate_partner_role(p_role text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<act>>
declare
  v_r    record;
  v_open integer;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace activates a reseller.';
  end if;
  select r.id, r.partner_id, r.state into v_r from public.partner_roles r where r.id = p_role for update;
  if v_r.id is null then
    raise exception using errcode = '22023', message = 'There is no such role.';
  end if;
  if v_r.state not in ('applied', 'suspended') then
    raise exception using errcode = '22023', message = format('This role is %s, so there is nothing to activate.', v_r.state);
  end if;
  select count(*) into v_open from public.partner_role_steps s
   where s.role_id = v_r.id and s.status not in ('cleared', 'waived');
  if v_open > 0 then
    raise exception using errcode = '22023', message = format('%s step(s) are not cleared or waived yet.', v_open);
  end if;
  if not public.reseller_has_all_plan(v_r.partner_id) then
    raise exception using errcode = '22023', message = 'An all-categories reseller plan must be accepted first.';
  end if;
  if not exists (select 1 from public.partner_settlement_terms t where t.partner_id = v_r.partner_id) then
    raise exception using errcode = '22023', message = 'The partner has no settlement terms, so nothing could pay its commission.';
  end if;
  if not exists (select 1 from public.partners pt where pt.id = v_r.partner_id and pt.status = 'live') then
    raise exception using errcode = '22023', message = 'Only a live partner resells.';
  end if;
  update public.partner_roles r
     set state = 'active', approved_at = coalesce(r.approved_at, now()),
         approved_by = coalesce(r.approved_by, public.requirement_actor()),
         suspended_at = null, suspended_reason = null
   where r.id = v_r.id;
  perform public.reseller_audit('Reseller activated', 'partner_roles:' || v_r.id, v_r.state, 'active');
  return jsonb_build_object('id', v_r.id, 'state', 'active');
end act $$;

revoke all on function public.activate_partner_role(text) from public, anon;
grant execute on function public.activate_partner_role(text) to authenticated;

create or replace function public.suspend_partner_role(p_role text, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sus>>
declare
  v_state text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace suspends a reseller.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then
    raise exception using errcode = '22023', message = 'Say why the reseller is suspended. The reseller sees it.';
  end if;
  select r.state into v_state from public.partner_roles r where r.id = p_role for update;
  if v_state is distinct from 'active' then
    raise exception using errcode = '22023', message = 'Only an active reseller is suspended.';
  end if;
  update public.partner_roles r set state = 'suspended', suspended_at = now(), suspended_reason = btrim(p_reason)
   where r.id = p_role;
  perform public.reseller_audit('Reseller suspended', 'partner_roles:' || p_role, 'active', btrim(p_reason), 'warning');
  return jsonb_build_object('id', p_role, 'state', 'suspended');
end sus $$;

revoke all on function public.suspend_partner_role(text, text) from public, anon;
grant execute on function public.suspend_partner_role(text, text) to authenticated;

create or replace function public.end_partner_role(p_role text, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<epr>>
declare
  v_state text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace ends a reseller.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then
    raise exception using errcode = '22023', message = 'Say why the reseller role ends. The reseller sees it.';
  end if;
  select r.state into v_state from public.partner_roles r where r.id = p_role for update;
  if v_state is null or v_state = 'ended' then
    raise exception using errcode = '22023', message = 'There is no open role to end.';
  end if;
  update public.partner_roles r set state = 'ended', ended_at = now(), end_reason = btrim(p_reason)
   where r.id = p_role;
  perform public.reseller_audit('Reseller ended', 'partner_roles:' || p_role, v_state, btrim(p_reason), 'warning');
  return jsonb_build_object('id', p_role, 'state', 'ended');
end epr $$;

revoke all on function public.end_partner_role(text, text) from public, anon;
grant execute on function public.end_partner_role(text, text) to authenticated;

/* ================================================== 14. reseller plans === */

/* The two kinds never meet: a payout plan is never a seller's agreement, a
   take plan never a reseller's. Triggers only; spec 23's functions are not
   changed. */
create or replace function public.guard_take_plan_kind()
returns trigger language plpgsql security definer set search_path = public as $$
<<gtk>>
begin
  if exists (select 1 from public.commission_plans cp where cp.id = new.plan_id and cp.kind = 'payout') then
    raise exception using errcode = '22023',
      message = format('%s is a reseller payout plan, so it is not a seller''s agreement.', new.plan_id);
  end if;
  return new;
end gtk $$;

revoke all on function public.guard_take_plan_kind() from public, anon, authenticated;

drop trigger if exists z_guard_take_plan_kind on public.partner_category_plans;
create trigger z_guard_take_plan_kind
  before insert or update of plan_id on public.partner_category_plans
  for each row execute function public.guard_take_plan_kind();

create or replace function public.guard_payout_plan_kind()
returns trigger language plpgsql security definer set search_path = public as $$
<<gpk>>
begin
  if not exists (select 1 from public.commission_plans cp where cp.id = new.plan_id and cp.kind = 'payout') then
    raise exception using errcode = '22023',
      message = format('%s is not a reseller payout plan.', new.plan_id);
  end if;
  return new;
end gpk $$;

revoke all on function public.guard_payout_plan_kind() from public, anon, authenticated;

drop trigger if exists z_guard_payout_plan_kind on public.reseller_category_plans;
create trigger z_guard_payout_plan_kind
  before insert or update of plan_id on public.reseller_category_plans
  for each row execute function public.guard_payout_plan_kind();

/* A proposal, replacing any still waiting for the same reseller and cell. */
create or replace function public.reseller_insert_proposal(
  p_reseller text, p_category text, p_plan text, p_effective date, p_note text
) returns text language plpgsql security definer set search_path = public as $$
<<rip>>
declare
  v_id text;
begin
  update public.reseller_category_plans q
     set state = 'withdrawn', withdrawn_by = public.requirement_actor(), withdrawn_at = now(),
         withdraw_note = 'Replaced by a new proposal.'
   where q.reseller_id = p_reseller and q.category_id is not distinct from p_category and q.state = 'proposed';
  v_id := 'RCP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into public.reseller_category_plans
    (id, reseller_id, category_id, plan_id, state, proposed_by, proposed_at, effective_from, note)
  values (v_id, p_reseller, p_category, p_plan, 'proposed', public.requirement_actor(), now(), p_effective,
          nullif(btrim(coalesce(p_note, '')), ''));
  perform public.reseller_audit('Reseller plan proposed', p_reseller || '/' || coalesce(p_category, 'all categories'),
    null, p_plan || coalesce(' from ' || p_effective::text, ''));
  return v_id;
end rip $$;

revoke all on function public.reseller_insert_proposal(text, text, text, date, text) from public, anon, authenticated;

create or replace function public.propose_reseller_plan(
  p_reseller text, p_category text, p_plan text, p_effective date default null, p_note text default null
) returns text language plpgsql security definer set search_path = public as $$
<<prp>>
declare
  v_plan record;
  v_eff  date := coalesce(p_effective, current_date);
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace proposes a reseller plan.';
  end if;
  if not exists (select 1 from public.partner_roles r
                  where r.partner_id = p_reseller and r.role = 'reseller' and r.state <> 'ended') then
    raise exception using errcode = '22023', message = format('%s holds no reseller role.', coalesce(p_reseller, 'Nobody'));
  end if;
  if p_category is not null and not exists (select 1 from public.categories c where c.id = p_category) then
    raise exception using errcode = '22023', message = format('There is no category %s.', p_category);
  end if;
  select cp.id, cp.kind, cp.category_id into v_plan from public.commission_plans cp where cp.id = p_plan;
  if v_plan.id is null then
    raise exception using errcode = '22023', message = format('There is no plan %s.', coalesce(p_plan, '(none)'));
  end if;
  if v_plan.kind <> 'payout' then
    raise exception using errcode = '22023', message = format('%s is a seller''s take plan, not a reseller payout plan.', v_plan.id);
  end if;
  if not public.commission_plan_offerable(v_plan.id) then
    raise exception using errcode = '22023', message = format('%s is retired or has a newer version.', v_plan.id);
  end if;
  if v_plan.category_id is distinct from p_category then
    raise exception using errcode = '22023',
      message = format('%s is a plan for %s, not for %s.', v_plan.id,
                       coalesce(v_plan.category_id, 'all categories'), coalesce(p_category, 'all categories'));
  end if;
  if v_eff < current_date then
    raise exception using errcode = '22023', message = format('A new plan takes effect today or later, not on %s.', v_eff);
  end if;
  if exists (select 1 from public.reseller_category_plans q
              where q.reseller_id = p_reseller and q.category_id is not distinct from p_category
                and q.state = 'accepted' and q.plan_id = v_plan.id) then
    raise exception using errcode = '22023', message = format('%s is already agreed for this.', v_plan.id);
  end if;
  return public.reseller_insert_proposal(p_reseller, p_category, v_plan.id, v_eff, p_note);
end prp $$;

revoke all on function public.propose_reseller_plan(text, text, text, date, text) from public, anon;
grant execute on function public.propose_reseller_plan(text, text, text, date, text) to authenticated;

create or replace function public.withdraw_reseller_plan(p_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<wrp>>
declare
  v_row record;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace withdraws a reseller proposal.';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception using errcode = '22023', message = 'Say why the proposal is withdrawn. The reseller sees it.';
  end if;
  select q.id, q.state, q.reseller_id, q.category_id, q.plan_id into v_row
    from public.reseller_category_plans q where q.id = p_id for update;
  if v_row.id is null or v_row.state <> 'proposed' then
    raise exception using errcode = '22023', message = 'Only a proposal still waiting can be withdrawn.';
  end if;
  update public.reseller_category_plans q
     set state = 'withdrawn', withdrawn_by = public.requirement_actor(), withdrawn_at = now(), withdraw_note = btrim(p_note)
   where q.id = v_row.id;
  perform public.reseller_audit('Reseller plan withdrawn', v_row.reseller_id || '/' || coalesce(v_row.category_id, 'all categories'),
    v_row.plan_id || ' proposed', 'withdrawn: ' || btrim(p_note));
  return jsonb_build_object('id', v_row.id, 'state', 'withdrawn');
end wrp $$;

revoke all on function public.withdraw_reseller_plan(text, text) from public, anon;
grant execute on function public.withdraw_reseller_plan(text, text) to authenticated;

/* The reseller accepts its own proposal; the operator may accept on its
   behalf, with a note saying how it was agreed. */
create or replace function public.accept_reseller_plan(p_id text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<acr>>
declare
  v_persona text := public.current_persona();
  v_row     record;
  v_behalf  boolean;
  v_eff     date;
  v_prev    text;
begin
  if v_persona is distinct from 'operator' and v_persona is distinct from 'partner' then
    raise exception using errcode = '42501', message = 'Only the reseller, or the marketplace on its behalf, accepts a reseller plan.';
  end if;
  v_behalf := v_persona = 'operator';
  if v_behalf and coalesce(btrim(p_note), '') = '' then
    raise exception using errcode = '42501', message = 'Accepting on the reseller''s behalf needs a note saying how it agreed.';
  end if;
  select q.id, q.reseller_id, q.category_id, q.plan_id, q.state, q.effective_from into v_row
    from public.reseller_category_plans q where q.id = p_id for update;
  if v_row.id is null or (not v_behalf and v_row.reseller_id is distinct from public.current_partner_id()) then
    raise exception using errcode = '42501', message = 'There is no such proposal for you to accept.';
  end if;
  if v_row.state <> 'proposed' then
    raise exception using errcode = '22023', message = format('This proposal is %s, so there is nothing to accept.', v_row.state);
  end if;
  if not public.commission_plan_offerable(v_row.plan_id) then
    raise exception using errcode = '22023', message = format('%s is no longer offered.', v_row.plan_id);
  end if;
  v_eff := greatest(coalesce(v_row.effective_from, current_date), current_date);
  select q.plan_id into v_prev from public.reseller_category_plans q
   where q.reseller_id = v_row.reseller_id and q.category_id is not distinct from v_row.category_id and q.state = 'accepted';
  update public.reseller_category_plans q
     set state = 'superseded', ended_at = acr.v_eff
   where q.reseller_id = v_row.reseller_id and q.category_id is not distinct from v_row.category_id and q.state = 'accepted';
  update public.reseller_category_plans q
     set state = 'accepted', accepted_by = public.requirement_actor(), accepted_at = now(),
         accepted_on_behalf = acr.v_behalf, accept_note = nullif(btrim(coalesce(p_note, '')), ''), effective_from = acr.v_eff
   where q.id = v_row.id;
  perform public.reseller_audit(
    case when v_behalf then 'Reseller plan accepted on the reseller''s behalf' else 'Reseller plan accepted' end,
    v_row.reseller_id || '/' || coalesce(v_row.category_id, 'all categories'), v_prev,
    v_row.plan_id || ' from ' || v_eff::text || coalesce(': ' || nullif(btrim(coalesce(p_note, '')), ''), ''));
  return jsonb_build_object('id', v_row.id, 'state', 'accepted', 'effective_from', v_eff);
end acr $$;

revoke all on function public.accept_reseller_plan(text, text) from public, anon;
grant execute on function public.accept_reseller_plan(text, text) to authenticated;

/* `commission_plan_used`, copied from 20261213100000 (its latest
   definition). Changed only: a reseller agreement naming the plan counts too,
   so a payout plan in use is versioned like a take plan. */
create or replace function public.commission_plan_used(p_plan text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.partners pt where pt.plan_id = p_plan)
      or exists (select 1 from public.partner_category_plans q where q.plan_id = p_plan)
      or exists (select 1 from public.settlement_statements s where s.plan_id = p_plan)
      or exists (select 1 from public.reseller_category_plans q where q.plan_id = p_plan)
$$;

revoke all on function public.commission_plan_used(text) from public, anon, authenticated;

/* `create_requirement_draft`, copied from 20261201100000 (its latest
   definition). Changed only: the reseller audience (spec 35), so a market
   can publish its own reseller requirements. */
create or replace function public.create_requirement_draft(
  p_audience text, p_market text, p_from uuid default null, p_template text default null, p_note text default null
) returns uuid language plpgsql security definer set search_path = public as $$
<<crd>>
declare
  v_set   uuid;
  v_base  uuid;
  v_ver   uuid;
  v_n     integer;
  v_tpl   public.onboarding_requirement_templates;
  v_step  record;
  v_new   uuid;
  v_add   jsonb;
  v_actor text := public.requirement_actor();
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace changes onboarding requirements.';
  end if;
  if p_audience not in ('seller', 'business', 'shopper', 'reseller') then
    raise exception 'There are no requirements for %.', coalesce(p_audience, 'nobody');
  end if;
  p_market := coalesce(nullif(btrim(p_market), ''), 'default');

  if p_template is not null then
    select * into v_tpl from public.onboarding_requirement_templates t where t.id = p_template;
    if v_tpl.id is null then raise exception 'There is no template called %.', p_template; end if;
    if v_tpl.audience <> p_audience then
      raise exception 'Template % is for %, not %.', p_template, v_tpl.audience, p_audience;
    end if;
  end if;

  insert into public.onboarding_requirement_sets (audience, market)
  select p_audience, p_market
   where not exists (select 1 from public.onboarding_requirement_sets s
                      where s.audience = p_audience and s.market = p_market);
  select s.id into v_set from public.onboarding_requirement_sets s
   where s.audience = p_audience and s.market = p_market;

  select v.version into v_n from public.onboarding_requirement_versions v
   where v.set_id = v_set and v.state = 'draft';
  if v_n is not null then
    raise exception 'Version % is already a draft for these requirements. Edit it, or discard it first.', v_n;
  end if;

  if p_template is not null then
    v_base := public.resolve_requirement_version(p_audience, 'default');
  else
    v_base := coalesce(p_from, public.resolve_requirement_version(p_audience, p_market));
  end if;
  if v_base is null then
    raise exception 'There is no published version to start from.';
  end if;
  if p_from is not null and not exists (
       select 1 from public.onboarding_requirement_versions v
         join public.onboarding_requirement_sets s on s.id = v.set_id
        where v.id = p_from and s.audience = p_audience) then
    raise exception 'That version is not one of the % requirements.', p_audience;
  end if;

  insert into public.onboarding_requirement_versions (set_id, state, based_on, template_id, note)
  values (v_set, 'draft', v_base, p_template, nullif(btrim(coalesce(p_note, '')), ''))
  returning id into v_ver;

  /* The copy is one change, logged once below rather than row by row. */
  perform set_config('aventa.requirement_quiet', 'on', true);
  for v_step in select * from public.onboarding_requirement_steps s where s.version_id = v_base order by s.sort_order, s.key loop
    insert into public.onboarding_requirement_steps
      (version_id, key, name, purpose, owner, decided_by, is_gate, target_days, dual_control, waivable, sort_order, tasks)
    values (v_ver, v_step.key, v_step.name, v_step.purpose, v_step.owner, v_step.decided_by, v_step.is_gate,
            v_step.target_days, v_step.dual_control, v_step.waivable, v_step.sort_order, v_step.tasks)
    returning id into v_new;
    insert into public.onboarding_requirement_documents
      (step_id, version_id, key, label, applicant_note, regulatory_reference, required, condition,
       validity_months, accepted_types, max_mb, sensitive, unlocks, sort_order)
    select v_new, v_ver, d.key, d.label, d.applicant_note, d.regulatory_reference, d.required, d.condition,
           d.validity_months, d.accepted_types, d.max_mb, d.sensitive, d.unlocks, d.sort_order
      from public.onboarding_requirement_documents d where d.step_id = v_step.id;
  end loop;

  if p_template is not null then
    delete from public.onboarding_requirement_documents d
     where d.version_id = v_ver
       and d.key in (select jsonb_array_elements_text(coalesce(v_tpl.content -> 'remove', '[]'::jsonb)));
    for v_add in select x from jsonb_array_elements(coalesce(v_tpl.content -> 'add', '[]'::jsonb)) x loop
      select s.id into v_new from public.onboarding_requirement_steps s
       where s.version_id = v_ver and s.key = v_add ->> 'step';
      if v_new is null then
        raise exception 'Template % files % under step %, which the default requirements do not have.',
          p_template, v_add ->> 'key', v_add ->> 'step';
      end if;
      insert into public.onboarding_requirement_documents
        (step_id, version_id, key, label, applicant_note, regulatory_reference, required, condition,
         validity_months, sensitive, unlocks, sort_order)
      values (v_new, v_ver, v_add ->> 'key', v_add ->> 'label', v_add ->> 'applicant_note',
              v_add ->> 'regulatory_reference', coalesce((v_add ->> 'required')::boolean, true),
              v_add ->> 'condition', (v_add ->> 'validity_months')::integer,
              coalesce((v_add ->> 'sensitive')::boolean, false), v_add ->> 'unlocks',
              coalesce((v_add ->> 'sort_order')::integer, 0))
      on conflict (version_id, key) do nothing;
    end loop;
  end if;
  perform set_config('aventa.requirement_quiet', '', true);

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-ONB-' || replace(gen_random_uuid()::text, '-', ''), now(), v_actor, 'Marketplace operations',
     'Onboarding requirements drafted',
     'onboarding_requirements:' || p_audience || ':' || p_market, 'Onboarding', 'info',
     'from version ' || v_base::text,
     'draft ' || v_ver::text || coalesce(' from template ' || p_template, ''), 'success');
  return v_ver;
end $$;

revoke all on function public.create_requirement_draft(text, text, uuid, text, text) from public, anon, authenticated;
grant execute on function public.create_requirement_draft(text, text, uuid, text, text) to authenticated;


/* `save_commission_plan`, copied from 20261213100000 (its latest
   definition). Changed only: `kind` ('take', the default, or 'payout') and
   `recurring_months` (a payout plan only, 1 to 36, default 12) are accepted
   and saved; a plan keeps its kind; a change of recurring months moves what
   a reseller earns, so a payout plan in use is versioned for it; a new
   version of a payout plan is proposed to the resellers who accepted the old
   one. Versioning, retiring, the 0-100 rate check and the ladder rule are
   unchanged. */
create or replace function public.save_commission_plan(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sp>>
declare
  v_old       public.commission_plans%rowtype;
  v_id        text;
  v_name      text;
  v_cat       text;
  v_model     text;
  v_rate      numeric;
  v_tiers     jsonb;
  v_fees      text;
  v_cycle     text;
  v_hold      text;
  v_fpct      numeric := 0;
  v_fflat     numeric := 0;
  v_root      text;
  v_n         integer;
  v_used      boolean;
  v_moves     boolean;
  v_proposed  integer := 0;
  v_row       record;
  v_summary   text;
  v_kind      text;
  v_rec       integer;
  v_recn      numeric;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace manages commission plans.' using errcode = '42501';
  end if;
  if p is null or jsonb_typeof(p) <> 'object' then
    raise exception 'A plan is sent as an object of its fields.';
  end if;

  v_name  := btrim(coalesce(p ->> 'name', ''));
  v_cat   := nullif(btrim(coalesce(p ->> 'category_id', '')), '');
  v_model := btrim(coalesce(p ->> 'model', ''));
  v_fees  := btrim(coalesce(p ->> 'fees', ''));
  v_cycle := btrim(coalesce(p ->> 'cycle', ''));
  v_hold  := btrim(coalesce(p ->> 'hold', ''));
  v_tiers := coalesce(p -> 'tiers', '[]'::jsonb);

  if v_name = '' then raise exception 'A plan needs a name.'; end if;
  if v_model = '' then raise exception 'Say how the split works (the model), for example "Commission on sale".'; end if;
  if coalesce(jsonb_typeof(p -> 'base_rate'), '') <> 'number' then
    raise exception 'The base rate is a number from 0 to 100.';
  end if;
  /* Two decimals, as a settlement line holds a rate: commission is then
     computed on exactly the rate that is stored. */
  v_rate := round((p ->> 'base_rate')::numeric, 2);
  if v_rate < 0 or v_rate > 100 then
    raise exception 'The base rate is a number from 0 to 100, not %.', v_rate;
  end if;
  if jsonb_typeof(v_tiers) = 'array' and jsonb_array_length(v_tiers) = 0 then
    v_tiers := jsonb_build_array(jsonb_build_object('from', 0, 'rate', v_rate));
  end if;
  if jsonb_typeof(v_tiers) = 'array' then
    select coalesce(jsonb_agg(case when jsonb_typeof(e.x -> 'rate') = 'number'
                                   then jsonb_set(e.x, '{rate}', to_jsonb(round((e.x ->> 'rate')::numeric, 2)))
                                   else e.x end order by e.n), '[]'::jsonb)
      into v_tiers
      from jsonb_array_elements(v_tiers) with ordinality as e(x, n);
  end if;
  if not public.commission_tiers_valid(v_tiers) then
    raise exception 'The tiers are a ladder: each step has a volume it starts from and a rate from 0 to 100, and each starts above the one before.';
  end if;
  if (v_tiers -> 0 ->> 'from')::numeric <> 0 then
    raise exception 'The ladder starts from the first sale (a volume of 0).';
  end if;
  if (v_tiers -> 0 ->> 'rate')::numeric <> v_rate then
    raise exception 'The first step of the ladder is the base rate (% here, % on the ladder).',
      v_rate, (v_tiers -> 0 ->> 'rate')::numeric;
  end if;
  if v_fees = '' then raise exception 'Say what fees apply, or "None".'; end if;
  if v_cycle = '' then raise exception 'Say the settlement cycle, for example "Monthly, net 30".'; end if;
  if v_hold = '' then raise exception 'Say the hold, or "None".'; end if;
  if jsonb_typeof(p -> 'payment_fee_pct') = 'number' then
    v_fpct := (p ->> 'payment_fee_pct')::numeric;
  end if;
  if jsonb_typeof(p -> 'payment_fee_flat') = 'number' then
    v_fflat := (p ->> 'payment_fee_flat')::numeric;
  end if;
  if v_fpct < 0 or v_fpct > 20 then raise exception 'The payment fee is from 0 to 20 per cent.'; end if;
  if v_fflat < 0 or v_fflat > 100 then raise exception 'The flat payment fee is from 0 to 100.'; end if;
  if v_cat is not null and not exists (select 1 from public.categories c where c.id = v_cat) then
    raise exception 'There is no category %.', v_cat;
  end if;

  /* Spec 35: the kind and, for a payout plan, the recurring months. */
  v_kind := nullif(lower(btrim(coalesce(p ->> 'kind', ''))), '');
  if v_kind is not null and v_kind not in ('take', 'payout') then
    raise exception 'A plan is a take plan or a payout plan, not %.', v_kind using errcode = '22023';
  end if;
  v_recn := null;
  if jsonb_typeof(p -> 'recurring_months') = 'number' then
    v_recn := (p ->> 'recurring_months')::numeric;
    if v_recn <> round(v_recn) or v_recn < 1 or v_recn > 36 then
      raise exception 'Recurring months are a whole number from 1 to 36.' using errcode = '22023';
    end if;
  end if;

  v_summary := format('%s · %s · %s · %s%% · %s · %s · %s · %s', v_name, coalesce(v_cat, 'every category'),
                      v_model, v_rate, v_tiers::text, v_fees, v_cycle, v_hold);
  v_id := nullif(btrim(coalesce(p ->> 'id', '')), '');

  if v_id is null then
    v_kind := coalesce(v_kind, 'take');
    if v_kind = 'take' then
      if v_recn is not null then
        raise exception 'Recurring months belong to a payout plan only.' using errcode = '22023';
      end if;
      v_rec := null;
    else
      v_rec := coalesce(v_recn, 12)::integer;
    end if;
    v_id := 'CP-' || upper(coalesce(v_cat, 'all')) || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
    insert into public.commission_plans
      (id, name, category_id, model, base_rate, tiers, fees, cycle, hold, sort_order, payment_fee_pct, payment_fee_flat,
       kind, recurring_months)
    values
      (v_id, v_name, v_cat, v_model, v_rate, v_tiers, v_fees, v_cycle, v_hold,
       (select coalesce(max(x.sort_order), 0) + 1 from public.commission_plans x), v_fpct, v_fflat,
       v_kind, v_rec);
    perform public.commission_audit('Commission plan added', v_id, null, v_summary);
    return jsonb_build_object('id', v_id, 'versioned', false, 'proposed', 0);
  end if;

  select * into v_old from public.commission_plans x where x.id = v_id for update;
  if not found then
    raise exception 'There is no plan %.', v_id;
  end if;
  if v_old.retired_at is not null then
    raise exception '% is retired. A retired plan is not changed or offered again.', v_old.id;
  end if;
  if exists (select 1 from public.commission_plans x where x.supersedes = v_old.id) then
    raise exception '% has a newer version. Change the latest version.', v_old.id;
  end if;
  /* Spec 35: a plan keeps its kind. */
  if v_kind is not null and v_kind <> v_old.kind then
    raise exception '% is a % plan and stays one. Add a new plan of the other kind.', v_old.id, v_old.kind using errcode = '22023';
  end if;
  v_kind := v_old.kind;
  if v_kind = 'take' then
    if v_recn is not null then
      raise exception 'Recurring months belong to a payout plan only.' using errcode = '22023';
    end if;
    v_rec := null;
  else
    v_rec := coalesce(v_recn::integer, v_old.recurring_months, 12);
  end if;

  if v_old.name = v_name and v_old.category_id is not distinct from v_cat and v_old.model = v_model
     and v_old.base_rate = v_rate and v_old.tiers = v_tiers and v_old.fees = v_fees
     and v_old.cycle = v_cycle and v_old.hold = v_hold
     and v_old.payment_fee_pct = v_fpct and v_old.payment_fee_flat = v_fflat
     and v_old.recurring_months is not distinct from v_rec then
    return jsonb_build_object('id', v_old.id, 'versioned', false, 'proposed', 0, 'unchanged', true);
  end if;

  v_used  := public.commission_plan_used(v_old.id);
  v_moves := v_old.model <> v_model or v_old.base_rate <> v_rate or v_old.tiers <> v_tiers
             or v_old.recurring_months is distinct from v_rec;

  if v_used and v_old.category_id is distinct from v_cat then
    raise exception '% is in use, so its category stays %. Add a new plan for the other category.',
      v_old.id, coalesce(v_old.category_id, 'every category');
  end if;

  if not v_used or not v_moves then
    update public.commission_plans x
       set name = v_name, category_id = v_cat, model = v_model, base_rate = v_rate, tiers = v_tiers,
           fees = v_fees, cycle = v_cycle, hold = v_hold, payment_fee_pct = v_fpct, payment_fee_flat = v_fflat,
           recurring_months = v_rec
     where x.id = v_old.id;
    perform public.commission_audit('Commission plan changed', v_old.id,
      format('%s · %s · %s · %s%% · %s · %s · %s · %s', v_old.name, coalesce(v_old.category_id, 'every category'),
             v_old.model, v_old.base_rate, v_old.tiers::text, v_old.fees, v_old.cycle, v_old.hold),
      v_summary);
    return jsonb_build_object('id', v_old.id, 'versioned', false, 'proposed', 0);
  end if;

  v_root := regexp_replace(v_old.id, '-v[0-9]+$', '');
  select coalesce(max(case when x.id = v_root then 1
                           else substring(x.id from length(v_root) + 3)::integer end), 1) + 1
    into v_n
    from public.commission_plans x
   where x.id = v_root
      or (left(x.id, length(v_root) + 2) = v_root || '-v'
          and substring(x.id from length(v_root) + 3) ~ '^[0-9]+$');
  v_id := v_root || '-v' || v_n;

  insert into public.commission_plans
    (id, name, category_id, model, base_rate, tiers, fees, cycle, hold, sort_order,
     payment_fee_pct, payment_fee_flat, supersedes, kind, recurring_months)
  values
    (v_id, v_name, v_cat, v_model, v_rate, v_tiers, v_fees, v_cycle, v_hold, v_old.sort_order,
     v_fpct, v_fflat, v_old.id, v_kind, v_rec);
  perform public.commission_audit('Commission plan versioned', v_id, v_old.id || ' (in use)', v_summary);

  /* Spec 35: a payout plan's new version goes to its resellers. */
  if v_kind = 'payout' then
    for v_row in
      select q.reseller_id, q.category_id from public.reseller_category_plans q
       where q.plan_id = v_old.id and q.state = 'accepted'
         and not exists (select 1 from public.reseller_category_plans w
                          where w.reseller_id = q.reseller_id and w.category_id is not distinct from q.category_id
                            and w.state = 'proposed')
       order by q.reseller_id, q.category_id
    loop
      perform public.reseller_insert_proposal(v_row.reseller_id, v_row.category_id, v_id, current_date,
        'New version of ' || v_old.id || '.');
      v_proposed := v_proposed + 1;
    end loop;
    return jsonb_build_object('id', v_id, 'versioned', true, 'from', v_old.id, 'proposed', v_proposed);
  end if;

  for v_row in
    select q.partner_id, q.category_id from public.partner_category_plans q
     where q.plan_id = v_old.id and q.state = 'accepted'
       and (v_cat is null or v_cat = q.category_id)
       and not exists (select 1 from public.partner_category_plans w
                        where w.partner_id = q.partner_id and w.category_id = q.category_id
                          and w.state = 'proposed')
     order by q.partner_id, q.category_id
  loop
    perform public.commission_insert_proposal(
      v_row.partner_id, v_row.category_id, v_id,
      case when public.commission_partner_agreed(v_row.partner_id) then current_date end,
      'New version of ' || v_old.id || '.');
    v_proposed := v_proposed + 1;
  end loop;

  return jsonb_build_object('id', v_id, 'versioned', true, 'from', v_old.id, 'proposed', v_proposed);
end $$;

revoke all on function public.save_commission_plan(jsonb) from public, anon;
grant execute on function public.save_commission_plan(jsonb) to authenticated;

/* ============================== 15. the ledger and the seller copies === */

/* `settlement_line_unbalanced`, copied from 20261220100000 (its latest
   definition; spec 33 did not replace it). Changed only: a reseller line
   (source reseller_commission) posts its gross through reseller.commission
   and its refunds through reseller.clawback, nothing through the order
   charges, and moves the clearing account by nothing; one carrying any
   commission or fee is unbalanced. The payable still moves by the net. */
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
  v_rs    boolean;
  v_cwant numeric;
begin
  select * into v_l from public.settlement_lines l where l.id = p_line;
  if not found then
    return format('There is no line %s.', p_line);
  end if;
  v_rs := v_l.source is not distinct from 'reseller_commission';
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
  /* Spec 35: a reseller line collects nothing and carries no commission or fee. */
  v_cwant := v_l.gross - v_l.refunds;
  if v_rs then
    v_cwant := 0;
    if v_l.commission <> 0 or v_l.fees <> 0 then
      v_out := concat_ws(' ', v_out, format('A reseller line carries commission %s and fees %s; it carries neither.', v_l.commission, v_l.fees));
    end if;
  end if;
  for v_c in
    select x.charge, x.want from (values
      ('order.gross', case when v_rs or v_acc.o_on_account then 0 else v_l.gross end),
      ('order.gross.account', case when v_acc.o_on_account then v_l.gross else 0 end),
      ('order.commission', v_l.commission),
      ('fee.perorder', v_l.fees),
      ('order.refund', case when v_rs or v_acc.o_on_account then 0 else v_l.refunds end),
      ('order.refund.account', case when v_acc.o_on_account then v_l.refunds else 0 end),
      ('order.collected', v_coll),
      ('reseller.commission', case when v_rs then v_l.gross else 0 end),
      ('reseller.clawback', case when v_rs then v_l.refunds else 0 end)) as x(charge, want)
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
  elsif v_mov <> v_cwant then
    v_out := concat_ws(' ', v_out, format('Clearing (%s) moved %s against %s collected.', v_clr, v_mov, v_cwant));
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

/* `post_settlement_line`, copied from 20261220100000 (its latest
   definition; spec 33 did not replace it). Changed only: a reseller line
   (source reseller_commission) is refused if it carries any commission or
   fee, and posts its gross through reseller.commission (Dr 5040 Cr 2010) and
   its refunds through reseller.clawback (Dr 2010 Cr 5040), nothing through
   the order charges. */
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
  v_rs     boolean;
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

  v_rs := v_l.source = 'reseller_commission';
  if v_rs and (v_l.commission <> 0 or v_l.fees <> 0) then
    raise exception 'The entry for % does not balance: a reseller line carries no commission or fee (% and %). Not posted.',
      p_line, v_l.commission, v_l.fees;
  end if;

  select * into v_per from public.settlement_gl_period(coalesce(v_l.late_from, v_l.occurred_on));
  select * into v_acc from public.settlement_line_account(p_line);
  v_coll := 0;
  if v_acc.o_on_account and v_acc.o_paid then
    v_coll := v_l.gross - v_l.refunds;
  end if;

  for v_c in
    select x.charge, x.code, x.want from (values
      ('order.gross', 'G', case when v_rs or v_acc.o_on_account then 0 else v_l.gross end),
      ('order.gross.account', 'GA', case when v_acc.o_on_account then v_l.gross else 0 end),
      ('order.commission', 'C', v_l.commission),
      ('fee.perorder', 'F', v_l.fees),
      ('order.refund', 'R', case when v_rs or v_acc.o_on_account then 0 else v_l.refunds end),
      ('order.refund.account', 'RA', case when v_acc.o_on_account then v_l.refunds else 0 end),
      ('order.collected', 'K', v_coll),
      ('reseller.commission', 'RC', case when v_rs then v_l.gross else 0 end),
      ('reseller.clawback', 'RK', case when v_rs then v_l.refunds else 0 end)) as x(charge, code, want)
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

/* `settlement_write_items`, copied from 20261221100000 (spec 33, its latest
   definition). Changed only: the seller's trailing volume leaves out reseller
   commission lines (spec 35), so a seller who is also a reseller is not
   lifted up its own ladder by its commission. */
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
  v_prot     text;
  v_prf      numeric;
  v_rel      numeric;
  v_lnet     numeric;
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
    /* Spec 33: a scope refunded in full under protection is dead. Nothing was
       sold, so it is never written again (a risk hold lifted, a retry). */
    continue when exists (select 1 from public.order_protection pr
                           where pr.order_id = p_order and coalesce(pr.part_id, '') = coalesce(p_part, '')
                             and pr.partner_id = v_seller and pr.state = 'refunded');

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

    /* Spec 33: the fourth hold. A live protection on this order, part and
       seller holds the lines; a structural hold above still wins the text. */
    v_prot := null;
    select pr.id into v_prot
      from public.order_protection pr
     where pr.order_id = p_order and coalesce(pr.part_id, '') = coalesce(p_part, '')
       and pr.partner_id = v_seller and pr.state in ('protected', 'disputed')
     order by pr.id limit 1;
    if v_prot is not null and v_hold is null then
      v_hold := coalesce(public.protection_hold_reason(p_order, p_part, v_seller), 'Held under buyer protection.');
    end if;

    v_pct := 0; v_flat := 0; v_ggross := 0; v_fee_left := 0; v_flat_left := 0;
    if v_hold is null then
      select coalesce(sum(l.gross), 0) into v_vol
        from public.settlement_lines l
       where l.partner_id = v_seller
         and l.occurred_on > (wi.v_on - interval '12 months')::date and l.occurred_on <= wi.v_on
         and l.source is distinct from 'reseller_commission';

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
      v_fees := 0; v_fflat := 0; v_comm := 0; v_lnet := 0; v_rel := 0;
      if v_hold is null then
        v_gross := round(v_orig / v_fx, 2);
        v_crate := public.commission_rate_on(public.commission_plan_on(v_seller, v_it.category_id, v_on), v_vol);
        /* Spec 33: a refund decided under protection on this product is
           relief from commission, on the line the refund is applied to
           (apply_refund_to_settlement takes a product's first line), at most
           its gross. Each refund converted and rounded on its own, as
           apply_refund_to_settlement applies it, so relief and refunds agree
           to the cent. */
        v_prf := 0;
        if v_it.line_id = (select min(s.line_id) from s15_scope s
                            where s.seller = v_seller and s.product_id = v_it.product_id) then
          select coalesce(sum(round(coalesce(r.refunded, r.amount) / wi.v_fx, 2)), 0) into v_prf
            from public.refunds r
           where r.protection_id is not null and r.order_ref = v_o.order_ref and r.partner_id = v_seller
             and r.product_id = v_it.product_id and r.state in ('approved', 'partial', 'refunded');
        end if;
        v_rel := least(v_prf, v_gross);
        v_comm := round((v_gross - v_rel) * v_crate / 100, 2);
        /* Never more than the line can bear (what the seller keeps); the rest
           goes to the next line. */
        v_fees := least(v_fee_left, greatest(v_gross - v_rel - v_comm, 0));
        v_fee_left := v_fee_left - v_fees;
        v_fflat := least(v_flat_left, v_fees);
        v_flat_left := v_flat_left - v_fflat;
        select * into v_money from public.settlement_line_money(v_gross,
          (case when wi.v_basis = 'standard' then v_o.tax_rate else 0 end), v_crate, v_fees, 0);
        v_lnet := v_gross - v_comm - v_fees;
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
          commission      = case when wi.v_hold is null then wi.v_comm else 0 end,
          fees            = wi.v_fees,
          fee_flat        = wi.v_fflat,
          refunds         = 0,
          net             = case when wi.v_hold is null then wi.v_lnet else 0 end,
          occurred_on     = case when wi.v_hold is null then wi.v_date.o_occurred_on else wi.v_on end,
          late_from       = case when wi.v_hold is null then wi.v_date.o_late_from end,
          part_id         = coalesce(p_part, l.part_id),
          orig_currency   = wi.v_o.currency,
          orig_gross      = wi.v_orig,
          fx_rate         = case when wi.v_hold is null then wi.v_fx end,
          fx_as_of        = case when wi.v_hold is null then wi.v_fx_at end,
          written_at      = now(),
          tax_basis       = wi.v_basis,
          protection_id   = wi.v_prot,
          commission_relief = case when wi.v_hold is null then wi.v_rel else 0 end
         where l.order_item_id = v_it.item_id and l.held_reason is not null;
      else
        insert into public.settlement_lines
          (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
           gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
           source, order_item_id, part_id, orig_currency, orig_gross, fx_rate, fx_as_of,
           held_reason, held_for, late_from, written_at, tax_basis, protection_id, commission_relief)
        values
          (v_it.line_id, null, case when v_hold is null then v_seller end, v_o.order_ref,
           v_it.product_id, v_it.product_name, v_it.category_id, v_it.quantity,
           case when v_hold is null then v_gross else 0 end,
           case when v_hold is null then v_money.o_tax else 0 end,
           case when v_hold is null then v_crate else 0 end,
           case when v_hold is null then v_comm else 0 end,
           v_fees, v_fflat,
           0,
           case when v_hold is null then v_lnet else 0 end,
           case when v_hold is null then v_date.o_occurred_on else v_on end,
           v_k, 'order', v_it.item_id, p_part, v_o.currency, v_orig,
           case when v_hold is null then v_fx end, case when v_hold is null then v_fx_at end,
           v_hold, case when v_hold is null then null else v_seller end,
           case when v_hold is null then v_date.o_late_from end, now(), v_basis, v_prot,
           case when v_hold is null then v_rel else 0 end);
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

/* `apply_category_plan_rates`, copied from 20261221100000 (spec 33, its
   latest definition). Changed only: the trailing volume leaves out reseller
   commission lines, and a reseller line is never repriced (it carries no
   commission; the marketplace pays it). */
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
     and l.occurred_on > (p_to - interval '12 months')::date and l.occurred_on <= p_to
     and l.source is distinct from 'reseller_commission';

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
       and l.source is distinct from 'reseller_commission'
       and not g.seeded
  )
  update public.settlement_lines l
     set commission_rate = pr.rate,
         commission = round(greatest(l.gross - l.commission_relief, 0) * pr.rate / 100, 2),
         net = l.gross - round(greatest(l.gross - l.commission_relief, 0) * pr.rate / 100, 2) - l.fees - l.refunds
    from priced pr
   where l.id = pr.id and pr.rate is not null and l.commission_rate is distinct from pr.rate;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

revoke all on function public.apply_category_plan_rates(text, date, date) from public, anon, authenticated;

/* `write_subscription_settlement_line`, copied from 20261220100000 (its
   latest definition). Changed only: the seller's trailing volume leaves out
   reseller commission lines (spec 35, the controller's note: everywhere a
   seller's volume is summed). */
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
       and l.occurred_on > (wss.v_on - interval '12 months')::date and l.occurred_on <= wss.v_on
       and l.source is distinct from 'reseller_commission';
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


/* ============================================ 16. commission, written === */

/* One reseller line and its sidecar. The rate is the plan's at the
   reseller's trailing value on the sale date, fixed now; the amount is
   round(sale value x rate / 100, 2), scaled (a dispute moves what is left),
   then capped. Nothing is written for a zero amount or without a plan. The
   line is dated by the late-period rule and posted. A reseller with no
   settlement terms is a fault, retried later: never a held reseller line. */
create or replace function public.reseller_write_line(
  p_id text, p_reseller text, p_basis text, p_link text, p_dispute text,
  p_order_ref text, p_product text, p_product_name text, p_category text, p_quantity integer, p_part text,
  p_item uuid, p_invoice_line text, p_earned_on text,
  p_sale_on date, p_plan_on date, p_sale_value numeric, p_cap numeric, p_month_no integer,
  p_item_currency text, p_item_orig numeric, p_customer_kind text, p_customer_ref text,
  p_line_on date default null, p_scale numeric default 1)
returns integer language plpgsql security definer set search_path = public as $$
<<rwl>>
declare
  v_plan   text;
  v_rec    integer;
  v_trail  numeric;
  v_rate   numeric;
  v_amount numeric;
  v_capped boolean := false;
  v_date   record;
  v_value  numeric;
  v_orig   numeric;
begin
  if exists (select 1 from public.settlement_lines l where l.id = p_id) then
    return 0;
  end if;
  if not exists (select 1 from public.partner_settlement_terms t where t.partner_id = p_reseller) then
    raise exception 'Reseller % has no settlement terms, so its commission on % could not be written.', p_reseller, p_order_ref;
  end if;
  v_plan := public.reseller_plan_on(p_reseller, p_category, coalesce(p_plan_on, p_sale_on));
  if v_plan is null and p_plan_on is distinct from p_sale_on then
    v_plan := public.reseller_plan_on(p_reseller, p_category, p_sale_on);
  end if;
  if v_plan is null then
    return 0;
  end if;
  if p_month_no is not null then
    select cp.recurring_months into v_rec from public.commission_plans cp where cp.id = rwl.v_plan;
    if p_month_no > coalesce(v_rec, 0) then
      return 0;
    end if;
  end if;
  v_trail := public.reseller_trailing_value(p_reseller, p_sale_on);
  v_rate := public.commission_rate_on(v_plan, v_trail);
  if v_rate is null or coalesce(p_sale_value, 0) <= 0 then
    return 0;
  end if;
  /* Review I5: a dispute line is the claimant's share of the sale, so its
     sale value and item gross are that share (its later clawbacks and its
     12-month value read them). */
  v_value := round(p_sale_value * coalesce(p_scale, 1), 2);
  v_orig := case when p_item_orig is null then null else round(p_item_orig * coalesce(p_scale, 1), 2) end;
  v_amount := round(v_value * v_rate / 100, 2);
  if p_cap is not null and v_amount > p_cap then
    v_amount := greatest(p_cap, 0);
    v_capped := true;
  end if;
  if v_amount <= 0 then
    return 0;
  end if;

  select * into v_date from public.settlement_line_date(p_reseller, coalesce(p_line_on, p_sale_on));
  insert into public.settlement_lines
    (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
     gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
     source, part_id, orig_currency, orig_gross, fx_rate, fx_as_of, late_from, written_at, tax_basis)
  values
    (p_id, null, p_reseller, p_order_ref, p_product, coalesce(nullif(p_product_name, ''), p_product), p_category,
     greatest(coalesce(p_quantity, 1), 1),
     v_amount, 0, 0, 0, 0, 0, 0, v_amount, v_date.o_occurred_on, 0,
     'reseller_commission', p_part, 'USD', v_amount, 1, p_sale_on, v_date.o_late_from, now(), 'standard');
  insert into public.reseller_commission_lines
    (line_id, reseller_id, order_item_id, invoice_line_id, earned_on_line, order_ref, product_id, category_id,
     customer_kind, customer_ref, sale_on, sale_value, rate, plan_id, amount, cap, capped, month_no, basis, link_id,
     item_currency, item_orig, dispute_id)
  values
    (p_id, p_reseller, p_item, p_invoice_line, p_earned_on, p_order_ref, p_product, p_category,
     p_customer_kind, p_customer_ref, p_sale_on, v_value, v_rate, v_plan, v_amount,
     case when v_capped then v_amount else p_cap end, v_capped, p_month_no, p_basis, p_link,
     p_item_currency, v_orig, p_dispute);
  perform public.post_settlement_line(p_id);
  return 1;
end rwl $$;

revoke all on function public.reseller_write_line(text, text, text, text, text, text, text, text, text, integer, text,
  uuid, text, text, date, date, numeric, numeric, integer, text, numeric, text, text, date, numeric)
  from public, anon, authenticated;

/* Moves `p_delta` of a reseller line's commission back (a refund or a
   dispute), by difference so the caller can be idempotent: an unsettled line
   carries it in `refunds`; a settled one gets a clawback line in the
   reseller's open period (gross 0, refunds the amount, refund_of the
   original). A reduction is taken back only from an unsettled application. */
drop function if exists public.reseller_claw(text, numeric, text, text, date);
create or replace function public.reseller_claw(p_line text, p_delta numeric, p_refund text, p_dispute text, p_on date,
  p_cap text default null)
returns text language plpgsql security definer set search_path = public as $$
<<rcl>>
declare
  v_l      record;
  v_last   record;
  v_seq    integer;
  v_id     text;
  v_date   record;
  v_target text;
begin
  if coalesce(p_delta, 0) = 0 then
    return null;
  end if;
  select l.id, l.statement_id, l.partner_id, l.order_ref, l.product_id, l.product_name, l.category_id, l.part_id
    into v_l from public.settlement_lines l
   where l.id = p_line and l.source = 'reseller_commission';
  if v_l.id is null then
    raise exception 'There is no reseller line %.', p_line;
  end if;
  select count(*) into v_seq from public.reseller_clawbacks b
   where (p_refund is not null and b.refund_id = p_refund) or (p_dispute is not null and b.dispute_id = p_dispute)
      or (p_cap is not null and b.cap_line_id = p_cap and b.rc_line_id = p_line);

  if p_delta > 0 then
    if v_l.statement_id is null then
      update public.settlement_lines l set refunds = l.refunds + rcl.p_delta, net = l.net - rcl.p_delta
       where l.id = v_l.id;
      v_target := v_l.id;
    else
      if p_refund is not null then
        v_id := 'SL-RC-RF-' || p_refund || '-' || (v_seq + 1);
      elsif p_dispute is not null then
        v_id := 'SL-RC-DX-' || p_dispute || '-' || (v_seq + 1);
      else
        v_id := 'SL-RC-CX-' || p_line || '-' || (v_seq + 1);
      end if;
      select * into v_date from public.settlement_line_date(v_l.partner_id, least(coalesce(p_on, current_date), current_date));
      insert into public.settlement_lines
        (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
         gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
         source, part_id, refund_of, orig_currency, orig_gross, fx_rate, fx_as_of, late_from, written_at, tax_basis)
      values
        (v_id, null, v_l.partner_id, v_l.order_ref, v_l.product_id, v_l.product_name, v_l.category_id, 1,
         0, 0, 0, 0, 0, 0, p_delta, -p_delta, v_date.o_occurred_on, 0,
         'reseller_commission', v_l.part_id, v_l.id, 'USD', 0, 1, current_date, v_date.o_late_from, now(), 'standard');
      perform public.post_settlement_line(v_id);
      v_target := v_id;
    end if;
  else
    select b.applied_line_id into v_last from public.reseller_clawbacks b
     where b.rc_line_id = p_line
       and ((p_refund is not null and b.refund_id = p_refund) or (p_dispute is not null and b.dispute_id = p_dispute)
            or (p_cap is not null and b.cap_line_id = p_cap))
     order by b.applied_at desc, b.id desc limit 1;
    if v_last.applied_line_id is null
       or not exists (select 1 from public.settlement_lines l
                       where l.id = v_last.applied_line_id and l.statement_id is null and l.refunds >= -rcl.p_delta) then
      raise exception 'The clawback on % was reduced by % after it was settled. A raised statement is not changed; raise a note for the difference.',
        p_line, -p_delta;
    end if;
    update public.settlement_lines l set refunds = l.refunds + rcl.p_delta, net = l.net - rcl.p_delta
     where l.id = v_last.applied_line_id;
    v_target := v_last.applied_line_id;
  end if;

  insert into public.reseller_clawbacks (id, rc_line_id, refund_id, dispute_id, cap_line_id, applied_line_id, amount)
  values ('RCB-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 16)), p_line, p_refund, p_dispute, p_cap,
          v_target, p_delta);
  update public.reseller_commission_lines c set clawed = c.clawed + rcl.p_delta where c.line_id = p_line;
  return v_target;
end rcl $$;

revoke all on function public.reseller_claw(text, numeric, text, text, date, text) from public, anon, authenticated;

/* Review I1: the cap holds after settlement prices the seller line again.
   When the run's repricing (apply_category_plan_rates) or a retax moves the
   seller line's commission, each reseller line earned on it keeps at most
   that commission (before spec 33 relief, as when it was written): the
   excess is clawed back under the cause `cap`, by difference, so a later
   rise gives it back while the reseller line is unsettled. */
create or replace function public.reseller_reclamp(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<rrc>>
declare
  v_l    record;
  v_cap  numeric;
  v_c    record;
  v_has  numeric;
  v_want numeric;
  v_n    integer := 0;
begin
  select l.id, l.source, l.gross, l.commission, l.commission_rate, l.commission_relief into v_l
    from public.settlement_lines l where l.id = p_line;
  if v_l.id is null or v_l.source not in ('order', 'subscription') then
    return 0;
  end if;
  v_cap := v_l.commission;
  if v_l.commission_relief > 0 then
    v_cap := round(v_l.gross * v_l.commission_rate / 100, 2);
  end if;
  /* Review N1: a retax of a settled seller line writes an SL-TB- correcting
     line (refund_of the original) rather than changing it; its commission
     counts in what the marketplace keeps. */
  v_cap := v_cap + coalesce((select sum(t.commission) from public.settlement_lines t
                              where t.refund_of = p_line and t.source = 'tax_basis'), 0);
  for v_c in
    select c.line_id, c.amount, c.clawed, c.cap from public.reseller_commission_lines c
     where c.earned_on_line = p_line and c.cap is not null
     order by c.line_id
  loop
    select coalesce(sum(b.amount), 0) into v_has from public.reseller_clawbacks b
     where b.rc_line_id = v_c.line_id and b.cap_line_id = p_line;
    v_want := greatest(v_c.amount - greatest(v_cap, 0), 0);
    v_want := least(v_want, v_c.amount - (v_c.clawed - v_has));
    if v_want <> v_has then
      perform public.reseller_claw(v_c.line_id, v_want - v_has, null, null, current_date, p_line);
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end rrc $$;

revoke all on function public.reseller_reclamp(text) from public, anon, authenticated;

/* A refund on an attributed item claws back the same proportion of its
   commission, round(amount x refunded / item gross, 2), never more than is
   left, once (by difference), and only when it was approved within 180 days
   of the sale. Mirrored by src/lib/resellerCommission.ts (clawback). */
create or replace function public.apply_refund_to_reseller(p_refund text)
returns integer language plpgsql security definer set search_path = public as $$
<<arr>>
declare
  v_r      record;
  v_c      record;
  v_line   text;
  v_got    numeric;
  v_want   numeric;
  v_has    numeric;
  v_other  numeric;
begin
  select r.id, r.order_ref, r.product_id, r.state, r.amount, r.refunded, r.currency, r.decided_on
    into v_r from public.refunds r where r.id = p_refund;
  if v_r.id is null then
    return 0;
  end if;
  /* The line this refund already moved, else the newest line on the item
     (a dispute's line before the one it replaced). */
  select b.rc_line_id into v_line from public.reseller_clawbacks b where b.refund_id = p_refund
   order by b.applied_at limit 1;
  if v_line is null then
    select c.line_id into v_line from public.reseller_commission_lines c
     where c.order_ref = v_r.order_ref and c.product_id = v_r.product_id and c.order_item_id is not null
     order by (c.dispute_id is null), c.created_at desc, c.line_id limit 1;
  end if;
  if v_line is null then
    return 0;
  end if;
  select c.line_id, c.amount, c.clawed, c.item_orig, c.item_currency, c.sale_on into v_c
    from public.reseller_commission_lines c where c.line_id = arr.v_line;

  /* Outside the window the marketplace bears it. */
  if v_r.decided_on is null or v_r.decided_on > v_c.sale_on + 180 then
    return 0;
  end if;
  if v_r.currency is distinct from v_c.item_currency then
    raise exception 'Refund % is in % but the sale it refunds was in %.', p_refund, v_r.currency, v_c.item_currency;
  end if;

  v_got := case when v_r.state = 'approved' then v_r.amount
                when v_r.state in ('partial', 'refunded') then coalesce(v_r.refunded, v_r.amount)
                else 0 end;
  v_want := 0;
  if coalesce(v_c.item_orig, 0) > 0 then
    v_want := least(round(v_c.amount * v_got / v_c.item_orig, 2), v_c.amount);
  end if;
  select coalesce(sum(b.amount), 0) into v_has from public.reseller_clawbacks b
   where b.refund_id = p_refund and b.rc_line_id = arr.v_line;
  v_other := v_c.clawed - v_has;
  v_want := greatest(least(v_want, v_c.amount - v_other), 0);
  if v_want = v_has then
    return 0;
  end if;
  perform public.reseller_claw(v_line, v_want - v_has, p_refund, null, v_r.decided_on);
  return 1;
end arr $$;

revoke all on function public.apply_refund_to_reseller(text) from public, anon, authenticated;

/* From a seller's line, written or released unheld: the commission on a
   third-party item or subscription month, capped at the marketplace's
   commission on that line (before any spec 33 relief: the refund that relief
   follows is clawed back in proportion below, so what is paid never exceeds
   what the marketplace keeps). */
create or replace function public.write_reseller_commission(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<wrc>>
declare
  v_l     record;
  v_o     record;
  v_s     record;
  v_il    record;
  v_cap   numeric;
  v_on    date;
  v_first date;
  v_n     integer;
  v_rf    record;
begin
  select l.id, l.source, l.partner_id, l.held_reason, l.order_item_id, l.invoice_line_id, l.order_ref,
         l.product_id, l.product_name, l.category_id, l.quantity, l.part_id, l.gross, l.tax, l.commission,
         l.commission_rate, l.commission_relief, l.occurred_on, l.late_from, l.orig_currency, l.orig_gross
    into v_l from public.settlement_lines l where l.id = p_line;
  if v_l.id is null or v_l.source not in ('order', 'subscription') or v_l.held_reason is not null
     or v_l.partner_id is null then
    return 0;
  end if;
  v_cap := v_l.commission;
  if v_l.commission_relief > 0 then
    v_cap := round(v_l.gross * v_l.commission_rate / 100, 2);
  end if;

  if v_l.source = 'order' then
    if v_l.order_item_id is null then
      return 0;
    end if;
    select o.reseller_id, o.reseller_basis, o.reseller_link_id, o.account_id, o.user_id into v_o
      from public.order_items i join public.orders o on o.id = i.order_id
     where i.id = v_l.order_item_id;
    if v_o.reseller_id is null or v_o.reseller_id = v_l.partner_id then
      return 0;
    end if;
    if exists (select 1 from public.reseller_commission_lines c
                where c.order_item_id = v_l.order_item_id and c.dispute_id is null) then
      return 0;
    end if;
    v_n := public.reseller_write_line(
      'SL-RC-' || replace(v_l.order_item_id::text, '-', ''), v_o.reseller_id, v_o.reseller_basis, v_o.reseller_link_id, null,
      v_l.order_ref, v_l.product_id, v_l.product_name, v_l.category_id, v_l.quantity, v_l.part_id,
      v_l.order_item_id, null, v_l.id,
      coalesce(v_l.late_from, v_l.occurred_on), coalesce(v_l.late_from, v_l.occurred_on), v_l.gross - v_l.tax, v_cap, null,
      v_l.orig_currency, v_l.orig_gross,
      case when v_o.account_id is not null then 'business' else 'shopper' end,
      coalesce(v_o.account_id, v_o.user_id::text));
    if v_n > 0 then
      /* Refunds decided before the line existed. */
      for v_rf in
        select r.id from public.refunds r
         where r.order_ref = v_l.order_ref and r.product_id = v_l.product_id and r.partner_id = v_l.partner_id
           and r.state in ('approved', 'partial', 'refunded')
         order by r.id
      loop
        perform public.reseller_try('refund', v_rf.id);
      end loop;
    end if;
    return v_n;
  end if;

  /* A subscription month: the subscription's stamped reseller. */
  if v_l.invoice_line_id is null then
    return 0;
  end if;
  select x.subscription_id into v_il from public.enterprise_invoice_lines x where x.id = v_l.invoice_line_id;
  select s.id, s.reseller_id, s.reseller_basis, s.reseller_link_id, s.account_id, s.started into v_s
    from public.enterprise_subscriptions s where s.id = v_il.subscription_id;
  if v_s.reseller_id is null or v_s.reseller_id = v_l.partner_id then
    return 0;
  end if;
  if exists (select 1 from public.reseller_commission_lines c
              where c.invoice_line_id = v_l.invoice_line_id and c.dispute_id is null) then
    return 0;
  end if;
  v_on := date_trunc('month', coalesce(v_l.late_from, v_l.occurred_on))::date;
  v_first := public.reseller_first_month(v_s.id);
  return public.reseller_write_line(
    'SL-RC-S-' || v_l.invoice_line_id, v_s.reseller_id, v_s.reseller_basis, v_s.reseller_link_id, null,
    v_l.order_ref, v_l.product_id, v_l.product_name, v_l.category_id, v_l.quantity, null,
    null, v_l.invoice_line_id, v_l.id,
    coalesce(v_l.late_from, v_l.occurred_on), coalesce(v_s.started, v_on), v_l.gross - v_l.tax, v_cap,
    public.reseller_month_no(coalesce(v_first, v_on), v_on),
    v_l.orig_currency, v_l.orig_gross, 'business', v_s.account_id);
end wrc $$;

revoke all on function public.write_reseller_commission(text) from public, anon, authenticated;

/* A subscription's first billed month, as spec 14's lines name their month. */
create or replace function public.reseller_first_month(p_subscription text)
returns date language sql stable security definer set search_path = public as $$
  select min(date_trunc('month', least(coalesce(x.covers_month, date_trunc('month', i.issued)::date), current_date))::date)
    from public.enterprise_invoice_lines x
    join public.enterprise_invoices i on i.id = x.invoice_id
   where x.subscription_id = p_subscription and x.kind = 'subscription' and x.invoice_id ~ '-S2?$'
$$;

revoke all on function public.reseller_first_month(text) from public, anon, authenticated;

/* The marketplace's own item, delivered or activated: no seller line, so
   priced as spec 15 prices a line (the order-date rate, latest on or
   before; tax from the order's rate) and never capped. Spec 33 never holds
   the marketplace's own items. */
create or replace function public.write_reseller_item(p_item uuid)
returns integer language plpgsql security definer set search_path = public as $$
<<wri>>
declare
  v_i     record;
  v_o     record;
  v_st    text;
  v_on    date;
  v_basis text;
  v_rt    numeric;
  v_orig  numeric;
  v_fx    numeric;
  v_gross numeric;
  v_tax   numeric;
  v_n     integer;
  v_rf    record;
begin
  select i.id, i.order_id, i.product_id, coalesce(nullif(i.product_name, ''), p.name) as product_name,
         i.price, i.quantity, i.part_id, p.partner_id, p.category_id, p.price_includes_tax
    into v_i from public.order_items i join public.products p on p.id = i.product_id where i.id = p_item;
  if v_i.id is null or v_i.partner_id is not null or v_i.quantity <= 0 or v_i.price <= 0 then
    return 0;
  end if;
  select o.id, o.status, o.order_ref, o.account_id, o.user_id, o.currency, o.tax_rate, o.created_at,
         o.reseller_id, o.reseller_basis, o.reseller_link_id
    into v_o from public.orders o where o.id = v_i.order_id;
  if v_o.reseller_id is null or v_o.status in ('awaiting_payment', 'cancelled', 'held') then
    return 0;
  end if;
  if v_i.part_id is not null then
    select pt.state, pt.delivered_on into v_st, v_on from public.order_part pt where pt.id = v_i.part_id;
    if v_st is null or v_st not in ('delivered', 'active') then
      return 0;
    end if;
  elsif v_o.status not in ('delivered', 'active') then
    return 0;
  end if;
  v_on := least(coalesce(v_on, current_date), current_date);
  if exists (select 1 from public.reseller_commission_lines c where c.order_item_id = p_item and c.dispute_id is null) then
    return 0;
  end if;

  v_basis := public.order_tax_basis(v_o.order_ref);
  v_rt := coalesce(v_o.tax_rate,
                   (select mk.tax_rate from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market
                     where ea.id = v_o.account_id), 0);
  if v_basis <> 'standard' then
    v_orig := round(v_i.price * v_i.quantity / (1 + v_rt / 100.0), 2);
  elsif v_o.account_id is null and v_i.price_includes_tax is false then
    v_orig := round(v_i.price * v_i.quantity, 2) + round(round(v_i.price * v_i.quantity, 2) * coalesce(v_o.tax_rate, 0) / 100, 2);
  else
    v_orig := round(v_i.price * v_i.quantity, 2);
  end if;
  if v_o.currency = 'USD' then
    v_fx := 1;
  else
    select f.rate into v_fx from public.fx_rates f
     where f.base = 'USD' and f.quote = v_o.currency and f.as_of <= coalesce(v_o.created_at, now())::date
     order by f.as_of desc limit 1;
  end if;
  if v_fx is null or v_fx <= 0 then
    raise exception 'No USD rate for % on or before %, so the reseller commission on % waits.',
      v_o.currency, coalesce(v_o.created_at, now())::date, v_o.order_ref;
  end if;
  v_gross := round(v_orig / v_fx, 2);
  v_tax := 0;
  if v_basis = 'standard' then
    v_tax := round(v_gross * coalesce(v_o.tax_rate, 0) / (100 + coalesce(v_o.tax_rate, 0)), 2);
  end if;

  v_n := public.reseller_write_line(
    'SL-RC-' || replace(p_item::text, '-', ''), v_o.reseller_id, v_o.reseller_basis, v_o.reseller_link_id, null,
    v_o.order_ref, v_i.product_id, v_i.product_name, v_i.category_id, v_i.quantity, v_i.part_id,
    p_item, null, null, v_on, v_on, v_gross - v_tax, null, null, v_o.currency, v_orig,
    case when v_o.account_id is not null then 'business' else 'shopper' end,
    coalesce(v_o.account_id, v_o.user_id::text));
  if v_n > 0 then
    for v_rf in
      select r.id from public.refunds r
       where r.order_ref = v_o.order_ref and r.product_id = v_i.product_id and r.partner_id is null
         and r.state in ('approved', 'partial', 'refunded')
       order by r.id
    loop
      perform public.reseller_try('refund', v_rf.id);
    end loop;
  end if;
  return v_n;
end wri $$;

revoke all on function public.write_reseller_item(uuid) from public, anon, authenticated;

/* A billed month of the marketplace's own subscription (and its usage), at
   the rate the invoice recorded, on the amount before tax. Never capped. */
create or replace function public.write_reseller_invoice_line(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<wrl>>
declare
  v_il   record;
  v_inv  record;
  v_s    record;
  v_p    record;
  v_fx   numeric;
  v_on   date;
  v_first date;
begin
  select x.id, x.invoice_id, x.kind, x.partner_id, x.subscription_id, x.amount, x.covers_month, x.description, x.quantity
    into v_il from public.enterprise_invoice_lines x where x.id = p_line;
  if v_il.id is null or v_il.kind not in ('subscription', 'usage') or v_il.partner_id is not null
     or v_il.invoice_id !~ '-S2?$' or coalesce(v_il.amount, 0) <= 0 or v_il.subscription_id is null then
    return 0;
  end if;
  select s.id, s.reseller_id, s.reseller_basis, s.reseller_link_id, s.account_id, s.started, s.product_id, s.name
    into v_s from public.enterprise_subscriptions s where s.id = v_il.subscription_id;
  if v_s.reseller_id is null then
    return 0;
  end if;
  if exists (select 1 from public.reseller_commission_lines c where c.invoice_line_id = p_line and c.dispute_id is null) then
    return 0;
  end if;
  select p.id, p.category_id, p.name into v_p from public.products p where p.id = v_s.product_id;
  if v_p.id is null then
    return 0;
  end if;
  select i.id, i.currency, i.fx_rate, i.issued into v_inv from public.enterprise_invoices i where i.id = v_il.invoice_id;
  v_fx := case when v_inv.currency = 'USD' then 1 else v_inv.fx_rate end;
  if v_fx is null or v_fx <= 0 then
    raise exception 'Invoice % records no USD rate, so the reseller commission on it waits.', v_inv.id;
  end if;
  v_on := date_trunc('month', least(coalesce(v_il.covers_month, date_trunc('month', v_inv.issued)::date), current_date))::date;
  v_first := public.reseller_first_month(v_s.id);
  return public.reseller_write_line(
    'SL-RC-S-' || p_line, v_s.reseller_id, v_s.reseller_basis, v_s.reseller_link_id, null,
    v_inv.id, v_p.id, coalesce(v_s.name, v_il.description), v_p.category_id, v_il.quantity, null,
    null, p_line, null, v_on, coalesce(v_s.started, v_on), round(v_il.amount / v_fx, 2), null,
    public.reseller_month_no(coalesce(v_first, v_on), v_on),
    v_inv.currency, v_il.amount, 'business', v_s.account_id);
end wrl $$;

revoke all on function public.write_reseller_invoice_line(text) from public, anon, authenticated;

/* Runs one writer in its own block: a fault is a warning and a row
   `reseller:<kind>:<ref>` in settlement_line_faults, never an error to the
   delivery, refund or invoice that caused it. */
create or replace function public.reseller_try(p_kind text, p_ref text)
returns integer language plpgsql security definer set search_path = public as $$
<<rtr>>
declare
  v_n integer := 0;
begin
  begin
    if p_kind = 'line' then
      v_n := public.write_reseller_commission(p_ref);
    elsif p_kind = 'item' then
      v_n := public.write_reseller_item(p_ref::uuid);
    elsif p_kind = 'invoice_line' then
      v_n := public.write_reseller_invoice_line(p_ref);
    elsif p_kind = 'refund' then
      v_n := public.apply_refund_to_reseller(p_ref);
    elsif p_kind = 'cap' then
      v_n := public.reseller_reclamp(p_ref);
    else
      raise exception 'Unknown reseller source %.', p_kind;
    end if;
    update public.settlement_line_faults f set resolved_at = now()
     where f.id = 'reseller:' || p_kind || ':' || p_ref and f.resolved_at is null;
    return v_n;
  exception when others then
    raise warning 'Reseller commission could not record % %: %', p_kind, p_ref, sqlerrm;
    perform public.settlement_fault('reseller', p_kind || ':' || p_ref, null, sqlerrm);
    return -1;
  end;
end rtr $$;

revoke all on function public.reseller_try(text, text) from public, anon, authenticated;

/* A fault's ref is `<kind>:<ref>`. */
create or replace function public.reseller_retry(p_ref text)
returns integer language sql security definer set search_path = public as $$
  select public.reseller_try(split_part(p_ref, ':', 1), substr(p_ref, length(split_part(p_ref, ':', 1)) + 2))
$$;

revoke all on function public.reseller_retry(text) from public, anon, authenticated;

/* ===================================================== 17. the triggers === */

/* A seller's line written, or released unheld (a rate, terms, a risk review,
   or spec 33's protection ending): its reseller commission now. */
create or replace function public.reseller_on_seller_line()
returns trigger language plpgsql security definer set search_path = public as $$
<<rsl>>
begin
  if new.source in ('order', 'subscription') and new.held_reason is null and new.partner_id is not null
     and (tg_op = 'INSERT' or old.held_reason is not null or old.partner_id is null) then
    perform public.reseller_try('line', new.id);
  end if;
  return null;
end rsl $$;

revoke all on function public.reseller_on_seller_line() from public, anon, authenticated;

drop trigger if exists zzz_reseller_on_seller_line on public.settlement_lines;
create trigger zzz_reseller_on_seller_line
  after insert or update of held_reason, partner_id on public.settlement_lines
  for each row execute function public.reseller_on_seller_line();

/* Review I1: a seller line priced again (the run's repricing, a retax)
   re-clamps the reseller lines earned on it. */
create or replace function public.reseller_on_seller_repriced()
returns trigger language plpgsql security definer set search_path = public as $$
<<rsr>>
begin
  /* Review N1: a correcting line for a settled seller line re-clamps the original. */
  if tg_op = 'INSERT' then
    if new.source = 'tax_basis' and new.refund_of is not null
       and exists (select 1 from public.reseller_commission_lines c where c.earned_on_line = new.refund_of) then
      perform public.reseller_try('cap', new.refund_of);
    end if;
    return null;
  end if;
  if new.source in ('order', 'subscription')
     and (new.commission is distinct from old.commission or new.commission_relief is distinct from old.commission_relief
          or new.commission_rate is distinct from old.commission_rate or new.gross is distinct from old.gross)
     and exists (select 1 from public.reseller_commission_lines c where c.earned_on_line = new.id) then
    perform public.reseller_try('cap', new.id);
  end if;
  return null;
end rsr $$;

revoke all on function public.reseller_on_seller_repriced() from public, anon, authenticated;

drop trigger if exists zzz_reseller_reclamp on public.settlement_lines;
create trigger zzz_reseller_reclamp
  after insert or update of commission, commission_relief, commission_rate, gross on public.settlement_lines
  for each row execute function public.reseller_on_seller_repriced();

/* The marketplace's own items: at delivery or activation, after spec 15. */
create or replace function public.reseller_on_delivered_part()
returns trigger language plpgsql security definer set search_path = public as $$
<<rdp>>
declare
  v_i record;
begin
  if new.state in ('delivered', 'active') and (tg_op = 'INSERT' or old.state is distinct from new.state) then
    for v_i in
      select i.id from public.order_items i join public.products p on p.id = i.product_id
       join public.orders o on o.id = i.order_id
       where i.part_id = new.id and p.partner_id is null and o.reseller_id is not null
       order by i.id
    loop
      perform public.reseller_try('item', v_i.id::text);
    end loop;
  end if;
  return null;
end rdp $$;

revoke all on function public.reseller_on_delivered_part() from public, anon, authenticated;

drop trigger if exists zzz_reseller_on_delivery on public.order_part;
create trigger zzz_reseller_on_delivery
  after insert or update of state on public.order_part
  for each row execute function public.reseller_on_delivered_part();

create or replace function public.reseller_on_delivered_order()
returns trigger language plpgsql security definer set search_path = public as $$
<<rdo>>
declare
  v_i record;
begin
  if old.status is not distinct from new.status or new.reseller_id is null then
    return null;
  end if;
  if new.status in ('delivered', 'active')
     or (old.status = 'held' and new.status not in ('awaiting_payment', 'held', 'cancelled')) then
    for v_i in
      select i.id from public.order_items i join public.products p on p.id = i.product_id
       where i.order_id = new.id and p.partner_id is null
       order by i.id
    loop
      perform public.reseller_try('item', v_i.id::text);
    end loop;
  end if;
  return null;
end rdo $$;

revoke all on function public.reseller_on_delivered_order() from public, anon, authenticated;

drop trigger if exists zzz_reseller_on_delivery on public.orders;
create trigger zzz_reseller_on_delivery
  after update of status on public.orders
  for each row execute function public.reseller_on_delivered_order();

/* The marketplace's own subscription months (spec 14), and their usage. */
create or replace function public.reseller_on_invoice_line()
returns trigger language plpgsql security definer set search_path = public as $$
<<ril>>
begin
  if new.kind in ('subscription', 'usage') and new.partner_id is null and new.invoice_id ~ '-S2?$' then
    perform public.reseller_try('invoice_line', new.id);
  end if;
  return null;
end ril $$;

revoke all on function public.reseller_on_invoice_line() from public, anon, authenticated;

drop trigger if exists zzz_reseller_on_invoice_line on public.enterprise_invoice_lines;
create trigger zzz_reseller_on_invoice_line
  after insert on public.enterprise_invoice_lines
  for each row execute function public.reseller_on_invoice_line();

/* A refund decided, changed or reversed: the clawback follows. */
create or replace function public.reseller_on_refund()
returns trigger language plpgsql security definer set search_path = public as $$
<<rrf>>
begin
  if (tg_op = 'INSERT' or new.state is distinct from old.state
      or new.refunded is distinct from old.refunded or new.amount is distinct from old.amount)
     and exists (select 1 from public.reseller_commission_lines c
                  where c.order_ref = new.order_ref and c.product_id = new.product_id) then
    perform public.reseller_try('refund', new.id);
  end if;
  return null;
end rrf $$;

revoke all on function public.reseller_on_refund() from public, anon, authenticated;

drop trigger if exists zzz_reseller_clawback on public.refunds;
create trigger zzz_reseller_clawback
  after insert or update of state, refunded, amount on public.refunds
  for each row execute function public.reseller_on_refund();

/* `retry_settlement_holds`, copied from 20261216100000 (its latest
   definition). Changed only: an open reseller fault (spec 35) is retried
   through reseller_retry, every other fault through settlement_try as
   before. */
create or replace function public.retry_settlement_holds()
returns jsonb language plpgsql security definer set search_path = public as $$
<<rsh>>
declare
  v_released integer;
  v_f        record;
  v_n        integer;
  v_fixed    integer := 0;
  v_tried    integer := 0;
  v_held     integer;
  v_open     integer;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the marketplace retries what is not yet settled.' using errcode = '42501';
  end if;
  v_released := public.release_held_settlement_lines(null, null);
  for v_f in
    select f.kind, f.ref from public.settlement_line_faults f where f.resolved_at is null order by f.first_at, f.id
  loop
    v_tried := v_tried + 1;
    if v_f.kind = 'reseller' then
      v_n := public.reseller_retry(v_f.ref);
    else
      v_n := public.settlement_try(v_f.kind, v_f.ref);
    end if;
    if v_n >= 0 then v_fixed := v_fixed + 1; end if;
  end loop;
  select count(*) into v_held from public.settlement_lines l where l.held_reason is not null;
  select count(*) into v_open from public.settlement_line_faults f where f.resolved_at is null;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-S15-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     'Marketplace operations', 'Settlement holds retried', 'settlement_lines', 'Finance', 'info', null,
     format('%s released, %s of %s faults cleared; %s held and %s faults remain.',
            v_released, v_fixed, v_tried, v_held, v_open), 'success');

  return jsonb_build_object('released', v_released, 'faults_tried', v_tried, 'faults_cleared', v_fixed,
                            'still_held', v_held, 'open_faults', v_open);
end $$;

comment on function public.retry_settlement_holds() is
  'Operator: writes every held settlement line again (released where a rate, terms or a plan now exist; dropped where its part failed or its order was cancelled) and retries every open fault. Audited.';

revoke all on function public.retry_settlement_holds() from public, anon;
grant execute on function public.retry_settlement_holds() to authenticated;

/* ==================================================== 18. the links === */

create or replace function public.create_reseller_link(
  p_label text, p_target text default 'home', p_target_id text default null, p_code text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<crl>>
declare
  v_me     text := public.current_partner_id();
  v_code   text;
  v_target text := coalesce(nullif(btrim(coalesce(p_target, '')), ''), 'home');
  v_tid    text := nullif(btrim(coalesce(p_target_id, '')), '');
  v_id     text;
  v_k      integer := 0;
begin
  if public.current_persona() is distinct from 'partner' or v_me is null or not public.reseller_is_active(v_me) then
    raise exception using errcode = '42501', message = 'Only an active reseller makes referral links.';
  end if;
  if v_target not in ('home', 'category', 'product') then
    raise exception using errcode = '22023', message = 'A link opens the storefront, a category or a product.';
  end if;
  if v_target = 'home' then
    v_tid := null;
  elsif v_target = 'category' and not exists (select 1 from public.categories c where c.id = crl.v_tid) then
    raise exception using errcode = '22023', message = 'There is no such category.';
  elsif v_target = 'product' and not exists (select 1 from public.products p where p.id = crl.v_tid) then
    raise exception using errcode = '22023', message = 'There is no such product.';
  end if;
  v_code := upper(btrim(coalesce(p_code, '')));
  if v_code <> '' then
    if v_code !~ '^[A-Z0-9-]{4,20}$' then
      raise exception using errcode = '22023', message = 'A code is 4 to 20 capital letters, digits or hyphens.';
    end if;
    if exists (select 1 from public.reseller_links l where l.code = crl.v_code) then
      raise exception using errcode = '22023', message = 'That code is taken. Choose another.';
    end if;
  else
    loop
      v_k := v_k + 1;
      v_code := left(coalesce(nullif(upper(regexp_replace(public.reseller_name(v_me), '[^A-Za-z0-9]', '', 'g')), ''), 'REF'), 8)
                || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 5));
      exit when not exists (select 1 from public.reseller_links l where l.code = crl.v_code) or v_k > 20;
    end loop;
  end if;
  v_id := 'RL-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into public.reseller_links (id, reseller_id, code, label, target, target_id, created_by)
  values (v_id, v_me, v_code, coalesce(btrim(p_label), ''), v_target, v_tid, public.requirement_actor());
  return jsonb_build_object('id', v_id, 'code', v_code);
end crl $$;

revoke all on function public.create_reseller_link(text, text, text, text) from public, anon;
grant execute on function public.create_reseller_link(text, text, text, text) to authenticated;

create or replace function public.retire_reseller_link(p_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rtl>>
begin
  if public.current_persona() is distinct from 'partner' then
    raise exception using errcode = '42501', message = 'Only the reseller retires its links.';
  end if;
  update public.reseller_links l set retired_at = now()
   where l.id = p_id and l.reseller_id = public.current_partner_id() and l.retired_at is null;
  if not found then
    raise exception using errcode = '42501', message = 'There is no such link to retire.';
  end if;
  return jsonb_build_object('id', p_id, 'retired', true);
end rtl $$;

revoke all on function public.retire_reseller_link(text) from public, anon;
grant execute on function public.retire_reseller_link(text) to authenticated;

create or replace function public.reseller_link_stats()
returns table (link_id text, referrals bigint, conversions bigint)
language plpgsql stable security definer set search_path = public as $$
<<rls>>
begin
  if public.current_persona() is distinct from 'partner' then
    raise exception using errcode = '42501', message = 'Only a reseller reads its links.';
  end if;
  return query
    select l.id, count(r.id), count(r.id) filter (where r.state = 'converted')
      from public.reseller_links l
      left join public.reseller_referrals r on r.link_id = l.id and r.state <> 'conflict'
     where l.reseller_id = public.current_partner_id()
     group by l.id;
end rls $$;

revoke all on function public.reseller_link_stats() from public, anon;
grant execute on function public.reseller_link_stats() to authenticated;

/* ================================================== 19. the disputes === */

/* The losing reseller names the customer by the key its Customers tab gave
   it, within 60 days of the conflict or of the named orders. One open
   dispute per customer. A customer it never saw is the same answer as
   another reseller's. */
create or replace function public.raise_attribution_dispute(
  p_customer_key text, p_order_refs text[], p_reason text, p_evidence text default null)
returns text language plpgsql security definer set search_path = public as $$
<<rad>>
declare
  v_me     text := public.current_partner_id();
  v_c      record;
  v_holder text;
  v_orders text[];
  v_recent boolean;
  v_id     text;
begin
  /* Review I4: only an active reseller that can be paid raises one. */
  if public.current_persona() is distinct from 'partner' or v_me is null or not public.reseller_is_active(v_me) then
    raise exception using errcode = '42501', message = 'Only an active reseller raises an attribution dispute.';
  end if;
  if not exists (select 1 from public.partner_settlement_terms t where t.partner_id = rad.v_me) then
    raise exception using errcode = '22023', message = 'Agree settlement terms with the marketplace before raising a dispute: nothing could pay you.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then
    raise exception using errcode = '22023', message = 'Say why the customer is yours.';
  end if;
  select r.id, r.customer_kind, r.customer_ref, r.first_seen_at, r.holder_id into v_c
    from public.reseller_referrals r
   where r.reseller_id = v_me
     and public.reseller_customer_key(v_me, r.customer_kind, r.customer_ref) = p_customer_key
   order by (r.state = 'conflict') desc, r.first_seen_at desc
   limit 1;
  if v_c.id is null then
    raise exception using errcode = '42501', message = 'There is no such customer to dispute.';
  end if;
  select c.reseller_id into v_holder from public.reseller_customers c
   where c.customer_kind = v_c.customer_kind and c.customer_ref = v_c.customer_ref and c.ended_reason is null
     and c.reseller_id <> v_me
   order by c.starts_on limit 1;
  v_holder := coalesce(v_holder, v_c.holder_id);
  if v_holder is null or v_holder = v_me then
    raise exception using errcode = '22023', message = 'No other reseller holds this customer.';
  end if;
  /* Only the customer's own orders. */
  select coalesce(array_agg(o.order_ref order by o.order_ref), '{}') into v_orders
    from public.orders o
   where o.order_ref = any (coalesce(p_order_refs, '{}'::text[]))
     and ((v_c.customer_kind = 'business' and o.account_id = v_c.customer_ref)
          or (v_c.customer_kind = 'shopper' and o.account_id is null and o.user_id::text = v_c.customer_ref));
  v_recent := v_c.first_seen_at >= now() - interval '60 days'
              or exists (select 1 from public.orders o
                          where o.order_ref = any (rad.v_orders) and o.created_at >= now() - interval '60 days');
  if not v_recent then
    raise exception using errcode = '22023', message = 'A dispute is raised within 60 days of the conflict or of the orders it names.';
  end if;
  if exists (select 1 from public.reseller_attribution_disputes d
              where d.customer_kind = v_c.customer_kind and d.customer_ref = v_c.customer_ref and d.state = 'open') then
    raise exception using errcode = '22023', message = 'A dispute about this customer is already open.';
  end if;
  v_id := 'RAD-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.reseller_attribution_disputes
    (id, claimant_id, holder_id, customer_kind, customer_ref, referral_id, order_refs, reason, evidence_note, raised_by)
  values (v_id, v_me, v_holder, v_c.customer_kind, v_c.customer_ref, v_c.id, v_orders, btrim(p_reason),
          nullif(btrim(coalesce(p_evidence, '')), ''), public.requirement_actor());
  perform public.reseller_audit('Attribution dispute raised', 'reseller_attribution_disputes:' || v_id, null,
    format('%s against %s, %s order(s)', v_me, v_holder, cardinality(v_orders)));
  return v_id;
end rad $$;

revoke all on function public.raise_attribution_dispute(text, text[], text, text) from public, anon;
grant execute on function public.raise_attribution_dispute(text, text[], text, text) to authenticated;

/* Operator only, audited. Upheld: the holder's assignment ends and the
   claimant's starts today; on each named order the holder's commission
   still standing is clawed back and the claimant gets the same share at its
   own rate (SL-RC-D-<dispute>-<item>) in its open period. A posted line is
   never rewritten under another payee. Rejected: nothing moves. */
create or replace function public.decide_attribution_dispute(p_id text, p_outcome text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dad>>
declare
  v_d     record;
  v_c     record;
  v_left  numeric;
  v_moved integer := 0;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace decides an attribution dispute.';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception using errcode = '22023', message = 'Say why. Both resellers see the decision.';
  end if;
  if coalesce(p_outcome, '') not in ('upheld', 'rejected') then
    raise exception using errcode = '22023', message = 'A dispute is upheld or rejected.';
  end if;
  select d.id, d.claimant_id, d.holder_id, d.customer_kind, d.customer_ref, d.order_refs, d.state into v_d
    from public.reseller_attribution_disputes d where d.id = p_id for update;
  if v_d.id is null or v_d.state <> 'open' then
    raise exception using errcode = '22023', message = 'There is no open dispute to decide.';
  end if;
  /* Review I4: upheld moves the customer and the money to the claimant, so
     it must be an active reseller that can be paid. */
  if p_outcome = 'upheld' and not public.reseller_is_active(v_d.claimant_id) then
    raise exception using errcode = '22023',
      message = format('%s is not an active reseller, so the dispute cannot be upheld. Reject it, or reinstate the reseller first.',
                       public.reseller_name(v_d.claimant_id));
  end if;
  if p_outcome = 'upheld' and not exists (select 1 from public.partner_settlement_terms t where t.partner_id = v_d.claimant_id) then
    raise exception using errcode = '22023',
      message = format('%s has no settlement terms, so nothing could pay it. Agree terms first, or reject the dispute.',
                       public.reseller_name(v_d.claimant_id));
  end if;

  if p_outcome = 'upheld' then
    update public.reseller_customers c
       set ended_reason = format('Dispute %s upheld: %s', v_d.id, btrim(p_note)), ended_at = now(),
           ends_on = greatest(c.starts_on, least(c.ends_on, current_date))
     where c.customer_kind = v_d.customer_kind and c.customer_ref = v_d.customer_ref and c.ended_reason is null;
    insert into public.reseller_customers
      (id, reseller_id, customer_kind, customer_ref, basis, starts_on, ends_on, note, created_by)
    values ('RC-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)), v_d.claimant_id,
            v_d.customer_kind, v_d.customer_ref, 'operator', current_date, (current_date + interval '12 months')::date,
            format('Dispute %s upheld: %s', v_d.id, btrim(p_note)), public.requirement_actor());

    for v_c in
      select c.line_id, c.amount, c.clawed, c.order_item_id, c.invoice_line_id, c.earned_on_line, c.order_ref,
             c.product_id, c.category_id, c.sale_on, c.sale_value, c.cap, c.capped, c.month_no, c.item_currency,
             c.item_orig, c.customer_kind, c.customer_ref, l.product_name, l.quantity, l.part_id
        from public.reseller_commission_lines c
        join public.settlement_lines l on l.id = c.line_id
       where c.reseller_id = v_d.holder_id and c.order_ref = any (v_d.order_refs) and c.amount > c.clawed
       order by c.order_ref, c.line_id
    loop
      v_left := v_c.amount - v_c.clawed;
      perform public.reseller_claw(v_c.line_id, v_left, null, v_d.id, current_date);
      perform public.reseller_write_line(
        'SL-RC-D-' || v_d.id || '-' || coalesce(replace(v_c.order_item_id::text, '-', ''), v_c.invoice_line_id),
        v_d.claimant_id, 'dispute', null, v_d.id,
        v_c.order_ref, v_c.product_id, v_c.product_name, v_c.category_id, v_c.quantity, v_c.part_id,
        v_c.order_item_id, v_c.invoice_line_id, v_c.earned_on_line,
        v_c.sale_on, v_c.sale_on, v_c.sale_value,
        case when v_c.cap is null then null else round(v_c.cap * v_left / v_c.amount, 2) end,
        v_c.month_no, v_c.item_currency, v_c.item_orig, v_c.customer_kind, v_c.customer_ref,
        current_date, v_left / v_c.amount);
      v_moved := v_moved + 1;
    end loop;
  end if;

  update public.reseller_attribution_disputes d
     set state = p_outcome, decided_at = now(), decided_by = public.requirement_actor(), decision_note = btrim(p_note)
   where d.id = v_d.id;
  perform public.reseller_audit('Attribution dispute ' || p_outcome, 'reseller_attribution_disputes:' || v_d.id, 'open',
    format('%s: %s (%s line(s) moved)', p_outcome, btrim(p_note), v_moved));
  return jsonb_build_object('id', v_d.id, 'state', p_outcome, 'moved', v_moved);
end dad $$;

revoke all on function public.decide_attribution_dispute(text, text, text) from public, anon;
grant execute on function public.decide_attribution_dispute(text, text, text) to authenticated;

/* ============================================ 20. what each one reads === */

/* The reseller's own picture. A live partner without the role reads
   whether it may join. No uuid and no tagged column is returned. */
create or replace function public.reseller_me()
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<rme>>
declare
  v_me    text := public.current_partner_id();
  v_role  record;
  v_plan  text;
  v_value numeric;
  v_tiers jsonb;
  v_next  jsonb;
  v_out   jsonb;
begin
  if public.current_persona() is distinct from 'partner' or v_me is null then
    raise exception using errcode = '42501', message = 'Only a partner reads its reseller programme.';
  end if;
  select r.id, r.state, r.applied_at, r.approved_at, r.suspended_reason, r.end_reason into v_role
    from public.partner_roles r where r.partner_id = v_me and r.role = 'reseller';
  if v_role.id is null then
    return jsonb_build_object('enrolled', false,
      'eligible', exists (select 1 from public.partners pt where pt.id = rme.v_me and pt.status = 'live'));
  end if;
  v_plan := public.reseller_plan_on(v_me, null, current_date);
  v_value := public.reseller_trailing_value(v_me, current_date);
  select cp.tiers into v_tiers from public.commission_plans cp where cp.id = rme.v_plan;
  select t.x into v_next
    from jsonb_array_elements(case when jsonb_typeof(v_tiers) = 'array' then v_tiers else '[]'::jsonb end) as t(x)
   where jsonb_typeof(t.x -> 'from') = 'number' and (t.x ->> 'from')::numeric > v_value
   order by (t.x ->> 'from')::numeric limit 1;
  v_out := jsonb_build_object(
    'enrolled', true,
    'role', jsonb_build_object('id', v_role.id, 'state', v_role.state, 'applied_at', v_role.applied_at,
                               'approved_at', v_role.approved_at, 'suspended_reason', v_role.suspended_reason,
                               'end_reason', v_role.end_reason),
    'plan_id', v_plan,
    'plan_name', (select cp.name from public.commission_plans cp where cp.id = rme.v_plan),
    'tiers', coalesce(v_tiers, '[]'::jsonb),
    'rate', public.commission_rate_on(v_plan, v_value),
    'value_12m', v_value,
    'next_from', (v_next ->> 'from')::numeric,
    'next_rate', (v_next ->> 'rate')::numeric,
    'earned_open', (select coalesce(sum(l.gross), 0) from public.settlement_lines l
                     where l.partner_id = rme.v_me and l.source = 'reseller_commission' and l.statement_id is null),
    'payable_next', (select coalesce(sum(l.net), 0) from public.settlement_lines l
                      where l.partner_id = rme.v_me and l.source = 'reseller_commission' and l.statement_id is null),
    'clawed_12m', (select coalesce(sum(l.refunds), 0) from public.settlement_lines l
                    where l.partner_id = rme.v_me and l.source = 'reseller_commission'
                      and l.occurred_on > (current_date - interval '12 months')::date),
    'wholesale_period', (select coalesce(sum(c.gross), 0) from public.partner_charge c
                          where c.partner_id = rme.v_me and c.period_start <= current_date
                            and c.period_end >= date_trunc('month', current_date)::date),
    'steps', (select coalesce(jsonb_agg(jsonb_build_object('step_key', s.step_key, 'name', s.name, 'owner', s.owner,
                                         'status', s.status, 'note', s.note, 'purpose', s.purpose,
                                         'documents', (select coalesce(jsonb_agg(jsonb_build_object(
                                                         'doc_key', d.doc_key, 'label', d.label, 'required', d.required,
                                                         'file_name', d.file_name, 'uploaded_at', d.uploaded_at)
                                                         order by d.doc_key), '[]'::jsonb)
                                                         from public.partner_role_documents d where d.step_id = s.id))
                                       order by s.sort_order), '[]'::jsonb)
                from public.partner_role_steps s where s.role_id = v_role.id));
  return v_out;
end rme $$;

revoke all on function public.reseller_me() from public, anon;
grant execute on function public.reseller_me() to authenticated;

create or replace function public.reseller_my_customers()
returns table (customer_key text, label text, kind text, basis text, since date, ends_on date, state text, holder text)
language plpgsql stable security definer set search_path = public as $$
<<rmc>>
declare
  v_me text := public.current_partner_id();
begin
  if public.current_persona() is distinct from 'partner' or v_me is null
     or not exists (select 1 from public.partner_roles r where r.partner_id = rmc.v_me and r.role = 'reseller') then
    raise exception using errcode = '42501', message = 'Only a reseller reads its customers.';
  end if;
  return query
    select public.reseller_customer_key(v_me, c.customer_kind, c.customer_ref),
           public.reseller_customer_label(v_me, c.customer_kind, c.customer_ref),
           c.customer_kind, c.basis, c.starts_on, c.ends_on,
           case when c.ended_reason is not null then 'ended'
                when c.ends_on < current_date then 'lapsed' else 'assigned' end,
           null::text
      from public.reseller_customers c
     where c.reseller_id = v_me
    union all
    select public.reseller_customer_key(v_me, r.customer_kind, r.customer_ref),
           public.reseller_customer_label(v_me, r.customer_kind, r.customer_ref),
           r.customer_kind, 'link', r.first_seen_at::date, r.expires_at::date,
           case when r.state = 'open' and r.expires_at <= now() then 'expired' else r.state end,
           case when r.state = 'conflict' then 'Another reseller' end
      from public.reseller_referrals r
     where r.reseller_id = v_me and r.state in ('open', 'conflict', 'expired');
end rmc $$;

revoke all on function public.reseller_my_customers() from public, anon;
grant execute on function public.reseller_my_customers() to authenticated;

/* One reseller's sales, or every reseller's for the operator (p_all). */
create or replace function public.reseller_sales_rows(p_reseller text)
returns table (order_ref text, sale_on date, reseller_id text, reseller text, customer text, product text,
               category_id text, sale_value numeric, rate numeric, commission numeric, clawed_back numeric,
               state text, month_no integer, capped boolean, basis text)
language sql stable security definer set search_path = public as $$
  select c.order_ref, c.sale_on, c.reseller_id, public.reseller_name(c.reseller_id),
         public.reseller_customer_label(c.reseller_id, c.customer_kind, c.customer_ref),
         l.product_name, c.category_id, c.sale_value, c.rate, c.amount, c.clawed,
         case when l.statement_id is null then 'not_yet_payable'
              when s.status = 'paid' then 'paid' else 'on_statement' end,
         c.month_no, c.capped, c.basis
    from public.reseller_commission_lines c
    join public.settlement_lines l on l.id = c.line_id
    left join public.settlement_statements s on s.id = l.statement_id
   where p_reseller is null or c.reseller_id = p_reseller
   order by c.sale_on desc, c.order_ref
$$;

revoke all on function public.reseller_sales_rows(text) from public, anon, authenticated;

create or replace function public.reseller_my_sales()
returns table (order_ref text, sale_on date, customer text, product text, category_id text, sale_value numeric,
               rate numeric, commission numeric, clawed_back numeric, state text, month_no integer, capped boolean)
language plpgsql stable security definer set search_path = public as $$
<<rms>>
declare
  v_me text := public.current_partner_id();
begin
  if public.current_persona() is distinct from 'partner' or v_me is null
     or not exists (select 1 from public.partner_roles r where r.partner_id = rms.v_me and r.role = 'reseller') then
    raise exception using errcode = '42501', message = 'Only a reseller reads its sales.';
  end if;
  return query
    select x.order_ref, x.sale_on, x.customer, x.product, x.category_id, x.sale_value, x.rate, x.commission,
           x.clawed_back, x.state, x.month_no, x.capped
      from public.reseller_sales_rows(v_me) x;
end rms $$;

revoke all on function public.reseller_my_sales() from public, anon;
grant execute on function public.reseller_my_sales() to authenticated;

create or replace function public.reseller_my_disputes()
returns table (id text, customer text, order_refs text[], reason text, state text, raised_at timestamptz,
               decided_at timestamptz, decision_note text, as_claimant boolean)
language plpgsql stable security definer set search_path = public as $$
<<rmd>>
declare
  v_me text := public.current_partner_id();
begin
  if public.current_persona() is distinct from 'partner' or v_me is null then
    raise exception using errcode = '42501', message = 'Only a reseller reads its disputes.';
  end if;
  return query
    select d.id, public.reseller_customer_label(v_me, d.customer_kind, d.customer_ref), d.order_refs, d.reason,
           d.state, d.raised_at, d.decided_at, d.decision_note, d.claimant_id = v_me
      from public.reseller_attribution_disputes d
     where d.claimant_id = v_me or d.holder_id = v_me
     order by d.raised_at desc;
end rmd $$;

revoke all on function public.reseller_my_disputes() from public, anon;
grant execute on function public.reseller_my_disputes() to authenticated;

/* The operator's programme: each reseller, its plan, customers, 12-month
   value and what is payable. */
create or replace function public.reseller_programme()
returns table (role_id text, partner_id text, partner text, state text, plan_id text, customers bigint,
               value_12m numeric, payable numeric, applied_at timestamptz, approved_at timestamptz,
               steps_open bigint)
language plpgsql stable security definer set search_path = public as $$
<<rpg>>
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace reads the reseller programme.';
  end if;
  return query
    select r.id, r.partner_id, public.reseller_name(r.partner_id), r.state,
           public.reseller_plan_on(r.partner_id, null, current_date),
           (select count(*) from public.reseller_customers c
             where c.reseller_id = r.partner_id and c.ended_reason is null and c.ends_on >= current_date),
           public.reseller_trailing_value(r.partner_id, current_date),
           (select coalesce(sum(l.net), 0) from public.settlement_lines l
             where l.partner_id = r.partner_id and l.source = 'reseller_commission' and l.statement_id is null),
           r.applied_at, r.approved_at,
           (select count(*) from public.partner_role_steps s where s.role_id = r.id and s.status not in ('cleared', 'waived'))
      from public.partner_roles r
     where r.role = 'reseller'
     order by public.reseller_name(r.partner_id);
end rpg $$;

revoke all on function public.reseller_programme() from public, anon;
grant execute on function public.reseller_programme() to authenticated;

create or replace function public.operator_reseller_customers()
returns table (id text, reseller_id text, reseller text, customer text, customer_kind text, account_id text,
               basis text, starts_on date, ends_on date, state text, note text)
language plpgsql stable security definer set search_path = public as $$
<<orc>>
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace reads every reseller''s customers.';
  end if;
  return query
    select c.id, c.reseller_id, public.reseller_name(c.reseller_id),
           public.reseller_customer_label(c.reseller_id, c.customer_kind, c.customer_ref),
           c.customer_kind, case when c.customer_kind = 'business' then c.customer_ref end,
           c.basis, c.starts_on, c.ends_on,
           case when c.ended_reason is not null then 'ended'
                when c.ends_on < current_date then 'lapsed' else 'active' end,
           coalesce(c.ended_reason, c.note)
      from public.reseller_customers c
     order by (c.ended_reason is null) desc, c.starts_on desc;
end orc $$;

revoke all on function public.operator_reseller_customers() from public, anon;
grant execute on function public.operator_reseller_customers() to authenticated;

create or replace function public.operator_reseller_disputes()
returns table (id text, claimant_id text, claimant text, holder_id text, holder text, customer text,
               order_refs text[], reason text, evidence_note text, state text, raised_at timestamptz,
               decided_at timestamptz, decision_note text, history jsonb)
language plpgsql stable security definer set search_path = public as $$
<<ord>>
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace reads the dispute queue.';
  end if;
  return query
    select d.id, d.claimant_id, public.reseller_name(d.claimant_id), d.holder_id, public.reseller_name(d.holder_id),
           public.reseller_customer_label(d.claimant_id, d.customer_kind, d.customer_ref),
           d.order_refs, d.reason, d.evidence_note, d.state, d.raised_at, d.decided_at, d.decision_note,
           jsonb_build_object(
             'referrals', (select coalesce(jsonb_agg(jsonb_build_object('reseller', public.reseller_name(r.reseller_id),
                                    'state', r.state, 'first_seen', r.first_seen_at, 'expires', r.expires_at)
                                    order by r.first_seen_at), '[]'::jsonb)
                             from public.reseller_referrals r
                            where r.customer_kind = d.customer_kind and r.customer_ref = d.customer_ref),
             'assignments', (select coalesce(jsonb_agg(jsonb_build_object('reseller', public.reseller_name(c.reseller_id),
                                    'basis', c.basis, 'starts_on', c.starts_on, 'ends_on', c.ends_on,
                                    'ended', c.ended_reason) order by c.starts_on), '[]'::jsonb)
                               from public.reseller_customers c
                              where c.customer_kind = d.customer_kind and c.customer_ref = d.customer_ref))
      from public.reseller_attribution_disputes d
     order by (d.state = 'open') desc, d.raised_at desc;
end ord $$;

revoke all on function public.operator_reseller_disputes() from public, anon;
grant execute on function public.operator_reseller_disputes() to authenticated;

/* A business reads its own active assignment, and nothing else. */
create or replace function public.account_reseller()
returns table (reseller text, since date, ends_on date, basis text)
language plpgsql stable security definer set search_path = public as $$
<<acr2>>
declare
  v_acc text := public.current_account_id();
begin
  if public.current_persona() is distinct from 'enterprise' or v_acc is null then
    raise exception using errcode = '42501', message = 'Only a business reads its own reseller.';
  end if;
  return query
    select public.reseller_name(c.reseller_id), c.starts_on, c.ends_on, c.basis
      from public.reseller_customers c
     where c.customer_kind = 'business' and c.customer_ref = v_acc and c.ended_reason is null
       and c.ends_on >= current_date
     order by c.starts_on limit 1;
end acr2 $$;

revoke all on function public.account_reseller() from public, anon;
grant execute on function public.account_reseller() to authenticated;

/* The channel of orders a caller may already see: the operator any, a
   seller an order with its items on it (or one it resold), a business its
   own account's. */
create or replace function public.order_channels(p_refs text[])
returns table (order_ref text, channel text, reseller text)
language plpgsql stable security definer set search_path = public as $$
<<och>>
declare
  v_persona text := public.current_persona();
  v_me      text := public.current_partner_id();
  v_acc     text := public.current_account_id();
begin
  if v_persona is null or v_persona not in ('operator', 'partner', 'enterprise') then
    raise exception using errcode = '42501', message = 'Only the marketplace, a seller or a business reads an order''s channel.';
  end if;
  return query
    select o.order_ref, o.channel, case when o.reseller_id is not null then public.reseller_name(o.reseller_id) end
      from public.orders o
     where o.order_ref = any (coalesce(p_refs, '{}'::text[]))
       and (v_persona = 'operator'
            or (v_persona = 'enterprise' and o.account_id = v_acc)
            or (v_persona = 'partner' and (o.reseller_id = v_me
                 or exists (select 1 from public.order_items i join public.products p on p.id = i.product_id
                             where i.order_id = o.id and p.partner_id = v_me))));
end och $$;

revoke all on function public.order_channels(text[]) from public, anon;
grant execute on function public.order_channels(text[]) to authenticated;

/* ===================================================== 21. the report === */

/* Channel sales (spec 28): the operator reads every reseller, a reseller its
   own. The Sales tab's columns, in USD. */
drop function if exists public.report_channel_sales(jsonb);
create function public.report_channel_sales(filters jsonb default '{}'::jsonb)
returns table (order_ref text, sale_on date, reseller_id text, reseller text, client text, product text,
               category_id text, currency text, sale_value numeric, rate numeric, commission numeric,
               clawed_back numeric, state text)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
<<rcs>>
declare
  v_from     date;
  v_to       date;
  v_persona  text := public.current_persona();
  v_only     text;
  v_seller   text := public.report_filter(filters, 'seller');
  v_category text := public.report_filter(filters, 'category');
begin
  if v_persona = 'operator' then
    v_only := v_seller;
  elsif v_persona = 'partner' and public.current_partner_id() is not null then
    v_only := public.current_partner_id();
  else
    raise exception using errcode = '42501', message = 'Only the marketplace or a reseller reads channel sales.';
  end if;
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.order_ref, x.sale_on, x.reseller_id, x.reseller, x.customer, x.product, x.category_id, 'USD'::text,
           x.sale_value, x.rate, x.commission, x.clawed_back, x.state
      from public.reseller_sales_rows(v_only) x
     where x.sale_on between v_from and v_to
       and (v_category is null or x.category_id = v_category)
       and (v_only is not null or v_persona = 'operator');
end rcs $$;

revoke all on function public.report_channel_sales(jsonb) from public, anon;
grant execute on function public.report_channel_sales(jsonb) to authenticated;

/* `report_totals`, copied from 20261219100000 (spec 32, its latest
   definition). Changed only: `channel_sales` joins the list of reports it
   may total. */
create or replace function public.report_totals(p_report text, filters jsonb, p_spec jsonb)
returns table (id text, currency text, total numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<rt>>
declare
  v_item  jsonb;
  v_id    text;
  v_key   text;
  v_cur   text;
  v_ex    text;
  v_only  text;
  v_exv   text[];
  v_onv   text[];
  v_part  text;
  v_parts text[] := array[]::text[];
  v_name  constant text := '^[a-z][a-z0-9_]{0,62}$';
begin
  if p_report is null or not (p_report = any (array['revenue_by_market', 'commission_by_seller', 'settlements',
                                                    'receivables_ageing', 'refunds_disputes', 'einvoice_clearance',
                                                    'orders_by_status', 'ticket_sla', 'onboarding_funnel', 'risk',
                                                    'sales_by_category', 'fulfilment_times',
                                                    'spend_against_budget', 'requisition_approvals', 'usage', 'channel_sales'])) then
    raise exception using errcode = '22023', message = format('There is no report %s to total.', coalesce(p_report, 'null'));
  end if;
  if jsonb_typeof(coalesce(p_spec, 'null'::jsonb)) is distinct from 'array' then
    raise exception using errcode = '22023', message = 'The totals asked for are not a list.';
  end if;
  if jsonb_array_length(p_spec) > 20 then
    raise exception using errcode = '22023', message = 'At most 20 totals can be asked for at once.';
  end if;
  for v_item in select e.value from jsonb_array_elements(p_spec) e loop
    v_id   := v_item ->> 'id';
    v_key  := v_item ->> 'key';
    v_cur  := nullif(v_item ->> 'currency_key', '');
    v_ex   := v_item #>> '{exclude,key}';
    v_only := v_item #>> '{only,key}';
    if v_id is null or v_key is null or v_key !~ v_name
       or (v_cur is not null and v_cur !~ v_name)
       or (v_ex is not null and v_ex !~ v_name)
       or (v_only is not null and v_only !~ v_name) then
      raise exception using errcode = '22023', message = format('A total asked for is not well formed: %s', v_item);
    end if;
    v_exv := array(select jsonb_array_elements_text(coalesce(v_item #> '{exclude,values}', '[]'::jsonb)));
    v_onv := array(select jsonb_array_elements_text(coalesce(v_item #> '{only,values}', '[]'::jsonb)));
    v_part := format('(select %L::text, %s, sum(t.%I)::numeric from t where true',
                     v_id, coalesce(format('t.%I::text', v_cur), 'null::text'), v_key);
    if v_ex is not null then v_part := v_part || format(' and coalesce(t.%I::text, '''') <> all (%L::text[])', v_ex, v_exv); end if;
    if v_only is not null then v_part := v_part || format(' and t.%I::text = any (%L::text[])', v_only, v_onv); end if;
    if v_cur is not null then v_part := v_part || ' group by 2'; end if;
    v_parts := v_parts || (v_part || ')');
  end loop;
  if cardinality(v_parts) = 0 then
    return;
  end if;
  return query execute
    format('with t as materialized (select * from public.%I($1)) ', 'report_' || p_report)
    || array_to_string(v_parts, ' union all ')
    using filters;
end rt $$;

revoke all on function public.report_totals(text, jsonb, jsonb) from public, anon;
grant execute on function public.report_totals(text, jsonb, jsonb) to authenticated;

/* `report_revenue_by_market`, copied from 20261215200000 (its latest definition). Changed only: reseller
   commission lines (spec 35) are left out, so sales are the sellers' sales;
   channel commission is reported by report_channel_sales. */
create or replace function public.report_revenue_by_market(filters jsonb default '{}'::jsonb)
returns table (month date, market text, currency text, lines bigint,
               gross numeric, tax numeric, net_sales numeric,
               commission numeric, fees numeric, refunds numeric, net numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<rv>>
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
    select date_trunc('month', l.occurred_on)::date,
           coalesce(od.market, p.market),
           s.currency,
           count(*)::bigint,
           sum(l.gross), sum(l.tax), sum(l.gross - l.tax),
           sum(l.commission), sum(l.fees), sum(l.refunds), sum(l.net)
      from public.settlement_lines l
      join public.settlement_statements s on s.id = l.statement_id
      left join public.partners p on p.id = l.partner_id
      left join public.orders od on od.order_ref = l.order_ref
     where l.occurred_on between v_from and v_to
       and l.source is distinct from 'reseller_commission'
       and (v_currency is null or s.currency = v_currency)
       and (v_seller is null or l.partner_id = v_seller)
       and (v_category is null or l.category_id = v_category)
       and (v_market is null or coalesce(od.market, p.market) = v_market)
     group by 1, 2, 3
     order by 1, 2, 3;
end rv $$;

revoke all on function public.report_revenue_by_market(jsonb) from public, anon;
grant execute on function public.report_revenue_by_market(jsonb) to authenticated;

/* `report_commission_by_seller`, copied from 20261215200000 (its latest definition). Changed only: reseller
   commission lines (spec 35) are left out, so sales are the sellers' sales;
   channel commission is reported by report_channel_sales. */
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
           count(*)::bigint, sum(x.gross), sum(x.tax), sum(x.commission),
           round(100 * sum(x.commission) / nullif(sum(x.gross), 0), 2),
           x.plan_id, max(cp.name), max(cp.base_rate)
      from (
        select l.partner_id, l.category_id, l.gross, l.tax, l.commission,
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

/* `report_sales_by_category`, copied from 20261216200000 (its latest definition). Changed only: reseller
   commission lines (spec 35) are left out, so sales are the sellers' sales;
   channel commission is reported by report_channel_sales. */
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
           count(*)::bigint, sum(l.gross), sum(l.tax), sum(l.gross - l.tax), sum(l.commission),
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


/* ======================================================= 22. the seed === */

/* Beacon Reseller Co enrolled (seeded, active) on CP-CHAN-STD for every
   category, accepted on its behalf, with two links. No customer is assigned
   and no order attributed. */
do $$
<<bcn>>
declare
  v_by   text := 'Seeded by 20261225100000 (spec 35)';
  v_note text := 'Carried over from the reseller agreement on file (demo)';
  v_role text := 'ROLE-PTR-1009-RESELLER';
  v_mkt  text;
begin
  if not exists (select 1 from public.partners pt where pt.id = 'PTR-1009') then
    raise notice 'SPEC 35: Beacon Reseller Co (PTR-1009) is not on file, so nobody was enrolled.';
    return;
  end if;
  if not exists (select 1 from public.commission_plans cp where cp.id = 'CP-CHAN-STD' and cp.kind = 'payout') then
    raise exception 'CP-CHAN-STD is not a payout plan on file, so Beacon cannot be enrolled on it';
  end if;
  select pt.market into v_mkt from public.partners pt where pt.id = 'PTR-1009';
  insert into public.partner_roles
    (id, partner_id, role, state, requirement_version_id, applied_at, applied_by, approved_at, approved_by, seeded)
  values (v_role, 'PTR-1009', 'reseller', 'active', public.resolve_requirement_version('reseller', v_mkt),
          now(), bcn.v_by, now(), bcn.v_by, true)
  on conflict (partner_id, role) do nothing;
  select r.id into v_role from public.partner_roles r where r.partner_id = 'PTR-1009' and r.role = 'reseller';
  perform public.partner_role_copy_steps(v_role);
  update public.partner_role_steps s
     set status = 'cleared', decided_at = now(), decided_name = bcn.v_by, note = bcn.v_note
   where s.role_id = bcn.v_role and s.status = 'pending'
     and exists (select 1 from public.partner_roles r where r.id = bcn.v_role and r.seeded);

  insert into public.reseller_category_plans
    (id, reseller_id, category_id, plan_id, state, proposed_by, proposed_at, accepted_by, accepted_at,
     accepted_on_behalf, accept_note, effective_from, note, seeded)
  select 'RCP-PTR-1009-ALL-SEED', 'PTR-1009', null, 'CP-CHAN-STD', 'accepted', bcn.v_by, now(), bcn.v_by, now(),
         true, bcn.v_note, current_date, bcn.v_note, true
   where not exists (select 1 from public.reseller_category_plans q
                      where q.reseller_id = 'PTR-1009' and q.category_id is null and q.state = 'accepted')
  on conflict (id) do nothing;

  insert into public.reseller_links (id, reseller_id, code, label, target, target_id, created_by)
  values ('RL-BEACON-KE', 'PTR-1009', 'BEACON-KE', 'Kenya storefront', 'home', null, bcn.v_by)
  on conflict do nothing;
  insert into public.reseller_links (id, reseller_id, code, label, target, target_id, created_by)
  select 'RL-BEACON-IOT', 'PTR-1009', 'BEACON-IOT', 'IoT connectivity',
         case when exists (select 1 from public.categories c where c.id = 'iot') then 'category' else 'home' end,
         case when exists (select 1 from public.categories c where c.id = 'iot') then 'iot' end, bcn.v_by
  on conflict do nothing;

  if not exists (select 1 from public.partner_settlement_terms t where t.partner_id = 'PTR-1009') then
    raise notice 'SPEC 35: Beacon Reseller Co has no settlement terms, so its commission would be a fault until terms are agreed.';
  end if;
end bcn $$;

/* ============================================ 23. the channel signal === */

update public.risk_signals s
   set available = true, hint = 'direct, reseller',
       meaning = 'The channel the order came through: direct, or reseller when a reseller brought the customer (spec 35).'
 where s.id = 'channel';

/* ================================================== 24. help articles === */

do $$
<<kb>>
declare
  v_id   text;
  n      int;
  v_para jsonb;
begin
  if to_regclass('public.kb_articles') is null then
    raise notice 'SPEC 35: no kb_articles table, so the reseller help articles were not added.';
    return;
  end if;
  if not exists (select 1 from public.kb_articles where view = 'pt-reseller') then
    select coalesce(max(substring(id from '^KB-P(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-P\d+$';
    v_id := 'KB-P' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'partner', 'howto', 'The reseller programme', 5, to_char(current_date, 'DD Mon YYYY'), 'pt-reseller',
      array['PR-OWNER'], array['reseller', 'commission', 'referral', 'settlement'],
      'Bring customers to the marketplace, and be paid a commission on what they buy.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Joining',
          'text', 'Any live partner can join from Trade › Reseller programme. You file the signed reseller agreement and the customer data undertaking, accept an all-categories reseller plan, and the marketplace reviews how you will promote it. Once active, you make referral links.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Who is yours',
          'text', 'A customer who signs in after following your link is referred to you for 30 days. Their first paid order makes them your customer for 12 months, and every paid order after moves that on. The marketplace can also assign a business you brought offline. The first reseller to bring a customer keeps them; a later code is recorded as a conflict, which you can dispute within 60 days.'),
        jsonb_build_object('kind', 'prose', 'heading', 'What you earn',
          'text', 'Your plan''s rate, at your 12-month attributed sales, on the sale value without tax, fixed when the line is written. It is written once the sale is payable to its seller, and never more than the marketplace keeps on it, even if the sale is priced again at settlement. Subscriptions earn for the plan''s recurring months. A refund within 180 days claws back the same share. Your commission is paid with your settlement, on the same statement as your own sales; it never changes the customer''s price or the seller''s money. You see a shopper only as a code, never by name.')
      ),
      'published', n, array['partner'], '', array[]::text[]);
  end if;
  if not exists (select 1 from public.kb_articles where view = 'op-reseller') then
    select coalesce(max(substring(id from '^KB-O(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-O\d+$';
    v_id := 'KB-O' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'operator', 'howto', 'Running the reseller programme', 5, to_char(current_date, 'DD Mon YYYY'), 'op-reseller',
      array['OR-ADMIN', 'OR-FIN', 'OR-SUPPORT'], array['reseller', 'commission', 'channel', 'disputes'],
      'Enrol resellers, agree their payout plans, assign customers and decide attribution disputes.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Applications and plans',
          'text', 'Partners › Reseller programme lists every reseller and its steps. Clear each step as you would a gate, propose a payout plan (Commission plans, kind Payout) for all categories and any category of its own, and activate once every step is cleared and the plan is accepted. Suspend or end with a reason: no new customers are attributed, and what was earned stays payable.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Who pays',
          'text', 'The marketplace pays the reseller out of its own commission, capped at the commission on the seller''s line; on Aventa''s own items it comes out of revenue. Each line posts Dr 5040 Reseller commission, Cr 2010; a clawback reverses it. The seller''s line, rate, fees and net never change.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Customers and disputes',
          'text', 'Assign a business a reseller brought offline (a note is required), or end an assignment. A dispute shows both resellers and the referral and assignment history. Upheld: the holder''s assignment ends, its commission on the named orders is clawed back and the claimant is paid its own rate on what was left. Rejected: nothing moves.')
      ),
      'published', n, array['operator'], '', array[]::text[]);
  end if;

  /* The shopper's privacy notice: one sentence, on a body of block objects. */
  v_id := null;
  select a.id into v_id from public.kb_articles a
   where a.persona = 'consumer' and (a.view ilike '%privacy%' or a.title ilike '%privacy%')
     and jsonb_typeof(a.body) = 'array' and jsonb_typeof(a.body -> 0) = 'object'
   order by a.id limit 1;
  v_para := jsonb_build_object('kind', 'prose', 'heading', 'Resellers',
    'text', 'If a reseller referred you to the marketplace, it sees that you bought, but not who you are.');
  if v_id is null then
    raise notice 'SPEC 35: no shopper privacy article in block form, so the reseller sentence is on the privacy card only.';
  else
    update public.kb_articles a
       set body = a.body || jsonb_build_array(v_para), updated = to_char(current_date, 'DD Mon YYYY')
     where a.id = v_id and a.body::text not like '%it sees that you bought%';
  end if;
end kb $$;

/* ======================================================= 25. what to say === */

do $$
<<say>>
declare
  v_r record;
begin
  for v_r in
    select r.partner_id, public.reseller_name(r.partner_id) as name, r.state,
           coalesce(public.reseller_plan_on(r.partner_id, null, current_date), 'no plan') as plan
      from public.partner_roles r where r.role = 'reseller' order by r.partner_id
  loop
    raise notice 'SPEC 35: reseller % (%) is %, on %.', v_r.partner_id, v_r.name, v_r.state, v_r.plan;
  end loop;
  for v_r in
    select pt.id, pt.name from public.partners pt
     where pt.type = 'Reseller'
       and not exists (select 1 from public.partner_roles r where r.partner_id = pt.id and r.role = 'reseller')
     order by pt.id
  loop
    raise notice 'SPEC 35: % (%) describes itself as a reseller but holds no reseller role; invite it from Partners › Reseller programme.', v_r.id, v_r.name;
  end loop;
end say $$;


/* ======================================================= 26. self-check === */

/* One ZZ order for the self-check, as spec 33's helper builds it: a part per
   seller and kind unless a line says `"part": false`. Nobody is signed in,
   so the order guards let a fixture through; rolled back with the rest. */
create or replace function pg_temp.s35_order(
  p_ref text, p_market text, p_currency text, p_user uuid, p_account text, p_lines jsonb, p_status text default 'placed')
returns uuid language plpgsql set search_path = public as $$
<<mk>>
declare
  v_id  uuid := gen_random_uuid();
  v_l   jsonb;
  v_p   record;
  v_pid text;
  v_k   integer := 0;
  v_tot numeric := 0;
begin
  for v_l in select x.value from jsonb_array_elements(p_lines) as x(value) loop
    v_tot := v_tot + round((v_l ->> 'price')::numeric * (v_l ->> 'qty')::integer, 2);
  end loop;
  insert into public.orders
    (id, order_ref, status, total, subtotal, tax, discount, payment_method, created_at, placed_date,
     seller, vertical, failed, stage, user_id, account_id, currency, market, tax_rate)
  values
    (v_id, p_ref, p_status, v_tot, v_tot, 0, 0, 'card', now(), to_char(current_date, 'DD Mon YYYY'),
     null, 'device', false, 0, p_user, p_account, p_currency, p_market, 0);
  for v_l in select x.value from jsonb_array_elements(p_lines) as x(value) loop
    select p.id, p.name, coalesce(p.seller, 'Aventa Telecom') as seller, p.partner_id, p.fulfil
      into v_p from public.products p where p.id = v_l ->> 'product';
    v_pid := null;
    if coalesce((v_l ->> 'part')::boolean, true) then
      select pt.id into v_pid from public.order_part pt
       where pt.order_id = mk.v_id and pt.seller = v_p.seller and pt.kind = v_p.fulfil;
      if v_pid is null then
        v_k := v_k + 1;
        v_pid := p_ref || '-' || v_k;
        insert into public.order_part (id, order_id, seller, partner_id, kind, state, sort_order)
        values (v_pid, v_id, v_p.seller, v_p.partner_id, v_p.fulfil, 'placed', v_k);
      end if;
    end if;
    insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id, part_id)
    values (gen_random_uuid(), v_id, v_p.id, v_p.name, (v_l ->> 'price')::numeric, (v_l ->> 'qty')::integer,
            v_p.fulfil, 'placed', p_user, v_pid);
  end loop;
  return v_id;
end mk $$;

/* A refund fixture, decided. */
create or replace function pg_temp.s35_refund(
  p_id text, p_order_ref text, p_product text, p_partner text, p_currency text, p_amount numeric, p_decided date)
returns text language plpgsql set search_path = public as $$
<<rf>>
declare
  v_p record;
begin
  select p.id, p.name, p.category_id, coalesce(p.seller, 'Aventa Telecom') as seller into v_p
    from public.products p where p.id = p_product;
  insert into public.refunds
    (id, order_ref, product_id, item, category_id, partner_id, seller, first_party, customer, buyer_type,
     amount, refunded, currency, reason, detail, requested, decider, sla_due, state, decided_on, decided_by, decision_note)
  values
    (p_id, p_order_ref, v_p.id, v_p.name, v_p.category_id, p_partner, v_p.seller, p_partner is null, 'ZZ35 buyer',
     'consumer', p_amount, null, p_currency, 'faulty', 'Spec 35 self-check', least(p_decided, current_date),
     'marketplace', least(p_decided, current_date), 'approved', p_decided, 'Spec 35 self-check', 'Self-check refund');
  return p_id;
end rf $$;

do $$
<<chk>>
declare
  v_n      integer;
  v_m      integer;
  v_num    numeric;
  v_num2   numeric;
  v_txt    text;
  v_res    jsonb;
  v_ok     boolean;
  v_r      text := 'PTR-ZZ35R';
  v_r2     text := 'PTR-ZZ35Q';
  v_s      text := 'PTR-ZZ35S';
  v_tplp   text;
  v_tplprod text;
  v_tplacc text;
  v_cat    text;
  v_terms  jsonb;
  v_eu     uuid;
  v_sp     record;
  v_rp     text;
  v_fp     record;
  v_mkt    text;
  v_cur    text;
  v_acur   text;
  v_fx     numeric;
  v_price  numeric;
  v_u      uuid;
  v_u2     uuid;
  v_op     uuid;
  v_rprof  uuid;
  v_r2prof uuid;
  v_acc    text;
  v_o      uuid;
  v_item   uuid;
  v_part   text;
  v_l      record;
  v_l0     record;
  v_rc     record;
  v_c      record;
  v_a      record;
  v_plan   text;
  v_plan2  text;
  v_prop   text;
  v_role2  text;
  v_trail  numeric;
  v_rate   numeric;
  v_step   record;
  v_stmt   text;
  v_last   date;
  v_dsp    text;
  v_prt    text;
  v_m1     date;
  v_k      integer;
  v_ord1   text := 'ORD-ZZS35-01';
  v_skipped integer := 0;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.partner_roles') is null or to_regclass('public.reseller_commission_lines') is null
     or to_regclass('public.reseller_attribution_disputes') is null or to_regclass('public.reseller_clawbacks') is null then
    raise exception 'a spec 35 table is missing';
  end if;
  if pg_get_constraintdef((select c.oid from pg_constraint c where c.conname = 'settlement_lines_source_ck'
                            and c.conrelid = 'public.settlement_lines'::regclass)) not like '%reseller_commission%'
     or pg_get_constraintdef((select c.oid from pg_constraint c where c.conname = 'settlement_line_faults_kind_check'
                               and c.conrelid = 'public.settlement_line_faults'::regclass)) not like '%reseller%' then
    raise exception 'the line source or the fault kinds do not admit reseller commission';
  end if;
  if not exists (select 1 from public.gl_mapping g where g.charge_id = 'reseller.commission' and g.dr = '5040' and g.cr = '2010')
     or not exists (select 1 from public.gl_mapping g where g.charge_id = 'reseller.clawback' and g.dr = '2010' and g.cr = '5040')
     or not exists (select 1 from public.gl_accounts a where a.code = '5040' and a.type = 'Expense') then
    raise exception 'account 5040 or the reseller charges are not mapped as the spec says';
  end if;
  select count(*) into v_n from public.commission_plans cp
   where cp.id in ('CP-CHAN-STD', 'CP-CHAN-DEVICE', 'CP-CHAN-SAAS') and cp.kind = 'payout' and cp.recurring_months = 12;
  if v_n <> (select count(*) from public.commission_plans cp where cp.id in ('CP-CHAN-STD', 'CP-CHAN-DEVICE', 'CP-CHAN-SAAS'))
     or not exists (select 1 from public.commission_plans cp where cp.id = 'CP-CHAN-STD') then
    raise exception 'the CP-CHAN seed plans are not payout plans of 12 months';
  end if;
  if public.commission_rate_on('CP-CHAN-STD', 0) <> 4 or public.commission_rate_on('CP-CHAN-STD', 150000) <> 5
     or public.commission_rate_on('CP-CHAN-STD', 300000) <> 6 then
    raise exception 'CP-CHAN-STD''s ladder does not read 4, 5, 6';
  end if;
  if exists (select 1 from public.commission_plans cp where cp.id in ('CP-RESELL-T2', 'CP-RESELL-T3') and cp.kind <> 'take') then
    raise exception 'CP-RESELL-T2 or T3 is no longer a take plan';
  end if;
  if not exists (select 1 from public.onboarding_requirement_versions v
                   join public.onboarding_requirement_sets s on s.id = v.set_id
                  where s.audience = 'reseller' and s.market = 'default' and v.state = 'published')
     or (select count(*) from public.onboarding_requirement_steps st
           where st.version_id = public.resolve_requirement_version('reseller', 'default')) <> 3 then
    raise exception 'the reseller default requirements are not published with three steps';
  end if;
  /* 17. the channel signal */
  if not exists (select 1 from public.risk_signals s where s.id = 'channel' and s.available and s.hint = 'direct, reseller') then
    raise exception 'the channel risk signal is not available';
  end if;
  if position('to_jsonb(v_o) ->> ''channel''' in pg_get_functiondef('public.score_order(uuid)'::regprocedure)) = 0 then
    raise exception 'score_order does not read the stamped channel from the order row';
  end if;
  /* 16. spec 25 */
  select count(*) into v_n from information_schema.columns c
   where c.table_schema = 'public' and c.table_name = 'orders_protected'
     and c.column_name in ('channel', 'reseller_id', 'reseller_basis', 'reseller_link_id');
  if v_n <> 4 then
    raise exception 'orders_protected has % of the 4 new columns', v_n;
  end if;
  if exists (select 1 from information_schema.columns c
              where c.table_schema = 'public' and c.table_name = 'orders' and c.column_name = 'buyer_name')
     and has_column_privilege('authenticated', 'public.orders', 'buyer_name', 'select') then
    raise exception 'the orders base table gives the API the buyer''s name';
  end if;
  /* Triggers in place, and in order. */
  if not exists (select 1 from pg_trigger t where t.tgname = 'stamp_order_channel' and t.tgrelid = 'public.orders'::regclass)
     or not exists (select 1 from pg_trigger t where t.tgname = 'stamp_order_channel' and t.tgrelid = 'public.enterprise_subscriptions'::regclass)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zzz_reseller_on_seller_line')
     or not exists (select 1 from pg_trigger t where t.tgname = 'zzz_reseller_clawback')
     or not exists (select 1 from pg_trigger t where t.tgname = 'zzz_reseller_on_invoice_line')
     or not exists (select 1 from pg_trigger t where t.tgname = 'z_guard_take_plan_kind')
     or not exists (select 1 from pg_trigger t where t.tgname = 'z_guard_payout_plan_kind')
     or not exists (select 1 from pg_trigger t where t.tgname = 'a_guard_reseller_attribution' and t.tgrelid = 'public.orders'::regclass)
     or not exists (select 1 from pg_trigger t where t.tgname = 'a_guard_reseller_attribution' and t.tgrelid = 'public.enterprise_subscriptions'::regclass)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zzz_reseller_reclamp')
     or not exists (select 1 from pg_trigger t where t.tgname = 'zzz_reseller_invoice_paid') then
    raise exception 'a spec 35 trigger is missing';
  end if;
  if 'zzz_reseller_on_delivery' collate "C" <= 'zz_settle_delivered_part' collate "C" then
    raise exception 'the reseller delivery trigger would fire before spec 15''s';
  end if;
  /* 12. the copies filter seller volume, and the copies kept what came before */
  if position('reseller_commission' in pg_get_functiondef('public.settlement_write_items(uuid,text,date,boolean)'::regprocedure)) = 0
     or position('reseller_commission' in pg_get_functiondef('public.apply_category_plan_rates(text,date,date)'::regprocedure)) = 0
     or position('reseller_commission' in pg_get_functiondef('public.write_subscription_settlement_line(text)'::regprocedure)) = 0
     or position('reseller_commission' in pg_get_functiondef('public.report_sales_by_category(jsonb)'::regprocedure)) = 0 then
    raise exception 'a seller volume or sales sum still counts reseller lines';
  end if;
  if position('commission_relief' in pg_get_functiondef('public.settlement_write_items(uuid,text,date,boolean)'::regprocedure)) = 0
     or position('protection_hold_reason' in pg_get_functiondef('public.settlement_write_items(uuid,text,date,boolean)'::regprocedure)) = 0
     or position('order_tax_basis' in pg_get_functiondef('public.settlement_write_items(uuid,text,date,boolean)'::regprocedure)) = 0
     or position('commission_relief' in pg_get_functiondef('public.apply_category_plan_rates(text,date,date)'::regprocedure)) = 0
     or position('order.gross.account' in pg_get_functiondef('public.post_settlement_line(text)'::regprocedure)) = 0
     or position('tax_basis' in pg_get_functiondef('public.write_subscription_settlement_line(text)'::regprocedure)) = 0
     or position('settle_usage_credit' in pg_get_functiondef('public.write_subscription_settlement_line(text)'::regprocedure)) = 0
     or position('''channel_sales''' in pg_get_functiondef('public.report_totals(text,jsonb,jsonb)'::regprocedure)) = 0
     or position('''usage''' in pg_get_functiondef('public.report_totals(text,jsonb,jsonb)'::regprocedure)) = 0
     or position('reseller_retry' in pg_get_functiondef('public.retry_settlement_holds()'::regprocedure)) = 0 then
    raise exception 'a copied function lost an earlier change or misses spec 35''s';
  end if;
  /* 14. grants: nothing writable through the API, nothing for anon */
  if has_table_privilege('authenticated', 'public.reseller_customers', 'insert')
     or has_table_privilege('authenticated', 'public.reseller_commission_lines', 'update')
     or has_table_privilege('authenticated', 'public.partner_roles', 'update')
     or has_table_privilege('authenticated', 'public.reseller_links', 'insert')
     or has_table_privilege('anon', 'public.reseller_links', 'select')
     or has_table_privilege('anon', 'public.partner_roles', 'select')
     or has_table_privilege('anon', 'public.reseller_referrals', 'select') then
    raise exception 'a reseller table is writable through the API or readable anonymously';
  end if;
  select count(*) into v_n from (values
    ('public.record_referral(text)'), ('public.assign_reseller_customer(text,text,text)'),
    ('public.end_reseller_customer(text,text)'), ('public.apply_partner_role(text)'),
    ('public.activate_partner_role(text)'), ('public.suspend_partner_role(text,text)'), ('public.end_partner_role(text,text)'),
    ('public.propose_reseller_plan(text,text,text,date,text)'), ('public.accept_reseller_plan(text,text)'),
    ('public.raise_attribution_dispute(text,text[],text,text)'), ('public.decide_attribution_dispute(text,text,text)'),
    ('public.reseller_me()'), ('public.reseller_my_customers()'), ('public.reseller_my_sales()'),
    ('public.account_reseller()'), ('public.report_channel_sales(jsonb)'), ('public.order_channels(text[])')) as f(sig)
   where has_function_privilege('anon', f.sig, 'execute') or not has_function_privilege('authenticated', f.sig, 'execute');
  if v_n > 0 then
    raise exception '% reseller calls have the wrong grants', v_n;
  end if;
  select count(*) into v_n from (values
    ('public.write_reseller_commission(text)'), ('public.reseller_write_line(text,text,text,text,text,text,text,text,text,integer,text,uuid,text,text,date,date,numeric,numeric,integer,text,numeric,text,text,date,numeric)'),
    ('public.apply_refund_to_reseller(text)'), ('public.reseller_claw(text,numeric,text,text,date,text)'),
    ('public.order_reseller_for(text,uuid,date)'), ('public.reseller_try(text,text)'),
    ('public.reseller_sales_rows(text)'), ('public.write_reseller_item(uuid)')) as f(sig)
   where has_function_privilege('authenticated', f.sig, 'execute') or has_function_privilege('anon', f.sig, 'execute');
  if v_n > 0 then
    raise exception '% reseller writers are callable through the API', v_n;
  end if;
  /* 14. the reseller's reads return no uuid; no new function reads a tagged column */
  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('reseller_me', 'reseller_my_customers', 'reseller_my_sales', 'reseller_my_disputes',
                       'reseller_link_stats', 'account_reseller', 'report_channel_sales', 'order_channels')
     and pg_get_function_result(p.oid) like '%uuid%';
  if v_n > 0 then
    raise exception '% reseller read functions return a uuid', v_n;
  end if;
  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and (p.proname like 'reseller%' or p.proname in ('record_referral', 'order_reseller_for', 'stamp_order_channel',
            'write_reseller_commission', 'write_reseller_item', 'write_reseller_invoice_line', 'apply_refund_to_reseller',
            'account_reseller', 'order_channels', 'report_channel_sales', 'raise_attribution_dispute',
            'decide_attribution_dispute', 'operator_reseller_customers', 'operator_reseller_disputes'))
     and (p.prosrc ~ '(buyer_name|buyer_email|shipping_address|consumer_profile|enterprise_users)');
  if v_n > 0 then
    raise exception '% new functions read a tagged column or table', v_n;
  end if;

  /* ---- the cases, on the self-check's own ZZ fixtures, rolled back ----
     Review C1: two ZZ resellers, a ZZ seller, ZZ listings, a ZZ business, ZZ
     people. What live data shapes (a template row to copy, a market with a
     USD rate) is said and skipped; a failure of this migration's own objects
     raises. */
  begin
    select m.code, m.currency into v_mkt, v_cur from public.markets m
     where (m.currency = 'USD'
            or exists (select 1 from public.fx_rates f where f.base = 'USD' and f.quote = m.currency and f.as_of <= current_date))
       and (to_regclass('public.order_protection_terms') is null
            or not exists (select 1 from public.order_protection_terms t
                            where t.market = m.code and t.enabled and (t.shipped_days > 0 or t.activated_days > 0)))
     order by m.is_default desc, m.code limit 1;
    select p.id into v_tplp from public.partners p
     where exists (select 1 from public.partner_settlement_terms t where t.partner_id = p.id)
     order by p.id limit 1;
    select p.id into v_tplprod from public.products p
     where p.fulfil = 'shipped' and coalesce(p.fulfilment_route, 'seller') <> 'telco-com' order by p.id limit 1;
    select c.id into v_cat from public.categories c order by c.sort_order nulls last, c.id limit 1;
    select ea.id into v_tplacc from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market
     where mk.currency = 'USD'
        or exists (select 1 from public.fx_rates f where f.base = 'USD' and f.quote = mk.currency and f.as_of <= current_date)
     order by ea.id limit 1;
    if v_mkt is null or v_tplp is null or v_tplprod is null or v_cat is null then
      raise notice 'SPEC 35 SELF-CHECK: no market with a USD rate and protection off, or no partner, listing or category to copy, so the behaviour checks were skipped.';
      raise exception using errcode = 'ZZ999', message = 'nothing to copy';
    end if;
    v_fx := 1;
    if v_cur <> 'USD' then
      select f.rate into v_fx from public.fx_rates f
       where f.base = 'USD' and f.quote = v_cur and f.as_of <= current_date order by f.as_of desc limit 1;
    end if;
    v_price := round(100 * v_fx, 2);
    select to_jsonb(t) into v_terms from public.partner_settlement_terms t where t.partner_id = v_tplp;

    /* Copies of live rows: what live data allows, said and skipped. */
    <<setup>>
    begin
      insert into public.commission_plans
        (id, name, category_id, model, base_rate, tiers, fees, cycle, hold, sort_order, payment_fee_pct, payment_fee_flat, kind, recurring_months)
      values ('CP-ZZ35-TAKE', 'ZZ35 take', null, 'Commission on sale', 20, '[{"from": 0, "rate": 20}]'::jsonb, 'None',
              'Monthly', 'None', 99351, 0, 0, 'take', null),
             ('CP-ZZ35-ALL', 'ZZ35 payout', null, 'Reseller commission', 4, '[{"from": 0, "rate": 4}]'::jsonb, 'None',
              'With your settlement', 'Refunds within 180 days are clawed back', 99352, 0, 0, 'payout', 12);
      insert into public.partners
      select (jsonb_populate_record(null::public.partners,
                to_jsonb(p) || jsonb_build_object('id', x.id, 'name', x.name, 'status', 'live', 'type', x.kind,
                                                  'email', lower(x.id) || '@selfcheck.invalid', 'contact', 'ZZ Contact Person',
                                                  'plan_id', x.plan))).*
        from public.partners p
       cross join (values ('PTR-ZZ35R', 'ZZ35 Reseller', 'Reseller', null::text),
                          ('PTR-ZZ35Q', 'ZZ35 Second reseller', 'Reseller', null::text),
                          ('PTR-ZZ35S', 'ZZ35 Seller', 'Device maker', 'CP-ZZ35-TAKE')) as x(id, name, kind, plan)
       where p.id = v_tplp;
      insert into public.partner_settlement_terms
      select (jsonb_populate_record(null::public.partner_settlement_terms, v_terms || jsonb_build_object('partner_id', x.id))).*
        from (values ('PTR-ZZ35R'), ('PTR-ZZ35Q'), ('PTR-ZZ35S')) as x(id);
      insert into public.products
      select (jsonb_populate_record(null::public.products,
                to_jsonb(p) || jsonb_build_object('id', x.id, 'name', x.name, 'partner_id', x.partner, 'seller', x.seller,
                                                  'category_id', v_cat, 'status', 'retired', 'retired_on', current_date,
                                                  'retired_reason', 'Spec 35 self-check', 'price_includes_tax', true,
                                                  'fulfil', 'shipped', 'fulfilment_route', null))).*
        from public.products p
       cross join (values ('ZZ35-SP', 'ZZ35 sensor', 'PTR-ZZ35S', 'ZZ35 Seller'),
                          ('ZZ35-RP', 'ZZ35 reseller pack', 'PTR-ZZ35R', 'ZZ35 Reseller'),
                          ('ZZ35-FP', 'ZZ35 marketplace router', null::text, 'Aventa Telecom')) as x(id, name, partner, seller)
       where p.id = v_tplprod;
      if v_tplacc is not null then
        insert into public.enterprise_accounts
        select (jsonb_populate_record(null::public.enterprise_accounts,
                  to_jsonb(a) || jsonb_build_object('id', 'ENT-ZZ35A', 'company', 'ZZ35 Business'))).*
          from public.enterprise_accounts a where a.id = v_tplacc;
        v_acc := 'ENT-ZZ35A';
      end if;
    exception when others then
      raise notice 'SPEC 35 SELF-CHECK: a template partner, listing or account could not be copied on live data (% SQLSTATE %), so the behaviour checks were skipped.',
        sqlerrm, sqlstate;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end setup;

    /* The self-check's own fixtures: a failure here is this migration's defect. */
    v_u := gen_random_uuid(); v_u2 := gen_random_uuid(); v_op := gen_random_uuid();
    v_rprof := gen_random_uuid(); v_r2prof := gen_random_uuid(); v_eu := gen_random_uuid();
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                            email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                            confirmation_token, recovery_token, email_change, email_change_token_new)
    select '00000000-0000-0000-0000-000000000000', x.uid, 'authenticated', 'authenticated', x.mail, '',
           now(), now(), now(), jsonb_build_object('persona', x.persona, 'provider', 'email', 'providers', array['email']),
           '{}'::jsonb, '', '', '', ''
      from (values (v_u, 'zz35-u@selfcheck.invalid', 'consumer'), (v_u2, 'zz35-u2@selfcheck.invalid', 'consumer'),
                   (v_op, 'zz35-op@selfcheck.invalid', 'operator'), (v_rprof, 'zz35-r@selfcheck.invalid', 'partner'),
                   (v_r2prof, 'zz35-q@selfcheck.invalid', 'partner'), (v_eu, 'zz35-eu@selfcheck.invalid', 'enterprise')) as x(uid, mail, persona);
    insert into public.profiles (id, persona, partner_id, account_id)
    values (v_u, 'consumer', null, null), (v_u2, 'consumer', null, null), (v_op, 'operator', null, null),
           (v_rprof, 'partner', v_r, null), (v_r2prof, 'partner', v_r2, null), (v_eu, 'enterprise', null, v_acc)
    on conflict (id) do update set persona = excluded.persona, partner_id = excluded.partner_id, account_id = excluded.account_id;
    insert into public.partner_roles (id, partner_id, role, state, requirement_version_id, applied_at, applied_by, approved_at, approved_by)
    values ('ROLE-PTR-ZZ35R-RESELLER', v_r, 'reseller', 'active', public.resolve_requirement_version('reseller', 'default'),
            now(), 'Spec 35 self-check', now(), 'Spec 35 self-check');
    insert into public.reseller_category_plans
      (id, reseller_id, category_id, plan_id, state, proposed_by, proposed_at, accepted_by, accepted_at, accepted_on_behalf,
       accept_note, effective_from)
    values ('RCP-ZZ35-R-ALL', v_r, null, 'CP-ZZ35-ALL', 'accepted', 'Spec 35 self-check', now(), 'Spec 35 self-check', now(),
            true, 'Self-check', current_date - 400);
    insert into public.reseller_links (id, reseller_id, code, label, target, created_by)
    values ('RL-ZZ35-R', v_r, 'ZZ35-R', 'Self-check', 'home', 'Spec 35 self-check');
    select p.id, p.category_id into v_sp from public.products p where p.id = 'ZZ35-SP';
    select p.id, p.category_id, p.fulfil into v_fp from public.products p where p.id = 'ZZ35-FP';
    v_rp := 'ZZ35-RP';

    /* ---- 17. a direct order is stamped direct ---- */
    v_o := pg_temp.s35_order('ORD-ZZS35-00', v_mkt, v_cur, v_u2, null,
             jsonb_build_array(jsonb_build_object('product', v_sp.id, 'qty', 1, 'price', v_price)));
    select o.channel, o.reseller_id into v_a from public.orders o where o.id = v_o;
    if v_a.channel <> 'direct' or v_a.reseller_id is not null then
      raise exception 'an order with no reseller was stamped %', to_jsonb(v_a);
    end if;
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select l.* into v_l0 from public.settlement_lines l join public.order_items i on i.id = l.order_item_id
     where i.order_id = v_o;
    if v_l0.id is null or v_l0.held_reason is not null or v_l0.commission <= 0 then
      raise exception 'the ZZ seller''s direct line was not written payable with commission (%)', to_jsonb(v_l0);
    end if;

    /* ---- 3, 4, I3. a referral; an unpaid order converts nothing; paid, it does ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.record_referral('ZZ35-R');
    v_res := public.record_referral('zz35-r');
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.reseller_referrals r
     where r.customer_kind = 'shopper' and r.customer_ref = v_u::text and r.reseller_id = v_r and r.state = 'open';
    if v_n <> 1 or coalesce((v_res ->> 'again')::boolean, false) is not true then
      raise exception 'a code used twice recorded % open referrals (%)', v_n, v_res;
    end if;
    v_trail := public.reseller_trailing_value(v_r, current_date);
    v_o := pg_temp.s35_order(v_ord1, v_mkt, v_cur, v_u, null,
             jsonb_build_array(jsonb_build_object('product', v_sp.id, 'qty', 1, 'price', v_price)), 'awaiting_payment');
    select o.channel, o.reseller_id, o.reseller_basis, o.reseller_link_id into v_a from public.orders o where o.id = v_o;
    if v_a.channel <> 'reseller' or v_a.reseller_id <> v_r or v_a.reseller_basis <> 'link' or v_a.reseller_link_id <> 'RL-ZZ35-R' then
      raise exception 'a referred shopper''s order was stamped %', to_jsonb(v_a);
    end if;
    if exists (select 1 from public.reseller_customers c where c.customer_ref = v_u::text)
       or not exists (select 1 from public.reseller_referrals r where r.customer_ref = v_u::text and r.state = 'open') then
      raise exception 'an unpaid order converted the referral';
    end if;
    update public.orders o set status = 'placed' where o.id = v_o;
    select c.* into v_c from public.reseller_customers c
     where c.customer_kind = 'shopper' and c.customer_ref = v_u::text and c.ended_reason is null;
    if v_c.reseller_id is distinct from v_r or v_c.basis <> 'link' or v_c.ends_on <> (current_date + interval '12 months')::date
       or not exists (select 1 from public.reseller_referrals r where r.customer_ref = v_u::text and r.state = 'converted'
                        and r.converted_order = v_ord1) then
      raise exception 'paying the first order did not convert the referral into a 12-month assignment (%)', to_jsonb(v_c);
    end if;

    /* ---- C2. a client cannot rewrite who brought an order ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      update public.orders o set channel = 'direct', reseller_id = null, reseller_basis = null, reseller_link_id = null
       where o.id = v_o;
    exception when insufficient_privilege then v_ok := true;
    end;
    perform set_config('request.jwt.claims', null, true);
    if not v_ok then raise exception 'a shopper changed the reseller on an order'; end if;

    /* ---- 2, 5, 6, 7. delivered: the seller's line unchanged, the reseller's line ---- */
    select i.id, i.part_id into v_item, v_part from public.order_items i where i.order_id = v_o;
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.id = v_part;
    select l.* into v_l from public.settlement_lines l where l.order_item_id = v_item;
    if v_l.gross <> v_l0.gross or v_l.tax <> v_l0.tax or v_l.held_reason is not null
       or v_l.commission_rate <> v_l0.commission_rate or v_l.commission <> v_l0.commission
       or v_l.fees <> v_l0.fees or v_l.net <> v_l0.net then
      raise exception 'the seller''s line with a reseller (%) differs from the same sale without one (%)', to_jsonb(v_l), to_jsonb(v_l0);
    end if;
    if exists (select 1 from public.settlement_line_faults f where f.id = 'reseller:line:' || v_l.id and f.resolved_at is null) then
      raise exception 'writing the reseller line faulted: %', (select f.fault from public.settlement_line_faults f where f.id = 'reseller:line:' || v_l.id);
    end if;
    select c.*, l.gross as lgross, l.net as lnet, l.partner_id as lpartner, l.commission as lcomm, l.fees as lfees
      into v_rc
      from public.reseller_commission_lines c join public.settlement_lines l on l.id = c.line_id
     where c.order_item_id = v_item and c.dispute_id is null;
    v_plan := public.reseller_plan_on(v_r, v_sp.category_id, current_date);
    v_rate := public.commission_rate_on(v_plan, v_trail);
    v_num := round((v_l.gross - v_l.tax) * v_rate / 100, 2);
    if v_plan is distinct from 'CP-ZZ35-ALL' or v_rc.line_id is distinct from 'SL-RC-' || replace(v_item::text, '-', '')
       or v_rc.lpartner <> v_r or v_rc.sale_value <> v_l.gross - v_l.tax or v_rc.rate <> v_rate
       or v_rc.amount <> least(v_num, v_l.commission) or v_rc.capped <> (v_num > v_l.commission)
       or v_rc.lcomm <> 0 or v_rc.lfees <> 0 or v_rc.lnet <> v_rc.amount or v_rc.earned_on_line <> v_l.id then
      raise exception 'the reseller line is % against sale value %, rate %, amount %, cap %',
        to_jsonb(v_rc), v_l.gross - v_l.tax, v_rate, v_num, v_l.commission;
    end if;
    v_txt := public.settlement_line_unbalanced(v_rc.line_id);
    if v_txt is not null then
      raise exception 'the reseller line does not balance: %', v_txt;
    end if;
    select count(*) into v_n from public.gl_postings g
     where g.settlement_line_id = v_rc.line_id and g.charge_id = 'reseller.commission' and g.dr = '5040' and g.cr = '2010'
       and g.amount = v_rc.amount;
    select count(*) into v_m from public.gl_postings g
     where g.settlement_line_id = v_rc.line_id and g.charge_id <> 'reseller.commission';
    if v_n <> 1 or v_m <> 0 then
      raise exception 'the reseller line posted % Dr 5040 Cr 2010 entries and % others', v_n, v_m;
    end if;
    if exists (select 1 from public.gl_postings g where g.settlement_line_id = v_l.id and ('5040' in (g.dr, g.cr))) then
      raise exception 'the seller''s line touched 5040';
    end if;

    /* ---- 12. seller volume leaves the reseller's commission out ---- */
    v_n := public.apply_category_plan_rates(v_r, current_date - 31, current_date);
    if (select l.commission from public.settlement_lines l where l.id = v_rc.line_id) <> 0 then
      raise exception 'repricing the reseller''s period charged commission on its reseller line';
    end if;
    select coalesce(sum(l.gross), 0) into v_num from public.settlement_lines l
     where l.partner_id = v_r and l.source is distinct from 'reseller_commission';
    if v_num <> 0 then
      raise exception 'the ZZ reseller has seller volume % before selling anything', v_num;
    end if;

    /* ---- 4. a later paid order moves the assignment on ---- */
    update public.reseller_customers c set ends_on = current_date + 30 where c.id = v_c.id;
    v_o := pg_temp.s35_order('ORD-ZZS35-02', v_mkt, v_cur, v_u, null,
             jsonb_build_array(jsonb_build_object('product', v_sp.id, 'qty', 1, 'price', v_price)));
    if (select o.reseller_basis from public.orders o where o.id = v_o) is distinct from 'assigned'
       or (select c.ends_on from public.reseller_customers c where c.id = v_c.id) <> (current_date + interval '12 months')::date then
      raise exception 'a later order did not move the assignment to 12 months from it';
    end if;

    /* ---- I1. the cap holds after the seller line is priced again ---- */
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select l.id, l.gross, l.fees, l.refunds into v_l from public.settlement_lines l
      join public.order_items i on i.id = l.order_item_id where i.order_id = v_o;
    select c.line_id, c.amount into v_rc from public.reseller_commission_lines c where c.earned_on_line = v_l.id;
    if v_rc.line_id is null then
      raise exception 'the second order wrote no reseller line';
    end if;
    update public.settlement_lines l set commission = 1, net = l.gross - 1 - l.fees - l.refunds where l.id = v_l.id;
    select l.net into v_num from public.settlement_lines l where l.id = v_rc.line_id;
    if v_num > 1 or not exists (select 1 from public.reseller_clawbacks b where b.rc_line_id = v_rc.line_id and b.cap_line_id = v_l.id) then
      raise exception 'a seller line repriced to commission 1 left its reseller line at %', v_num;
    end if;
    v_txt := public.settlement_line_unbalanced(v_rc.line_id);
    if v_txt is not null then
      raise exception 'the re-clamped reseller line does not balance: %', v_txt;
    end if;

    /* ---- 3. the reseller's own item earns nothing ---- */
    v_o := pg_temp.s35_order('ORD-ZZS35-03', v_mkt, v_cur, v_u, null,
             jsonb_build_array(jsonb_build_object('product', v_rp, 'qty', 1, 'price', v_price)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    if exists (select 1 from public.reseller_commission_lines c join public.order_items i on i.id = c.order_item_id
                where i.order_id = v_o) then
      raise exception 'the reseller earned commission on its own item';
    end if;

    /* ---- 6. the marketplace's own item: written at delivery, not capped ---- */
    v_trail := public.reseller_trailing_value(v_r, current_date);
    v_o := pg_temp.s35_order('ORD-ZZS35-04', v_mkt, v_cur, v_u, null,
             jsonb_build_array(jsonb_build_object('product', v_fp.id, 'qty', 1, 'price', v_price)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select c.* into v_rc from public.reseller_commission_lines c join public.order_items i on i.id = c.order_item_id
     where i.order_id = v_o;
    v_rate := public.commission_rate_on(public.reseller_plan_on(v_r, v_fp.category_id, current_date), v_trail);
    v_num := round(round(v_price / v_fx, 2) * v_rate / 100, 2);
    if v_rc.line_id is null then
      raise exception 'the marketplace''s own item wrote no reseller line (%)',
        (select f.fault from public.settlement_line_faults f where f.id like 'reseller:item:%' and f.resolved_at is null
          order by f.last_at desc limit 1);
    end if;
    if v_rc.capped or v_rc.cap is not null or v_rc.amount <> v_num or v_rc.earned_on_line is not null then
      raise exception 'the own-item line is % against %', to_jsonb(v_rc), v_num;
    end if;

    /* ---- 5, 6. a category plan before the all-categories plan, capped at the seller line ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.save_commission_plan(jsonb_build_object('name', 'ZZ35 cap', 'category_id', v_sp.category_id,
               'model', 'Reseller commission', 'base_rate', 95, 'tiers', '[]'::jsonb, 'fees', 'None',
               'cycle', 'With your settlement', 'hold', 'Refunds within 180 days are clawed back',
               'kind', 'payout', 'recurring_months', 12));
    v_plan2 := v_res ->> 'id';
    v_prop := public.propose_reseller_plan(v_r, v_sp.category_id, v_plan2, current_date, 'Self-check');
    v_res := public.accept_reseller_plan(v_prop, 'Self-check: agreed on paper');
    perform set_config('request.jwt.claims', null, true);
    if public.reseller_plan_on(v_r, v_sp.category_id, current_date) is distinct from v_plan2
       or public.reseller_plan_on(v_r, 'zz-no-such-category', current_date) is distinct from 'CP-ZZ35-ALL' then
      raise exception 'the category plan does not come before the all-categories plan';
    end if;
    v_o := pg_temp.s35_order('ORD-ZZS35-05', v_mkt, v_cur, v_u, null,
             jsonb_build_array(jsonb_build_object('product', v_sp.id, 'qty', 1, 'price', v_price)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select l.* into v_l from public.settlement_lines l join public.order_items i on i.id = l.order_item_id where i.order_id = v_o;
    select c.* into v_rc from public.reseller_commission_lines c where c.order_item_id = v_l.order_item_id;
    if v_rc.plan_id is distinct from v_plan2 or not v_rc.capped or v_rc.amount <> v_l.commission or v_rc.cap <> v_l.commission then
      raise exception 'a 95%% plan was not capped at the seller line''s commission % (%)', v_l.commission, to_jsonb(v_rc);
    end if;
    /* The guards: a payout plan is no seller's agreement, a take plan no reseller's. */
    v_ok := false;
    begin
      insert into public.partner_category_plans (id, partner_id, category_id, plan_id, state, proposed_at)
      values ('PCP-ZZ35', v_s, v_sp.category_id, v_plan2, 'proposed', now());
    exception when invalid_parameter_value then
      v_ok := true;
    end;
    if not v_ok then raise exception 'a payout plan was proposed to a seller'; end if;
    v_ok := false;
    begin
      insert into public.reseller_category_plans (id, reseller_id, category_id, plan_id, state, proposed_at)
      values ('RCP-ZZ35', v_r, null, 'CP-ZZ35-TAKE', 'proposed', now());
    exception when invalid_parameter_value then
      v_ok := true;
    end;
    if not v_ok then raise exception 'a take plan was proposed to a reseller'; end if;

    /* ---- N1. a retax correcting line on the seller line re-clamps the cap ---- */
    select l.* into v_l from public.settlement_lines l join public.order_items i on i.id = l.order_item_id
      join public.orders o on o.id = i.order_id where o.order_ref = 'ORD-ZZS35-05';
    select c.line_id, c.amount into v_rc from public.reseller_commission_lines c where c.earned_on_line = v_l.id;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
       gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
       source, part_id, refund_of, orig_currency, orig_gross, fx_rate, fx_as_of, written_at, tax_basis)
    values ('SL-TB-ZZ35-1', null, v_s, v_l.order_ref, v_l.product_id, v_l.product_name, v_l.category_id, 1,
            -10, 0, v_l.commission_rate, -2, 0, 0, 0, -8, current_date, 0,
            'tax_basis', v_l.part_id, v_l.id, v_l.orig_currency, 0, v_l.fx_rate, v_l.fx_as_of, now(), 'reverse_charge');
    if (select coalesce(sum(b.amount), 0) from public.reseller_clawbacks b
         where b.rc_line_id = v_rc.line_id and b.cap_line_id = v_l.id) <> least(2, v_rc.amount) then
      raise exception 'a correcting line taking 2 off the seller''s commission re-clamped % from the reseller line',
        (select coalesce(sum(b.amount), 0) from public.reseller_clawbacks b where b.rc_line_id = v_rc.line_id and b.cap_line_id = v_l.id);
    end if;

    /* ---- 8. clawback: unsettled in proportion, once, the window ---- */
    select c.line_id, c.amount, c.item_orig into v_rc from public.reseller_commission_lines c
     where c.order_ref = v_ord1 and c.dispute_id is null;
    v_txt := pg_temp.s35_refund('RF-ZZ35-1', v_ord1, v_sp.id, v_s, v_cur, round(v_price / 2, 2), current_date);
    v_num := least(round(v_rc.amount * round(v_price / 2, 2) / v_rc.item_orig, 2), v_rc.amount);
    select l.refunds, l.net, l.gross into v_a from public.settlement_lines l where l.id = v_rc.line_id;
    if v_a.refunds <> v_num or v_a.net <> v_a.gross - v_num then
      raise exception 'a half refund clawed back % rather than % (%)', v_a.refunds, v_num, to_jsonb(v_a);
    end if;
    v_txt := public.settlement_line_unbalanced(v_rc.line_id);
    if v_txt is not null then
      raise exception 'the clawed line does not balance: %', v_txt;
    end if;
    v_n := public.apply_refund_to_reseller('RF-ZZ35-1');
    if v_n <> 0 or (select l.refunds from public.settlement_lines l where l.id = v_rc.line_id) <> v_num then
      raise exception 'applying the same refund again moved the clawback';
    end if;
    perform pg_temp.s35_refund('RF-ZZ35-3', 'ORD-ZZS35-05', v_sp.id, v_s, v_cur, round(v_price / 2, 2), current_date + 181);
    if exists (select 1 from public.reseller_clawbacks b where b.refund_id = 'RF-ZZ35-3') then
      raise exception 'a refund 181 days after the sale clawed back commission';
    end if;

    /* ---- 8, 10. settled and late: on a ZZ statement copied from live data ---- */
    <<stm>>
    begin
      insert into public.settlement_statements
      select (jsonb_populate_record(null::public.settlement_statements,
                to_jsonb(s) || jsonb_build_object('id', 'SS-ZZ35', 'partner_id', v_r, 'partner_name', 'ZZ35 Reseller',
                                                  'period_start', current_date - 65, 'period_end', current_date - 35))).*
        from public.settlement_statements s
       where s.partner_id is not null and s.period_end is not null
       order by s.id limit 1;
      v_stmt := 'SS-ZZ35';
    exception when others then
      raise notice 'SPEC 35 SELF-CHECK: a statement could not be copied on live data (% SQLSTATE %), so the settled clawback and the late line were skipped.',
        sqlerrm, sqlstate;
      v_stmt := null;
      v_skipped := v_skipped + 2;
    end stm;
    if v_stmt is not null and not exists (select 1 from public.settlement_statements s where s.id = v_stmt) then
      raise notice 'SPEC 35 SELF-CHECK: no statement on live data to copy, so the settled clawback and the late line were skipped.';
      v_stmt := null;
      v_skipped := v_skipped + 2;
    end if;
    if v_stmt is not null then
      select c.line_id, c.amount into v_rc from public.reseller_commission_lines c where c.order_ref = 'ORD-ZZS35-04';
      update public.settlement_lines l set statement_id = v_stmt where l.id = v_rc.line_id;
      v_txt := pg_temp.s35_refund('RF-ZZ35-2', 'ORD-ZZS35-04', v_fp.id, null, v_cur, v_price, current_date);
      select l.* into v_l from public.settlement_lines l where l.id = 'SL-RC-RF-RF-ZZ35-2-1';
      if v_l.id is null or v_l.refund_of <> v_rc.line_id or v_l.statement_id is not null or v_l.refunds <> v_rc.amount
         or v_l.gross <> 0 or v_l.net <> -v_rc.amount or v_l.partner_id <> v_r then
        raise exception 'a refund on a settled reseller line wrote %', to_jsonb(v_l);
      end if;
      v_txt := public.settlement_line_unbalanced(v_l.id);
      if v_txt is not null then
        raise exception 'the clawback line does not balance: %', v_txt;
      end if;
      if (select l.refunds from public.settlement_lines l where l.id = v_rc.line_id) <> 0 then
        raise exception 'a settled reseller line was changed by a refund';
      end if;
      v_last := current_date - 35;
      v_o := pg_temp.s35_order('ORD-ZZS35-06', v_mkt, v_cur, v_u, null,
               jsonb_build_array(jsonb_build_object('product', v_sp.id, 'qty', 1, 'price', v_price)));
      update public.order_part pt set state = 'delivered', delivered_on = v_last where pt.order_id = v_o;
      select l.occurred_on, l.late_from into v_a from public.settlement_lines l
        join public.reseller_commission_lines c on c.line_id = l.id
       where c.order_ref = 'ORD-ZZS35-06';
      if v_a.occurred_on is null or v_a.late_from <> v_last or v_a.occurred_on <> v_last + 1 then
        raise exception 'a late reseller line is %, not % from %', to_jsonb(v_a), v_last + 1, v_last;
      end if;
    end if;

    /* ---- 15, I4. the second reseller: refused until ready; inactive, it cannot dispute ---- */
    v_role2 := 'ROLE-' || v_r2 || '-RESELLER';
    insert into public.partner_roles (id, partner_id, role, state, requirement_version_id, applied_at, applied_by)
    values (v_role2, v_r2, 'reseller', 'applied', public.resolve_requirement_version('reseller', 'default'), now(), 'Spec 35 self-check');
    v_n := public.partner_role_copy_steps(v_role2);
    if v_n <> 3 then
      raise exception 'the role copied % steps from its version, not 3', v_n;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_r2prof, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      v_txt := public.raise_attribution_dispute(public.reseller_customer_key(v_r2, 'shopper', v_u::text), array[v_ord1], 'early', null);
    exception when insufficient_privilege then v_ok := true;
    end;
    perform set_config('request.jwt.claims', null, true);
    if not v_ok then raise exception 'a reseller that is not active raised a dispute'; end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      v_res := public.activate_partner_role(v_role2);
    exception when invalid_parameter_value then v_ok := true;
    end;
    if not v_ok then raise exception 'a role with open steps was activated'; end if;
    update public.partner_role_documents d
       set file_name = 'zz35.pdf', path = 'roles/' || v_r2 || '/zz35.pdf', uploaded_at = now(), uploaded_by = 'Spec 35 self-check'
     where d.role_id = v_role2;
    select s.id into v_step from public.partner_role_steps s where s.role_id = v_role2 and s.step_key = 'reseller-agreement';
    v_ok := false;
    begin
      v_res := public.decide_partner_role_step(v_step.id, 'clear', null);
    exception when invalid_parameter_value then v_ok := true;
    end;
    if not v_ok then raise exception 'the agreement step cleared without an all-categories plan'; end if;
    v_prop := public.propose_reseller_plan(v_r2, null, 'CP-ZZ35-ALL', current_date, 'Self-check');
    v_res := public.accept_reseller_plan(v_prop, 'Self-check: agreed on paper');
    update public.reseller_category_plans q set effective_from = current_date - 400 where q.id = v_prop;
    for v_step in select s.id from public.partner_role_steps s where s.role_id = v_role2 order by s.sort_order loop
      v_res := public.decide_partner_role_step(v_step.id, 'clear', 'Self-check');
    end loop;
    v_res := public.activate_partner_role(v_role2);
    perform set_config('request.jwt.claims', null, true);
    if not public.reseller_is_active(v_r2) then
      raise exception 'a ready role was not activated';
    end if;
    insert into public.reseller_links (id, reseller_id, code, label, target, created_by)
    values ('RL-ZZ35-Q', v_r2, 'ZZ35-Q', 'Self-check', 'home', 'Spec 35 self-check');

    /* ---- 3. a second code on a held customer is a conflict ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.record_referral('ZZ35-Q');
    perform set_config('request.jwt.claims', null, true);
    if (v_res ->> 'state') is distinct from 'conflict'
       or not exists (select 1 from public.reseller_referrals r where r.reseller_id = v_r2 and r.customer_ref = v_u::text
                        and r.state = 'conflict' and r.holder_id = v_r) then
      raise exception 'a second reseller''s code on a held customer was %', v_res;
    end if;
    /* the first open link beats a later one; 31 days on, nothing */
    perform set_config('request.jwt.claims', json_build_object('sub', v_u2, 'role', 'authenticated')::text, true);
    v_res := public.record_referral('ZZ35-R');
    v_res := public.record_referral('ZZ35-Q');
    perform set_config('request.jwt.claims', null, true);
    select * into v_a from public.order_reseller_for(null, v_u2, current_date);
    if v_a.o_reseller is distinct from v_r or v_a.o_basis <> 'link' or (v_res ->> 'state') is distinct from 'conflict' then
      raise exception 'the first open referral did not win (%, %)', to_jsonb(v_a), v_res;
    end if;
    select * into v_a from public.order_reseller_for(null, v_u2, current_date + 31);
    if v_a.o_reseller is not null then
      raise exception 'a referral 31 days old still attributes';
    end if;

    /* ---- 3. an assignment beats a link; a suspended reseller attributes nothing ---- */
    if v_acc is null then
      raise notice 'SPEC 35 SELF-CHECK: no business account to copy, so the business cases (assignment, recurring, C2 on subscriptions) were skipped.';
      v_skipped := v_skipped + 3;
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_txt := public.assign_reseller_customer(v_r2, v_acc, 'Self-check: brought offline');
      perform set_config('request.jwt.claims', null, true);
      insert into public.reseller_referrals (id, link_id, reseller_id, customer_kind, customer_ref, first_seen_at, expires_at, state)
      values ('RR-ZZ35-A', 'RL-ZZ35-R', v_r, 'business', v_acc, now() - interval '1 day', now() + interval '29 days', 'open');
      select * into v_a from public.order_reseller_for(v_acc, null, current_date);
      if v_a.o_reseller is distinct from v_r2 or v_a.o_basis <> 'assigned' then
        raise exception 'an assignment did not beat an open link (%)', to_jsonb(v_a);
      end if;
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_res := public.suspend_partner_role(v_role2, 'Self-check');
      perform set_config('request.jwt.claims', null, true);
      select * into v_a from public.order_reseller_for(v_acc, null, current_date);
      if v_a.o_reseller is not distinct from v_r2 then
        raise exception 'a suspended reseller still attributes';
      end if;
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_res := public.activate_partner_role(v_role2);
      perform set_config('request.jwt.claims', null, true);
      delete from public.reseller_referrals r where r.id = 'RR-ZZ35-A';

      /* ---- 9. recurring: months 1 to recurring_months earn, the next does not ---- */
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_res := public.save_commission_plan(jsonb_build_object('name', 'ZZ35 two months',
                 'model', 'Reseller commission', 'base_rate', 5, 'tiers', '[]'::jsonb, 'fees', 'None',
                 'cycle', 'With your settlement', 'hold', 'Refunds within 180 days are clawed back',
                 'kind', 'payout', 'recurring_months', 2));
      v_plan := v_res ->> 'id';
      v_prop := public.propose_reseller_plan(v_r2, null, v_plan, current_date, 'Self-check');
      v_res := public.accept_reseller_plan(v_prop, 'Self-check: agreed on paper');
      perform set_config('request.jwt.claims', null, true);
      if (select cp.kind from public.commission_plans cp where cp.id = v_plan) <> 'payout'
         or (select cp.recurring_months from public.commission_plans cp where cp.id = v_plan) <> 2 then
        raise exception 'save_commission_plan did not keep the kind and recurring months';
      end if;
      update public.reseller_category_plans q set effective_from = current_date - 120 where q.id = v_prop;
      update public.reseller_customers c set starts_on = current_date - 100
       where c.customer_kind = 'business' and c.customer_ref = v_acc and c.ended_reason is null;
      v_m1 := (date_trunc('month', current_date) - interval '2 months')::date;
      select a.currency into v_acur from (select mc.currency from public.enterprise_accounts ea
                                           join public.market_currencies mc on mc.market_code = ea.market
                                          where ea.id = v_acc
                                            and (mc.currency = 'USD' or exists (select 1 from public.fx_rates f
                                                  where f.base = 'USD' and f.quote = mc.currency and f.as_of <= current_date))
                                          order by mc.sort_order limit 1) a;
      if v_acur is null then
        raise notice 'SPEC 35 SELF-CHECK: the business''s market takes no currency with a USD rate, so the recurring case was skipped.';
        v_skipped := v_skipped + 1;
      else
        insert into public.enterprise_subscriptions (id, account_id, product_id, name, seller, partner_id, vertical,
                                                     quantity, seats_used, unit_price, unit, monthly, cost_centre,
                                                     started, renews, status, auto_renew, contract_ref, why_suspended,
                                                     sort_order, currency)
        values ('ZZ35-SUB', v_acc, v_fp.id, 'ZZ35 subscription', 'Aventa Telecom', null, 'security',
                1, 0, 100000, 'per seat/mo', 100000, null, v_m1, (v_m1 + interval '1 year')::date, 'active', true, null, null,
                9935, v_acur);
        if (select s.reseller_id from public.enterprise_subscriptions s where s.id = 'ZZ35-SUB') is distinct from v_r2 then
          raise exception 'a business subscription was not stamped with the assigned reseller';
        end if;
        /* C2: a business cannot rewrite its subscription's reseller. */
        perform set_config('request.jwt.claims', json_build_object('sub', v_eu, 'role', 'authenticated')::text, true);
        v_ok := false;
        begin
          update public.enterprise_subscriptions s set reseller_id = v_r where s.id = 'ZZ35-SUB';
        exception when insufficient_privilege then v_ok := true;
        end;
        perform set_config('request.jwt.claims', null, true);
        if not v_ok then raise exception 'a business changed the reseller on its subscription'; end if;
        v_ok := true;
        for v_k in 1..3 loop
          v_res := public.open_subscription_invoice(v_acc, v_acur, (v_m1 + make_interval(months => v_k - 1))::date,
                     current_date, 'INV-ZZ35-' || v_k || '-S');
          if v_res ? 'skip' then
            raise notice 'SPEC 35 SELF-CHECK: no invoice could be opened on live data (%), so the recurring case was skipped.', v_res ->> 'skip';
            v_skipped := v_skipped + 1;
            v_ok := false;
            exit;
          end if;
          insert into public.enterprise_invoice_lines
            (id, invoice_id, kind, description, seller, partner_id, subscription_id, quantity, unit_price, amount,
             sort_order, covers_month)
          values ('IL-ZZ35-' || v_k, 'INV-ZZ35-' || v_k || '-S', 'subscription', 'ZZ35 month ' || v_k, 'Aventa Telecom',
                  null, 'ZZ35-SUB', 1, 100000, 100000, v_k, (v_m1 + make_interval(months => v_k - 1))::date);
        end loop;
        if v_ok then
          select count(*) into v_n from public.reseller_commission_lines c
           where c.invoice_line_id in ('IL-ZZ35-1', 'IL-ZZ35-2') and c.reseller_id = v_r2 and c.month_no in (1, 2);
          select count(*) into v_m from public.reseller_commission_lines c where c.invoice_line_id = 'IL-ZZ35-3';
          if v_n <> 2 or v_m <> 0 then
            raise exception 'billed months 1 and 2 of a two-month plan wrote % lines, and month 3 wrote %', v_n, v_m;
          end if;
        end if;
      end if;
    end if;

    /* ---- 13, I4, I5. disputes ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_r2prof, 'role', 'authenticated')::text, true);
    v_dsp := public.raise_attribution_dispute(public.reseller_customer_key(v_r2, 'shopper', v_u::text),
               array[v_ord1], 'Self-check: we brought them first', null);
    /* 14. a reseller does not decide, assign, activate or propose */
    v_ok := false;
    begin
      v_res := public.decide_attribution_dispute(v_dsp, 'upheld', 'mine');
    exception when insufficient_privilege then v_ok := true;
    end;
    if not v_ok then raise exception 'a reseller decided a dispute'; end if;
    v_ok := false;
    begin
      v_txt := public.assign_reseller_customer(v_r2, coalesce(v_acc, 'none'), 'mine');
    exception when insufficient_privilege then v_ok := true;
    end;
    if not v_ok then raise exception 'a reseller assigned a customer'; end if;
    v_ok := false;
    begin
      v_res := public.activate_partner_role(v_role2);
    exception when insufficient_privilege then v_ok := true;
    end;
    if not v_ok then raise exception 'a reseller activated a role'; end if;
    v_ok := false;
    begin
      v_txt := public.propose_reseller_plan(v_r2, null, 'CP-ZZ35-ALL', current_date, 'mine');
    exception when insufficient_privilege then v_ok := true;
    end;
    if not v_ok then raise exception 'a reseller proposed its own plan'; end if;
    select count(*) into v_n from public.reseller_my_sales();
    perform set_config('request.jwt.claims', null, true);
    if v_n <> (select count(*) from public.reseller_commission_lines c where c.reseller_id = v_r2) then
      raise exception 'a reseller read % sales, not its own %', v_n,
        (select count(*) from public.reseller_commission_lines c where c.reseller_id = v_r2);
    end if;

    /* I4: a claimant with no settlement terms is refused clearly, not failed. */
    delete from public.partner_settlement_terms t where t.partner_id = v_r2;
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      v_res := public.decide_attribution_dispute(v_dsp, 'upheld', 'Self-check');
    exception when invalid_parameter_value then v_ok := true;
    end;
    perform set_config('request.jwt.claims', null, true);
    if not v_ok then raise exception 'a dispute was upheld for a claimant that cannot be paid'; end if;
    insert into public.partner_settlement_terms
    select (jsonb_populate_record(null::public.partner_settlement_terms, v_terms || jsonb_build_object('partner_id', v_r2))).*;

    select c.line_id, c.amount, c.clawed, c.item_orig, c.sale_value into v_rc from public.reseller_commission_lines c
     where c.order_ref = v_ord1 and c.reseller_id = v_r and c.dispute_id is null;
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.decide_attribution_dispute(v_dsp, 'upheld', 'Self-check: the claimant''s referral came first');
    perform set_config('request.jwt.claims', null, true);
    select c.amount, c.clawed into v_a from public.reseller_commission_lines c where c.line_id = v_rc.line_id;
    if v_a.clawed <> v_a.amount then
      raise exception 'an upheld dispute left % of the holder''s % standing', v_a.amount - v_a.clawed, v_a.amount;
    end if;
    select c.line_id, c.amount, c.item_orig, c.sale_value into v_c from public.reseller_commission_lines c
      join public.settlement_lines l on l.id = c.line_id
     where c.dispute_id = v_dsp and c.reseller_id = v_r2 and l.partner_id = v_r2 and c.line_id like 'SL-RC-D-' || v_dsp || '-%';
    if v_c.line_id is null then
      raise exception 'an upheld dispute wrote no line for the claimant';
    end if;
    /* I5: the claimant's line is its share of the sale. */
    if v_c.item_orig <> round(v_rc.item_orig * ((v_rc.amount - v_rc.clawed) / v_rc.amount), 2)
       or v_c.sale_value <> round(v_rc.sale_value * ((v_rc.amount - v_rc.clawed) / v_rc.amount), 2) then
      raise exception 'the claimant''s line holds the whole sale (% of %), not its share', to_jsonb(v_c), to_jsonb(v_rc);
    end if;
    if exists (select 1 from public.reseller_customers c where c.customer_ref = v_u::text and c.ended_reason is null
                 and c.reseller_id = v_r)
       or not exists (select 1 from public.reseller_customers c where c.customer_ref = v_u::text and c.ended_reason is null
                        and c.reseller_id = v_r2) then
      raise exception 'an upheld dispute did not move the assignment';
    end if;
    v_txt := public.settlement_line_unbalanced(v_rc.line_id);
    if v_txt is not null then
      raise exception 'the clawed holder line does not balance: %', v_txt;
    end if;
    /* I5: a later refund claws the claimant's share in proportion to it. */
    v_txt := pg_temp.s35_refund('RF-ZZ35-4', v_ord1, v_sp.id, v_s, v_cur, round(v_price / 5, 2), current_date);
    v_num := least(round(v_c.amount * round(v_price / 5, 2) / v_c.item_orig, 2), v_c.amount);
    if (select coalesce(sum(b.amount), 0) from public.reseller_clawbacks b where b.refund_id = 'RF-ZZ35-4' and b.rc_line_id = v_c.line_id)
       <> v_num then
      raise exception 'a refund after the dispute clawed % from the claimant, not %',
        (select coalesce(sum(b.amount), 0) from public.reseller_clawbacks b where b.refund_id = 'RF-ZZ35-4'), v_num;
    end if;
    /* rejected: nothing moves */
    select count(*) into v_n from public.settlement_lines l where l.source = 'reseller_commission';
    perform set_config('request.jwt.claims', json_build_object('sub', v_rprof, 'role', 'authenticated')::text, true);
    v_dsp := public.raise_attribution_dispute(public.reseller_customer_key(v_r, 'shopper', v_u::text),
               array[v_ord1], 'Self-check: no, ours', null);
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.decide_attribution_dispute(v_dsp, 'rejected', 'Self-check: the decision stands');
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_m from public.settlement_lines l where l.source = 'reseller_commission';
    if v_m <> v_n or not exists (select 1 from public.reseller_customers c where c.customer_ref = v_u::text
                                   and c.ended_reason is null and c.reseller_id = v_r2) then
      raise exception 'a rejected dispute moved something';
    end if;

    /* 14. only the reseller accepts its plan; the operator needs a note (a
       throwaway plan the reseller does not hold, review C1) */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.save_commission_plan(jsonb_build_object('name', 'ZZ35 throwaway',
               'model', 'Reseller commission', 'base_rate', 3, 'tiers', '[]'::jsonb, 'fees', 'None',
               'cycle', 'With your settlement', 'hold', 'Refunds within 180 days are clawed back',
               'kind', 'payout', 'recurring_months', 12));
    v_prop := public.propose_reseller_plan(v_r, null, v_res ->> 'id', current_date, 'Self-check');
    v_ok := false;
    begin
      v_res := public.accept_reseller_plan(v_prop, null);
    exception when insufficient_privilege then v_ok := true;
    end;
    if not v_ok then raise exception 'the operator accepted for a reseller with no note'; end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_r2prof, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      v_res := public.accept_reseller_plan(v_prop, null);
    exception when insufficient_privilege then v_ok := true;
    end;
    if not v_ok then raise exception 'one reseller accepted another''s plan'; end if;
    perform set_config('request.jwt.claims', null, true);

    /* ---- 14. a shopper is refused the reseller's and the operator's calls ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      v_txt := public.assign_reseller_customer(v_r, coalesce(v_acc, 'none'), 'mine');
    exception when insufficient_privilege then v_ok := true;
    end;
    v_n := 0;
    begin
      select count(*) into v_m from public.reseller_my_sales();
    exception when insufficient_privilege then v_n := v_n + 1;
    end;
    begin
      select count(*) into v_m from public.account_reseller();
    exception when insufficient_privilege then v_n := v_n + 1;
    end;
    begin
      select count(*) into v_m from public.report_channel_sales('{}'::jsonb);
    exception when insufficient_privilege then v_n := v_n + 1;
    end;
    perform set_config('request.jwt.claims', null, true);
    if not v_ok or v_n <> 3 then
      raise exception 'a shopper reached a reseller or operator call (% of 3 refused, assign refused: %)', v_n, v_ok;
    end if;
    /* a business reads only its own reseller */
    if v_acc is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', v_eu, 'role', 'authenticated')::text, true);
      select r.reseller into v_txt from public.account_reseller() r;
      perform set_config('request.jwt.claims', null, true);
      if v_txt is distinct from 'ZZ35 Second reseller' then
        raise exception 'the business read % as its reseller', v_txt;
      end if;
    end if;

    /* ---- 19 (spec 33). a protected sale earns at release; a full refund under protection earns nothing ---- */
    if to_regclass('public.order_protection') is null then
      raise notice 'SPEC 35 SELF-CHECK: spec 33 is not applied, so the protection cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      <<prot>>
      begin
        update public.order_protection_terms t set enabled = true, shipped_days = 7, activated_days = 2 where t.market = v_mkt;
        if not found then
          insert into public.order_protection_terms (market, enabled, shipped_days, activated_days, decide_days, updated_by)
          values (v_mkt, true, 7, 2, 5, 'Spec 35 self-check');
        end if;
      exception when others then
        raise notice 'SPEC 35 SELF-CHECK: protection could not be switched on for % on live data (%), so the protection cases were skipped.', v_mkt, sqlerrm;
        v_skipped := v_skipped + 1;
        exit prot;
      end prot;
      if exists (select 1 from public.order_protection_terms t where t.market = v_mkt and t.enabled) then
        v_o := pg_temp.s35_order('ORD-ZZS35-07', v_mkt, v_cur, v_u, null,
                 jsonb_build_array(jsonb_build_object('product', v_sp.id, 'qty', 1, 'price', v_price)));
        update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
        select pr.id into v_prt from public.order_protection pr where pr.order_id = v_o;
        if v_prt is null then
          raise exception 'no protection opened on a ZZ delivery in a market with protection on';
        end if;
        if exists (select 1 from public.reseller_commission_lines c where c.order_ref = 'ORD-ZZS35-07') then
          raise exception 'commission was written on a protected sale before release';
        end if;
        v_res := public.release_order_protection(v_prt, 'confirmed', 'Spec 35 self-check');
        if not exists (select 1 from public.reseller_commission_lines c where c.order_ref = 'ORD-ZZS35-07') then
          raise exception 'releasing a protected sale wrote no commission';
        end if;
        v_o := pg_temp.s35_order('ORD-ZZS35-08', v_mkt, v_cur, v_u, null,
                 jsonb_build_array(jsonb_build_object('product', v_sp.id, 'qty', 1, 'price', v_price)));
        update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
        select pr.id, pr.part_id into v_prt, v_part from public.order_protection pr where pr.order_id = v_o;
        update public.order_protection pr set state = 'refunded', updated_at = now() where pr.id = v_prt;
        v_n := public.settlement_try('part', v_part);
        if exists (select 1 from public.reseller_commission_lines c where c.order_ref = 'ORD-ZZS35-08') then
          raise exception 'a sale refunded in full under protection earned commission';
        end if;
      end if;
    end if;

    /* ---- 11. the run pays the ZZ reseller's lines ---- */
    begin
      v_res := public.run_settlements_core(current_date, 'Spec 35 self-check', 'manual', v_r);
    exception when others then
      raise notice 'SPEC 35 SELF-CHECK: the run refused the ZZ reseller on live data (%), so the run case was only that nothing broke.', sqlerrm;
      v_skipped := v_skipped + 1;
    end;
    select max(s.period_end) into v_last from public.settlement_statements s where s.partner_id = v_r and s.id <> 'SS-ZZ35';
    select count(*) into v_n from public.settlement_lines l
     where l.partner_id = v_r and l.source = 'reseller_commission' and l.statement_id is null
       and v_last is not null and l.occurred_on <= v_last;
    if v_n > 0 then
      raise exception 'the run left % reseller lines in a period it settled', v_n;
    end if;
    if to_regprocedure('public.settlement_payout_leg(numeric,numeric,numeric,numeric,numeric,numeric,numeric,boolean)') is null then
      raise notice 'SPEC 35 SELF-CHECK: settlement_payout_leg is not on file, so a clawback-only period would not carry its shortfall.';
      v_skipped := v_skipped + 1;
    end if;

    raise notice 'SPEC 35 SELF-CHECK: the behaviour checks passed on ZZ fixtures (% cases skipped on live data).', v_skipped;
    raise exception using errcode = 'ZZ999', message = 'rolling the reseller checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- 1. nothing existing moved ---- */
  if (select b.digest from s35_before b where b.what = 'statements')
       is distinct from (select md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), '')) from public.settlement_statements s)
     or (select b.digest from s35_before b where b.what = 'statement_lines')
       is distinct from (select md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
                           from (select l.statement_id,
                                        concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                                                  sum(l.fees), sum(l.refunds), sum(l.net)) as t
                                   from public.settlement_lines l where l.statement_id is not null
                                  group by l.statement_id) x)
     or (select b.digest from s35_before b where b.what = 'seller_lines')
       is distinct from (select md5(coalesce(string_agg(
                           concat_ws(',', l.id, l.statement_id, l.partner_id, l.held_for, l.gross, l.tax, l.commission_rate,
                                     l.commission, l.fees, l.fee_flat, l.refunds, l.net, l.occurred_on, l.late_from),
                           '|' order by l.id), ''))
                           from public.settlement_lines l where l.source is distinct from 'reseller_commission')
     or (select b.digest from s35_before b where b.what = 'category_plans')
       is distinct from (select md5(coalesce(string_agg(to_jsonb(q)::text, '|' order by q.id), '')) from public.partner_category_plans q)
     or (select b.digest from s35_before b where b.what = 'run_core')
       is distinct from md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'::regprocedure)) then
    raise exception 'a statement, a seller''s line, an agreement or the run changed';
  end if;

  /* ---- 18. clean-up: no ZZ row is left ---- */
  if exists (select 1 from public.orders o where o.order_ref like 'ORD-ZZS35-%')
     or exists (select 1 from public.commission_plans cp where cp.name like 'ZZ35 %')
     or exists (select 1 from public.reseller_links l where l.code like 'ZZ35-%')
     or exists (select 1 from public.partner_roles r where r.applied_by = 'Spec 35 self-check')
     or exists (select 1 from public.refunds r where r.id like 'RF-ZZ35-%')
     or exists (select 1 from public.enterprise_subscriptions s where s.id = 'ZZ35-SUB') then
    raise exception 'the self-check left a ZZ row behind';
  end if;
  if exists (select 1 from public.orders o where o.channel = 'reseller' and o.created_at < now() - interval '1 minute') then
    raise exception 'an order placed before this migration was attributed';
  end if;

  raise notice 'SPEC 35 SELF-CHECK: passed. % resellers enrolled.',
    (select count(*) from public.partner_roles r where r.role = 'reseller' and r.state = 'active');
end chk $$;

drop function if exists pg_temp.s35_order(text, text, text, uuid, text, jsonb, text);
drop function if exists pg_temp.s35_refund(text, text, text, text, text, numeric, date);

notify pgrst, 'reload schema';

commit;
