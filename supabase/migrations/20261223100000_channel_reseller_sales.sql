/*
 * Channel and reseller sales, phase 1: referral. A reseller brings a
 * customer; the sale is made, fulfilled and paid exactly as today; the
 * marketplace pays the reseller a commission out of its own commission.
 *
 * Spec 35 (docs/superpowers/specs/2026-12-22-channel-reseller-sales-design.md).
 * 20261223100000: applies after 20261221100000 (spec 33, escrow), and so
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
  constraint reseller_clawbacks_cause_ck check ((refund_id is null) <> (dispute_id is null))
);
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
  v_by   text := 'Seeded by 20261223100000 (spec 35)';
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
              then coalesce((select ea.name from public.enterprise_accounts ea where ea.id = p_ref), 'A business')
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

/* After an attributed order: a link's first order converts the referral into
   a 12-month assignment; every attributed order moves the assignment's end
   to the order's date plus 12 months. Never fails the order. */
create or replace function public.reseller_order_attributed()
returns trigger language plpgsql security definer set search_path = public as $$
<<roa>>
declare
  v_kind text;
  v_ref  text;
  v_on   date;
  v_ref_id text;
  v_conv text;
begin
  if new.channel is distinct from 'reseller' or new.reseller_id is null then
    return null;
  end if;
  begin
    /* Each table's own columns, read only in its own branch. */
    if tg_table_name = 'orders' then
      if new.account_id is not null then
        v_kind := 'business'; v_ref := new.account_id;
      else
        v_kind := 'shopper'; v_ref := new.user_id::text;
      end if;
      v_on := coalesce(new.created_at, now())::date;
      v_conv := new.order_ref;
    else
      v_kind := 'business'; v_ref := new.account_id;
      v_on := least(coalesce(new.started, current_date), current_date);
      v_conv := new.id;
    end if;

    if new.reseller_basis = 'link' then
      select r.id into v_ref_id from public.reseller_referrals r
       where r.customer_kind = roa.v_kind and r.customer_ref = roa.v_ref and r.state = 'open'
         and r.reseller_id = new.reseller_id
       order by r.first_seen_at, r.id limit 1;
      update public.reseller_referrals r
         set state = 'converted', converted_order = roa.v_conv
       where r.id = roa.v_ref_id;
      /* A lapsed assignment is closed first: one active per customer. */
      update public.reseller_customers c
         set ended_reason = 'Lapsed: no attributed order for 12 months.', ended_at = now()
       where c.customer_kind = roa.v_kind and c.customer_ref = roa.v_ref and c.ended_reason is null
         and c.ends_on < roa.v_on;
      insert into public.reseller_customers
        (id, reseller_id, customer_kind, customer_ref, basis, link_id, starts_on, ends_on, created_by)
      select 'RC-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)), new.reseller_id,
             roa.v_kind, roa.v_ref, 'link', new.reseller_link_id, roa.v_on,
             (roa.v_on + interval '12 months')::date, 'First attributed order'
       where not exists (select 1 from public.reseller_customers c
                          where c.customer_kind = roa.v_kind and c.customer_ref = roa.v_ref and c.ended_reason is null);
    else
      update public.reseller_customers c
         set ends_on = greatest(c.ends_on, (roa.v_on + interval '12 months')::date)
       where c.customer_kind = roa.v_kind and c.customer_ref = roa.v_ref and c.ended_reason is null
         and c.reseller_id = new.reseller_id;
    end if;
  exception when others then
    raise warning 'The reseller assignment for % could not be moved on: %', tg_table_name, sqlerrm;
  end;
  return null;
end roa $$;

revoke all on function public.reseller_order_attributed() from public, anon, authenticated;

drop trigger if exists zzz_reseller_order_attributed on public.orders;
create trigger zzz_reseller_order_attributed
  after insert on public.orders
  for each row execute function public.reseller_order_attributed();

drop trigger if exists zzz_reseller_order_attributed on public.enterprise_subscriptions;
create trigger zzz_reseller_order_attributed
  after insert on public.enterprise_subscriptions
  for each row execute function public.reseller_order_attributed();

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

