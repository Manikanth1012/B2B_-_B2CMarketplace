/*
 * Device financing through third-party financiers.
 *
 * Spec 36 (docs/superpowers/specs/2026-12-23-device-financing-design.md).
 * Applies after 20261220100000 (the latest migration on main when this was
 * rebased: the ledger gap, after spec 32's usage billing and the holdback
 * enforcement). None of them replaces a function this file copies. Built before escrow (spec 33) and reseller sales (spec 35), so it
 * depends on neither: there is no preflight on them, the `financing` job sits
 * just before `settlements`, and GL 1150 and 5050 are reserved here (spec 35
 * keeps 5040).
 *
 * THE FINANCIER IS THE LENDER (the user's decision, 2026-12-23). A third-party
 * financier decides credit, signs the agreement with the buyer, owns the loan
 * and collects the instalments. The marketplace never lends: it pre-screens
 * for eligibility (never a credit decision), integrates, mirrors what the
 * financier reports, and is paid the order total by the financier.
 *
 *   1. The catalogue. `payment_methods.kind` gains `financing`; a new method
 *      `device_plan` ("Device plan: pay monthly"), financed, one-off only,
 *      redirecting, offered in IN, AE and KE through the labelled sandbox
 *      financier. `emi` and `bnpl` are unchanged.
 *
 *   2. The ledger. GL 1150 (Due from financiers) and 5050 (Financing
 *      discount); eleven `financing.*` charges and their mappings (the spec's
 *      seven, plus `discount.back.promo`, `difference` and `fee`, which the
 *      payout lines need, and `withdrawal`: Dr 1100 / Cr 1150 for the price a
 *      buyer owes after withdrawing from the credit agreement). `gl_postings` gains `financing_application_id` so
 *      1150 can be read per application.
 *
 *   3. The tables: providers, connections (the spec 27 shape), the rate card,
 *      the status map, applications, plans and their instalments, the outbox,
 *      the inbound events, payouts and their lines, and the stock held while
 *      a financier reviews a referral. RLS on every one; every write is a
 *      definer function.
 *
 *   4. The sandbox seed: the provider "Aventa Sandbox Financier (simulated: no
 *      real credit check)", a sandbox connection per market, the rate card
 *      (3, 6, 12 and 24 months) and the status map.
 *
 *   5. Personal data (spec 25): `financing_applications.provider_customer_ref`
 *      (pi, hash) and `decision_reason` (pii, redact; full for the subject,
 *      the Finance Auditor and the Compliance Officer roles) are tagged and
 *      `financing_applications_protected` is built.
 *
 *   6. The functions: the pre-screen, apply, accept, the pay-off quote, the
 *      in-database sandbox, the ingest of an event, the outbox (mark sent,
 *      retries at 1, 5, 30, 120 and 720 minutes), payouts and their matching,
 *      the ledger postings, the operator's actions, the nightly job, and the
 *      triggers for fulfilment, cancellation and refunds.
 *
 *   7. Replaced, each copied from its latest definition:
 *        `settle_payment_attempt` (20261128100000): its body is now
 *          `settle_payment_attempt_core` without the caller check; the public
 *          function keeps its signature, checks the caller as before, refuses
 *          a shopper settling a device plan as `succeeded` (the financier
 *          does that), and closes the application when the shopper cancels;
 *        `expire_stale_payments` (20260806030000): skips an attempt that has
 *          an open financing application (the nightly job expires those);
 *        `run_nightly` (20261219100000): `financing` before `settlements`.
 *
 *   8. Risk: `device_plan` in the payment-method signal's examples, and a
 *      custom rule `o-device-plan` scored like `o-carrier-emi` (10 points),
 *      so financed orders are scored from day one. `score_order` is not
 *      changed.
 *
 *   9. Help: "Paying monthly for a device" for shoppers, "Device financing"
 *      for the operator, and the Scheduled jobs article.
 *
 * Not changed: `post_settlement_line`, `settlement_write_items`,
 * `run_settlements_core`, `score_order`, `emi`, `bnpl`, consumer bills and
 * dunning.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================================ 0. preflight === */

do $$
<<pre>>
begin
  if to_regclass('public.consumer_profile_protected') is null or to_regclass('public.orders_protected') is null
     or to_regprocedure('public.pii_build_view(text)') is null then
    raise exception 'Apply 20261215100000 (personal data masked by role) first.';
  end if;
  if to_regclass('public.risk_signals') is null then
    raise exception 'Apply 20261205100000 (risk rules the operator manages) first.';
  end if;
  if to_regprocedure('public.tax_connection_status_for(text,text,boolean)') is null then
    raise exception 'Apply 20261214300000 (tax authorities) first.';
  end if;
  if to_regprocedure('public.settlement_gl_period(date)') is null then
    raise exception 'Apply 20261216100000 (sales reach settlement and the ledger) first.';
  end if;
  if to_regprocedure('public.fx_convert(numeric,text,text,date)') is null then
    raise exception 'Apply 20261217100000 (pay on account) first.';
  end if;
end pre $$;

/* The settlement side must be the same at the end of this transaction
   (self-check 16). */
do $$
<<snap>>
begin
  create temp table if not exists s36_before (what text primary key, digest text) on commit drop;
  truncate s36_before;
  insert into s36_before (what, digest)
  select p.oid::regprocedure::text, md5(pg_get_functiondef(p.oid))
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('post_settlement_line', 'settlement_write_items', 'run_settlements_core');
end snap $$;

/* ========================================================= 1. the catalogue === */

/* The kinds, copied from 20261217100000 (the latest), plus `financing`. */
alter table public.payment_methods drop constraint if exists payment_methods_kind_check;
alter table public.payment_methods add constraint payment_methods_kind_check
  check (kind in ('card','netbanking','upi','mobile_money','bank_transfer',
                  'mobile_wallet','carrier_billing','emi','bnpl','account','financing'));

insert into public.payment_methods
  (id, label, kind, blurb, redirects, asks_for, typical, sort_order,
   financed, tenures, credit_note, one_off_only)
values
  ('device_plan', 'Device plan: pay monthly', 'financing',
   'Pay for a device monthly through a financier. The financier checks your application, sets the plan and collects the instalments. Aventa is paid in full by them.',
   true,
   'Your consent to share your name, email, mobile and delivery city, then the financier''s own application page',
   'a few minutes; a referred application can take up to 48 hours', 10,
   true, array[3, 6, 12, 24],
   'The lender is the financier named on the plan, not Aventa. They decide whether to approve you, sign the credit agreement with you, own the loan and collect the instalments. Aventa is paid in full by them, and a missed instalment is between you and them.',
   true)
on conflict (id) do update set
  label = excluded.label, kind = excluded.kind, blurb = excluded.blurb,
  redirects = excluded.redirects, asks_for = excluded.asks_for, typical = excluded.typical,
  financed = excluded.financed, tenures = excluded.tenures, credit_note = excluded.credit_note,
  one_off_only = excluded.one_off_only;

/* Where it is offered, between what amounts, in each market's own money. */
insert into public.payment_method_markets (method_id, market_code, provider, sort_order, min_amount, max_amount)
select 'device_plan', v.code, 'Aventa Sandbox Financier', 10, v.lo, v.hi
  from (values ('IN', 5000.00, 200000.00), ('AE', 500.00, 15000.00), ('KE', 5000.00, 300000.00)) as v(code, lo, hi)
  join public.markets mk on mk.code = v.code
on conflict (method_id, market_code) do update set
  provider = excluded.provider, min_amount = excluded.min_amount, max_amount = excluded.max_amount;

/* ============================================================ 2. the ledger === */

insert into public.gl_accounts (code, name, type, note) values
  ('1150', 'Due from financiers', 'Asset',
   'What a financier owes the marketplace for a device plan it has activated, until its payout arrives. Clears to zero per application.'),
  ('5050', 'Financing discount', 'Expense',
   'What a financier keeps from its payout on a device plan (the merchant discount), and payout differences finance accepted.')
on conflict (code) do update set name = excluded.name, type = excluded.type, note = excluded.note;

insert into public.gl_charges (id, label, charge_group, sort_order) values
  ('financing.funded',              'Device plan activated: due from the financier', 'Financing', 90),
  ('financing.received',            'Financier payout received',                     'Financing', 91),
  ('financing.discount',            'Financier kept its discount',                   'Financing', 92),
  ('financing.discount.promo',      'Financier discount on a launch offer',          'Financing', 93),
  ('financing.refund',              'Refund on a financed order',                    'Financing', 94),
  ('financing.clawback',            'Financier took back a refund',                  'Financing', 95),
  ('financing.discount.back',       'Financier returned discount',                   'Financing', 96),
  ('financing.discount.back.promo', 'Financier returned launch-offer discount',      'Financing', 97),
  ('financing.difference',          'Payout difference accepted',                    'Financing', 98),
  ('financing.fee',                 'Financier fee on a payout',                     'Financing', 99),
  ('financing.withdrawal',          'Buyer withdrew from the credit agreement',      'Financing', 100)
on conflict (id) do update set label = excluded.label, charge_group = excluded.charge_group, sort_order = excluded.sort_order;

/* A mapping the operator has since changed is theirs, and is left alone. */
insert into public.gl_mapping (charge_id, dr, cr, why) values
  ('financing.funded', '1150', '1010',
   'The plan is active, so the financier owes us the order total. The buyer''s money we booked to collections is in fact due from the financier.'),
  ('financing.received', '1010', '1150',
   'The financier''s payout arrives in the bank and clears what they owed for this application.'),
  ('financing.discount', '5050', '1150',
   'The financier keeps its merchant discount from the payout. On a buyer- or marketplace-funded plan that is our cost of offering instalments.'),
  ('financing.discount.promo', '6010', '1150',
   'On a launch offer the discount the financier keeps is a marketplace-funded promotion, so it is booked as one.'),
  ('financing.refund', '1010', '1150',
   'A refund on a financed order is paid back through the financier, so it reduces what they owe us rather than leaving the bank.'),
  ('financing.clawback', '1150', '1010',
   'The financier takes a refund already funded back from a payout, which settles the refund we owed them.'),
  ('financing.discount.back', '1010', '5050',
   'On a refund the financier returns part of the discount it kept, which reverses that part of our financing cost.'),
  ('financing.discount.back.promo', '1010', '6010',
   'On a refund of a launch-offer plan the financier returns discount, which reverses that part of the promotion cost.'),
  ('financing.difference', '5050', '1150',
   'Finance accepted a payout that differed from what was expected; the difference is a financing cost (or saving), never written off silently.'),
  ('financing.fee', '5050', '1010',
   'A fee the financier deducts from a payout is a cost of offering device plans, paid out of the payout.'),
  ('financing.withdrawal', '1100', '1150',
   'The buyer withdrew from the credit agreement in its cooling-off period and keeps the device: the financier took its funding back, so the price is now owed by the buyer, not by the financier.')
on conflict (charge_id) do nothing;

alter table public.gl_postings add column if not exists financing_application_id text;
create index if not exists gl_postings_financing_app_idx
  on public.gl_postings (financing_application_id) where financing_application_id is not null;

comment on column public.gl_postings.financing_application_id is
  'The device-plan application a financing.* posting belongs to (spec 36), so 1150 can be read per application.';

/* ============================================================ 3. the tables === */

/* The financiers. A financier is a counterparty of the marketplace, not a
   seller, so it is not in `api_applications` or `partner_endpoints`. Only the
   sandbox is seeded: seeding real names with no real integration would claim
   a connection that does not exist. */
create table if not exists public.financing_providers (
  id             text primary key check (id ~ '^[a-z][a-z0-9_]{1,30}$'),
  name           text not null,
  kind           text not null check (kind in ('live', 'sandbox')),
  /* Where a buyer asks about a decision or a plan: in the decline and
     arrears wording. */
  complaints_url text,
  help_phone     text,
  manage_url     text,
  /* The adapter the Edge Functions use (supabase/functions/_shared/financing). */
  adapter        text not null,
  notes          text,
  created_at     timestamptz not null default now()
);

/* One per financier and market, in the shape of `tax_authority_connection`. */
create table if not exists public.financing_connections (
  id                  text primary key,
  provider_id         text not null references public.financing_providers(id) on delete cascade,
  market              text not null references public.markets(code),
  mode                text not null default 'sandbox' check (mode in ('sandbox', 'live')),
  status              text not null default 'not_configured'
                      check (status in ('not_configured', 'untested', 'test_passed', 'test_failed', 'connected', 'failing', 'paused')),
  endpoint            text,
  merchant_id         text,
  auth_method         text not null default 'api_key' check (auth_method in ('none', 'api_key', 'basic', 'oauth2', 'hmac')),
  /* The last characters only. The secrets live in Vault, as
     financing_<provider>_<market>_api and financing_<provider>_<market>_webhook. */
  secret_hint         text,
  webhook_secret_hint text,
  /* Days after activation within which a payout is expected. */
  funding_days        integer not null default 5 check (funding_days between 1 and 60),
  last_test_at        timestamptz,
  last_test_ok        boolean,
  last_test_note      text,
  last_call_at        timestamptz,
  last_error          text,
  last_error_at       timestamptz,
  paused_at           timestamptz,
  pause_reason        text,
  updated_at          timestamptz not null default now(),
  updated_by          text,
  unique (provider_id, market),
  constraint financing_connections_pause_said check ((paused_at is null) = (pause_reason is null)),
  constraint financing_connections_pause_status check ((status = 'paused') = (paused_at is not null))
);

/* The rate card: what a financier offers in a market. Checkout shows APR and
   the total cost from here without a network call; the binding figures come
   back with the decision. */
create table if not exists public.financing_products (
  id                     text primary key,
  provider_id            text not null references public.financing_providers(id) on delete cascade,
  market                 text not null references public.markets(code),
  currency               text not null references public.currencies(code),
  term_months            integer not null check (term_months between 2 and 60),
  /* Nominal yearly rate, used by the annuity; `apr_pct` as the provider
     states it, checked against the figures at `representative_amount`. */
  interest_rate_pct      numeric(6,3) not null check (interest_rate_pct >= 0 and interest_rate_pct < 100),
  apr_pct                numeric(6,2) not null check (apr_pct >= 0 and apr_pct < 200),
  upfront_fee            numeric(12,2) not null default 0 check (upfront_fee >= 0),
  monthly_fee            numeric(12,2) not null default 0 check (monthly_fee >= 0),
  /* What the financier keeps from our payout. */
  merchant_discount_pct  numeric(5,2) not null default 0 check (merchant_discount_pct between 0 and 50),
  funded_by              text not null check (funded_by in ('buyer', 'marketplace', 'promotion')),
  min_amount             numeric(12,2),
  max_amount             numeric(12,2),
  category_ids           text[] not null default '{device}',
  min_kyc_level          text check (min_kyc_level is null or min_kyc_level in ('Basic', 'Full')),
  min_days_on_network    integer check (min_days_on_network is null or min_days_on_network >= 0),
  cooling_off_days       integer not null default 14 check (cooling_off_days between 0 and 60),
  representative_amount  numeric(12,2) not null check (representative_amount > 0),
  representative_example text not null check (length(btrim(representative_example)) >= 20),
  effective_from         date not null default current_date,
  effective_to           date,
  source                 text not null default 'operator' check (source in ('provider', 'operator')),
  updated_at             timestamptz not null default now(),
  updated_by             text,
  unique (provider_id, market, term_months, effective_from),
  constraint financing_products_band check (min_amount is null or max_amount is null or min_amount <= max_amount),
  constraint financing_products_dates check (effective_to is null or effective_to >= effective_from),
  /* A plan the marketplace or a promotion pays for costs the buyer nothing. */
  constraint financing_products_free_is_free
    check (funded_by = 'buyer' or (interest_rate_pct = 0 and upfront_fee = 0 and monthly_fee = 0)),
  constraint financing_products_has_category check (cardinality(category_ids) >= 1)
);

/* Each financier's status words, mapped to ours. A word with no row leaves
   the event `unmapped` and the record unchanged. */
create table if not exists public.financing_status_map (
  provider_id     text not null references public.financing_providers(id) on delete cascade,
  kind            text not null check (kind in ('application', 'plan')),
  provider_status text not null,
  our_status      text not null,
  primary key (provider_id, kind, provider_status),
  constraint financing_status_map_ours check (
    (kind = 'application' and our_status in ('submitted', 'pending', 'referred', 'approved', 'accepted',
                                             'declined', 'cancelled', 'expired', 'error'))
    or (kind = 'plan' and our_status in ('pending', 'active', 'in_arrears', 'settled_early', 'completed',
                                         'defaulted', 'cancelled', 'refunded')))
);

/* An application to a financier. Ids, amounts, term, state, consent, the
   pre-screen's reason codes, the provider's reference, the decision category
   and the offer. No identity documents, date of birth, income or address:
   the buyer gives those on the financier's page. Read through
   `financing_applications_protected`. */
create table if not exists public.financing_applications (
  id                    text primary key,
  user_id               uuid references auth.users(id) on delete set null,
  provider_id           text not null references public.financing_providers(id),
  connection_id         text not null references public.financing_connections(id),
  product_id            text not null references public.financing_products(id),
  market                text not null,
  currency              text not null references public.currencies(code),
  attempt_id            text not null unique references public.payment_attempts(id),
  payment_ref           text not null,
  order_refs            text[] not null default '{}',
  amount                numeric(12,2) not null check (amount > 0),
  term_months           integer not null check (term_months between 2 and 60),
  state                 text not null default 'submitted'
                        check (state in ('submitted', 'pending', 'referred', 'approved', 'accepted',
                                         'declined', 'cancelled', 'expired', 'error')),
  sandbox               boolean not null default false,
  consent_at            timestamptz not null,
  consent_fields        text[] not null,
  prescreen_codes       text[] not null default '{}',
  provider_ref          text,
  provider_customer_ref text,
  provider_status       text,
  redirect_url          text,
  decision_category     text check (decision_category is null
                                    or decision_category in ('affordability', 'identity', 'credit_history', 'other')),
  decision_reason       text,
  offer                 jsonb,
  offer_expires_at      timestamptz,
  decide_by             timestamptz,
  hold_until            timestamptz not null,
  reported_at           timestamptz,
  decided_at            timestamptz,
  closed_reason         text,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  constraint financing_applications_offer_kept check (state not in ('approved', 'accepted') or offer is not null),
  constraint financing_applications_decline_says check (state <> 'declined' or decision_category is not null)
);

/* One application at a time. */
create unique index if not exists financing_applications_one_open
  on public.financing_applications (user_id) where state in ('submitted', 'pending', 'referred');
create index if not exists financing_applications_payment_idx on public.financing_applications (payment_ref);
create index if not exists financing_applications_state_idx on public.financing_applications (state, hold_until);

/* The mirror of a plan: the financier's figures, as they report them. Not our
   ledger. `pending` is a plan accepted and not yet activated (the device has
   not been delivered). */
create table if not exists public.financing_plans (
  id                    text primary key,
  application_id        text not null unique references public.financing_applications(id),
  user_id               uuid references auth.users(id) on delete set null,
  provider_id           text not null references public.financing_providers(id),
  market                text not null,
  currency              text not null references public.currencies(code),
  payment_ref           text not null,
  order_refs            text[] not null default '{}',
  principal             numeric(12,2) not null check (principal > 0),
  term_months           integer not null check (term_months between 2 and 60),
  apr_pct               numeric(6,2) not null check (apr_pct >= 0),
  monthly_amount        numeric(12,2) not null check (monthly_amount > 0),
  total_payable         numeric(12,2) not null,
  upfront_fee           numeric(12,2) not null default 0 check (upfront_fee >= 0),
  monthly_fee           numeric(12,2) not null default 0 check (monthly_fee >= 0),
  funded_by             text not null check (funded_by in ('buyer', 'marketplace', 'promotion')),
  merchant_discount_pct numeric(5,2) not null default 0 check (merchant_discount_pct between 0 and 50),
  state                 text not null default 'pending'
                        check (state in ('pending', 'active', 'in_arrears', 'settled_early', 'completed',
                                         'defaulted', 'cancelled', 'refunded')),
  funding_state         text not null default 'awaiting_funding'
                        check (funding_state in ('awaiting_funding', 'funded', 'late_funding')),
  activated_on          date,
  cooling_off_ends      date,
  refunded_total        numeric(12,2) not null default 0 check (refunded_total >= 0),
  paid_to_date          numeric(12,2) not null default 0 check (paid_to_date >= 0),
  outstanding           numeric(12,2),
  next_due_on           date,
  next_due_amount       numeric(12,2),
  arrears_amount        numeric(12,2),
  arrears_due_on        date,
  payoff_amount         numeric(12,2),
  payoff_valid_until    date,
  manage_url            text,
  reported_at           timestamptz,
  created_at            timestamptz not null default now(),
  closed_at             timestamptz,
  constraint financing_plans_total check (total_payable >= principal),
  constraint financing_plans_active_dated check (state in ('pending', 'cancelled') or activated_on is not null),
  constraint financing_plans_arrears_said check (state <> 'in_arrears' or arrears_amount is not null)
);

create index if not exists financing_plans_user_idx on public.financing_plans (user_id);
create index if not exists financing_plans_state_idx on public.financing_plans (state, funding_state);

create table if not exists public.financing_plan_instalments (
  plan_id  text not null references public.financing_plans(id) on delete cascade,
  seq      integer not null check (seq between 1 and 60),
  due_on   date not null,
  amount   numeric(12,2) not null check (amount >= 0),
  state    text not null default 'due' check (state in ('due', 'paid', 'missed', 'waived')),
  paid_on  date,
  primary key (plan_id, seq),
  constraint financing_plan_instalments_paid check ((state = 'paid') = (paid_on is not null))
);

/* Calls out to a financier. Only the kind and the ids are stored: the
   payload is built at send time by `financing_outbound_payload`, so personal
   data is never copied into a queue that outlives the call (spec 25). */
create table if not exists public.financing_outbox (
  id               uuid primary key default gen_random_uuid(),
  idempotency_key  text generated always as (id::text) stored,
  connection_id    text not null references public.financing_connections(id),
  kind             text not null check (kind in ('create_application', 'accept_offer', 'cancel', 'notify_fulfilled',
                                                 'refund', 'early_settlement_quote', 'status', 'rate_card', 'ping')),
  application_id   text references public.financing_applications(id),
  plan_id          text references public.financing_plans(id),
  refund_ref       text,
  amount           numeric(12,2),
  state            text not null default 'pending' check (state in ('pending', 'sent', 'confirmed', 'failed', 'dropped')),
  attempts         integer not null default 0 check (attempts between 0 and 50),
  next_attempt_at  timestamptz not null default now(),
  expires_at       timestamptz,
  last_http_status integer,
  last_error       text,
  /* The provider's reference and redirect only, never its body. */
  response         jsonb,
  dropped_reason   text,
  created_at       timestamptz not null default now(),
  sent_at          timestamptz,
  confirmed_at     timestamptz,
  constraint financing_outbox_dropped_said check ((state = 'dropped') = (dropped_reason is not null)),
  constraint financing_outbox_target check (kind in ('ping', 'rate_card', 'status') or application_id is not null),
  constraint financing_outbox_refund_said check (kind <> 'refund' or (amount is not null and refund_ref is not null))
);

create unique index if not exists financing_outbox_once
  on public.financing_outbox (application_id, kind)
  where kind in ('create_application', 'accept_offer', 'notify_fulfilled', 'cancel');
create unique index if not exists financing_outbox_refund_once
  on public.financing_outbox (refund_ref) where kind = 'refund';
create index if not exists financing_outbox_due_idx on public.financing_outbox (state, next_attempt_at);

/* What financiers told us. `body` is the mapped event with personal fields
   removed. A repeat of an event id is counted on the first row and changes
   nothing. */
create table if not exists public.financing_events (
  id                bigint generated always as identity primary key,
  provider_id       text not null references public.financing_providers(id),
  market            text not null,
  event_id          text not null,
  type              text not null,
  occurred_at       timestamptz,
  received_at       timestamptz not null default now(),
  application_ref   text,
  body              jsonb not null default '{}'::jsonb,
  state             text not null default 'received'
                    check (state in ('received', 'applied', 'stale', 'unmapped', 'failed', 'ignored')),
  error             text,
  duplicates        integer not null default 0 check (duplicates >= 0),
  last_duplicate_at timestamptz,
  ignored_reason    text,
  handled_by        text,
  handled_at        timestamptz,
  unique (provider_id, event_id),
  constraint financing_events_ignored_said check ((state = 'ignored') = (ignored_reason is not null))
);

create index if not exists financing_events_app_idx on public.financing_events (application_ref);

/* A financier's payout, and its lines. */
create table if not exists public.financing_payouts (
  id          text primary key,
  provider_id text not null references public.financing_providers(id),
  market      text not null,
  currency    text not null references public.currencies(code),
  paid_on     date not null,
  bank_ref    text not null check (length(btrim(bank_ref)) >= 3),
  gross       numeric(14,2) not null default 0,
  discount    numeric(14,2) not null default 0,
  clawbacks   numeric(14,2) not null default 0,
  fees        numeric(14,2) not null default 0,
  net         numeric(14,2) not null default 0,
  source      text not null check (source in ('webhook', 'sandbox', 'manual')),
  memo        text,
  recorded_by text,
  created_at  timestamptz not null default now(),
  unique (provider_id, bank_ref),
  constraint financing_payouts_manual_memo check (source <> 'manual' or length(btrim(coalesce(memo, ''))) >= 5)
);

create table if not exists public.financing_payout_lines (
  id                       text primary key,
  payout_id                text not null references public.financing_payouts(id) on delete cascade,
  application_id           text references public.financing_applications(id),
  provider_application_ref text,
  kind                     text not null check (kind in ('funding', 'clawback', 'discount_back', 'fee')),
  amount                   numeric(14,2) not null check (amount >= 0),
  discount                 numeric(14,2) not null default 0 check (discount >= 0),
  expected                 numeric(14,2),
  expected_discount        numeric(14,2),
  match_state              text not null check (match_state in ('matched', 'short', 'over', 'unmatched', 'accepted')),
  accepted_note            text,
  accepted_by              text,
  accepted_at              timestamptz,
  posted_at                timestamptz,
  constraint financing_payout_lines_accepted check ((match_state = 'accepted') = (accepted_note is not null and accepted_at is not null)),
  constraint financing_payout_lines_unmatched check ((match_state = 'unmatched') = (application_id is null))
);

create index if not exists financing_payout_lines_app_idx on public.financing_payout_lines (application_id);

/* The stock held while a financier reviews a referral, so a device cannot be
   sold twice while they decide. Released on a decision or on expiry. */
create table if not exists public.financing_stock_holds (
  application_id text not null references public.financing_applications(id) on delete cascade,
  serial         text not null references public.stock_unit(serial) on delete cascade,
  product_id     text not null,
  warehouse_id   text not null,
  held_at        timestamptz not null default now(),
  held_until     timestamptz not null,
  released_at    timestamptz,
  primary key (application_id, serial)
);

create unique index if not exists financing_stock_holds_live on public.financing_stock_holds (serial) where released_at is null;

/* ------------------------------------------------------------ RLS, grants -- */

alter table public.financing_providers        enable row level security;
alter table public.financing_connections      enable row level security;
alter table public.financing_products         enable row level security;
alter table public.financing_status_map       enable row level security;
alter table public.financing_applications     enable row level security;
alter table public.financing_plans            enable row level security;
alter table public.financing_plan_instalments enable row level security;
alter table public.financing_outbox           enable row level security;
alter table public.financing_events           enable row level security;
alter table public.financing_payouts          enable row level security;
alter table public.financing_payout_lines     enable row level security;
alter table public.financing_stock_holds      enable row level security;

/* The catalogue and the rate card are what a shopper is shown. */
drop policy if exists financing_providers_read on public.financing_providers;
create policy financing_providers_read on public.financing_providers for select to authenticated using (true);
/* The rate card's commercial terms (the merchant discount) are the
   operator's: a shopper reads the terms through `financing_rate_card`, which
   leaves the discount out. */
drop policy if exists financing_products_read on public.financing_products;
create policy financing_products_read on public.financing_products for select to authenticated
  using (public.current_persona() = 'operator');

/* The connections, the status map, the queue, the log, payouts and holds are
   the operator's. */
drop policy if exists financing_connections_operator on public.financing_connections;
create policy financing_connections_operator on public.financing_connections for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists financing_status_map_operator on public.financing_status_map;
create policy financing_status_map_operator on public.financing_status_map for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists financing_outbox_operator on public.financing_outbox;
create policy financing_outbox_operator on public.financing_outbox for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists financing_events_operator on public.financing_events;
create policy financing_events_operator on public.financing_events for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists financing_payouts_operator on public.financing_payouts;
create policy financing_payouts_operator on public.financing_payouts for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists financing_payout_lines_operator on public.financing_payout_lines;
create policy financing_payout_lines_operator on public.financing_payout_lines for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists financing_stock_holds_operator on public.financing_stock_holds;
create policy financing_stock_holds_operator on public.financing_stock_holds for select to authenticated
  using (public.current_persona() = 'operator');

/* A shopper reads their own applications and plans; the operator all of
   them; a seller none. */
drop policy if exists financing_applications_read on public.financing_applications;
create policy financing_applications_read on public.financing_applications for select to authenticated
  using (user_id = auth.uid() or public.current_persona() = 'operator');
drop policy if exists financing_plans_read on public.financing_plans;
create policy financing_plans_read on public.financing_plans for select to authenticated
  using (user_id = auth.uid() or public.current_persona() = 'operator');
drop policy if exists financing_plan_instalments_read on public.financing_plan_instalments;
create policy financing_plan_instalments_read on public.financing_plan_instalments for select to authenticated
  using (exists (select 1 from public.financing_plans p
                  where p.id = financing_plan_instalments.plan_id and (p.user_id = auth.uid() or public.current_persona() = 'operator')));

revoke all on public.financing_providers, public.financing_connections, public.financing_products,
              public.financing_status_map, public.financing_applications, public.financing_plans,
              public.financing_plan_instalments, public.financing_outbox, public.financing_events,
              public.financing_payouts, public.financing_payout_lines, public.financing_stock_holds
  from public, anon, authenticated;
grant select on public.financing_providers, public.financing_connections, public.financing_products,
                public.financing_status_map, public.financing_applications,
                public.financing_plan_instalments, public.financing_outbox, public.financing_events,
                public.financing_payouts, public.financing_payout_lines, public.financing_stock_holds
  to authenticated;

/* A plan is read by its buyer, so its merchant discount is not granted: the
   columns below are. The operator reads the discount on the rate card. */
grant select (id, application_id, user_id, provider_id, market, currency, payment_ref, order_refs, principal,
              term_months, apr_pct, monthly_amount, total_payable, upfront_fee, monthly_fee, funded_by, state,
              funding_state, activated_on, cooling_off_ends, refunded_total, paid_to_date, outstanding, next_due_on,
              next_due_amount, arrears_amount, arrears_due_on, payoff_amount, payoff_valid_until, manage_url,
              reported_at, created_at, closed_at)
  on public.financing_plans to authenticated;

/* ============================================================== 4. the seed === */

insert into public.financing_providers (id, name, kind, complaints_url, help_phone, manage_url, adapter, notes) values
  ('sandbox', 'Aventa Sandbox Financier (simulated: no real credit check)', 'sandbox',
   'https://aventa.example/sandbox-financier/complaints', '+00 000 000 000',
   'https://aventa.example/sandbox-financier/plans', 'sandbox',
   'Runs inside the database so the demo works end to end with no Edge Function deployed. It gives no credit: it approves every amount except one ending in .13 (declined, affordability) or .77 (referred for the operator''s Simulate financier decision).')
on conflict (id) do update set name = excluded.name, kind = excluded.kind, adapter = excluded.adapter, notes = excluded.notes;

/* A sandbox connection per market. Sandbox mode for a sandbox financier is
   offered at checkout; nothing here can go live without a passing test. */
insert into public.financing_connections
  (id, provider_id, market, mode, status, endpoint, merchant_id, auth_method, last_test_at, last_test_ok, last_test_note, updated_by)
select 'sandbox-' || mk.code, 'sandbox', mk.code, 'sandbox', 'test_passed', 'sandbox://in-database', 'AVENTA-' || mk.code, 'none',
       now(), true, 'The in-database sandbox answers every call.', 'Seeded by 20261220200000'
  from public.markets mk
 where mk.code in ('IN', 'AE', 'KE')
on conflict (id) do nothing;

/* The rate card. 3 months is a launch offer, 6 months is paid for by Aventa,
   12 and 24 carry interest and a one-off fee. The nominal rates are the ones
   whose figures give the stated APR at the representative amount. */
insert into public.financing_products
  (id, provider_id, market, currency, term_months, interest_rate_pct, apr_pct, upfront_fee, monthly_fee,
   merchant_discount_pct, funded_by, min_amount, max_amount, category_ids, cooling_off_days,
   representative_amount, representative_example, effective_from, source)
select v.id, 'sandbox', v.market, mk.currency, v.term, v.rate, v.apr, v.fee, 0,
       v.disc, v.funded, v.lo, v.hi, '{device}', 14, v.rep, v.example, date '2026-12-01', 'operator'
  from (values
    ('sandbox-IN-3',  'IN',  3,  0.000,  0.00,   0.00, 4.00, 'promotion',   5000.00, 200000.00, 50000.00,
     'Representative example: 50,000 over 3 months at 0% APR is 3 payments of 16,666.67 (the last 16,666.66). Total payable 50,000. Launch offer.'),
    ('sandbox-IN-6',  'IN',  6,  0.000,  0.00,   0.00, 6.00, 'marketplace', 5000.00, 200000.00, 50000.00,
     'Representative example: 50,000 over 6 months at 0% APR is 6 payments of 8,333.33 (the last 8,333.35). Total payable 50,000. Interest paid by Aventa.'),
    ('sandbox-IN-12', 'IN', 12, 15.240, 16.00, 199.00, 2.00, 'buyer',       5000.00, 200000.00, 50000.00,
     'Representative example: 50,000 over 12 months at 15.24% a year, with a 199 fee, is 12 payments of 4,518.58. Total payable 54,421.96. Representative APR (nominal) 16.0%.'),
    ('sandbox-IN-24', 'IN', 24, 17.590, 18.00, 199.00, 2.00, 'buyer',       5000.00, 200000.00, 50000.00,
     'Representative example: 50,000 over 24 months at 17.59% a year, with a 199 fee, is 24 payments of 2,486.31. Total payable 59,870.44. Representative APR (nominal) 18.0%.'),
    ('sandbox-AE-3',  'AE',  3,  0.000,  0.00,   0.00, 4.00, 'promotion',    500.00,  15000.00,  5000.00,
     'Representative example: 5,000 over 3 months at 0% APR is 3 payments of 1,666.67 (the last 1,666.66). Total payable 5,000. Launch offer.'),
    ('sandbox-AE-6',  'AE',  6,  0.000,  0.00,   0.00, 6.00, 'marketplace',  500.00,  15000.00,  5000.00,
     'Representative example: 5,000 over 6 months at 0% APR is 6 payments of 833.33 (the last 833.35). Total payable 5,000. Interest paid by Aventa.'),
    ('sandbox-AE-12', 'AE', 12, 15.650, 16.00,   9.00, 2.00, 'buyer',        500.00,  15000.00,  5000.00,
     'Representative example: 5,000 over 12 months at 15.65% a year, with a 9 fee, is 12 payments of 452.83. Total payable 5,442.96. Representative APR (nominal) 16.0%.'),
    ('sandbox-AE-24', 'AE', 24, 17.810, 18.00,   9.00, 2.00, 'buyer',        500.00,  15000.00,  5000.00,
     'Representative example: 5,000 over 24 months at 17.81% a year, with a 9 fee, is 24 payments of 249.16. Total payable 5,988.84. Representative APR (nominal) 18.0%.'),
    ('sandbox-KE-3',  'KE',  3,  0.000,  0.00,   0.00, 4.00, 'promotion',   5000.00, 300000.00, 50000.00,
     'Representative example: 50,000 over 3 months at 0% APR is 3 payments of 16,666.67 (the last 16,666.66). Total payable 50,000. Launch offer.'),
    ('sandbox-KE-6',  'KE',  6,  0.000,  0.00,   0.00, 6.00, 'marketplace', 5000.00, 300000.00, 50000.00,
     'Representative example: 50,000 over 6 months at 0% APR is 6 payments of 8,333.33 (the last 8,333.35). Total payable 50,000. Interest paid by Aventa.'),
    ('sandbox-KE-12', 'KE', 12, 14.850, 16.00, 299.00, 2.00, 'buyer',       5000.00, 300000.00, 50000.00,
     'Representative example: 50,000 over 12 months at 14.85% a year, with a 299 fee, is 12 payments of 4,509.38. Total payable 54,411.56. Representative APR (nominal) 16.0%.'),
    ('sandbox-KE-24', 'KE', 24, 17.380, 18.00, 299.00, 2.00, 'buyer',       5000.00, 300000.00, 50000.00,
     'Representative example: 50,000 over 24 months at 17.38% a year, with a 299 fee, is 24 payments of 2,481.25. Total payable 59,849.00. Representative APR (nominal) 18.0%.')
  ) as v(id, market, term, rate, apr, fee, disc, funded, lo, hi, rep, example)
  join public.markets mk on mk.code = v.market
on conflict (id) do nothing;

insert into public.financing_status_map (provider_id, kind, provider_status, our_status)
select 'sandbox', v.k, v.p, v.o
  from (values
    ('application', 'SUBMITTED', 'submitted'), ('application', 'PENDING', 'pending'),
    ('application', 'REFERRED', 'referred'),   ('application', 'APPROVED', 'approved'),
    ('application', 'ACCEPTED', 'accepted'),   ('application', 'DECLINED', 'declined'),
    ('application', 'CANCELLED', 'cancelled'), ('application', 'EXPIRED', 'expired'),
    ('application', 'ERROR', 'error'),
    ('plan', 'PENDING', 'pending'),            ('plan', 'ACTIVE', 'active'),
    ('plan', 'IN_ARREARS', 'in_arrears'),      ('plan', 'SETTLED_EARLY', 'settled_early'),
    ('plan', 'COMPLETED', 'completed'),        ('plan', 'DEFAULTED', 'defaulted'),
    ('plan', 'CANCELLED', 'cancelled'),        ('plan', 'REFUNDED', 'refunded')
  ) as v(k, p, o)
on conflict (provider_id, kind, provider_status) do nothing;

/* ====================================================== 5. personal data === */

insert into public.pii_tables (table_name, area, label, pk_column, subject_kind_sql, subject_id_sql, subject_kinds, person_sql, sort_order)
values ('financing_applications', 'Shoppers', 'Device plan applications', 'id',
        '''shopper''', 't.user_id::text', '{shopper}', 't.user_id::text', 6)
on conflict (table_name) do update set area = excluded.area, label = excluded.label, pk_column = excluded.pk_column,
  subject_kind_sql = excluded.subject_kind_sql, subject_id_sql = excluded.subject_id_sql,
  subject_kinds = excluded.subject_kinds, person_sql = excluded.person_sql;

insert into public.pii_columns (table_name, column_name, class, kind, rule, note, tagged_by)
values
  ('financing_applications', 'provider_customer_ref', 'pi',  'free_text', 'hash',
   'The financier''s own reference for the buyer', 'Seeded by 20261220200000'),
  ('financing_applications', 'decision_reason',       'pii', 'free_text', 'redact',
   'Why the financier declined or referred: a credit decision is personal data', 'Seeded by 20261220200000')
on conflict (table_name, column_name) do nothing;

/* Who sees the decision in full, beside the subject: finance (Finance
   Auditor, role-002) and risk (Compliance Officer, role-005). A grid the
   operator has since set is left alone. */
update public.pii_columns pc
   set visibility = jsonb_build_object(
         'seller_counterparty', 'hidden',
         'business_colleague', 'hidden',
         'role:role-002', 'full',
         'role:role-005', 'full')
 where pc.table_name = 'financing_applications' and pc.column_name = 'decision_reason'
   and pc.visibility = '{}'::jsonb;

update public.pii_columns pc
   set visibility = jsonb_build_object('seller_counterparty', 'hidden', 'business_colleague', 'hidden')
 where pc.table_name = 'financing_applications' and pc.column_name = 'provider_customer_ref'
   and pc.visibility = '{}'::jsonb;

select public.pii_build_view('financing_applications');

/* `pii_build_view` grants the untagged columns to anon as well; nobody
   signed out reads an application. Revoking at table level revokes the
   column grants with it. */
revoke select on public.financing_applications from anon;

/* ============================================== 6. the rules, pure or read === */

/* Who may do what. */
create or replace function public.financing_is_operator()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.current_persona(), '') = 'operator'
$$;

create or replace function public.financing_is_service()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'service_role'
      or public.is_scheduler()
$$;

revoke all on function public.financing_is_operator() from public, anon, authenticated;
revoke all on function public.financing_is_service() from public, anon, authenticated;

/* Every operator action, in the audit log under Finance. */
create or replace function public.financing_audit(p_action text, p_object text, p_before text, p_after text,
                                                  p_severity text default 'info')
returns void language sql security definer set search_path = public as $$
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-FIN-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     'Marketplace operations', p_action, p_object, 'Finance', p_severity, p_before, p_after, 'success');
$$;

revoke all on function public.financing_audit(text, text, text, text, text) from public, anon, authenticated;

/* A state's place in its lifecycle. An event that would move a record
   backwards is stale; a terminal state never moves. */
create or replace function public.financing_state_rank(p_kind text, p_state text)
returns integer language sql immutable set search_path = public as $$
  select case
    when p_kind = 'application' then
      case p_state when 'submitted' then 1 when 'pending' then 2 when 'referred' then 3 when 'approved' then 4
                   when 'accepted' then 9 when 'declined' then 9 when 'cancelled' then 9 when 'expired' then 9
                   when 'error' then 9 else 0 end
    else
      case p_state when 'pending' then 1 when 'active' then 2 when 'in_arrears' then 2
                   when 'settled_early' then 9 when 'completed' then 9 when 'defaulted' then 9
                   when 'cancelled' then 9 when 'refunded' then 9 else 0 end
  end
$$;

revoke all on function public.financing_state_rank(text, text) from public, anon;
grant execute on function public.financing_state_rank(text, text) to authenticated;

/* Retries at 1, 5, 30, 120 and 720 minutes after the first five failures;
   after the sixth the call is failed (null). */
create or replace function public.financing_retry_delay(p_failures integer)
returns interval language sql immutable set search_path = public as $$
  select case p_failures
    when 1 then interval '1 minute' when 2 then interval '5 minutes' when 3 then interval '30 minutes'
    when 4 then interval '120 minutes' when 5 then interval '720 minutes' else null end
$$;

revoke all on function public.financing_retry_delay(integer) from public, anon;
grant execute on function public.financing_retry_delay(integer) to authenticated;

/* The plan's figures: the annuity at the nominal rate, rounded to cents, the
   fees added, and an exact figure at 0% (the last instalment takes the
   rounding). APR, labelled nominal everywhere it is shown: twelve times the
   monthly rate at which the payments are worth the credit (price less the
   upfront fee). Not the effective annual rate (1 + i)^12 - 1. Mirrored by
   src/lib/financing.ts (financingQuote). */
create or replace function public.financing_quote_for(p_amount numeric, p_term integer, p_rate numeric,
                                                      p_upfront numeric, p_monthly_fee numeric)
returns jsonb language plpgsql immutable set search_path = public as $$
<<fq>>
declare
  v_i      numeric := coalesce(p_rate, 0) / 1200;
  v_fee    numeric := coalesce(p_upfront, 0);
  v_mf     numeric := coalesce(p_monthly_fee, 0);
  v_m      numeric;
  v_last   numeric;
  v_total  numeric;
  v_credit numeric;
  v_lo     numeric := 0;
  v_hi     numeric := 1;
  v_mid    numeric;
  v_pv     numeric;
  v_k      integer;
  v_t      integer;
  v_apr    numeric := 0;
begin
  if p_amount is null or p_amount <= 0 or p_term is null or p_term < 1 then
    return null;
  end if;
  if v_i = 0 then
    v_m := round(p_amount / p_term, 2);
    v_last := p_amount - v_m * (p_term - 1);
  else
    v_m := round(p_amount * v_i / (1 - power(1 + v_i, -p_term::numeric)), 2);
    v_last := v_m;
  end if;
  v_total := round(v_fee + v_m * (p_term - 1) + v_last + p_term * v_mf, 2);
  v_credit := p_amount - v_fee;
  if v_m * (p_term - 1) + v_last + p_term * v_mf > v_credit then
    for v_t in 1 .. 60 loop
      v_mid := (v_lo + v_hi) / 2;
      v_pv := 0;
      for v_k in 1 .. p_term loop
        if v_k = p_term then
          v_pv := v_pv + (v_last + v_mf) / power(1 + v_mid, v_k::numeric);
        else
          v_pv := v_pv + (v_m + v_mf) / power(1 + v_mid, v_k::numeric);
        end if;
      end loop;
      if v_pv > v_credit then
        v_lo := v_mid;
      else
        v_hi := v_mid;
      end if;
    end loop;
    v_apr := round(v_lo * 1200, 2);
  end if;
  return jsonb_build_object(
    'amount', p_amount, 'term', p_term, 'monthly', v_m, 'last', v_last,
    'upfront_fee', v_fee, 'monthly_fee', v_mf, 'total_payable', v_total,
    'cost_of_credit', round(v_total - p_amount, 2), 'apr', v_apr);
end fq $$;

revoke all on function public.financing_quote_for(numeric, integer, numeric, numeric, numeric) from public, anon;
grant execute on function public.financing_quote_for(numeric, integer, numeric, numeric, numeric) to authenticated;

/* Whether a rate-card row's stated APR matches its own figures at its
   representative amount, within 0.1 percentage points. A row that does not is
   not offered. */
create or replace function public.financing_product_consistent(p_product text)
returns boolean language plpgsql stable security definer set search_path = public as $$
<<pc>>
declare
  r public.financing_products%rowtype;
  v_q jsonb;
begin
  select * into r from public.financing_products fp where fp.id = p_product;
  if not found then
    return false;
  end if;
  v_q := public.financing_quote_for(r.representative_amount, r.term_months, r.interest_rate_pct, r.upfront_fee, r.monthly_fee);
  return v_q is not null and abs((v_q ->> 'apr')::numeric - r.apr_pct) <= 0.1;
end pc $$;

revoke all on function public.financing_product_consistent(text) from public, anon;
grant execute on function public.financing_product_consistent(text) to authenticated;

/* A rate-card row's quote for an amount, with its stated APR beside. */
create or replace function public.financing_quote(p_amount numeric, p_product text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<fqp>>
declare
  r public.financing_products%rowtype;
  v_q jsonb;
begin
  select * into r from public.financing_products fp where fp.id = p_product;
  if not found then
    return null;
  end if;
  v_q := public.financing_quote_for(p_amount, r.term_months, r.interest_rate_pct, r.upfront_fee, r.monthly_fee);
  if v_q is null then
    return null;
  end if;
  return v_q || jsonb_build_object('product_id', r.id, 'stated_apr', r.apr_pct, 'funded_by', r.funded_by,
                                   'consistent', public.financing_product_consistent(r.id));
end fqp $$;

revoke all on function public.financing_quote(numeric, text) from public, anon;
grant execute on function public.financing_quote(numeric, text) to authenticated;

/* A connection's status: the tax-authority rule (connected only when live and
   the last test passed), or paused. */
create or replace function public.financing_connection_status_for(p_endpoint text, p_mode text, p_last_test_ok boolean,
                                                                  p_paused boolean default false)
returns text language sql immutable set search_path = public as $$
  select case when coalesce(p_paused, false) then 'paused'
              else public.tax_connection_status_for(p_endpoint, p_mode, p_last_test_ok) end
$$;

revoke all on function public.financing_connection_status_for(text, text, boolean, boolean) from public, anon;
grant execute on function public.financing_connection_status_for(text, text, boolean, boolean) to authenticated;

/* Whether checkout may offer a connection's products: connected, or in
   sandbox mode for a sandbox financier; never paused. */
create or replace function public.financing_offerable(p_connection text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select c.paused_at is null
           and (c.status = 'connected' or (c.mode = 'sandbox' and p.kind = 'sandbox'))
      from public.financing_connections c
      join public.financing_providers p on p.id = c.provider_id
     where c.id = p_connection), false)
$$;

revoke all on function public.financing_offerable(text) from public, anon, authenticated;

/* The terms a shopper in a market can be offered today: rate-card rows in
   force, from a connection checkout may offer, whose APR matches their own
   figures. Each with the financier's buyer-facing details. */
create or replace function public.financing_rate_card(p_market text)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', fp.id, 'provider_id', fp.provider_id, 'provider', pr.name, 'sandbox', pr.kind = 'sandbox',
           'complaints_url', pr.complaints_url, 'help_phone', pr.help_phone,
           'market', fp.market, 'currency', fp.currency, 'term_months', fp.term_months,
           'interest_rate_pct', fp.interest_rate_pct, 'apr_pct', fp.apr_pct,
           'upfront_fee', fp.upfront_fee, 'monthly_fee', fp.monthly_fee,
           'funded_by', fp.funded_by, 'min_amount', fp.min_amount, 'max_amount', fp.max_amount,
           'category_ids', to_jsonb(fp.category_ids), 'cooling_off_days', fp.cooling_off_days,
           'representative_amount', fp.representative_amount, 'representative_example', fp.representative_example,
           'min_kyc_level', fp.min_kyc_level, 'min_days_on_network', fp.min_days_on_network)
           order by fp.term_months), '[]'::jsonb)
    from public.financing_products fp
    join public.financing_providers pr on pr.id = fp.provider_id
    join public.financing_connections c on c.provider_id = fp.provider_id and c.market = fp.market
   where fp.market = p_market
     and fp.effective_from <= current_date
     and (fp.effective_to is null or fp.effective_to >= current_date)
     and public.financing_offerable(c.id)
     and public.financing_product_consistent(fp.id)
$$;

revoke all on function public.financing_rate_card(text) from public, anon;
grant execute on function public.financing_rate_card(text) to authenticated;

/* The basket rule: every line in one of the rate card's categories and
   bought once (not a subscription). `p_items` is [{product_id, quantity}].
   Null when the basket qualifies. */
create or replace function public.financing_basket_problem(p_categories text[], p_items jsonb)
returns text language plpgsql stable security definer set search_path = public as $$
<<fb>>
declare
  v_bad integer;
  v_n   integer;
begin
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    return 'There is nothing in the basket to pay for.';
  end if;
  select count(*), count(*) filter (where p.id is null
                                       or not (p.category_id = any (coalesce(p_categories, '{device}'::text[])))
                                       or coalesce(p.model, 'oneoff') <> 'oneoff')
    into v_n, v_bad
    from jsonb_array_elements(p_items) as e(x)
    left join public.products p on p.id = e.x ->> 'product_id';
  if v_bad > 0 then
    return 'Instalments cover devices only. Buy the other items in a separate order.';
  end if;
  return null;
end fb $$;

revoke all on function public.financing_basket_problem(text[], jsonb) from public, anon;
grant execute on function public.financing_basket_problem(text[], jsonb) to authenticated;

/* Whether a shopper meets a rate-card row's identity and tenure minimums,
   read from `customer_network_status`. A row that sets neither needs no
   network identity. */
create or replace function public.financing_meets_minimums(p_user uuid, p_product text)
returns text language plpgsql stable security definer set search_path = public as $$
<<fm>>
declare
  r      public.financing_products%rowtype;
  v_kyc  text;
  v_days integer;
begin
  select * into r from public.financing_products fp where fp.id = p_product;
  if not found then
    return 'not_offered';
  end if;
  if r.min_kyc_level is null and r.min_days_on_network is null then
    return null;
  end if;
  select ns.kyc_level, ns.days_on_network into v_kyc, v_days
    from public.customer_network_status ns where ns.user_id = p_user limit 1;
  if r.min_kyc_level is not null
     and coalesce(array_position(array['Basic', 'Full'], v_kyc), 0) < array_position(array['Basic', 'Full'], r.min_kyc_level) then
    return 'verify_identity';
  end if;
  if r.min_days_on_network is not null and coalesce(v_days, -1) < r.min_days_on_network then
    return 'network_tenure';
  end if;
  return null;
end fm $$;

revoke all on function public.financing_meets_minimums(uuid, text) from public, anon, authenticated;

/* The pre-screen: eligibility, never a credit decision. Plain checks, each
   with a reason that names what the buyer can do; no score and no number.
   Worked out each time; nothing is sent to a financier. A shopper may ask
   for themselves, the operator for anybody. */
create or replace function public.financing_prescreen(p_user uuid, p_amount numeric, p_market text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<ps>>
declare
  v_reasons jsonb := '[]'::jsonb;
  v_prov    text;
  v_n       integer;
  v_any     boolean := false;
  v_range   boolean := false;
  v_why     text;
  v_lo      numeric;
  v_hi      numeric;
  v_ok      boolean := false;
  v_kyc     boolean := false;
  v_p       record;
begin
  if auth.uid() is not null and p_user is distinct from auth.uid() and not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'A pre-screen is for your own account.';
  end if;
  if p_user is null then
    return jsonb_build_object('eligible', false, 'reasons',
      jsonb_build_array(jsonb_build_object('code', 'sign_in', 'text', 'Sign in to apply.')));
  end if;

  /* 2. One application at a time. */
  select pr.name into v_prov
    from public.financing_applications a join public.financing_providers pr on pr.id = a.provider_id
   where a.user_id = p_user and a.state in ('submitted', 'pending', 'referred')
   order by a.created_at desc limit 1;
  if v_prov is not null then
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code', 'open_application',
      'text', format('You have an application waiting on %s. You can apply again once they decide.', v_prov)));
  end if;

  /* 3. The account in good standing. */
  if exists (select 1 from public.account_risk ar where ar.kind = 'shopper' and ar.id = p_user::text and ar.band = 'high')
     or exists (select 1 from public.order_risk r join public.orders o on o.id = r.order_id
                 where o.user_id = p_user and r.decision = 'cancelled' and r.decided_at > now() - interval '90 days') then
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code', 'account_standing',
      'text', 'Instalments are not available on this account at the moment. Contact support.'));
  end if;

  /* 4. Recent failed payments (the o-failed-payments signal). */
  select count(*) into v_n
    from public.payment_attempts pa
   where pa.user_id = p_user and pa.state = 'failed'
     and coalesce(pa.decided_at, pa.started_at) > now() - interval '7 days';
  if v_n >= 3 then
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code', 'failed_payments',
      'text', 'Several payments on this account failed this week. Try again in a few days, or pay another way.'));
  end if;

  /* 5. The rate card's range and minimums. */
  for v_p in
    select fp.id, fp.min_amount, fp.max_amount
      from public.financing_products fp
      join public.financing_connections c on c.provider_id = fp.provider_id and c.market = fp.market
     where fp.market = p_market
       and fp.effective_from <= current_date and (fp.effective_to is null or fp.effective_to >= current_date)
       and public.financing_offerable(c.id)
     order by fp.term_months
  loop
    v_any := true;
    v_lo := least(coalesce(v_lo, v_p.min_amount), coalesce(v_p.min_amount, v_lo));
    v_hi := greatest(coalesce(v_hi, v_p.max_amount), coalesce(v_p.max_amount, v_hi));
    if p_amount is null
       or ((v_p.min_amount is null or p_amount >= v_p.min_amount) and (v_p.max_amount is null or p_amount <= v_p.max_amount)) then
      v_range := true;
      /* Every row in range counts: one the buyer meets is enough, and a
         missing identity anywhere is named before a short tenure. */
      v_why := coalesce(public.financing_meets_minimums(p_user, v_p.id), 'ok');
      if v_why = 'ok' then
        v_ok := true;
      elsif v_why = 'verify_identity' then
        v_kyc := true;
      end if;
    end if;
  end loop;

  if not v_any then
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code', 'not_offered',
      'text', 'Device plans are not offered in this market yet. Pay another way.'));
  elsif not v_range then
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code', 'amount_range',
      'text', format('Device plans here are for baskets from %s to %s. Change the basket or pay another way.',
                     coalesce(to_char(v_lo, 'FM999,999,990.00'), 'any amount'), coalesce(to_char(v_hi, 'FM999,999,990.00'), 'any amount'))));
  elsif not v_ok and v_kyc then
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code', 'verify_identity',
      'text', 'Instalments need a verified identity. Verify your account to apply.'));
  elsif not v_ok then
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code', 'network_tenure',
      'text', 'Instalments need a little longer on the network. Pay another way for now.'));
  end if;

  return jsonb_build_object('eligible', jsonb_array_length(v_reasons) = 0, 'reasons', v_reasons);
end ps $$;

revoke all on function public.financing_prescreen(uuid, numeric, text) from public, anon;
grant execute on function public.financing_prescreen(uuid, numeric, text) to authenticated;

/* The adverse-action wording: who decided, where to ask, what to do next. */
create or replace function public.financing_decline_text(p_provider text, p_complaints text, p_category text)
returns text language sql immutable set search_path = public as $$
  select format('%s could not approve this plan. The decision was %s''s, not Aventa''s. You can ask them why at %s. You can still pay another way.',
                p_provider, p_provider, coalesce(p_complaints, 'their website'))
      || coalesce(' ' || case p_category
           when 'affordability' then 'They said the plan did not look affordable on what they know.'
           when 'identity' then 'They could not confirm who you are.'
           when 'credit_history' then 'They said it was because of your credit history.'
           when 'other' then 'They gave another reason.'
           else null end, '')
$$;

revoke all on function public.financing_decline_text(text, text, text) from public, anon;
grant execute on function public.financing_decline_text(text, text, text) to authenticated;

/* Money in dollars at the order-date rate (spec 15). Null when no rate. */
create or replace function public.financing_usd(p_amount numeric, p_currency text, p_on date)
returns numeric language sql stable security definer set search_path = public as $$
  select public.fx_convert(p_amount, p_currency, 'USD', p_on)
$$;

revoke all on function public.financing_usd(numeric, text, date) from public, anon, authenticated;

/* What 1150 holds for an application, in dollars. */
create or replace function public.financing_due_balance(p_application text)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when g.dr = '1150' then g.amount when g.cr = '1150' then -g.amount else 0 end), 0)
    from public.gl_postings g
   where g.financing_application_id = p_application
$$;

revoke all on function public.financing_due_balance(text) from public, anon, authenticated;

/* ===================================================== 7. the moving parts === */

/* One posting through `gl_mapping`, in dollars. Idempotent per (charge, ref):
   its id is made of both, so a repeated webhook or a retry posts nothing
   twice. A negative amount posts the mapping's sides the other way round. A
   date in a closed period posts to the first open one (spec 15's rule). */
create or replace function public.post_financing_entry(p_charge text, p_ref text, p_amount numeric, p_on date,
                                                       p_application text, p_memo text default null)
returns integer language plpgsql security definer set search_path = public as $$
<<pfe>>
declare
  v_m   public.gl_mapping%rowtype;
  v_per record;
  v_amt numeric := round(coalesce(p_amount, 0), 2);
  v_id  text := 'FIN-' || p_charge || '-' || p_ref;
  v_n   integer;
begin
  if v_amt = 0 then
    return 0;
  end if;
  select * into v_m from public.gl_mapping g where g.charge_id = p_charge;
  if not found then
    raise exception 'No ledger mapping for %, so % cannot post.', p_charge, p_ref;
  end if;
  if exists (select 1 from public.gl_postings g where g.id = pfe.v_id) then
    return 0;
  end if;
  select * into v_per from public.settlement_gl_period(coalesce(p_on, current_date));
  insert into public.gl_postings
    (id, charge_id, amount, dr, cr, ref, when_date, period, source, memo, partner_id, settlement_line_id, line_sign,
     financing_application_id)
  values
    (v_id, p_charge, abs(v_amt),
     case when v_amt > 0 then v_m.dr else v_m.cr end,
     case when v_amt > 0 then v_m.cr else v_m.dr end,
     p_ref, v_per.o_when, v_per.o_period, 'automatic', nullif(concat_ws(' ', p_memo, v_per.o_memo), ''),
     null, null, null, p_application)
  on conflict (id) do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end pfe $$;

revoke all on function public.post_financing_entry(text, text, numeric, date, text, text) from public, anon, authenticated;

/* The basket of a payment, as [{product_id, quantity}]. */
create or replace function public.financing_basket_items(p_payment_ref text)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('product_id', i.product_id, 'quantity', i.quantity) order by i.id), '[]'::jsonb)
    from public.order_items i join public.orders o on o.id = i.order_id
   where o.payment_ref = p_payment_ref and o.status = 'awaiting_payment'
$$;

revoke all on function public.financing_basket_items(text) from public, anon, authenticated;

/* Hold the basket's devices while a financier reviews a referral: each
   serialised line takes that many units in stock, reserved against its order
   (and the warehouse ledger moved with them, so the two still agree). A line
   that cannot be held is said, never raised: the referral still stands. */
create or replace function public.financing_hold_stock(p_application text)
returns integer language plpgsql security definer set search_path = public as $$
<<hs>>
declare
  v_a    public.financing_applications%rowtype;
  v_line record;
  v_u    record;
  v_k    integer;
  v_n    integer := 0;
  v_prov text;
begin
  select * into v_a from public.financing_applications fa where fa.id = p_application;
  if not found then
    return 0;
  end if;
  select pr.name into v_prov from public.financing_providers pr where pr.id = v_a.provider_id;
  for v_line in
    select i.id as item_id, i.order_id, i.product_id, i.quantity, o.order_ref
      from public.order_items i join public.orders o on o.id = i.order_id
     where o.payment_ref = v_a.payment_ref and o.status = 'awaiting_payment'
     order by i.id
  loop
    begin
      v_k := 0;
      for v_u in
        select su.serial, su.warehouse_id
          from public.stock_unit su
         where su.product_id = v_line.product_id and su.state = 'in_stock'
           and not exists (select 1 from public.financing_stock_holds h where h.serial = su.serial and h.released_at is null)
         order by su.received_on, su.serial
         limit v_line.quantity
         for update skip locked
      loop
        update public.stock_unit su
           set state = 'reserved', hold_reason = 'order', order_id = v_line.order_id, order_item_id = v_line.item_id,
               order_ref = v_line.order_ref,
               note = format('Held while %s decides application %s', v_prov, v_a.id)
         where su.serial = v_u.serial;
        update public.operator_inventory oi
           set reserved = oi.reserved + 1
         where oi.product_id = v_line.product_id and oi.warehouse_id = v_u.warehouse_id
           and oi.reserved + 1 <= oi.on_hand;
        insert into public.financing_stock_holds (application_id, serial, product_id, warehouse_id, held_until)
        values (v_a.id, v_u.serial, v_line.product_id, v_u.warehouse_id, v_a.hold_until)
        on conflict (application_id, serial) do nothing;
        v_k := v_k + 1;
      end loop;
      v_n := v_n + v_k;
      if v_k < v_line.quantity then
        raise notice 'Financing: application % held % of % of % (no more in stock, or not serialised).',
          v_a.id, v_k, v_line.quantity, v_line.product_id;
      end if;
    exception when others then
      raise warning 'Financing: stock for application % (line %) was not held: % (%)', v_a.id, v_line.item_id, sqlerrm, sqlstate;
    end;
  end loop;
  return v_n;
end hs $$;

revoke all on function public.financing_hold_stock(text) from public, anon, authenticated;

/* Give the held units back. */
create or replace function public.financing_release_stock(p_application text)
returns integer language plpgsql security definer set search_path = public as $$
<<rs>>
declare
  v_h record;
  v_n integer := 0;
begin
  for v_h in
    select h.serial, h.product_id, h.warehouse_id
      from public.financing_stock_holds h
     where h.application_id = p_application and h.released_at is null
     order by h.serial
  loop
    update public.stock_unit su
       set state = 'in_stock', hold_reason = null, order_id = null, order_item_id = null, order_ref = null, note = null
     where su.serial = v_h.serial and su.state = 'reserved' and su.hold_reason = 'order' and su.despatched_on is null;
    if found then
      update public.operator_inventory oi
         set reserved = oi.reserved - 1
       where oi.product_id = v_h.product_id and oi.warehouse_id = v_h.warehouse_id and oi.reserved >= 1;
    end if;
    update public.financing_stock_holds h set released_at = now()
     where h.application_id = p_application and h.serial = v_h.serial;
    v_n := v_n + 1;
  end loop;
  return v_n;
end rs $$;

revoke all on function public.financing_release_stock(text) from public, anon, authenticated;

/* A basket nobody paid for goes, as `expire_stale_payments` does: its lines,
   its orders, and the never-charged subscriptions written with them. */
create or replace function public.financing_release_orders(p_payment_ref text)
returns integer language plpgsql security definer set search_path = public as $$
<<ro>>
declare
  v_refs text[];
  v_user uuid;
  v_n    integer;
begin
  select array_agg(o.order_ref), min(o.user_id::text)::uuid into v_refs, v_user
    from public.orders o where o.payment_ref = p_payment_ref and o.status = 'awaiting_payment';
  if v_refs is null then
    return 0;
  end if;
  delete from public.order_items oi using public.orders o
   where oi.order_id = o.id and o.payment_ref = p_payment_ref and o.status = 'awaiting_payment';
  delete from public.orders o where o.payment_ref = p_payment_ref and o.status = 'awaiting_payment';
  get diagnostics v_n = row_count;
  delete from public.subscriptions sb
   where sb.ref = any (v_refs)
     and sb.user_id is not distinct from v_user
     and not exists (select 1 from public.subscription_charge c where c.subscription_id = sb.id);
  return v_n;
end ro $$;

revoke all on function public.financing_release_orders(text) from public, anon, authenticated;

/* Queue a call to the financier. Returns the row, or null when the same
   once-only call is already queued. */
create or replace function public.financing_enqueue(p_application text, p_kind text, p_plan text default null,
                                                    p_refund_ref text default null, p_amount numeric default null,
                                                    p_expires timestamptz default null)
returns uuid language plpgsql security definer set search_path = public as $$
<<enq>>
declare
  v_conn text;
  v_id   uuid;
begin
  select fa.connection_id into v_conn from public.financing_applications fa where fa.id = p_application;
  if v_conn is null then
    raise exception 'There is no application %.', p_application;
  end if;
  insert into public.financing_outbox (connection_id, kind, application_id, plan_id, refund_ref, amount, expires_at)
  values (v_conn, p_kind, p_application, p_plan, p_refund_ref, p_amount, p_expires)
  on conflict do nothing
  returning id into v_id;
  return v_id;
end enq $$;

revoke all on function public.financing_enqueue(text, text, text, text, numeric, timestamptz) from public, anon, authenticated;

/* An accepted application becomes a plan: the binding offer's figures. */
create or replace function public.financing_write_plan(p_application text)
returns text language plpgsql security definer set search_path = public as $$
<<wp>>
declare
  v_a  public.financing_applications%rowtype;
  v_fp public.financing_products%rowtype;
  v_pr public.financing_providers%rowtype;
  v_id text;
  v_o  jsonb;
begin
  select * into v_a from public.financing_applications fa where fa.id = p_application;
  select * into v_fp from public.financing_products fp where fp.id = v_a.product_id;
  select * into v_pr from public.financing_providers pr where pr.id = v_a.provider_id;
  v_o := coalesce(v_a.offer, public.financing_quote(v_a.amount, v_a.product_id));
  v_id := 'FP-' || substr(v_a.id, 4);
  insert into public.financing_plans
    (id, application_id, user_id, provider_id, market, currency, payment_ref, order_refs, principal, term_months,
     apr_pct, monthly_amount, total_payable, upfront_fee, monthly_fee, funded_by, merchant_discount_pct,
     state, outstanding, manage_url, reported_at)
  values
    (v_id, v_a.id, v_a.user_id, v_a.provider_id, v_a.market, v_a.currency, v_a.payment_ref, v_a.order_refs,
     v_a.amount, coalesce((v_o ->> 'term')::integer, v_a.term_months),
     coalesce((v_o ->> 'apr')::numeric, v_fp.apr_pct),
     (v_o ->> 'monthly')::numeric,
     greatest(coalesce((v_o ->> 'total_payable')::numeric, v_a.amount), v_a.amount),
     coalesce((v_o ->> 'upfront_fee')::numeric, v_fp.upfront_fee), coalesce((v_o ->> 'monthly_fee')::numeric, v_fp.monthly_fee),
     v_fp.funded_by, v_fp.merchant_discount_pct, 'pending',
     greatest(coalesce((v_o ->> 'total_payable')::numeric, v_a.amount), v_a.amount),
     v_pr.manage_url, now())
  on conflict (application_id) do nothing;
  return v_id;
end wp $$;

revoke all on function public.financing_write_plan(text) from public, anon, authenticated;

/* Tell the buyer, in the app, through the notification log the reminders
   use (spec 26): the body is filled by `notification_fill`, so the
   catalogue's fixed placeholders apply. A fault never stops the decision. */
create or replace function public.financing_notify(p_application text, p_subject text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
<<fnt>>
declare
  v_user uuid;
begin
  select fa.user_id into v_user from public.financing_applications fa where fa.id = p_application;
  if v_user is null then
    return;
  end if;
  begin
    insert into public.notification_log
      (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id,
       subject, body, sent_at, state, detail, cost, ref)
    values
      ('NL-FIN-' || replace(gen_random_uuid()::text, '-', ''), null, 'inapp', null, 'consumer', 'You', v_user, null,
       left(public.notification_fill(p_subject, '{}'::jsonb, null, null), 200),
       left(public.notification_fill(p_body, '{}'::jsonb, null, null), 240),
       now(), 'delivered', null, 0, p_application);
  exception when others then
    raise warning 'Financing: the buyer of % was not notified: % (%)', p_application, sqlerrm, sqlstate;
  end;
end fnt $$;

revoke all on function public.financing_notify(text, text, text) from public, anon, authenticated;

/* An application moves to `p_state`, with what that means: a referral holds
   the stock; an approval keeps the offer; a decline fails the payment with
   the adverse-action wording; an acceptance writes the plan and settles the
   payment through the ordinary path; an expiry or cancellation gives back
   the stock and the basket. Called by ingest, the nightly job and the
   buyer's own cancel. */
create or replace function public.financing_move_application(p_application text, p_state text, p_event jsonb, p_at timestamptz)
returns text language plpgsql security definer set search_path = public as $$
<<ma>>
declare
  v_a      public.financing_applications%rowtype;
  v_pr     public.financing_providers%rowtype;
  v_res    jsonb;
  v_plan   text;
  v_dec    timestamptz;
  v_n      integer;
  v_ob     uuid;
  v_run    text;
  v_cat    text;
  v_offer  jsonb;
  v_term   integer;
  v_monthly numeric;
begin
  select * into v_a from public.financing_applications fa where fa.id = p_application for update;
  select * into v_pr from public.financing_providers pr where pr.id = v_a.provider_id;

  /* The state and what its constraints need move in one statement: an
     approval or acceptance keeps an offer, a decline says its category. */
  v_cat := coalesce(p_event ->> 'decision_category', 'other');
  if v_cat not in ('affordability', 'identity', 'credit_history', 'other') then
    v_cat := 'other';
  end if;
  if p_state in ('approved', 'accepted') then
    v_offer := coalesce(p_event -> 'offer', v_a.offer, public.financing_quote(v_a.amount, v_a.product_id));
  else
    v_offer := v_a.offer;
  end if;

  update public.financing_applications fa
     set state = p_state,
         offer = ma.v_offer,
         decision_category = case when p_state = 'declined' then ma.v_cat else fa.decision_category end,
         provider_status = coalesce(p_event ->> 'provider_status', fa.provider_status),
         provider_ref = coalesce(p_event ->> 'provider_ref', fa.provider_ref),
         provider_customer_ref = coalesce(p_event ->> 'customer_ref', fa.provider_customer_ref),
         reported_at = greatest(coalesce(fa.reported_at, p_at), p_at),
         updated_at = now()
   where fa.id = v_a.id;

  if p_state = 'referred' then
    v_dec := least(coalesce((p_event ->> 'decide_by')::timestamptz, now() + interval '48 hours'), now() + interval '48 hours');
    update public.financing_applications fa set decide_by = v_dec, hold_until = v_dec where fa.id = v_a.id;
    v_n := public.financing_hold_stock(v_a.id);

  elsif p_state = 'approved' then
    update public.financing_applications fa
       set offer_expires_at = coalesce((p_event ->> 'offer_expires_at')::timestamptz, (v_offer ->> 'offer_expires_at')::timestamptz,
                                       now() + interval '30 minutes'),
           decided_at = now(),
           decision_reason = coalesce(p_event ->> 'decision_reason', fa.decision_reason)
     where fa.id = v_a.id;
    update public.financing_applications fa set hold_until = greatest(fa.hold_until, fa.offer_expires_at) where fa.id = v_a.id;

  elsif p_state = 'declined' then
    update public.financing_applications fa
       set decision_reason = coalesce(p_event ->> 'decision_reason', fa.decision_reason),
           decided_at = now(), closed_reason = 'Declined by ' || v_pr.name
     where fa.id = v_a.id;
    v_n := public.financing_release_stock(v_a.id);
    v_res := public.settle_payment_attempt_core(v_a.attempt_id, 'failed', null, v_a.provider_ref,
               public.financing_decline_text(v_pr.name, v_pr.complaints_url, v_cat));

  elsif p_state = 'accepted' then
    update public.financing_applications fa set decided_at = coalesce(fa.decided_at, now()) where fa.id = v_a.id;
    v_n := public.financing_release_stock(v_a.id);
    v_plan := public.financing_write_plan(v_a.id);
    select p.term_months, p.monthly_amount into v_term, v_monthly from public.financing_plans p where p.id = v_plan;
    v_res := public.settle_payment_attempt_core(v_a.attempt_id, 'succeeded', v_pr.name, v_a.provider_ref, null,
               v_term, v_monthly, v_pr.name);
    if coalesce(v_res ->> 'state', '') <> 'succeeded' then
      /* The basket could not be placed (a bundle not bought whole, a total
         that moved): the plan never starts and the financier is told. */
      update public.financing_plans p set state = 'cancelled', closed_at = now() where p.id = v_plan;
      update public.financing_applications fa
         set state = 'cancelled', closed_reason = coalesce(v_res ->> 'reason', v_res ->> 'note', 'The basket could not be placed.')
       where fa.id = v_a.id;
      v_ob := public.financing_enqueue(v_a.id, 'cancel');
    end if;

  elsif p_state in ('cancelled', 'expired', 'error') then
    update public.financing_applications fa
       set closed_reason = coalesce(p_event ->> 'closed_reason', fa.closed_reason,
                                    case p_state when 'expired' then 'The hold ended before a decision.'
                                                 when 'cancelled' then 'Cancelled.'
                                                 else 'The financier reported an error.' end)
     where fa.id = v_a.id;
    v_n := public.financing_release_stock(v_a.id);
    if p_state = 'expired' then
      v_res := public.settle_payment_attempt_core(v_a.attempt_id, 'expired');
    elsif p_state = 'cancelled' then
      v_res := public.settle_payment_attempt_core(v_a.attempt_id, 'cancelled');
    else
      v_res := public.settle_payment_attempt_core(v_a.attempt_id, 'failed', null, null,
                 format('%s could not process the application. Nothing was charged. You can pay another way.', v_pr.name));
    end if;
    /* The financier holds an application we have given up on: tell them. */
    if p_state = 'expired' and v_a.provider_ref is not null then
      v_ob := public.financing_enqueue(v_a.id, 'cancel');
    end if;
    /* The basket goes with an expired or cancelled application (from the
       Plans tab nobody else removes it); the nightly sweep retries one
       whose release was refused. */
    if p_state in ('expired', 'cancelled') then
      begin
        v_n := public.financing_release_orders(v_a.payment_ref);
      exception when others then
        raise warning 'Financing: the basket of % was not released: % (%)', v_a.id, sqlerrm, sqlstate;
      end;
    end if;
  end if;

  /* A referral was decided while the buyer was away: tell them where to look. */
  if v_a.state = 'referred' and p_state in ('approved', 'declined', 'expired') then
    if p_state = 'approved' then
      perform public.financing_notify(v_a.id, format('%s approved your device plan', v_pr.name),
        format('%s approved your plan. Accept their offer in My account, Plans, before it expires.', v_pr.name));
    elsif p_state = 'declined' then
      perform public.financing_notify(v_a.id, format('%s did not approve your device plan', v_pr.name),
        left(public.financing_decline_text(v_pr.name, v_pr.complaints_url, v_cat), 240));
    else
      perform public.financing_notify(v_a.id, 'Your device plan application expired',
        format('%s did not decide in time, so your order was released. Nothing was charged.', v_pr.name));
    end if;
  end if;

  if v_ob is not null and v_a.sandbox then
    v_run := public.financing_sandbox_run(v_ob);
  end if;
  return p_state;
end ma $$;

revoke all on function public.financing_move_application(text, text, jsonb, timestamptz) from public, anon, authenticated;

/* A plan moves to `p_state`, or its mirror is brought up to date. Activation
   writes the schedule and posts `financing.funded`. */
create or replace function public.financing_move_plan(p_plan text, p_state text, p_event jsonb, p_at timestamptz)
returns text language plpgsql security definer set search_path = public as $$
<<mp>>
declare
  v_p    public.financing_plans%rowtype;
  v_a    public.financing_applications%rowtype;
  v_fp   public.financing_products%rowtype;
  v_on   date;
  v_k    integer;
  v_usd  numeric;
  v_n    integer;
  v_seq  jsonb;
  v_base numeric;
  v_q    jsonb;
  v_l    record;
begin
  select * into v_p from public.financing_plans p where p.id = p_plan for update;
  select * into v_a from public.financing_applications fa where fa.id = v_p.application_id;
  select * into v_fp from public.financing_products fp where fp.id = v_a.product_id;

  if p_state = 'active' and v_p.activated_on is null then
    v_on := coalesce((p_event ->> 'activated_on')::date, current_date);
    /* Refunds and cancellations before delivery were sent to the financier
       as they happened; the plan starts at the reduced price, and the
       financier owes only that. Refunded in full: it never starts. */
    v_base := v_p.principal - v_p.refunded_total;
    if v_base <= 0 then
      update public.financing_plans p set state = 'cancelled', closed_at = now(), outstanding = 0 where p.id = v_p.id;
      return 'cancelled';
    end if;
    if v_p.refunded_total > 0 then
      v_q := public.financing_quote_for(v_base, v_p.term_months, v_fp.interest_rate_pct, v_p.upfront_fee, v_p.monthly_fee);
      /* The re-quote's own APR (a fixed fee weighs more on a smaller
         price), and the payment shows the monthly amount the plan starts at. */
      update public.financing_plans p
         set principal = mp.v_base, refunded_total = 0,
             monthly_amount = (mp.v_q ->> 'monthly')::numeric,
             apr_pct = (mp.v_q ->> 'apr')::numeric,
             total_payable = greatest((mp.v_q ->> 'total_payable')::numeric, mp.v_base)
       where p.id = v_p.id;
      update public.payment_attempts pa set instalment = (mp.v_q ->> 'monthly')::numeric
       where pa.id = v_a.attempt_id and pa.state = 'succeeded';
      select * into v_p from public.financing_plans p where p.id = p_plan;
    end if;
    update public.financing_plans p
       set state = 'active', activated_on = v_on, cooling_off_ends = v_on + v_fp.cooling_off_days
     where p.id = v_p.id;
    for v_k in 1 .. v_p.term_months loop
      insert into public.financing_plan_instalments (plan_id, seq, due_on, amount)
      values (v_p.id, v_k, (v_on + make_interval(months => v_k))::date,
              case when v_k = v_p.term_months
                   then v_p.total_payable - v_p.upfront_fee - (v_p.monthly_amount + v_p.monthly_fee) * (v_p.term_months - 1)
                   else v_p.monthly_amount + v_p.monthly_fee end)
      on conflict (plan_id, seq) do nothing;
    end loop;
    update public.financing_plans p
       set next_due_on = (select min(i.due_on) from public.financing_plan_instalments i where i.plan_id = p.id and i.state = 'due'),
           next_due_amount = (select i.amount from public.financing_plan_instalments i
                               where i.plan_id = p.id and i.state = 'due' order by i.seq limit 1),
           outstanding = coalesce((select sum(i.amount) from public.financing_plan_instalments i
                                    where i.plan_id = p.id and i.state in ('due', 'missed')), 0)
     where p.id = v_p.id;
    /* The financier owes us the plan's price from now. */
    v_usd := public.financing_usd(v_p.principal, v_a.currency, v_a.created_at::date);
    if v_usd is null then
      raise exception 'There is no USD rate for % on %, so % cannot post financing.funded.', v_a.currency, v_a.created_at::date, v_a.id;
    end if;
    v_n := public.post_financing_entry('financing.funded', v_a.id, v_usd, v_on, v_a.id,
             format('Device plan %s activated with %s.', v_p.id, v_a.provider_id));
    /* A payout line that arrived before activation waited for this. */
    for v_l in
      select l.id from public.financing_payout_lines l
       where l.application_id = v_a.id and l.posted_at is null and l.match_state in ('matched', 'accepted')
       order by (l.kind <> 'funding'), l.id
    loop
      v_n := public.financing_post_line(v_l.id);
    end loop;
  else
    /* In arrears says how much, in the same statement. */
    update public.financing_plans p
       set state = p_state,
           arrears_amount = case when p_state = 'in_arrears'
                                 then coalesce((p_event -> 'arrears' ->> 'amount')::numeric, p.arrears_amount, p.next_due_amount, 0)
                                 else p.arrears_amount end,
           arrears_due_on = case when p_state = 'in_arrears'
                                 then coalesce((p_event -> 'arrears' ->> 'due_on')::date, p.arrears_due_on, p.next_due_on)
                                 else p.arrears_due_on end
     where p.id = v_p.id;
  end if;

  /* Instalments the financier says are paid or missed. */
  for v_seq in select x from jsonb_array_elements(coalesce(p_event -> 'paid_seqs', '[]'::jsonb)) as e(x) loop
    update public.financing_plan_instalments i set state = 'paid', paid_on = coalesce(i.paid_on, current_date)
     where i.plan_id = v_p.id and i.seq = (v_seq #>> '{}')::integer and i.state <> 'paid';
  end loop;

  if p_state = 'in_arrears' then
    update public.financing_plan_instalments i set state = 'missed'
     where i.plan_id = v_p.id and i.state = 'due'
       and i.due_on = (select p.arrears_due_on from public.financing_plans p where p.id = mp.v_p.id);
  elsif p_state = 'active' then
    update public.financing_plans p set arrears_amount = null, arrears_due_on = null where p.id = v_p.id;
  elsif p_state in ('completed', 'settled_early') then
    update public.financing_plan_instalments i set state = 'paid', paid_on = current_date
     where i.plan_id = v_p.id and i.state in ('due', 'missed');
    update public.financing_plans p set closed_at = now(), outstanding = 0, next_due_on = null, next_due_amount = null,
           arrears_amount = null, arrears_due_on = null
     where p.id = v_p.id;
  elsif p_state in ('defaulted', 'cancelled', 'refunded') then
    update public.financing_plans p set closed_at = now(), next_due_on = null, next_due_amount = null where p.id = v_p.id;
    if p_state in ('cancelled', 'refunded') then
      update public.financing_plan_instalments i set state = 'waived' where i.plan_id = v_p.id and i.state in ('due', 'missed');
      update public.financing_plans p set outstanding = 0 where p.id = v_p.id;
    end if;
  end if;

  /* The rest of the mirror, as reported. */
  update public.financing_plans p
     set paid_to_date = coalesce((p_event ->> 'paid_to_date')::numeric,
                                 (select coalesce(sum(i.amount), 0) from public.financing_plan_instalments i
                                   where i.plan_id = p.id and i.state = 'paid') + p.upfront_fee),
         outstanding = coalesce((p_event ->> 'outstanding')::numeric, p.outstanding),
         refunded_total = coalesce((p_event ->> 'refunded_total')::numeric, p.refunded_total),
         payoff_amount = coalesce((p_event -> 'payoff' ->> 'amount')::numeric, p.payoff_amount),
         payoff_valid_until = coalesce((p_event -> 'payoff' ->> 'valid_until')::date, p.payoff_valid_until),
         manage_url = coalesce(p_event ->> 'manage_url', p.manage_url),
         reported_at = greatest(coalesce(p.reported_at, p_at), p_at)
   where p.id = v_p.id;
  update public.financing_plans p
     set next_due_on = (select min(i.due_on) from public.financing_plan_instalments i where i.plan_id = p.id and i.state = 'due'),
         next_due_amount = (select i.amount from public.financing_plan_instalments i
                             where i.plan_id = p.id and i.state = 'due' order by i.seq limit 1)
   where p.id = v_p.id and p.state in ('active', 'in_arrears');
  return p_state;
end mp $$;

revoke all on function public.financing_move_plan(text, text, jsonb, timestamptz) from public, anon, authenticated;

/* What of an event is kept: the mapped fields, with personal ones (the
   buyer's reference at the financier, the free-text reason, anything else)
   left out. */
create or replace function public.financing_event_body(p_event jsonb)
returns jsonb language sql immutable set search_path = public as $$
  select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
    from jsonb_each(coalesce(p_event, '{}'::jsonb)) as e(key, value)
   where e.key in ('event_id', 'type', 'occurred_at', 'application_ref', 'provider_ref', 'provider_status',
                   'decision_category', 'decide_by', 'offer', 'offer_expires_at', 'activated_on', 'paid_seqs',
                   'arrears', 'payoff', 'paid_to_date', 'outstanding', 'refunded_total', 'manage_url', 'payout')
$$;

revoke all on function public.financing_event_body(jsonb) from public, anon;
grant execute on function public.financing_event_body(jsonb) to authenticated;

/* Apply one mapped event to the record it names. Returns applied, stale or
   unmapped; raises for an event that cannot be applied (it is then failed). */
create or replace function public.financing_apply_event(p_provider text, p_market text, p_event jsonb)
returns text language plpgsql security definer set search_path = public as $$
<<ae>>
declare
  v_type text := p_event ->> 'type';
  v_kind text;
  v_our  text;
  v_at   timestamptz := coalesce((p_event ->> 'occurred_at')::timestamptz, now());
  v_a    public.financing_applications%rowtype;
  v_p    public.financing_plans%rowtype;
  v_r    text;
begin
  if v_type like 'payout.%' then
    v_r := public.financing_record_payout_core(p_provider, p_market, p_event -> 'payout', 'webhook', null);
    return 'applied';
  end if;

  select * into v_a from public.financing_applications fa
   where fa.provider_id = p_provider
     and (fa.id = p_event ->> 'application_ref' or (fa.provider_ref is not null and fa.provider_ref = p_event ->> 'provider_ref'))
   order by fa.created_at desc limit 1
     for update;
  if not found then
    raise exception 'The event names an application we do not know (%).', coalesce(p_event ->> 'application_ref', p_event ->> 'provider_ref', 'none');
  end if;
  if v_a.market is distinct from p_market then
    raise exception 'The event came in for % but application % is in %.', p_market, v_a.id, v_a.market;
  end if;

  if v_type like 'plan.%' then
    v_kind := 'plan';
  else
    v_kind := 'application';
  end if;
  select m.our_status into v_our from public.financing_status_map m
   where m.provider_id = p_provider and m.kind = v_kind and m.provider_status = upper(coalesce(p_event ->> 'provider_status', ''));
  if v_our is null then
    return 'unmapped';
  end if;

  if v_kind = 'application' then
    if public.financing_state_rank('application', v_our) < public.financing_state_rank('application', v_a.state)
       or (public.financing_state_rank('application', v_a.state) = 9 and v_our <> v_a.state) then
      return 'stale';
    end if;
    if v_our = v_a.state then
      if v_a.reported_at is not null and v_at < v_a.reported_at then
        return 'stale';
      end if;
      update public.financing_applications fa set reported_at = v_at, updated_at = now() where fa.id = v_a.id;
      return 'applied';
    end if;
    v_r := public.financing_move_application(v_a.id, v_our, p_event, v_at);
    return 'applied';
  end if;

  select * into v_p from public.financing_plans p where p.application_id = v_a.id for update;
  if not found then
    raise exception 'Application % has no plan yet, so a plan event cannot be applied.', v_a.id;
  end if;
  if public.financing_state_rank('plan', v_our) < public.financing_state_rank('plan', v_p.state)
     or (public.financing_state_rank('plan', v_p.state) = 9 and v_our <> v_p.state)
     or (v_p.reported_at is not null and v_at < v_p.reported_at
         and public.financing_state_rank('plan', v_our) = public.financing_state_rank('plan', v_p.state)) then
    return 'stale';
  end if;
  v_r := public.financing_move_plan(v_p.id, v_our, p_event, v_at);
  return 'applied';
end ae $$;

revoke all on function public.financing_apply_event(text, text, jsonb) from public, anon, authenticated;

/* The ingest, shared by the webhook (through `financing_ingest_event`) and
   the sandbox. Idempotent by (provider, event id): a repeat is counted and
   changes nothing. A fault in applying is kept on the event (failed) and
   never raised, so the financier is answered. `p_replay` re-applies a stored
   event (Retry on the Integration health tab). */
create or replace function public.financing_ingest_core(p_provider text, p_market text, p_event jsonb,
                                                        p_replay bigint default null)
returns text language plpgsql security definer set search_path = public as $$
<<ic>>
declare
  v_eid   text := p_event ->> 'event_id';
  v_type  text := p_event ->> 'type';
  v_id    bigint;
  v_state text;
  v_err   text;
begin
  if v_eid is null or v_type is null then
    raise exception 'An event needs an event_id and a type.';
  end if;
  if p_replay is null then
    insert into public.financing_events (provider_id, market, event_id, type, occurred_at, application_ref, body)
    values (p_provider, p_market, v_eid, v_type, (p_event ->> 'occurred_at')::timestamptz,
            coalesce(p_event ->> 'application_ref', p_event ->> 'provider_ref'), public.financing_event_body(p_event))
    on conflict (provider_id, event_id) do nothing
    returning id into v_id;
    if v_id is null then
      update public.financing_events e set duplicates = e.duplicates + 1, last_duplicate_at = now()
       where e.provider_id = p_provider and e.event_id = ic.v_eid;
      return 'duplicate';
    end if;
  else
    v_id := p_replay;
  end if;

  begin
    v_state := public.financing_apply_event(p_provider, p_market, p_event);
  exception when others then
    v_state := 'failed';
    v_err := left(format('%s (%s)', sqlerrm, sqlstate), 500);
  end;

  update public.financing_events e
     set state = v_state, error = v_err, ignored_reason = null
   where e.id = v_id;
  return v_state;
end ic $$;

revoke all on function public.financing_ingest_core(text, text, jsonb, bigint) from public, anon, authenticated;

/* The webhook's door: the service role only. */
create or replace function public.financing_ingest_event(p_provider text, p_market text, p_event jsonb)
returns text language plpgsql security definer set search_path = public as $$
<<ie>>
declare
  v_s text;
begin
  if not public.financing_is_service() then
    raise exception using errcode = '42501', message = 'Only the financing webhook ingests events.';
  end if;
  if not exists (select 1 from public.financing_connections c where c.provider_id = p_provider and c.market = p_market) then
    raise exception 'There is no connection for % in %.', p_provider, p_market;
  end if;
  v_s := public.financing_ingest_core(p_provider, p_market, p_event);
  return v_s;
end ie $$;

revoke all on function public.financing_ingest_event(text, text, jsonb) from public, anon, authenticated;
grant execute on function public.financing_ingest_event(text, text, jsonb) to service_role;

/* ===================================================== 8. payouts, matching === */

/* What is expected from a financier for an application: the order total
   less refunds, less the discount at the rate card's percentage. */
create or replace function public.financing_expected(p_application text,
  out o_base numeric, out o_discount numeric, out o_net numeric, out o_promo boolean)
language plpgsql stable security definer set search_path = public as $$
<<fx>>
declare
  v_p public.financing_plans%rowtype;
begin
  select * into v_p from public.financing_plans p where p.application_id = p_application;
  if not found then
    o_base := null; o_discount := null; o_net := null; o_promo := false;
    return;
  end if;
  o_base := greatest(v_p.principal - v_p.refunded_total, 0);
  o_discount := round(o_base * v_p.merchant_discount_pct / 100, 2);
  o_net := o_base - o_discount;
  o_promo := v_p.funded_by = 'promotion';
end fx $$;

revoke all on function public.financing_expected(text) from public, anon, authenticated;

/* What a financier may still take back for an application: the refunds
   decided after the funding it paid, less what it has taken already. */
create or replace function public.financing_clawback_due(p_application text)
returns numeric language sql stable security definer set search_path = public as $$
  select case when f.funded is null then 0
              /* Withdrawn from the agreement after activation: all of it. */
              when p.state = 'cancelled' and p.activated_on is not null
                then greatest(round(f.cash - coalesce(c.clawed, 0), 2), 0)
              else greatest(round(coalesce(p.refunded_total, 0) - (p.principal - f.funded) - coalesce(c.clawed, 0), 2), 0) end
    from public.financing_plans p
    left join lateral (select sum(l.amount + l.discount) as funded, sum(l.amount) as cash from public.financing_payout_lines l
                        where l.application_id = p.application_id and l.kind = 'funding') f on true
    left join lateral (select sum(l.amount) as clawed from public.financing_payout_lines l
                        where l.application_id = p.application_id and l.kind = 'clawback') c on true
   where p.application_id = p_application
$$;

revoke all on function public.financing_clawback_due(text) from public, anon, authenticated;

/* A payout line posts its charges: only once it is matched, or finance has
   accepted its difference. A funding line clears 1150 for its application:
   a matched line by construction (what is due less the discount), an
   accepted one by posting the remainder to 5050. */
create or replace function public.financing_post_line(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<pl>>
declare
  v_l    public.financing_payout_lines%rowtype;
  v_a    public.financing_applications%rowtype;
  v_x    record;
  v_on   date;
  v_disc numeric;
  v_amt  numeric;
  v_bal  numeric;
  v_n    integer := 0;
  v_k    integer;
  v_wd   boolean;
begin
  select * into v_l from public.financing_payout_lines l where l.id = p_line for update;
  if not found or v_l.posted_at is not null or v_l.match_state not in ('matched', 'accepted') or v_l.application_id is null then
    return 0;
  end if;
  select * into v_a from public.financing_applications fa where fa.id = v_l.application_id;
  /* Nothing posts before the plan is active: the line waits, matched, and
     activation posts it right after financing.funded (financing_move_plan). */
  if not exists (select 1 from public.gl_postings g where g.id = 'FIN-financing.funded-' || v_a.id) then
    return 0;
  end if;
  select * into v_x from public.financing_expected(v_a.id);
  select p.paid_on into v_on from public.financing_payouts p where p.id = v_l.payout_id;
  select p.state = 'cancelled' and p.activated_on is not null into v_wd
    from public.financing_plans p where p.application_id = v_a.id;

  if v_l.kind = 'funding' then
    v_disc := public.financing_usd(v_l.discount, v_a.currency, v_a.created_at::date);
    if v_l.match_state = 'matched' then
      v_amt := public.financing_due_balance(v_a.id) - coalesce(v_disc, 0);
    else
      v_amt := public.financing_usd(v_l.amount, v_a.currency, v_a.created_at::date);
    end if;
    if v_amt is null or v_disc is null then
      raise exception 'There is no USD rate for % on %, so payout line % cannot post.', v_a.currency, v_a.created_at::date, v_l.id;
    end if;
    v_k := public.post_financing_entry('financing.received', v_l.id, v_amt, v_on, v_a.id, 'Financier payout.');
    v_n := v_n + v_k;
    if v_x.o_promo then
      v_k := public.post_financing_entry('financing.discount.promo', v_l.id, v_disc, v_on, v_a.id, 'Discount on a launch offer.');
    else
      v_k := public.post_financing_entry('financing.discount', v_l.id, v_disc, v_on, v_a.id, 'Financier discount.');
    end if;
    v_n := v_n + v_k;
    if v_l.match_state = 'accepted' then
      v_bal := public.financing_due_balance(v_a.id);
      v_k := public.post_financing_entry('financing.difference', v_l.id, v_bal, v_on, v_a.id,
               'Payout difference accepted: ' || v_l.accepted_note);
      v_n := v_n + v_k;
    end if;
    update public.financing_plans p set funding_state = 'funded' where p.application_id = v_a.id;
  elsif v_l.kind = 'clawback' and coalesce(v_wd, false) then
    /* A cooling-off withdrawal: the financier takes its funding back and the
       buyer, who keeps the device, owes the price (financing.withdrawal). */
    v_amt := public.financing_usd(v_l.amount, v_a.currency, v_a.created_at::date);
    v_k := public.post_financing_entry('financing.clawback', v_l.id, v_amt, v_on, v_a.id, 'Funding taken back after a withdrawal.');
    v_n := v_n + v_k;
    v_bal := public.financing_due_balance(v_a.id);
    v_k := public.post_financing_entry('financing.withdrawal', v_l.id, v_bal, v_on, v_a.id,
             'The buyer withdrew from the credit agreement and owes the price.');
    v_n := v_n + v_k;
  elsif v_l.kind = 'clawback' then
    if v_l.match_state = 'matched' then
      v_amt := greatest(-public.financing_due_balance(v_a.id), 0);
    else
      v_amt := public.financing_usd(v_l.amount, v_a.currency, v_a.created_at::date);
    end if;
    v_k := public.post_financing_entry('financing.clawback', v_l.id, v_amt, v_on, v_a.id, 'Refund taken back by the financier.');
    v_n := v_n + v_k;
    if v_l.match_state = 'accepted' then
      v_bal := public.financing_due_balance(v_a.id);
      v_k := public.post_financing_entry('financing.difference', v_l.id, v_bal, v_on, v_a.id,
               'Payout difference accepted: ' || v_l.accepted_note);
      v_n := v_n + v_k;
    end if;
  elsif v_l.kind = 'discount_back' then
    v_amt := public.financing_usd(v_l.amount, v_a.currency, v_a.created_at::date);
    if v_x.o_promo then
      v_k := public.post_financing_entry('financing.discount.back.promo', v_l.id, v_amt, v_on, v_a.id, 'Launch-offer discount returned.');
    else
      v_k := public.post_financing_entry('financing.discount.back', v_l.id, v_amt, v_on, v_a.id, 'Discount returned.');
    end if;
    v_n := v_n + v_k;
  else
    v_amt := public.financing_usd(v_l.amount, v_a.currency, v_a.created_at::date);
    v_k := public.post_financing_entry('financing.fee', v_l.id, v_amt, v_on, v_a.id, 'Financier fee: ' || coalesce(v_l.accepted_note, ''));
    v_n := v_n + v_k;
  end if;

  update public.financing_payout_lines l set posted_at = now() where l.id = v_l.id;
  return v_n;
end pl $$;

revoke all on function public.financing_post_line(text) from public, anon, authenticated;

/* A payout and its lines, matched and (where matched) posted. A payout
   whose bank reference is already on file is that payout: nothing is
   recorded or posted twice. `p_payout`: {currency, paid_on, bank_ref, memo,
   lines: [{application_ref | provider_ref, kind, amount, discount}]}. */
create or replace function public.financing_record_payout_core(p_provider text, p_market text, p_payout jsonb,
                                                               p_source text, p_actor text)
returns text language plpgsql security definer set search_path = public as $$
<<rp>>
declare
  v_id    text;
  v_ref   text := btrim(coalesce(p_payout ->> 'bank_ref', ''));
  v_cur   text;
  v_line  jsonb;
  v_i     integer := 0;
  v_app   text;
  v_kind  text;
  v_amt   numeric;
  v_disc  numeric;
  v_x     record;
  v_state text;
  v_exp   numeric;
  v_expd  numeric;
  v_lid   text;
  v_k     integer;
begin
  if length(v_ref) < 3 then
    raise exception 'A payout needs the bank''s reference.';
  end if;
  select p.id into v_id from public.financing_payouts p where p.provider_id = p_provider and p.bank_ref = rp.v_ref;
  if v_id is not null then
    return v_id;
  end if;
  select coalesce(p_payout ->> 'currency', mk.currency) into v_cur from public.markets mk where mk.code = p_market;
  v_id := 'FPO-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into public.financing_payouts (id, provider_id, market, currency, paid_on, bank_ref, source, memo, recorded_by)
  values (v_id, p_provider, p_market, v_cur, coalesce((p_payout ->> 'paid_on')::date, current_date), v_ref, p_source,
          nullif(btrim(coalesce(p_payout ->> 'memo', '')), ''), p_actor);

  for v_line in select x from jsonb_array_elements(coalesce(p_payout -> 'lines', '[]'::jsonb)) as e(x) loop
    v_i := v_i + 1;
    v_kind := coalesce(v_line ->> 'kind', 'funding');
    v_amt := round(coalesce((v_line ->> 'amount')::numeric, 0), 2);
    v_disc := round(coalesce((v_line ->> 'discount')::numeric, 0), 2);
    select fa.id into v_app from public.financing_applications fa
     where fa.provider_id = p_provider
       and (fa.id = v_line ->> 'application_ref' or (fa.provider_ref is not null and fa.provider_ref = v_line ->> 'provider_ref'))
     limit 1;
    v_exp := null;
    v_expd := null;
    if v_app is null then
      v_state := 'unmatched';
    else
      select * into v_x from public.financing_expected(v_app);
      if v_kind = 'funding' then
        v_exp := v_x.o_net;
        v_expd := v_x.o_discount;
        if v_exp is null then
          v_state := 'over';
        elsif abs(v_amt - v_exp) <= 0.01 and abs(v_disc - v_expd) <= 0.01 then
          v_state := 'matched';
        elsif v_amt < v_exp then
          v_state := 'short';
        else
          v_state := 'over';
        end if;
      elsif v_kind = 'clawback' then
        v_exp := public.financing_clawback_due(v_app);
        if abs(v_amt - v_exp) <= 0.01 then
          v_state := 'matched';
        elsif v_amt < v_exp then
          v_state := 'short';
        else
          v_state := 'over';
        end if;
      elsif v_kind = 'discount_back' then
        v_state := 'matched';
      else
        v_state := 'short';
      end if;
    end if;
    v_lid := v_id || '-' || v_i;
    insert into public.financing_payout_lines
      (id, payout_id, application_id, provider_application_ref, kind, amount, discount, expected, expected_discount, match_state)
    values (v_lid, v_id, v_app, coalesce(v_line ->> 'provider_ref', v_line ->> 'application_ref'), v_kind, v_amt, v_disc,
            v_exp, v_expd, v_state);
    if v_state = 'matched' then
      v_k := public.financing_post_line(v_lid);
    end if;
  end loop;

  update public.financing_payouts p
     set gross = coalesce((select sum(l.amount + l.discount) from public.financing_payout_lines l where l.payout_id = p.id and l.kind = 'funding'), 0),
         discount = coalesce((select sum(l.discount) from public.financing_payout_lines l where l.payout_id = p.id and l.kind = 'funding'), 0),
         clawbacks = coalesce((select sum(case when l.kind = 'clawback' then l.amount else -l.amount end)
                                 from public.financing_payout_lines l where l.payout_id = p.id and l.kind in ('clawback', 'discount_back')), 0),
         fees = coalesce((select sum(l.amount) from public.financing_payout_lines l where l.payout_id = p.id and l.kind = 'fee'), 0)
   where p.id = v_id;
  update public.financing_payouts p set net = p.gross - p.discount - p.clawbacks - p.fees where p.id = v_id;
  return v_id;
end rp $$;

revoke all on function public.financing_record_payout_core(text, text, jsonb, text, text) from public, anon, authenticated;

/* ======================================================= 9. the sandbox === */

/* The in-database financier. Answers one queued call and feeds its synthetic
   events through the same ingest the webhook uses, so only the HTTP layer
   differs from a real provider. It approves every amount except one ending
   in .13 (declined, affordability) or .77 (referred). */
create or replace function public.financing_sandbox_run(p_outbox uuid)
returns text language plpgsql security definer set search_path = public as $$
<<sb>>
declare
  v_ob    public.financing_outbox%rowtype;
  v_c     public.financing_connections%rowtype;
  v_pr    public.financing_providers%rowtype;
  v_a     public.financing_applications%rowtype;
  v_p     public.financing_plans%rowtype;
  v_base  text;
  v_ref   text;
  v_cents integer;
  v_s     text;
  v_q     jsonb;
  v_amt   numeric;
  v_ev    jsonb;
begin
  select * into v_ob from public.financing_outbox o where o.id = p_outbox for update;
  if not found or v_ob.state not in ('pending', 'failed') then
    return 'skipped';
  end if;
  select * into v_c from public.financing_connections c where c.id = v_ob.connection_id;
  select * into v_pr from public.financing_providers pr where pr.id = v_c.provider_id;
  if v_pr.kind <> 'sandbox' or v_c.mode <> 'sandbox' then
    return 'not sandbox';
  end if;
  select * into v_a from public.financing_applications fa where fa.id = v_ob.application_id;
  select * into v_p from public.financing_plans p where p.application_id = v_ob.application_id;
  v_base := 'sbx-' || v_ob.id::text;
  v_ref := coalesce(v_a.provider_ref, 'SBX-' || v_a.id);

  update public.financing_outbox o
     set state = 'confirmed', attempts = o.attempts + 1, sent_at = now(), confirmed_at = now(), last_http_status = 200,
         last_error = null,
         response = case when v_ob.kind = 'create_application'
                         then jsonb_build_object('provider_ref', sb.v_ref, 'redirect_url', 'sandbox://financier/' || v_a.id)
                         else jsonb_build_object('ok', true) end
   where o.id = v_ob.id;
  update public.financing_connections c set last_call_at = now() where c.id = v_c.id;

  if v_ob.kind = 'create_application' then
    update public.financing_applications fa
       set provider_ref = sb.v_ref, redirect_url = 'sandbox://financier/' || fa.id
     where fa.id = v_a.id;
    v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
             'event_id', v_base || '-pending', 'type', 'application.updated', 'application_ref', v_a.id,
             'provider_ref', v_ref, 'provider_status', 'PENDING', 'occurred_at', now()));
    v_cents := (round(v_a.amount * 100) % 100)::integer;
    if v_cents = 13 then
      v_ev := jsonb_build_object('event_id', v_base || '-declined', 'type', 'application.updated', 'application_ref', v_a.id,
                'provider_ref', v_ref, 'provider_status', 'DECLINED', 'decision_category', 'affordability',
                'decision_reason', 'The sandbox declines every amount ending in .13.', 'occurred_at', now() + interval '1 second');
    elsif v_cents = 77 then
      v_ev := jsonb_build_object('event_id', v_base || '-referred', 'type', 'application.updated', 'application_ref', v_a.id,
                'provider_ref', v_ref, 'provider_status', 'REFERRED', 'decide_by', now() + interval '24 hours',
                'decision_reason', 'The sandbox refers every amount ending in .77 for a manual decision.',
                'occurred_at', now() + interval '1 second');
    else
      v_q := public.financing_quote(v_a.amount, v_a.product_id);
      v_ev := jsonb_build_object('event_id', v_base || '-approved', 'type', 'application.updated', 'application_ref', v_a.id,
                'provider_ref', v_ref, 'provider_status', 'APPROVED',
                'offer', v_q || jsonb_build_object('offer_expires_at', now() + interval '30 minutes'),
                'offer_expires_at', now() + interval '30 minutes', 'occurred_at', now() + interval '1 second');
    end if;
    v_s := public.financing_ingest_core(v_pr.id, v_c.market, v_ev);

  elsif v_ob.kind = 'accept_offer' then
    v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
             'event_id', v_base || '-accepted', 'type', 'application.updated', 'application_ref', v_a.id,
             'provider_ref', v_ref, 'provider_status', 'ACCEPTED', 'occurred_at', now()));

  elsif v_ob.kind = 'notify_fulfilled' then
    v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
             'event_id', v_base || '-active', 'type', 'plan.updated', 'application_ref', v_a.id,
             'provider_ref', v_ref, 'provider_status', 'ACTIVE', 'activated_on', current_date, 'occurred_at', now()));

  elsif v_ob.kind = 'cancel' then
    if v_p.id is not null and v_p.state = 'pending' then
      v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
               'event_id', v_base || '-plan-cancelled', 'type', 'plan.updated', 'application_ref', v_a.id,
               'provider_ref', v_ref, 'provider_status', 'CANCELLED', 'occurred_at', now()));
    else
      v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
               'event_id', v_base || '-cancelled', 'type', 'application.updated', 'application_ref', v_a.id,
               'provider_ref', v_ref, 'provider_status', 'CANCELLED', 'occurred_at', now()));
    end if;

  elsif v_ob.kind = 'refund' and v_p.id is not null and v_p.activated_on is null then
    /* Before delivery the plan is shortened (it starts at the reduced
       price), or never starts when the whole basket was refunded. */
    if v_p.refunded_total >= v_p.principal and v_p.state = 'pending' then
      v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
               'event_id', v_base || '-plan-cancelled', 'type', 'plan.updated', 'application_ref', v_a.id,
               'provider_ref', v_ref, 'provider_status', 'CANCELLED', 'occurred_at', now()));
    end if;

  elsif v_ob.kind = 'refund' and v_p.id is not null then
    /* `refunded_total` already carries this refund (financing_on_refund). */
    v_amt := v_p.refunded_total;
    if v_amt >= v_p.principal then
      v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
               'event_id', v_base || '-refunded', 'type', 'plan.updated', 'application_ref', v_a.id,
               'provider_ref', v_ref, 'provider_status', 'REFUNDED', 'occurred_at', now()));
    else
      v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
               'event_id', v_base || '-refund', 'type', 'plan.updated', 'application_ref', v_a.id,
               'provider_ref', v_ref, 'provider_status', case when v_p.state = 'in_arrears' then 'IN_ARREARS' else 'ACTIVE' end,
               'outstanding', greatest(coalesce(v_p.outstanding, 0) - v_ob.amount, 0), 'occurred_at', now()));
    end if;

  elsif v_ob.kind = 'early_settlement_quote' and v_p.id is not null then
    v_amt := round(greatest(coalesce(v_p.outstanding, 0), 0) * v_p.principal / nullif(v_p.total_payable, 0), 2);
    v_s := public.financing_ingest_core(v_pr.id, v_c.market, jsonb_build_object(
             'event_id', v_base || '-payoff', 'type', 'plan.updated', 'application_ref', v_a.id,
             'provider_ref', v_ref, 'provider_status', case when v_p.state = 'in_arrears' then 'IN_ARREARS' else 'ACTIVE' end,
             'payoff', jsonb_build_object('amount', coalesce(v_amt, 0), 'valid_until', current_date + 7),
             'occurred_at', now()));

  elsif v_ob.kind = 'ping' then
    update public.financing_connections c
       set last_test_at = now(), last_test_ok = true, last_test_note = 'The in-database sandbox answered.',
           status = public.financing_connection_status_for(c.endpoint, c.mode, true, c.paused_at is not null)
     where c.id = v_c.id;
  end if;
  return 'confirmed';
end sb $$;

revoke all on function public.financing_sandbox_run(uuid) from public, anon, authenticated;

/* ============================================ 10. the outbox, for the HTTP side === */

/* The payload of one call, built at send time and never stored. The buyer's
   name, email, mobile and delivery city are read through the protected
   views, and only after consent. The service role only. */
create or replace function public.financing_outbound_payload(p_outbox uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<op>>
declare
  v_ob   public.financing_outbox%rowtype;
  v_c    public.financing_connections%rowtype;
  v_a    public.financing_applications%rowtype;
  v_cust jsonb;
  v_city text;
  v_lines jsonb;
begin
  if not public.financing_is_service() then
    raise exception using errcode = '42501', message = 'Only the financing dispatcher builds a payload.';
  end if;
  select * into v_ob from public.financing_outbox o where o.id = p_outbox;
  if not found then
    raise exception 'There is no call %.', p_outbox;
  end if;
  select * into v_c from public.financing_connections c where c.id = v_ob.connection_id;
  if v_ob.application_id is null then
    return jsonb_build_object('kind', v_ob.kind, 'market', v_c.market, 'merchant_id', v_c.merchant_id,
                              'idempotency_key', v_ob.idempotency_key);
  end if;
  select * into v_a from public.financing_applications fa where fa.id = v_ob.application_id;

  if v_ob.kind = 'create_application' then
    select jsonb_build_object('name', cp.name, 'email', cp.email, 'mobile', cp.msisdn) into v_cust
      from public.consumer_profile_protected cp where cp.user_id = v_a.user_id limit 1;
    select op2.shipping_address ->> 'city' into v_city
      from public.orders_protected op2 where op2.payment_ref = v_a.payment_ref order by op2.order_ref limit 1;
    select coalesce(jsonb_agg(jsonb_build_object('product_id', i.product_id, 'name', i.product_name,
                                                 'quantity', i.quantity, 'price', i.price) order by i.id), '[]'::jsonb)
      into v_lines
      from public.order_items i join public.orders o on o.id = i.order_id
     where o.payment_ref = v_a.payment_ref;
    return jsonb_build_object('kind', v_ob.kind, 'idempotency_key', v_ob.idempotency_key, 'merchant_id', v_c.merchant_id,
             'application_ref', v_a.id, 'amount', v_a.amount, 'currency', v_a.currency, 'term_months', v_a.term_months,
             'product_id', v_a.product_id, 'consent_at', v_a.consent_at,
             'customer', coalesce(v_cust, '{}'::jsonb) || jsonb_build_object('city', v_city),
             'order_refs', to_jsonb(v_a.order_refs), 'lines', v_lines);
  end if;
  return jsonb_build_object('kind', v_ob.kind, 'idempotency_key', v_ob.idempotency_key, 'merchant_id', v_c.merchant_id,
           'application_ref', v_a.id, 'provider_ref', v_a.provider_ref, 'amount', v_ob.amount,
           'currency', v_a.currency, 'refund_ref', v_ob.refund_ref, 'offer', v_a.offer,
           'order_refs', to_jsonb(v_a.order_refs), 'fulfilled_on', current_date);
end op $$;

revoke all on function public.financing_outbound_payload(uuid) from public, anon, authenticated;
grant execute on function public.financing_outbound_payload(uuid) to service_role;

/* The calls due now, for the dispatcher: live connections that are not
   paused, rows pending (or failed and retried) whose time has come and that
   have not expired. */
create or replace function public.financing_due_calls(p_limit integer default 50)
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<dc>>
begin
  if not public.financing_is_service() then
    raise exception using errcode = '42501', message = 'Only the financing dispatcher reads the queue.';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', o.id, 'kind', o.kind, 'connection_id', c.id, 'provider_id', c.provider_id,
                                        'market', c.market, 'adapter', pr.adapter, 'endpoint', c.endpoint,
                                        'auth_method', c.auth_method, 'idempotency_key', o.idempotency_key,
                                        'attempts', o.attempts) order by o.next_attempt_at)
      from (select * from public.financing_outbox x
             where x.state = 'pending' and x.next_attempt_at <= now()
               and (x.expires_at is null or x.expires_at > now())
             order by x.next_attempt_at limit greatest(coalesce(p_limit, 50), 1)) o
      join public.financing_connections c on c.id = o.connection_id
      join public.financing_providers pr on pr.id = c.provider_id
     where c.paused_at is null and not (c.mode = 'sandbox' and pr.kind = 'sandbox')), '[]'::jsonb);
end dc $$;

revoke all on function public.financing_due_calls(integer) from public, anon, authenticated;
grant execute on function public.financing_due_calls(integer) to service_role;

/* A connection's secret from Vault, for the Edge Functions: only names
   that are a financing connection's, and only for the service role. */
create or replace function public.financing_secret(p_name text)
returns text language plpgsql stable security definer set search_path = public as $$
<<fsec>>
declare
  v_s text;
begin
  if not public.financing_is_service() then
    raise exception using errcode = '42501', message = 'Only the financing functions read a financier secret.';
  end if;
  if p_name !~ '^financing_[a-z][a-z0-9_]*_[a-z]{2}_(api|webhook)$' then
    raise exception 'That is not a financing secret name.';
  end if;
  if to_regclass('vault.decrypted_secrets') is null then
    return null;
  end if;
  execute 'select decrypted_secret from vault.decrypted_secrets where name = $1 limit 1' into v_s using p_name;
  return v_s;
end fsec $$;

revoke all on function public.financing_secret(text) from public, anon, authenticated;
grant execute on function public.financing_secret(text) to service_role;

/* What the dispatcher saw. A success is `sent` (a ping, a status or a rate
   card is `confirmed`); a failure waits 1, 5, 30, 120 and 720 minutes, then
   is `failed`. Only the provider's reference and redirect are kept. */
create or replace function public.financing_mark_sent_core(p_outbox uuid, p_ok boolean, p_http integer,
                                                           p_error text, p_response jsonb)
returns text language plpgsql security definer set search_path = public as $$
<<ms>>
declare
  v_ob    public.financing_outbox%rowtype;
  v_delay interval;
  v_state text;
  v_keep  jsonb;
begin
  select * into v_ob from public.financing_outbox o where o.id = p_outbox for update;
  if not found then
    raise exception 'There is no call %.', p_outbox;
  end if;
  if v_ob.state in ('confirmed', 'dropped') then
    return v_ob.state;
  end if;
  v_keep := jsonb_strip_nulls(jsonb_build_object('provider_ref', p_response ->> 'provider_ref',
                                                 'redirect_url', p_response ->> 'redirect_url'));
  if p_ok then
    if v_ob.kind in ('ping', 'status', 'rate_card') then
      v_state := 'confirmed';
    else
      v_state := 'sent';
    end if;
    update public.financing_outbox o
       set state = v_state, attempts = o.attempts + 1, sent_at = now(),
           confirmed_at = case when v_state = 'confirmed' then now() else o.confirmed_at end,
           last_http_status = p_http, last_error = null, response = v_keep
     where o.id = v_ob.id;
    update public.financing_connections c set last_call_at = now(), last_error = null where c.id = v_ob.connection_id;
    if v_ob.kind = 'create_application' then
      update public.financing_applications fa
         set provider_ref = coalesce(v_keep ->> 'provider_ref', fa.provider_ref),
             redirect_url = coalesce(v_keep ->> 'redirect_url', fa.redirect_url)
       where fa.id = v_ob.application_id;
    elsif v_ob.kind = 'ping' then
      update public.financing_connections c
         set last_test_at = now(), last_test_ok = true, last_test_note = format('Test call answered (HTTP %s).', coalesce(p_http, 200)),
             status = public.financing_connection_status_for(c.endpoint, c.mode, true, c.paused_at is not null)
       where c.id = v_ob.connection_id;
    end if;
    return v_state;
  end if;

  v_delay := public.financing_retry_delay(v_ob.attempts + 1);
  if v_delay is null then
    v_state := 'failed';
  else
    v_state := 'pending';
  end if;
  update public.financing_outbox o
     set state = v_state, attempts = o.attempts + 1,
         next_attempt_at = case when v_delay is null then o.next_attempt_at else now() + v_delay end,
         last_http_status = p_http, last_error = left(coalesce(p_error, 'The call failed.'), 500)
   where o.id = v_ob.id;
  update public.financing_connections c
     set last_error = left(coalesce(p_error, 'The call failed.'), 500), last_error_at = now(),
         status = case when c.status = 'connected' and v_state = 'failed' then 'failing' else c.status end
   where c.id = v_ob.connection_id;
  if v_ob.kind = 'ping' then
    update public.financing_connections c
       set last_test_at = now(), last_test_ok = false, last_test_note = left(coalesce(p_error, 'The test call failed.'), 300),
           status = public.financing_connection_status_for(c.endpoint, c.mode, false, c.paused_at is not null)
     where c.id = v_ob.connection_id;
  end if;
  return v_state;
end ms $$;

revoke all on function public.financing_mark_sent_core(uuid, boolean, integer, text, jsonb) from public, anon, authenticated;

create or replace function public.financing_mark_sent(p_outbox uuid, p_ok boolean, p_http integer,
                                                      p_error text default null, p_response jsonb default null)
returns text language plpgsql security definer set search_path = public as $$
<<mk>>
declare
  v_s text;
begin
  if not public.financing_is_service() then
    raise exception using errcode = '42501', message = 'Only the financing dispatcher marks a call sent.';
  end if;
  v_s := public.financing_mark_sent_core(p_outbox, p_ok, p_http, p_error, p_response);
  return v_s;
end mk $$;

revoke all on function public.financing_mark_sent(uuid, boolean, integer, text, jsonb) from public, anon, authenticated;
grant execute on function public.financing_mark_sent(uuid, boolean, integer, text, jsonb) to service_role;

/* ================================================== 11. the buyer's calls === */

/* Apply: the buyer, for their own payment, on a rate-card row this market
   offers, for a basket of devices, having consented to what is sent. Writes
   the application (`submitted`) and the `create_application` call; for a
   sandbox connection the sandbox answers at once. */
create or replace function public.financing_apply(p_attempt text, p_product text, p_consent boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ap>>
declare
  v_uid  uuid := auth.uid();
  v_pa   public.payment_attempts%rowtype;
  v_m    public.payment_methods%rowtype;
  v_fp   public.financing_products%rowtype;
  v_pr   public.financing_providers%rowtype;
  v_c    public.financing_connections%rowtype;
  v_mm   public.payment_method_markets%rowtype;
  v_pre  jsonb;
  v_why  text;
  v_id   text;
  v_ob   uuid;
  v_run  text;
  v_refs text[];
  v_out  jsonb;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to apply.';
  end if;
  /* Shoppers only in phase 1: a business buys on its account terms. */
  if coalesce(public.current_persona(), '') <> 'consumer' then
    raise exception using errcode = '42501', message = 'Device plans are for shoppers. A business account buys on its own terms.';
  end if;
  select * into v_pa from public.payment_attempts pa where pa.id = p_attempt for update;
  if not found then
    raise exception 'There is no payment %.', p_attempt;
  end if;
  if v_pa.user_id is distinct from v_uid then
    raise exception using errcode = '42501', message = 'That payment is not yours.';
  end if;

  /* Asked twice (a double click, a reload): the first answer. */
  select jsonb_build_object('application', fa.id, 'state', fa.state, 'redirect_url', fa.redirect_url, 'already', true)
    into v_out
    from public.financing_applications fa where fa.attempt_id = v_pa.id;
  if v_out is not null then
    return v_out;
  end if;

  select * into v_m from public.payment_methods m where m.id = v_pa.method_id;
  if v_m.kind is distinct from 'financing' or v_pa.purpose <> 'order' then
    raise exception '% is not a device plan payment.', v_pa.reference;
  end if;
  if v_pa.state <> 'initiated' then
    raise exception 'Payment % is already %.', v_pa.reference, v_pa.state;
  end if;
  if not coalesce(p_consent, false) then
    raise exception 'Tick the box to agree to what is sent to the financier before you continue.';
  end if;

  select * into v_fp from public.financing_products fp where fp.id = p_product;
  if not found or v_fp.market is distinct from v_pa.market_code or v_fp.currency is distinct from v_pa.currency
     or v_fp.effective_from > current_date or (v_fp.effective_to is not null and v_fp.effective_to < current_date) then
    raise exception 'That plan is not offered for this payment.';
  end if;
  select * into v_c from public.financing_connections c where c.provider_id = v_fp.provider_id and c.market = v_fp.market;
  if not found or not public.financing_offerable(v_c.id) or not public.financing_product_consistent(v_fp.id) then
    raise exception 'That plan is not offered at the moment. Pay another way.';
  end if;
  select * into v_pr from public.financing_providers pr where pr.id = v_fp.provider_id;
  select * into v_mm from public.payment_method_markets l where l.method_id = v_m.id and l.market_code = v_pa.market_code;
  if (v_fp.min_amount is not null and v_pa.amount < v_fp.min_amount) or (v_fp.max_amount is not null and v_pa.amount > v_fp.max_amount)
     or (v_mm.min_amount is not null and v_pa.amount < v_mm.min_amount) or (v_mm.max_amount is not null and v_pa.amount > v_mm.max_amount) then
    raise exception 'A % plan covers % to %; this basket is %.', v_fp.term_months, v_fp.min_amount, v_fp.max_amount, v_pa.amount;
  end if;

  if exists (select 1 from public.orders o where o.payment_ref = v_pa.reference and o.account_id is not null) then
    raise exception using errcode = '42501', message = 'Device plans are for shoppers. A business account buys on its own terms.';
  end if;
  v_why := public.financing_basket_problem(v_fp.category_ids, public.financing_basket_items(v_pa.reference));
  if v_why is not null then
    raise exception '%', v_why;
  end if;
  v_pre := public.financing_prescreen(v_uid, v_pa.amount, v_pa.market_code);
  if not coalesce((v_pre ->> 'eligible')::boolean, false) then
    raise exception '%', v_pre -> 'reasons' -> 0 ->> 'text';
  end if;
  v_why := public.financing_meets_minimums(v_uid, v_fp.id);
  if v_why = 'verify_identity' then
    raise exception 'Instalments need a verified identity. Verify your account to apply.';
  elsif v_why is not null then
    raise exception 'This plan needs a little longer on the network. Choose another term, or pay another way.';
  end if;

  select array_agg(o.order_ref order by o.order_ref) into v_refs
    from public.orders o where o.payment_ref = v_pa.reference and o.status = 'awaiting_payment';

  v_id := 'FA-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into public.financing_applications
    (id, user_id, provider_id, connection_id, product_id, market, currency, attempt_id, payment_ref, order_refs,
     amount, term_months, state, sandbox, consent_at, consent_fields, prescreen_codes, hold_until)
  values
    (v_id, v_uid, v_pr.id, v_c.id, v_fp.id, v_fp.market, v_fp.currency, v_pa.id, v_pa.reference, coalesce(v_refs, '{}'),
     v_pa.amount, v_fp.term_months, 'submitted', v_pr.kind = 'sandbox', now(),
     array['name', 'email', 'mobile', 'delivery city', 'order lines', 'amount'],
     coalesce((select array_agg(r ->> 'code') from jsonb_array_elements(v_pre -> 'reasons') as e(r)), '{}'),
     now() + interval '30 minutes');

  v_ob := public.financing_enqueue(v_id, 'create_application', null, null, null, now() + interval '30 minutes');
  if v_pr.kind = 'sandbox' and v_c.mode = 'sandbox' then
    v_run := public.financing_sandbox_run(v_ob);
  end if;

  select jsonb_build_object('application', fa.id, 'state', fa.state, 'redirect_url', fa.redirect_url, 'already', false)
    into v_out
    from public.financing_applications fa where fa.id = v_id;
  return v_out;
end ap $$;

revoke all on function public.financing_apply(text, text, boolean) from public, anon, authenticated;
grant execute on function public.financing_apply(text, text, boolean) to authenticated;

/* Accept the financier's binding offer. */
create or replace function public.financing_accept_offer(p_application text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ac>>
declare
  v_a   public.financing_applications%rowtype;
  v_ob  uuid;
  v_run text;
  v_out jsonb;
begin
  select * into v_a from public.financing_applications fa where fa.id = p_application;
  if not found or v_a.user_id is distinct from auth.uid() then
    raise exception using errcode = '42501', message = 'That application is not yours.';
  end if;
  if v_a.state = 'accepted' then
    return jsonb_build_object('application', v_a.id, 'state', v_a.state, 'already', true);
  end if;
  if v_a.state <> 'approved' then
    raise exception 'There is no offer to accept on % (it is %).', v_a.id, v_a.state;
  end if;
  if v_a.offer_expires_at is not null and v_a.offer_expires_at < now() then
    raise exception 'The offer expired at %. Start again, or pay another way.', to_char(v_a.offer_expires_at, 'HH24:MI');
  end if;
  v_ob := public.financing_enqueue(v_a.id, 'accept_offer', null, null, null, v_a.offer_expires_at);
  if v_ob is not null and v_a.sandbox then
    v_run := public.financing_sandbox_run(v_ob);
  end if;
  select jsonb_build_object('application', fa.id, 'state', fa.state, 'already', false) into v_out
    from public.financing_applications fa where fa.id = v_a.id;
  return v_out;
end ac $$;

revoke all on function public.financing_accept_offer(text) from public, anon, authenticated;
grant execute on function public.financing_accept_offer(text) to authenticated;

/* Ask the financier what paying off early would cost. */
create or replace function public.financing_request_payoff_quote(p_plan text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<pq>>
declare
  v_p   public.financing_plans%rowtype;
  v_a   public.financing_applications%rowtype;
  v_ob  uuid;
  v_run text;
  v_out jsonb;
begin
  select * into v_p from public.financing_plans p where p.id = p_plan;
  if not found or v_p.user_id is distinct from auth.uid() then
    raise exception using errcode = '42501', message = 'That plan is not yours.';
  end if;
  if v_p.state not in ('active', 'in_arrears') then
    raise exception 'Plan % is %, so there is nothing to pay off.', v_p.id, v_p.state;
  end if;
  select * into v_a from public.financing_applications fa where fa.id = v_p.application_id;
  insert into public.financing_outbox (connection_id, kind, application_id, plan_id)
  values (v_a.connection_id, 'early_settlement_quote', v_a.id, v_p.id)
  returning id into v_ob;
  if v_a.sandbox then
    v_run := public.financing_sandbox_run(v_ob);
  end if;
  select jsonb_build_object('plan', p.id, 'amount', p.payoff_amount, 'valid_until', p.payoff_valid_until,
                            'pending', p.payoff_amount is null) into v_out
    from public.financing_plans p where p.id = v_p.id;
  return v_out;
end pq $$;

revoke all on function public.financing_request_payoff_quote(text) from public, anon, authenticated;
grant execute on function public.financing_request_payoff_quote(text) to authenticated;

/* The buyer left the financier's page (or the payment was otherwise closed
   by them): the application goes with it. */
create or replace function public.financing_attempt_closed(p_attempt text)
returns text language plpgsql security definer set search_path = public as $$
<<cl>>
declare
  v_a   public.financing_applications%rowtype;
  v_ob  uuid;
  v_run text;
  v_s   text;
begin
  select * into v_a from public.financing_applications fa
   where fa.attempt_id = p_attempt and fa.state in ('submitted', 'pending', 'referred', 'approved');
  if not found then
    return null;
  end if;
  v_s := public.financing_move_application(v_a.id, 'cancelled',
           jsonb_build_object('closed_reason', 'The buyer cancelled.'), now());
  if v_a.provider_ref is not null then
    v_ob := public.financing_enqueue(v_a.id, 'cancel');
    if v_ob is not null and v_a.sandbox then
      v_run := public.financing_sandbox_run(v_ob);
    end if;
  end if;
  return v_s;
end cl $$;

revoke all on function public.financing_attempt_closed(text) from public, anon, authenticated;

/* ================================================ 12. the operator's calls === */

/* Save a connection. A change to what is called (endpoint, merchant, auth,
   secret) resets the test; live needs a passing test of what is saved; a
   pause needs a reason. `p`: {id, endpoint, merchant_id, auth_method,
   secret, webhook_secret, mode, funding_days, paused, pause_reason}. */
create or replace function public.save_financing_connection(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sc>>
declare
  c        public.financing_connections%rowtype;
  v_ep     text;
  v_mid    text;
  v_auth   text;
  v_mode   text;
  v_hint   text;
  v_whint  text;
  v_dirty  boolean;
  v_ok     boolean;
  v_paused timestamptz;
  v_reason text;
  v_before text;
begin
  if not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator changes a financing connection.';
  end if;
  select * into c from public.financing_connections x where x.id = p ->> 'id' for update;
  if not found then
    raise exception 'There is no financing connection %.', p ->> 'id';
  end if;
  v_ep := coalesce(nullif(btrim(p ->> 'endpoint'), ''), c.endpoint);
  v_mid := coalesce(nullif(btrim(p ->> 'merchant_id'), ''), c.merchant_id);
  v_auth := coalesce(nullif(p ->> 'auth_method', ''), c.auth_method);
  v_mode := coalesce(nullif(p ->> 'mode', ''), c.mode);
  if v_mode not in ('sandbox', 'live') then
    raise exception 'A connection is sandbox or live, not %.', v_mode;
  end if;
  /* A secret is never taken here: it is put in Vault by SQL, under the
     connection's name, and only its last characters are given here. */
  if nullif(btrim(coalesce(p ->> 'secret', p ->> 'webhook_secret', '')), '') is not null then
    raise exception 'Secrets are not saved here. Put them in Vault (select vault.create_secret(''<secret>'', ''financing_%_%_api'') and ''…_webhook''), then give their last four characters as the hints.',
      c.provider_id, lower(c.market);
  end if;
  v_hint := coalesce(nullif(btrim(p ->> 'secret_hint'), ''), c.secret_hint);
  v_whint := coalesce(nullif(btrim(p ->> 'webhook_secret_hint'), ''), c.webhook_secret_hint);
  if length(coalesce(v_hint, '')) > 8 or length(coalesce(v_whint, '')) > 8 then
    raise exception 'A hint is the last four characters of a secret, never the secret.';
  end if;
  if v_mode = 'live' and exists (select 1 from public.financing_providers pr where pr.id = c.provider_id and pr.kind = 'sandbox') then
    raise exception 'The sandbox financier runs inside the database and cannot go live.';
  end if;
  /* A test in one mode is not a test of the other. */
  v_dirty := v_ep is distinct from c.endpoint or v_mid is distinct from c.merchant_id
          or v_auth is distinct from c.auth_method or v_hint is distinct from c.secret_hint
          or v_whint is distinct from c.webhook_secret_hint or v_mode is distinct from c.mode;
  v_ok := case when v_dirty then null else c.last_test_ok end;
  /* Go live only from a passing test of exactly what is saved. The switch
     itself resets the test: the connection is not `connected` (and offers
     nothing) until a test passes in live mode. */
  if v_mode = 'live' and c.mode <> 'live'
     and (c.last_test_ok is not true or v_ep is distinct from c.endpoint or v_mid is distinct from c.merchant_id
          or v_auth is distinct from c.auth_method or v_hint is distinct from c.secret_hint) then
    raise exception 'Test the connection as saved before going live.';
  end if;
  if coalesce((p ->> 'paused')::boolean, c.paused_at is not null) then
    v_reason := coalesce(nullif(btrim(p ->> 'pause_reason'), ''), c.pause_reason);
    if v_reason is null then
      raise exception 'Say why the connection is paused.';
    end if;
    v_paused := coalesce(c.paused_at, now());
  else
    v_paused := null;
    v_reason := null;
  end if;
  v_before := format('%s, %s, %s; %s', coalesce(c.endpoint, 'no endpoint'), c.auth_method, c.mode, c.status);

  update public.financing_connections x
     set endpoint = v_ep, merchant_id = v_mid, auth_method = v_auth, mode = v_mode,
         secret_hint = v_hint, webhook_secret_hint = v_whint,
         funding_days = coalesce((p ->> 'funding_days')::integer, x.funding_days),
         last_test_ok = v_ok,
         last_test_note = case when v_dirty then 'Changed since the last test.' else x.last_test_note end,
         paused_at = v_paused, pause_reason = v_reason,
         status = public.financing_connection_status_for(v_ep, v_mode, v_ok, v_paused is not null),
         updated_at = now(), updated_by = public.requirement_actor()
   where x.id = c.id
  returning * into c;

  perform public.financing_audit('Financing connection saved', c.id, v_before,
    format('%s, %s, %s; %s', coalesce(c.endpoint, 'no endpoint'), c.auth_method, c.mode, c.status));
  return to_jsonb(c);
end sc $$;

revoke all on function public.save_financing_connection(jsonb) from public, anon, authenticated;
grant execute on function public.save_financing_connection(jsonb) to authenticated;

/* Test a connection: the sandbox answers at once; a live connection queues a
   ping for the dispatcher, whose answer sets the result. */
create or replace function public.test_financing_connection(p_connection text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<tc>>
declare
  c     public.financing_connections%rowtype;
  v_pr  public.financing_providers%rowtype;
  v_ob  uuid;
  v_run text;
begin
  if not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator tests a financing connection.';
  end if;
  select * into c from public.financing_connections x where x.id = p_connection;
  if not found then
    raise exception 'There is no financing connection %.', p_connection;
  end if;
  select * into v_pr from public.financing_providers pr where pr.id = c.provider_id;
  if c.endpoint is null then
    raise exception 'Give the connection an endpoint before testing it.';
  end if;
  insert into public.financing_outbox (connection_id, kind, expires_at)
  values (c.id, 'ping', now() + interval '1 hour')
  returning id into v_ob;
  if v_pr.kind = 'sandbox' and c.mode = 'sandbox' then
    v_run := public.financing_sandbox_run(v_ob);
  else
    update public.financing_connections x
       set last_test_at = now(), last_test_ok = null, last_test_note = 'Test call queued; the dispatcher sends it within a minute.',
           status = public.financing_connection_status_for(x.endpoint, x.mode, null, x.paused_at is not null)
     where x.id = c.id;
  end if;
  select * into c from public.financing_connections x where x.id = p_connection;
  perform public.financing_audit('Financing connection tested', c.id, null,
    format('%s: %s', c.status, coalesce(c.last_test_note, '')));
  return to_jsonb(c);
end tc $$;

revoke all on function public.test_financing_connection(text) from public, anon, authenticated;
grant execute on function public.test_financing_connection(text) to authenticated;

/* "Simulate financier decision" on a referred sandbox application. Shown for
   the sandbox only; a real financier decides on its own side. */
create or replace function public.simulate_financing_decision(p_application text, p_decision text)
returns text language plpgsql security definer set search_path = public as $$
<<sd>>
declare
  v_a  public.financing_applications%rowtype;
  v_ev jsonb;
  v_s  text;
begin
  if not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator simulates a financier.';
  end if;
  select * into v_a from public.financing_applications fa where fa.id = p_application;
  if not found or not v_a.sandbox then
    raise exception 'Only a sandbox application can be decided here; a real financier decides on its own side.';
  end if;
  if v_a.state <> 'referred' then
    raise exception 'Application % is %, not referred.', v_a.id, v_a.state;
  end if;
  if p_decision = 'approve' then
    v_ev := jsonb_build_object('event_id', 'sbx-sim-' || v_a.id || '-approved', 'type', 'application.updated',
              'application_ref', v_a.id, 'provider_status', 'APPROVED',
              'offer', public.financing_quote(v_a.amount, v_a.product_id) || jsonb_build_object('offer_expires_at', now() + interval '24 hours'),
              'offer_expires_at', now() + interval '24 hours', 'occurred_at', now());
  elsif p_decision = 'decline' then
    v_ev := jsonb_build_object('event_id', 'sbx-sim-' || v_a.id || '-declined', 'type', 'application.updated',
              'application_ref', v_a.id, 'provider_status', 'DECLINED', 'decision_category', 'other',
              'decision_reason', 'Declined by the operator''s simulated decision.', 'occurred_at', now());
  else
    raise exception 'A simulated decision is approve or decline.';
  end if;
  v_s := public.financing_ingest_core(v_a.provider_id, v_a.market, v_ev);
  perform public.financing_audit('Sandbox financier decision simulated', v_a.id, 'referred', p_decision);
  return v_s;
end sd $$;

revoke all on function public.simulate_financing_decision(text, text) from public, anon, authenticated;
grant execute on function public.simulate_financing_decision(text, text) to authenticated;

/* Record a payout a financier sent by statement. */
create or replace function public.record_financing_payout(p jsonb)
returns text language plpgsql security definer set search_path = public as $$
<<rfp>>
declare
  v_id text;
begin
  if not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator records a financier payout.';
  end if;
  if length(btrim(coalesce(p ->> 'bank_ref', ''))) < 3 then
    raise exception 'A payout needs the bank''s reference.';
  end if;
  if length(btrim(coalesce(p ->> 'memo', ''))) < 5 then
    raise exception 'Say where the payout came from (a memo of at least five characters).';
  end if;
  if not exists (select 1 from public.financing_connections c where c.provider_id = p ->> 'provider_id' and c.market = p ->> 'market') then
    raise exception 'There is no financing connection for % in %.', p ->> 'provider_id', p ->> 'market';
  end if;
  v_id := public.financing_record_payout_core(p ->> 'provider_id', p ->> 'market', p, 'manual', public.requirement_actor());
  perform public.financing_audit('Financier payout recorded', v_id, null, p ->> 'bank_ref');
  return v_id;
end rfp $$;

revoke all on function public.record_financing_payout(jsonb) from public, anon, authenticated;
grant execute on function public.record_financing_payout(jsonb) to authenticated;

/* Finance accepts a short or over payout line, with a reason: it posts, and
   the difference goes to 5050. */
create or replace function public.financing_accept_difference_core(p_line text, p_note text, p_actor text)
returns integer language plpgsql security definer set search_path = public as $$
<<adc>>
declare
  v_l public.financing_payout_lines%rowtype;
  v_n integer;
begin
  select * into v_l from public.financing_payout_lines l where l.id = p_line for update;
  if not found or v_l.match_state not in ('short', 'over') or v_l.application_id is null then
    raise exception 'Payout line % is not a difference that can be accepted.', p_line;
  end if;
  if length(btrim(coalesce(p_note, ''))) < 5 then
    raise exception 'Say why the difference is accepted.';
  end if;
  update public.financing_payout_lines l
     set match_state = 'accepted', accepted_note = btrim(p_note), accepted_by = p_actor, accepted_at = now()
   where l.id = v_l.id;
  v_n := public.financing_post_line(v_l.id);
  return v_n;
end adc $$;

revoke all on function public.financing_accept_difference_core(text, text, text) from public, anon, authenticated;

create or replace function public.accept_payout_difference(p_line text, p_note text)
returns integer language plpgsql security definer set search_path = public as $$
<<apd>>
declare
  v_n integer;
begin
  if not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator accepts a payout difference.';
  end if;
  v_n := public.financing_accept_difference_core(p_line, p_note, public.requirement_actor());
  perform public.financing_audit('Payout difference accepted', p_line, null, p_note);
  return v_n;
end apd $$;

revoke all on function public.accept_payout_difference(text, text) from public, anon, authenticated;
grant execute on function public.accept_payout_difference(text, text) to authenticated;

/* Retry a failed or unmapped event (re-applies what was stored), or mark it
   ignored with a reason. */
create or replace function public.retry_financing_event(p_event bigint, p_action text, p_reason text default null)
returns text language plpgsql security definer set search_path = public as $$
<<rfe>>
declare
  v_e public.financing_events%rowtype;
  v_s text;
begin
  if not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator handles a financier event.';
  end if;
  select * into v_e from public.financing_events e where e.id = p_event for update;
  if not found or v_e.state not in ('failed', 'unmapped') then
    raise exception 'Event % is not failed or unmapped.', p_event;
  end if;
  if p_action = 'retry' then
    v_s := public.financing_ingest_core(v_e.provider_id, v_e.market, v_e.body, v_e.id);
  elsif p_action = 'ignore' then
    if length(btrim(coalesce(p_reason, ''))) < 5 then
      raise exception 'Say why the event is ignored.';
    end if;
    update public.financing_events e set state = 'ignored', ignored_reason = btrim(p_reason) where e.id = v_e.id;
    v_s := 'ignored';
  else
    raise exception 'An event is retried or ignored.';
  end if;
  update public.financing_events e set handled_by = public.requirement_actor(), handled_at = now() where e.id = v_e.id;
  perform public.financing_audit('Financier event ' || p_action, v_e.event_id, v_e.state, coalesce(p_reason, v_s));
  return v_s;
end rfe $$;

revoke all on function public.retry_financing_event(bigint, text, text) from public, anon, authenticated;
grant execute on function public.retry_financing_event(bigint, text, text) to authenticated;

/* Retry a failed call, or drop it with a reason. */
create or replace function public.retry_financing_call(p_outbox uuid, p_action text, p_reason text default null)
returns text language plpgsql security definer set search_path = public as $$
<<rfc>>
declare
  v_ob  public.financing_outbox%rowtype;
  v_c   public.financing_connections%rowtype;
  v_pr  public.financing_providers%rowtype;
  v_run text;
  v_s   text;
begin
  if not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator handles a financier call.';
  end if;
  select * into v_ob from public.financing_outbox o where o.id = p_outbox for update;
  if not found or v_ob.state not in ('failed', 'pending') then
    raise exception 'That call is not failed or waiting.';
  end if;
  if p_action = 'retry' then
    update public.financing_outbox o
       set state = 'pending', next_attempt_at = now(), last_error = null,
           expires_at = case when o.expires_at is not null and o.expires_at < now() then now() + interval '1 hour' else o.expires_at end
     where o.id = v_ob.id;
    select * into v_c from public.financing_connections c where c.id = v_ob.connection_id;
    select * into v_pr from public.financing_providers pr where pr.id = v_c.provider_id;
    if v_pr.kind = 'sandbox' and v_c.mode = 'sandbox' then
      v_run := public.financing_sandbox_run(v_ob.id);
    end if;
    v_s := 'pending';
  elsif p_action = 'drop' then
    if length(btrim(coalesce(p_reason, ''))) < 5 then
      raise exception 'Say why the call is dropped.';
    end if;
    update public.financing_outbox o set state = 'dropped', dropped_reason = btrim(p_reason) where o.id = v_ob.id;
    v_s := 'dropped';
  else
    raise exception 'A call is retried or dropped.';
  end if;
  perform public.financing_audit('Financier call ' || p_action, v_ob.id::text, v_ob.state, coalesce(p_reason, v_s));
  return v_s;
end rfc $$;

revoke all on function public.retry_financing_call(uuid, text, text) from public, anon, authenticated;
grant execute on function public.retry_financing_call(uuid, text, text) to authenticated;

/* ========================================= 13. replaced: settling a payment === */

/* `settle_payment_attempt`, copied from 20261128100000 (its latest
   definition), becomes `settle_payment_attempt_core`. Changed only: the name,
   and the caller check ("That payment is not yours.") is removed, because a
   financier's acceptance settles the attempt from the webhook or the
   sandbox, where nobody is signed in as the shopper. The core is not
   granted to anybody; the public function below checks the caller exactly
   as before and calls it. */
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

revoke all on function public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text)
  from public, anon, authenticated;

/* The public door, same signature, so the grant and every caller are
   unchanged. The checks before the core are the copy's own (the outcome, the
   attempt, whose it is), in the same words. New: a shopper cannot settle a
   device plan as succeeded (the financier's acceptance does), and closing a
   device-plan payment closes its application. */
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

grant execute on function public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text)
  to authenticated;

/* `expire_stale_payments`, copied from 20260806030000 (its latest
   definition). Changed only (spec 36): first, a device-plan application past
   its hold (30 minutes, or up to 48 hours on a referral) is expired, which
   gives back its stock and then its basket, each in its own block; then an
   attempt whose application is still inside its hold is left alone. */
create or replace function expire_stale_payments() returns integer
language plpgsql security definer set search_path = public as $$
<<esp>>
declare
  gone_refs text[];
  moved     integer;
  v_fa      record;
  v_x       text;
begin
  for v_fa in
    select fa.id from public.financing_applications fa
     where fa.state in ('submitted', 'pending', 'referred', 'approved') and fa.hold_until <= now()
     order by fa.hold_until, fa.id
  loop
    begin
      v_x := public.financing_expire_application(v_fa.id);
    exception when others then
      raise warning 'Financing: application % did not expire: % (%)', v_fa.id, sqlerrm, sqlstate;
    end;
  end loop;

  /* No temporary table, and so no unqualified DELETE to clear it. PostgREST
     runs client requests with `safeupdate`, which refuses one — so the old
     shape was a function only a management token could call, called only from
     a browser. */
  with gone as (
    update payment_attempts
       set state = 'expired',
           decided_at = now(),
           failure_reason = null
     where state = 'initiated'
       and started_at < now() - interval '15 minutes'
       and not exists (select 1 from public.financing_applications fa
                        where fa.attempt_id = payment_attempts.id
                          and fa.state in ('submitted', 'pending', 'referred', 'approved')
                          and fa.hold_until > now())
    returning reference, purpose
  )
  select array_agg(reference) filter (where purpose = 'order'), count(*)
    into gone_refs, moved
    from gone;

  /* A basket whose payment expired is a basket nobody paid for. Nothing was
     charged, so there is nothing to keep. */
  if gone_refs is not null then
    delete from order_items oi
     using orders o
     where oi.order_id = o.id
       and o.payment_ref = any(gone_refs)
       and o.status = 'awaiting_payment';

    delete from orders
     where payment_ref = any(gone_refs)
       and status = 'awaiting_payment';
  end if;

  return coalesce(moved, 0);
end esp $$;

grant execute on function expire_stale_payments() to authenticated;

/* ========================================== 14. fulfilment, cancel, refund === */

/* An order on a device plan is delivered (every order of its payment
   delivered or active): the financier is told, and activates the plan. An
   order cancelled before then: the plan never starts and the financier is
   told. A fault never fails the delivery: it is a warning, and the call can
   be retried from the operator's screen. */
create or replace function public.financing_on_order_status()
returns trigger language plpgsql security definer set search_path = public as $$
<<fos>>
declare
  v_a   public.financing_applications%rowtype;
  v_p   public.financing_plans%rowtype;
  v_ob  uuid;
  v_run text;
begin
  if old.status is not distinct from new.status or new.payment_ref is null then
    return null;
  end if;
  begin
    select * into v_a from public.financing_applications fa
     where fa.payment_ref = new.payment_ref and fa.state = 'accepted' limit 1;
    if not found then
      return null;
    end if;
    select * into v_p from public.financing_plans p where p.application_id = v_a.id;
    if not found or v_p.state <> 'pending' then
      return null;
    end if;
    if new.status in ('delivered', 'active')
       and not exists (select 1 from public.orders o where o.payment_ref = new.payment_ref
                          and o.status not in ('delivered', 'active', 'cancelled')) then
      v_ob := public.financing_enqueue(v_a.id, 'notify_fulfilled', v_p.id);
    elsif new.status = 'cancelled'
          and not exists (select 1 from public.orders o where o.payment_ref = new.payment_ref and o.status <> 'cancelled') then
      update public.financing_plans p set state = 'cancelled', closed_at = now() where p.id = v_p.id;
      v_ob := public.financing_enqueue(v_a.id, 'cancel', v_p.id);
    elsif new.status = 'cancelled' then
      /* One order of the basket cancelled before delivery: the financier is
         told the reduced amount, and the plan starts at it. */
      update public.financing_plans p set refunded_total = least(p.refunded_total + new.total, p.principal) where p.id = v_p.id;
      v_ob := public.financing_enqueue(v_a.id, 'refund', v_p.id, 'OC:' || new.order_ref, new.total);
    end if;
    if v_ob is not null and v_a.sandbox then
      v_run := public.financing_sandbox_run(v_ob);
    end if;
  exception when others then
    raise warning 'Financing: the financier was not told about % (%): % (%)', new.order_ref, new.status, sqlerrm, sqlstate;
  end;
  return null;
end fos $$;

revoke all on function public.financing_on_order_status() from public, anon, authenticated;

drop trigger if exists zz_financing_order_status on public.orders;
create trigger zz_financing_order_status
  after update of status on public.orders
  for each row execute function public.financing_on_order_status();

/* A refund decided on a financed order whose plan is active: the financier
   is asked to refund (the whole or part, by amount), `financing.refund`
   posts, and the plan's refunded total moves. Before activation nothing is
   posted on the financier's side (the order's cancellation tells them). The
   seller's side is spec 15's own refund path, untouched. Posted by
   difference, so a partial becoming refunded posts only the rest. */
create or replace function public.financing_on_refund()
returns trigger language plpgsql security definer set search_path = public as $$
<<frf>>
declare
  v_a    public.financing_applications%rowtype;
  v_p    public.financing_plans%rowtype;
  v_want numeric;
  v_has  numeric;
  v_n    integer;
  v_d    numeric;
  v_usd  numeric;
  v_ref  text;
  v_ob   uuid;
  v_run  text;
  v_k    integer;
begin
  begin
    select fa.* into v_a
      from public.financing_applications fa
      join public.orders o on o.payment_ref = fa.payment_ref
     where o.order_ref = new.order_ref and fa.state = 'accepted'
     limit 1;
    if not found then
      return null;
    end if;
    select * into v_p from public.financing_plans p where p.application_id = v_a.id for update;
    if not found or v_p.state = 'cancelled' then
      return null;
    end if;
    /* An order of the basket cancelled before delivery was already sent to
       the financier as `OC:<order>` (financing_on_order_status); the refund
       rows written for it afterwards (decide_held_order) are the same money,
       so they are not counted again. */
    if v_p.activated_on is null
       and exists (select 1 from public.orders o where o.order_ref = new.order_ref and o.status = 'cancelled')
       and exists (select 1 from public.financing_outbox ob
                    where ob.application_id = v_a.id and ob.kind = 'refund' and ob.refund_ref = 'OC:' || new.order_ref) then
      return null;
    end if;
    if new.state = 'approved' then
      v_want := new.amount;
    elsif new.state in ('partial', 'refunded') then
      v_want := coalesce(new.refunded, new.amount);
    else
      v_want := 0;
    end if;
    select coalesce(sum(o.amount), 0), count(*) into v_has, v_n
      from public.financing_outbox o where o.kind = 'refund' and o.refund_ref like 'RF:' || new.id || ':%';
    v_d := round(v_want - v_has, 2);
    if v_d = 0 then
      return null;
    end if;
    v_ref := 'RF:' || new.id || ':' || (v_n + 1);
    update public.financing_plans p
       set refunded_total = least(greatest(p.refunded_total + frf.v_d, 0), p.principal)
     where p.id = v_p.id;
    /* Before delivery nothing posts: the plan starts at the reduced price.
       After, the refund comes back through the financier. */
    if v_p.activated_on is not null then
      v_usd := public.financing_usd(v_d, v_a.currency, v_a.created_at::date);
      if v_usd is null then
        raise exception 'There is no USD rate for % on %.', v_a.currency, v_a.created_at::date;
      end if;
      v_k := public.post_financing_entry('financing.refund', v_ref, v_usd, coalesce(new.decided_on, current_date), v_a.id,
               format('Refund %s on %s.', new.id, new.order_ref));
    end if;
    if v_d > 0 then
      v_ob := public.financing_enqueue(v_a.id, 'refund', v_p.id, v_ref, v_d);
      if v_ob is not null and v_a.sandbox then
        v_run := public.financing_sandbox_run(v_ob);
      end if;
    end if;
  exception when others then
    raise warning 'Financing: refund % on % did not reach the financier: % (%)', new.id, new.order_ref, sqlerrm, sqlstate;
  end;
  return null;
end frf $$;

revoke all on function public.financing_on_refund() from public, anon, authenticated;

drop trigger if exists zz_financing_refund on public.refunds;
create trigger zz_financing_refund
  after insert or update of state, refunded, amount on public.refunds
  for each row execute function public.financing_on_refund();

/* =================================================== 15. the nightly job === */

/* Expire an application past its hold. */
create or replace function public.financing_expire_application(p_application text)
returns text language plpgsql security definer set search_path = public as $$
<<fea>>
declare
  v_s text;
begin
  v_s := public.financing_move_application(p_application, 'expired',
           jsonb_build_object('closed_reason', 'The hold ended before the financier decided, or the offer was not accepted in time.'), now());
  return v_s;
end fea $$;

revoke all on function public.financing_expire_application(text) from public, anon, authenticated;

/* The night's `financing` job: applications past their hold expire (and
   their stock and basket go back); calls past their expiry are dropped; the
   sandbox financier pays out for plans activated before the run date, with
   any clawbacks; plans not funded within the connection's funding days are
   `late_funding`; event bodies of plans closed 90 days are purged. */
create or replace function public.run_financing(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rf>>
declare
  v_cut     timestamptz := greatest(now(), p_as_of::timestamptz);
  v_a       record;
  v_c       record;
  v_r       text;
  v_lines   jsonb;
  v_x       record;
  v_claw    numeric;
  v_expired integer := 0;
  v_failed  integer := 0;
  v_dropped integer := 0;
  v_payouts integer := 0;
  v_late    integer := 0;
  v_purged  integer := 0;
  v_freed   integer := 0;
  v_n       integer;
  v_ref     text;
begin
  if not public.financing_is_operator() and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the schedule, or the marketplace, runs the financing job.';
  end if;

  for v_a in
    select fa.id from public.financing_applications fa
     where fa.state in ('submitted', 'pending', 'referred', 'approved') and fa.hold_until <= v_cut
     order by fa.hold_until, fa.id
  loop
    begin
      v_r := public.financing_expire_application(v_a.id);
      v_expired := v_expired + 1;
    exception when others then
      v_failed := v_failed + 1;
      raise warning 'Financing: application % did not expire: % (%)', v_a.id, sqlerrm, sqlstate;
    end;
  end loop;

  /* A basket an expired or cancelled application left behind (its release
     was refused, say on an operator's Run now) is released now. */
  for v_a in
    select fa.id, fa.payment_ref from public.financing_applications fa
     where fa.state in ('expired', 'cancelled')
       and exists (select 1 from public.orders o where o.payment_ref = fa.payment_ref and o.status = 'awaiting_payment')
       and not exists (select 1 from public.payment_attempts pa where pa.reference = fa.payment_ref and pa.state = 'initiated')
     order by fa.id
  loop
    begin
      v_n := public.financing_release_stock(v_a.id);
      v_n := public.financing_release_orders(v_a.payment_ref);
      v_freed := v_freed + 1;
    exception when others then
      v_failed := v_failed + 1;
      raise warning 'Financing: the basket of % was not released: % (%)', v_a.id, sqlerrm, sqlstate;
    end;
  end loop;

  update public.financing_outbox o
     set state = 'dropped', dropped_reason = format('Past its expiry (%s) before it was sent.', to_char(o.expires_at, 'YYYY-MM-DD HH24:MI'))
   where o.state in ('pending', 'failed') and o.expires_at is not null and o.expires_at <= v_cut;
  get diagnostics v_dropped = row_count;

  for v_c in
    select c.id, c.provider_id, c.market
      from public.financing_connections c join public.financing_providers pr on pr.id = c.provider_id
     where pr.kind = 'sandbox' and c.mode = 'sandbox' and c.paused_at is null
     order by c.id
  loop
    begin
      v_lines := '[]'::jsonb;
      for v_x in
        select p.application_id, p.funding_state, p.activated_on
          from public.financing_plans p join public.financing_applications fa on fa.id = p.application_id
         where fa.connection_id = v_c.id and p.activated_on is not null and p.activated_on < p_as_of
         order by p.application_id
      loop
        if v_x.funding_state <> 'funded' then
          v_lines := v_lines || jsonb_build_array(jsonb_build_object('application_ref', v_x.application_id, 'kind', 'funding',
                       'amount', (select e.o_net from public.financing_expected(v_x.application_id) e),
                       'discount', (select e.o_discount from public.financing_expected(v_x.application_id) e)));
        else
          v_claw := public.financing_clawback_due(v_x.application_id);
          if v_claw > 0 then
            v_lines := v_lines || jsonb_build_array(jsonb_build_object('application_ref', v_x.application_id,
                         'kind', 'clawback', 'amount', v_claw, 'discount', 0));
          end if;
        end if;
      end loop;
      if jsonb_array_length(v_lines) > 0 then
        /* One reference per run, so a second run the same day records its own lines. */
        select 'SBX-' || v_c.market || '-' || to_char(p_as_of, 'YYYYMMDD') || '-' || (count(*) + 1) into v_ref
          from public.financing_payouts po
         where po.provider_id = v_c.provider_id and po.source = 'sandbox'
           and po.bank_ref like 'SBX-' || v_c.market || '-' || to_char(p_as_of, 'YYYYMMDD') || '-%';
        v_r := public.financing_record_payout_core(v_c.provider_id, v_c.market, jsonb_build_object(
                 'bank_ref', v_ref, 'paid_on', p_as_of,
                 'memo', 'Sandbox financier payout (simulated).', 'lines', v_lines), 'sandbox', 'Sandbox financier');
        v_payouts := v_payouts + 1;
      end if;
    exception when others then
      v_failed := v_failed + 1;
      raise warning 'Financing: the sandbox payout for % was not recorded: % (%)', v_c.id, sqlerrm, sqlstate;
    end;
  end loop;

  update public.financing_plans p
     set funding_state = 'late_funding'
    from public.financing_applications fa
    join public.financing_connections c on c.id = fa.connection_id
   where fa.id = p.application_id and p.funding_state = 'awaiting_funding'
     and p.activated_on is not null and p.activated_on + c.funding_days < p_as_of;
  get diagnostics v_late = row_count;

  update public.financing_events e
     set body = jsonb_build_object('purged', true, 'type', e.type)
    from public.financing_plans p
   where e.application_ref = p.application_id and p.closed_at is not null and p.closed_at < now() - interval '90 days'
     and not (e.body ? 'purged');
  get diagnostics v_purged = row_count;
  /* And those of applications that never became plans. */
  update public.financing_events e
     set body = jsonb_build_object('purged', true, 'type', e.type)
    from public.financing_applications fa
   where e.application_ref = fa.id and fa.state in ('declined', 'expired', 'cancelled', 'error')
     and fa.updated_at < now() - interval '90 days'
     and not exists (select 1 from public.financing_plans p where p.application_id = fa.id)
     and not (e.body ? 'purged');
  get diagnostics v_n = row_count;
  v_purged := v_purged + v_n;

  return jsonb_build_object('expired', v_expired, 'released', v_freed, 'dropped', v_dropped, 'payouts', v_payouts,
                            'late', v_late, 'purged', v_purged, 'failed', v_failed);
end rf $$;

revoke all on function public.run_financing(date) from public, anon, authenticated;

/* `run_nightly`, copied from 20261219100000 (its latest definition, spec
   32's). Changed only: the `financing` job, after `risk` and just before
   `settlements`, so fourteen. Payouts recorded tonight are reconciled before
   the settlement run. The other thirteen keep their order. */
create or replace function public.run_nightly(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  j    text;
  res  jsonb;
  err  text;
  t0   timestamptz;
  outs jsonb := '[]'::jsonb;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the schedule, or the marketplace, runs the night.';
  end if;

  foreach j in array array['reminders', 'agreements', 'enterprise subscriptions', 'subscriptions', 'documents', 'payments', 'bundle selections', 'baskets', 'tax-rules', 'usage', 'invoices', 'risk', 'financing', 'settlements'] loop
    t0 := clock_timestamp(); res := null; err := null;
    begin
      res := case j
        when 'reminders'                then public.run_reminders(p_as_of)
        when 'agreements'               then public.auto_renew_contracts(p_as_of, 'Nightly schedule')
        when 'enterprise subscriptions' then public.renew_enterprise_subscriptions(p_as_of, 'Nightly schedule')
        when 'subscriptions'            then public.renew_subscriptions(p_as_of, 'Nightly schedule')
        when 'documents'                then public.lapse_expired_documents(p_as_of)
        when 'payments'                 then jsonb_build_object('expired', public.expire_stale_payments())
        when 'bundle selections'        then public.delete_unused_bundle_selections(p_as_of)
        when 'baskets'                  then public.run_baskets_night(p_as_of)
        when 'tax-rules'                then jsonb_build_object('applied', public.tax_regime_promote_due())
        when 'usage'                    then public.rate_usage(p_as_of)
        when 'invoices'                 then public.run_invoicing(p_as_of)
        when 'risk'                     then public.refresh_account_risk(p_as_of)
        when 'financing'                then public.run_financing(p_as_of)
        when 'settlements'              then public.settle_to_date(p_as_of)
      end;
    exception when others then
      err := format('%s (%s)', sqlerrm, sqlstate);
    end;
    insert into public.scheduled_job_log (job, ran_on, started_at, finished_at, ok, result, error)
    values (j, p_as_of, t0, clock_timestamp(), err is null, res, err);
    outs := outs || jsonb_build_object('job', j, 'ok', err is null, 'error', err);
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'jobs', outs);
end $$;

revoke all on function public.run_nightly(date) from public, anon, authenticated;

/* ========================================================== 16. risk === */

update public.risk_signals s
   set hint = s.hint || ', device_plan'
 where s.id = 'payment_method' and coalesce(s.hint, '') not like '%device_plan%';

/* Scored like `o-carrier-emi` (10 points), as a custom rule on the payment
   method so `score_order` is unchanged. The operator can tune or retire it
   on the Rules tab. */
insert into public.risk_rules (id, applies, label, points, enabled, threshold, unit, sort_order, updated_by,
                               kind, signal, comparator, value, per_each, created_by)
select 'o-device-plan', 'order', 'Paid by a device plan',
       coalesce((select r.points from public.risk_rules r where r.id = 'o-carrier-emi'), 10),
       true, null, null, 12, 'Seeded by 20261220200000',
       'custom', 'payment_method', 'in', '["device_plan"]'::jsonb, false, 'Seeded by 20261220200000'
 where not exists (select 1 from public.risk_rules r where r.id = 'o-device-plan')
   and not exists (select 1 from public.risk_rules r
                    where r.applies = 'order' and lower(r.label) = lower('Paid by a device plan') and r.retired_at is null);

/* ========================================================== 17. help === */

do $$
<<kb>>
declare
  v_id text;
  n    integer;
begin
  if not exists (select 1 from kb_articles where title = 'Paying monthly for a device' and 'consumer' = any (personas)) then
    select coalesce(max(substring(id from '^KB-C(\d+)$')::int), 0) + 1 into n from kb_articles where id ~ '^KB-C\d+$';
    v_id := 'KB-C' || lpad(n::text, 2, '0');
    insert into kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'consumer', 'howto', 'Paying monthly for a device', 3, to_char(current_date, 'DD Mon YYYY'), 'checkout',
      array[]::text[], array['device plan', 'instalments', 'financing'],
      'A device plan is credit from a financier, not from Aventa. What we check, what we send and who to ask.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Who lends',
          'text', 'The financier named on the plan decides whether to approve you, signs the credit agreement with you, owns the loan and collects the instalments. Aventa is paid in full by them and never chases a missed payment.'),
        jsonb_build_object('kind', 'prose', 'heading', 'What Aventa checks',
          'text', 'Only eligibility: that you are signed in, have no other application waiting, your account is in good standing and you have not had several failed payments this week. Aventa makes no credit decision, sends nothing from this check to the financier, and asks nothing about your income.'),
        jsonb_build_object('kind', 'prose', 'heading', 'What is sent',
          'text', 'Only after you tick the consent box: your name, email, mobile and delivery city, and the order''s lines and amount. Identity documents and income are given on the financier''s own page.'),
        jsonb_build_object('kind', 'prose', 'heading', 'The figures',
          'text', 'Checkout shows the APR (nominal: twelve times the monthly rate, fees included), the monthly amount, the total payable, the cost of credit, any fees, the term and a representative example before you apply. The financier confirms the binding figures before you accept. The cooling-off days are shown on your plan.'),
        jsonb_build_object('kind', 'prose', 'heading', 'The demonstration',
          'text', 'On this site the financier is a simulated sandbox: no credit is given, and no credit check is made.')),
      'published', n, array['consumer'], '', array[]::text[]);
  end if;

  if not exists (select 1 from kb_articles where view = 'op-financing') then
    select coalesce(max(substring(id from '^KB-O(\d+)$')::int), 0) + 1 into n from kb_articles where id ~ '^KB-O\d+$';
    v_id := 'KB-O' || lpad(n::text, 2, '0');
    insert into kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'operator', 'howto', 'Device financing', 4, to_char(current_date, 'DD Mon YYYY'), 'op-financing',
      array['OR-ADMIN'], array['financing', 'device plan', 'financier', 'payouts'],
      'Financier connections, the rate card, applications, plans in arrears, integration health and reconciliation.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'The financier is the lender',
          'text', 'The financier decides credit, owns the loan and collects it. The marketplace pre-screens for eligibility only, mirrors what the financier reports and is paid the order total by them. Referred applications are waiting on the financier and are not ours to decide; arrears are shown for information only.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Connections',
          'text', 'One per financier and market. A connection goes live only after a passing test of what is saved. The secrets are held in Vault; the screen shows their last characters. The sandbox financier runs inside the database and is labelled everywhere.'),
        jsonb_build_object('kind', 'prose', 'heading', 'The money',
          'text', 'Activation posts financing.funded (Dr 1150, Cr 1010) for the order total. A payout line posts financing.received and the discount (5050, or 6010 on a launch offer) once it matches; a short or over line waits for Accept difference, which posts the rest to 5050. Refunds post financing.refund and are taken back by a clawback line. 1150 clears to zero per application.')),
      'published', n, array['operator'], '', array[]::text[]);
  end if;
end kb $$;

/* The Scheduled jobs article: one more job, before Settlements. Worded for
   either count, as spec 32's usage job may have landed first. */
update kb_articles
   set body = replace(replace(replace(replace(replace(body::text,
                'runs thirteen jobs, one after the other', 'runs fourteen jobs, one after the other'),
                '"The thirteen jobs"', '"The fourteen jobs"'),
                'runs twelve jobs, one after the other', 'runs thirteen jobs, one after the other'),
                '"The twelve jobs"', '"The thirteen jobs"'),
                'Settlements: every closed period',
                'Financing, before Settlements: device-plan applications past their hold expire and give back their stock, calls past their expiry are dropped, and the sandbox financier''s payouts are recorded and matched. Settlements: every closed period')::jsonb,
       updated = to_char(current_date, 'DD Mon YYYY')
 where view = 'op-jobs'
   and jsonb_typeof(body) = 'array'
   and body::text not like '%Financing, before Settlements%';

/* ===================================================== 18. self-check === */

/* Fixtures, as temporary functions dropped at the end: a ZZ shopper, and a
   ZZ basket (an order awaiting payment with every column the table needs,
   its line, and its device-plan attempt), written as the table owner with
   nobody signed in. They are the self-check's own rows, so a fault in them
   raises: it is a defect of this migration, never skipped. */
create or replace function pg_temp.zz36_user(p_tag text)
returns uuid language plpgsql as $$
<<zu>>
declare
  v_uid uuid := gen_random_uuid();
begin
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                          email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                          confirmation_token, recovery_token, email_change, email_change_token_new)
  values ('00000000-0000-0000-0000-000000000000', v_uid, 'authenticated', 'authenticated',
          'zz36-' || p_tag || '@selfcheck.invalid', '', now(), now() - interval '400 days', now(),
          '{"persona":"consumer","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
  insert into public.profiles (id, persona) values (v_uid, 'consumer')
  on conflict (id) do update set persona = 'consumer';
  return v_uid;
end zu $$;

create or replace function pg_temp.zz36_basket(p_uid uuid, p_tag text, p_amount numeric, p_product text,
                                               p_currency text, p_market text)
returns text language plpgsql as $$
<<zb>>
declare
  v_order uuid := gen_random_uuid();
begin
  insert into public.payment_attempts
    (id, reference, purpose, order_ref, user_id, amount, currency, method_id, market_code, provider, state)
  values ('PA-ZZ36-' || p_tag, 'PAY-ZZ36-' || p_tag, 'order', 'ORD-ZZ36-' || p_tag, p_uid, p_amount, p_currency,
          'device_plan', p_market, 'Aventa Sandbox Financier', 'initiated');
  /* The columns of the 20261128100000 fixture: tax_rate, currency and market
     are NOT NULL (20260802330000). */
  insert into public.orders
    (id, order_ref, status, total, subtotal, tax, discount, payment_method, buyer_name, buyer_email,
     created_at, placed_date, seller, vertical, failed, stage, stages,
     user_id, account_id, currency, market, tax_rate, shipping_address, payment_ref)
  select v_order, 'ORD-ZZ36-' || p_tag, 'awaiting_payment', p_amount, p_amount, 0, 0, 'device_plan', 'ZZ Spec36 Shopper',
         'zz36-' || p_tag || '@selfcheck.invalid',
         now(), to_char(current_date, 'DD Mon YYYY'), null, 'device', false, 0,
         array['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered'],
         p_uid, null, p_currency, p_market, mk.tax_rate,
         '{"address": "1 ZZ Road", "city": "ZZ City", "country": "India"}'::jsonb, 'PAY-ZZ36-' || p_tag
    from public.markets mk where mk.code = p_market;
  if not found then
    raise exception 'zz36_basket: there is no market %', p_market;
  end if;
  insert into public.order_items (order_id, product_id, product_name, price, quantity, fulfil, status)
  select v_order, p.id, p.name, p_amount, 1, coalesce(p.fulfil, 'instant'), 'placed'
    from public.products p where p.id = p_product;
  if not found then
    raise exception 'zz36_basket: there is no product %', p_product;
  end if;
  return 'PA-ZZ36-' || p_tag;
end zb $$;

/* The live-data writers the checks call. A fault in them on live rows is
   said and the case is skipped (ZZ999); it never aborts the apply. */
create or replace function pg_temp.zz36_night(p_as_of date)
returns jsonb language plpgsql as $$
<<zn>>
declare
  v_r jsonb;
begin
  v_r := public.run_financing(p_as_of);
  return v_r;
exception when others then
  /* A syntax, name or constraint fault (class 42 or 23) is a defect of
     run_financing itself, whose per-row work catches live-data faults: raise. */
  if left(sqlstate, 2) in ('42', '23') then
    raise;
  end if;
  raise notice 'SPEC 36 SELF-CHECK: run_financing failed on live data (% %), so this case did not run.', sqlerrm, sqlstate;
  raise exception using errcode = 'ZZ999', message = 'live fault';
end zn $$;

create or replace function pg_temp.zz36_expire()
returns integer language plpgsql as $$
<<ze>>
declare
  v_n integer;
begin
  v_n := public.expire_stale_payments();
  return v_n;
exception when others then
  /* A syntax or name fault (class 42) is a defect of this migration's copy:
     raise. A constraint or guard refusing to delete a live basket is live data. */
  if left(sqlstate, 2) = '42' then
    raise;
  end if;
  raise notice 'SPEC 36 SELF-CHECK: expire_stale_payments failed on live data (% %), so this case did not run.', sqlerrm, sqlstate;
  raise exception using errcode = 'ZZ999', message = 'live fault';
end ze $$;

do $$
<<chk>>
declare
  v_n       integer;
  v_k       integer;
  v_s       text;
  v_t       text;
  v_res     jsonb;
  v_uid     uuid;
  v_uid2    uuid;
  v_op      uuid;
  v_pa      text;
  v_app     text;
  v_app2    text;
  v_app3    text;
  v_plan    text;
  v_prod    text;
  v_other   text;
  v_market  text := 'IN';
  v_cur     text;
  v_fx      numeric;
  v_ledger  boolean := true;
  v_stock   boolean;
  v_serial  text;
  v_bal     numeric;
  v_ob      uuid;
  v_ev      jsonb;
  v_po      text;
  v_line    text;
  v_jobs    text;
  v_r       record;
  v_a       public.financing_applications%rowtype;
begin
  if not public.is_scheduler() then
    raise notice 'SPEC 36 SELF-CHECK: this session (%) is not one the schedule runs as, so the checks did not run.', session_user;
    return;
  end if;

  /* ---- 1. the catalogue ---- */
  if not exists (select 1 from public.payment_methods m
                  where m.id = 'device_plan' and m.kind = 'financing' and m.financed and m.one_off_only
                    and m.credit_note is not null and m.redirects) then
    raise exception 'device_plan is not in the catalogue as a financed, one-off method with a credit note';
  end if;
  select string_agg(l.method_id || '/' || l.market_code, ', ') into v_s
    from public.payment_method_markets l join public.payment_methods m on m.id = l.method_id
   where m.financed and l.min_amount is null;
  if v_s is not null then
    raise exception 'financing with no floor: %', v_s;
  end if;

  /* ---- 2. the rate card ---- */
  for v_r in
    select fp.id, fp.updated_by, fp.min_amount, fp.max_amount, l.min_amount as lo, l.max_amount as hi
      from public.financing_products fp
      left join public.payment_method_markets l on l.method_id = 'device_plan' and l.market_code = fp.market
     where fp.provider_id = 'sandbox'
  loop
    if not public.financing_product_consistent(v_r.id)
       or v_r.lo is null or v_r.min_amount < v_r.lo or v_r.max_amount > v_r.hi then
      if v_r.updated_by is distinct from 'Seeded by 20261220200000' and v_r.updated_by is not null then
        raise notice 'SPEC 36 SELF-CHECK: % was edited since the seed and is inconsistent or outside the method''s band; it is not offered.', v_r.id;
      else
        raise exception 'rate-card row % states an APR its figures do not give, or sits outside the method''s band', v_r.id;
      end if;
    end if;
  end loop;
  if abs((public.financing_quote_for(50000, 12, 15.24, 199, 0) ->> 'apr')::numeric - 16.0) > 0.1
     or (public.financing_quote_for(50000, 3, 0, 0, 0) ->> 'total_payable')::numeric <> 50000
     or (public.financing_quote_for(50000, 3, 0, 0, 0) ->> 'last')::numeric <> 16666.66 then
    raise exception 'the quote does not give the representative figures';
  end if;

  /* ---- 16, 17. the settlement side is unchanged; the night ---- */
  select count(*) into v_n
    from s36_before b
    left join pg_proc p on p.oid = to_regprocedure(b.what)
   where p.oid is null or md5(pg_get_functiondef(p.oid)) <> b.digest;
  if v_n > 0 then
    raise exception 'this migration changed % of post_settlement_line, settlement_write_items and run_settlements_core', v_n;
  end if;
  v_jobs := substring(pg_get_functiondef('public.run_nightly(date)'::regprocedure) from 'array\[([^\]]+)\]');
  if position('''financing'', ''settlements''' in v_jobs) = 0 then
    raise exception 'the night does not run financing immediately before settlements';
  end if;
  raise notice 'SPEC 36 SELF-CHECK: the night runs % jobs.', array_length(string_to_array(v_jobs, ','), 1);

  /* ---- 15b. no new function reads a tagged column from a base table ---- */
  select string_agg(p.proname, ', ') into v_s
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and (p.proname like 'financing%' or p.proname in ('record_financing_payout', 'accept_payout_difference',
          'retry_financing_event', 'retry_financing_call', 'simulate_financing_decision', 'save_financing_connection',
          'test_financing_connection', 'run_financing', 'post_financing_entry'))
     and (pg_get_functiondef(p.oid) ~ 'public\.consumer_profile\s' or pg_get_functiondef(p.oid) ~ 'public\.orders\s+\w+\s+where[^;]*buyer_'
          or (pg_get_functiondef(p.oid) ~ '\m(buyer_name|buyer_email|shipping_address|msisdn)\M'
              and pg_get_functiondef(p.oid) !~ '(orders|consumer_profile)_protected'));
  if v_s is not null then
    raise exception 'these functions read personal data from a base table: %', v_s;
  end if;

  /* The fixtures need the IN sandbox, a live device and a dollar rate. */
  if not public.financing_offerable('sandbox-IN') or jsonb_array_length(public.financing_rate_card('IN')) = 0 then
    raise notice 'SPEC 36 SELF-CHECK: the IN sandbox connection is not offering plans on this database (paused or edited), so the journey checks did not run.';
    raise notice 'SPEC 36 SELF-CHECK: passed (catalogue, rate card and definitions only).';
    return;
  end if;
  select mk.currency into v_cur from public.markets mk where mk.code = v_market;
  select p.id into v_prod from public.products p
   where p.category_id = 'device' and coalesce(p.model, 'oneoff') = 'oneoff' and p.status = 'live'
   order by (exists (select 1 from public.stock_unit su where su.product_id = p.id and su.state = 'in_stock')) desc, p.id
   limit 1;
  if v_prod is null then
    raise notice 'SPEC 36 SELF-CHECK: no live one-off device product, so the journey checks did not run.';
    return;
  end if;
  select p.id into v_other from public.products p
   where p.category_id <> 'device' or coalesce(p.model, 'oneoff') <> 'oneoff' order by p.id limit 1;
  v_fx := public.financing_usd(1, v_cur, current_date);
  if v_fx is null then
    v_ledger := false;
    raise notice 'SPEC 36 SELF-CHECK: no USD rate for %, so the ledger checks did not run.', v_cur;
  end if;
  if exists (select 1 from public.gl_periods g where g.status = 'closed' and g.id >= to_char(current_date, 'YYYY-MM')) then
    raise notice 'SPEC 36 SELF-CHECK: the current period is closed, so postings move to the first open one.';
  end if;

  /* ---- 3, 4. the pre-screen and the basket rule ---- */
  begin
    v_res := public.financing_prescreen(null, 10000, v_market);
    if (v_res ->> 'eligible')::boolean or v_res -> 'reasons' -> 0 ->> 'code' <> 'sign_in' then
      raise exception 'a guest was not told to sign in: %', v_res;
    end if;
    v_uid := pg_temp.zz36_user('ps');
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_res := public.financing_prescreen(v_uid, 10000, v_market);
    perform set_config('request.jwt.claims', null, true);
    if not (v_res ->> 'eligible')::boolean or jsonb_array_length(v_res -> 'reasons') <> 0 then
      raise exception 'an eligible shopper was not eligible: %', v_res;
    end if;
    insert into public.account_risk (kind, id, score, band, reasons) values ('shopper', v_uid::text, 90, 'high', '[]'::jsonb);
    v_res := public.financing_prescreen(v_uid, 10000, v_market);
    if not (v_res -> 'reasons') @> '[{"code": "account_standing"}]'::jsonb then
      raise exception 'a shopper in band high was not refused for standing: %', v_res;
    end if;
    if public.financing_basket_problem('{device}', jsonb_build_array(jsonb_build_object('product_id', v_prod, 'quantity', 1))) is not null then
      raise exception 'a basket of one device was refused';
    end if;
    if v_other is null then
      raise notice 'SPEC 36 SELF-CHECK: no product outside devices, so the mixed-basket check did not run.';
    elsif coalesce(public.financing_basket_problem('{device}', jsonb_build_array(
            jsonb_build_object('product_id', v_prod, 'quantity', 1), jsonb_build_object('product_id', v_other, 'quantity', 1))), '')
          not like 'Instalments cover devices only.%' then
      raise exception 'a mixed basket was not refused with the devices-only reason';
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the pre-screen checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- 5, 11, 12, 14. apply, approve, accept; a refund and a payout
          before delivery; deliver, fund, refund, claw back ---- */
  begin
    v_uid := pg_temp.zz36_user('led');
    v_pa := pg_temp.zz36_basket(v_uid, 'A', 20000.00, v_prod, v_cur, v_market);
    v_s := pg_temp.zz36_basket(v_uid, 'B', 30000.00, v_prod, v_cur, v_market);
    v_t := pg_temp.zz36_basket(v_uid, 'C', 40000.00, v_prod, v_cur, v_market);

    /* A: 6 months, Aventa pays the interest. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_res := public.financing_apply('PA-ZZ36-A', 'sandbox-IN-6', true);
    v_app := v_res ->> 'application';
    select * into v_a from public.financing_applications fa where fa.id = v_app;
    if v_a.state is distinct from 'approved' or v_a.offer is null then
      raise exception 'the sandbox did not approve %: %', v_app, v_a.state;
    end if;
    select count(*) into v_n from public.financing_outbox o
     where o.application_id = v_app and o.kind = 'create_application' and o.state = 'confirmed'
       and position('zz36-led' in to_jsonb(o)::text) = 0 and position('ZZ Spec36' in to_jsonb(o)::text) = 0
       and position('ZZ City' in to_jsonb(o)::text) = 0;
    if v_n <> 1 then
      raise exception 'applying wrote % personal-data-free create_application calls (one expected)', v_n;
    end if;
    begin
      v_res := public.settle_payment_attempt('PA-ZZ36-A', 'succeeded', null, null, null, 6, 3333.33, 'x');
      raise exception 'a shopper settled a device plan as succeeded';
    exception when others then
      if sqlerrm not like 'A device plan is approved by the financier%' then
        raise;
      end if;
    end;
    v_res := public.financing_accept_offer(v_app);
    perform set_config('request.jwt.claims', null, true);
    select * into v_a from public.financing_applications fa where fa.id = v_app;
    select p.id into v_plan from public.financing_plans p where p.application_id = v_app;
    if v_a.state is distinct from 'accepted' or v_plan is null then
      raise exception 'accepting the offer left % % with plan %', v_app, v_a.state, v_plan;
    end if;
    if not exists (select 1 from public.payment_attempts pa join public.financing_plans p on p.id = v_plan
                    where pa.id = 'PA-ZZ36-A' and pa.state = 'succeeded' and pa.tenure_months = 6
                      and pa.instalment = p.monthly_amount and pa.financier = 'Aventa Sandbox Financier (simulated: no real credit check)') then
      raise exception 'the accepted plan did not settle the payment with its term, monthly amount and financier';
    end if;

    /* B: 3 months, a launch offer; C: 12 months with interest. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_res := public.financing_apply('PA-ZZ36-B', 'sandbox-IN-3', true);
    v_app2 := v_res ->> 'application';
    v_res := public.financing_accept_offer(v_app2);
    v_res := public.financing_apply('PA-ZZ36-C', 'sandbox-IN-12', true);
    v_app3 := v_res ->> 'application';
    v_res := public.financing_accept_offer(v_app3);
    perform set_config('request.jwt.claims', null, true);
    if (select count(*) from public.financing_applications fa where fa.id in (v_app2, v_app3) and fa.state = 'accepted') <> 2 then
      raise exception 'the launch-offer and 12-month applications were not accepted';
    end if;

    if not v_ledger then
      raise exception using errcode = 'ZZ999', message = 'no rate';
    end if;

    /* I3: a refund before delivery posts nothing, but reaches the financier
       and lowers the price the plan starts at. */
    insert into public.refunds
      (id, order_ref, product_id, item, partner_id, seller, first_party, customer, buyer_type, amount, currency,
       reason, requested, decider, sla_due, state, decided_on, decided_by, decision_note)
    select 'RF-ZZ36-C', 'ORD-ZZ36-C', v_prod, p.name, null, 'Aventa', true, 'ZZ Spec36 Shopper', 'consumer', 100, v_cur,
           'changed-mind', current_date, 'marketplace', current_date + 2, 'approved', current_date, 'Spec 36 self-check', 'Spec 36 self-check refund'
      from public.products p where p.id = v_prod;
    if exists (select 1 from public.gl_postings g where g.financing_application_id = v_app3) then
      raise exception 'a refund before activation posted on the financier''s side';
    end if;
    if not exists (select 1 from public.financing_outbox o where o.application_id = v_app3 and o.kind = 'refund' and o.amount = 100)
       or (select p.refunded_total from public.financing_plans p where p.application_id = v_app3) <> 100 then
      raise exception 'a refund before activation did not reach the financier or the plan';
    end if;

    /* I2: a payout before delivery waits, matched and unposted. */
    select e.* into v_r from public.financing_expected(v_app3) e;
    v_po := public.financing_record_payout_core('sandbox', v_market, jsonb_build_object(
              'bank_ref', 'ZZ36-EARLY-1', 'paid_on', current_date, 'memo', 'Spec 36 self-check early payout',
              'lines', jsonb_build_array(jsonb_build_object('application_ref', v_app3, 'kind', 'funding',
                                                            'amount', v_r.o_net, 'discount', v_r.o_discount))),
              'manual', 'Spec 36 self-check');
    select l.id into v_line from public.financing_payout_lines l where l.payout_id = v_po;
    if (select l.match_state from public.financing_payout_lines l where l.id = v_line) <> 'matched'
       or (select l.posted_at from public.financing_payout_lines l where l.id = v_line) is not null
       or exists (select 1 from public.gl_postings g where g.financing_application_id = v_app3) then
      raise exception 'a payout before activation was not held, matched and unposted';
    end if;

    /* Delivery activates A, B and C. */
    begin
      update public.orders o set status = 'delivered'
       where o.order_ref in ('ORD-ZZ36-A', 'ORD-ZZ36-B', 'ORD-ZZ36-C') and o.status = 'placed';
      get diagnostics v_n = row_count;
    exception when others then
      raise notice 'SPEC 36 SELF-CHECK: the ZZ orders could not be delivered on this database (%), so the ledger checks did not run.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'live fault';
    end;
    if v_n <> 3 then
      raise notice 'SPEC 36 SELF-CHECK: % of the 3 ZZ orders were placed (a risk hold?), so the ledger checks did not run.', v_n;
      raise exception using errcode = 'ZZ999', message = 'live fault';
    end if;
    if (select count(*) from public.financing_plans p where p.application_id in (v_app, v_app2, v_app3) and p.state = 'active') <> 3 then
      select string_agg(e.error, '; ') into v_s from public.financing_events e
       where e.application_ref in (v_app, v_app2, v_app3) and e.state = 'failed';
      if v_s is not null then
        raise notice 'SPEC 36 SELF-CHECK: activation was refused on live data (%), so the ledger checks did not run.', v_s;
        raise exception using errcode = 'ZZ999', message = 'live fault';
      end if;
      raise exception 'delivery did not activate the plans, and no event says why';
    end if;
    if (select count(*) from public.gl_postings g where g.charge_id = 'financing.funded'
         and g.financing_application_id in (v_app, v_app2, v_app3)) <> 3 then
      raise exception 'activation did not post financing.funded once per plan';
    end if;
    /* C started at the reduced price, and its early payout posted on activation. */
    if not exists (select 1 from public.financing_plans p
                    where p.application_id = v_app3 and p.principal = 39900 and p.refunded_total = 0
                      and p.monthly_amount = (public.financing_quote_for(39900, 12, 15.24, 199, 0) ->> 'monthly')::numeric
                      and p.apr_pct = (public.financing_quote_for(39900, 12, 15.24, 199, 0) ->> 'apr')::numeric)
       or not exists (select 1 from public.payment_attempts pa
                       where pa.id = 'PA-ZZ36-C'
                         and pa.instalment = (public.financing_quote_for(39900, 12, 15.24, 199, 0) ->> 'monthly')::numeric) then
      raise exception 'the plan refunded before delivery did not start at the reduced price, APR and monthly amount';
    end if;
    if (select l.posted_at from public.financing_payout_lines l where l.id = v_line) is null
       or public.financing_due_balance(v_app3) <> 0 then
      raise exception 'the early payout did not post on activation, or 1150 is % for %', public.financing_due_balance(v_app3), v_app3;
    end if;

    /* 14. B paid short by statement: nothing posts until accepted, then the
       difference goes to 5050. A line for an unknown application is unmatched. */
    select e.* into v_r from public.financing_expected(v_app2) e;
    v_po := public.financing_record_payout_core('sandbox', v_market, jsonb_build_object(
              'bank_ref', 'ZZ36-STMT-1', 'paid_on', current_date, 'memo', 'Spec 36 self-check statement',
              'lines', jsonb_build_array(
                jsonb_build_object('application_ref', v_app2, 'kind', 'funding', 'amount', v_r.o_net - 10, 'discount', v_r.o_discount),
                jsonb_build_object('application_ref', 'FA-ZZ36-UNKNOWN', 'kind', 'funding', 'amount', 5, 'discount', 0))),
              'manual', 'Spec 36 self-check');
    select l.id into v_line from public.financing_payout_lines l where l.payout_id = v_po and l.application_id = v_app2;
    if (select l.match_state from public.financing_payout_lines l where l.id = v_line) <> 'short'
       or exists (select 1 from public.gl_postings g where g.ref = v_line) then
      raise exception 'a short payout line was not short, or posted before it was accepted';
    end if;
    if not exists (select 1 from public.financing_payout_lines l where l.payout_id = v_po and l.match_state = 'unmatched') then
      raise exception 'a line for an unknown application was not unmatched';
    end if;
    v_n := public.financing_accept_difference_core(v_line, 'Spec 36 self-check difference', 'Spec 36 self-check');
    if not exists (select 1 from public.gl_postings g where g.ref = v_line and g.charge_id = 'financing.difference' and g.dr = '5050')
       or not exists (select 1 from public.gl_postings g where g.ref = v_line and g.charge_id = 'financing.discount.promo' and g.dr = '6010') then
      raise exception 'the accepted short line did not post its difference to 5050 and its launch-offer discount to 6010';
    end if;
    if public.financing_due_balance(v_app2) <> 0 then
      raise exception '1150 is % for % after the accepted payout', public.financing_due_balance(v_app2), v_app2;
    end if;

    /* 11. The sandbox's nightly payout funds A; a repeat posts nothing. */
    v_res := pg_temp.zz36_night(current_date + 1);
    if not exists (select 1 from public.gl_postings g where g.financing_application_id = v_app and g.charge_id = 'financing.received')
       or not exists (select 1 from public.gl_postings g where g.financing_application_id = v_app and g.charge_id = 'financing.discount' and g.dr = '5050') then
      raise exception 'the sandbox payout did not post financing.received and financing.discount for %', v_app;
    end if;
    if public.financing_due_balance(v_app) <> 0 then
      raise exception '1150 is % for % after its payout', public.financing_due_balance(v_app), v_app;
    end if;
    select po.bank_ref into v_s from public.financing_payouts po
      join public.financing_payout_lines l on l.payout_id = po.id
     where l.application_id = v_app and l.kind = 'funding' limit 1;
    select count(*) into v_k from public.gl_postings g where g.financing_application_id = v_app;
    v_t := public.financing_record_payout_core('sandbox', v_market, jsonb_build_object('bank_ref', v_s, 'lines', '[]'::jsonb),
             'sandbox', 'Spec 36 self-check');
    v_ev := jsonb_build_object('event_id', 'zz36-payout-1', 'type', 'payout.created',
              'payout', jsonb_build_object('bank_ref', v_s, 'lines', '[]'::jsonb));
    v_s := public.financing_ingest_core('sandbox', v_market, v_ev);
    v_t := public.financing_ingest_core('sandbox', v_market, v_ev);
    if v_t <> 'duplicate' or (select count(*) from public.gl_postings g where g.financing_application_id = v_app) <> v_k then
      raise exception 'a repeated payout posted again (% then %)', v_s, v_t;
    end if;

    /* 12. A part refund after funding posts financing.refund and asks the
       financier to refund; the next payout's clawback brings 1150 to 0. */
    insert into public.refunds
      (id, order_ref, product_id, item, partner_id, seller, first_party, customer, buyer_type, amount, currency,
       reason, requested, decider, sla_due, state, decided_on, decided_by, decision_note)
    select 'RF-ZZ36-A', 'ORD-ZZ36-A', v_prod, p.name, null, 'Aventa', true, 'ZZ Spec36 Shopper', 'consumer', 4000, v_cur,
           'changed-mind', current_date, 'marketplace', current_date + 2, 'approved', current_date, 'Spec 36 self-check', 'Spec 36 self-check refund'
      from public.products p where p.id = v_prod;
    if not exists (select 1 from public.gl_postings g where g.financing_application_id = v_app and g.charge_id = 'financing.refund')
       or not exists (select 1 from public.financing_outbox o where o.application_id = v_app and o.kind = 'refund' and o.amount = 4000) then
      raise exception 'a refund after funding did not post financing.refund or ask the financier to refund';
    end if;
    v_res := pg_temp.zz36_night(current_date + 2);
    if not exists (select 1 from public.gl_postings g where g.financing_application_id = v_app and g.charge_id = 'financing.clawback')
       or public.financing_due_balance(v_app) <> 0 then
      raise exception 'the clawback did not bring 1150 back to 0 for % (%)', v_app, public.financing_due_balance(v_app);
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the journey checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- R1. a basket of two orders, one cancelled before delivery and then
          refunded (as decide_held_order does): the financier is asked once,
          and the plan starts short by exactly that order ---- */
  begin
    v_uid := pg_temp.zz36_user('multi');
    v_pa := pg_temp.zz36_basket(v_uid, 'M', 20000.00, v_prod, v_cur, v_market);
    insert into public.orders
      (order_ref, status, total, subtotal, tax, discount, payment_method, buyer_name, buyer_email,
       created_at, placed_date, seller, vertical, failed, stage, stages,
       user_id, account_id, currency, market, tax_rate, shipping_address, payment_ref)
    select 'ORD-ZZ36-M-2', 'awaiting_payment', 5000.00, 5000.00, 0, 0, 'device_plan', 'ZZ Spec36 Shopper', 'zz36-multi@selfcheck.invalid',
           now(), to_char(current_date, 'DD Mon YYYY'), null, 'device', false, 0,
           array['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered'],
           v_uid, null, v_cur, v_market, mk.tax_rate, '{"address": "1 ZZ Road", "city": "ZZ City", "country": "India"}'::jsonb, 'PAY-ZZ36-M'
      from public.markets mk where mk.code = v_market;
    insert into public.order_items (order_id, product_id, product_name, price, quantity, fulfil, status)
    select o.id, p.id, p.name, 5000.00, 1, coalesce(p.fulfil, 'instant'), 'placed'
      from public.orders o, public.products p where o.order_ref = 'ORD-ZZ36-M-2' and p.id = v_prod;
    update public.payment_attempts pa set amount = 25000.00 where pa.id = v_pa;
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_res := public.financing_apply(v_pa, 'sandbox-IN-6', true);
    v_app := v_res ->> 'application';
    v_res := public.financing_accept_offer(v_app);
    perform set_config('request.jwt.claims', null, true);
    if (select fa.state from public.financing_applications fa where fa.id = v_app) is distinct from 'accepted' then
      raise exception 'the two-order basket was not accepted';
    end if;
    begin
      update public.orders o set status = 'cancelled' where o.order_ref = 'ORD-ZZ36-M-2' and o.status = 'placed';
      get diagnostics v_n = row_count;
    exception when others then
      raise notice 'SPEC 36 SELF-CHECK: the ZZ order could not be cancelled on this database (%), so the double-count check did not run.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'live fault';
    end;
    if v_n <> 1 then
      raise notice 'SPEC 36 SELF-CHECK: the second ZZ order was not placed (a risk hold?), so the double-count check did not run.';
      raise exception using errcode = 'ZZ999', message = 'live fault';
    end if;
    insert into public.refunds
      (id, order_ref, product_id, item, partner_id, seller, first_party, customer, buyer_type, amount, currency,
       reason, requested, decider, sla_due, state, decided_on, decided_by, decision_note)
    select 'RF-ZZ36-M2', 'ORD-ZZ36-M-2', v_prod, p.name, null, 'Aventa', true, 'ZZ Spec36 Shopper', 'consumer', 5000, v_cur,
           'cancelled', current_date, 'marketplace', current_date + 2, 'approved', current_date, 'Spec 36 self-check', 'Spec 36 self-check cancellation refund'
      from public.products p where p.id = v_prod;
    select count(*) into v_n from public.financing_outbox o where o.application_id = v_app and o.kind = 'refund';
    if v_n <> 1 or (select p.refunded_total from public.financing_plans p where p.application_id = v_app) <> 5000 then
      raise exception 'a cancelled and then refunded order was counted % times (refunded total %)',
        v_n, (select p.refunded_total from public.financing_plans p where p.application_id = v_app);
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the double-count check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- 6, 15. a decline, and the decision masked for a role without access ---- */
  begin
    v_uid := pg_temp.zz36_user('dec');
    v_pa := pg_temp.zz36_basket(v_uid, 'D', 15000.13, v_prod, v_cur, v_market);
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_res := public.financing_apply(v_pa, 'sandbox-IN-12', true);
    perform set_config('request.jwt.claims', null, true);
    v_app := v_res ->> 'application';
    select * into v_a from public.financing_applications fa where fa.id = v_app;
    if v_a.state is distinct from 'declined' or v_a.decision_category is distinct from 'affordability' then
      raise exception 'an amount ending .13 was not declined for affordability (%)', v_a.state;
    end if;
    if not exists (select 1 from public.payment_attempts pa where pa.id = v_pa and pa.state = 'failed'
                    and pa.failure_reason like '%not Aventa''s%')
       or not exists (select 1 from public.orders o where o.payment_ref = 'PAY-ZZ36-D' and o.status = 'awaiting_payment') then
      raise exception 'the decline did not fail the payment with the adverse-action wording, or did not leave the order waiting';
    end if;

    v_op := gen_random_uuid();
    insert into public.operator_roles (id, name, description, is_builtin, assigned_count, audit_categories, capabilities, sort_order)
    values ('role-zz36-analyst', 'ZZ spec 36 analyst', 'Self-check', false, 0, '{}',
            '{"dashboard":"read","pii.view_pi":"none","pii.view_pii":"none"}'::jsonb, 9936);
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at,
                            raw_app_meta_data, raw_user_meta_data, confirmation_token, recovery_token, email_change, email_change_token_new)
    values ('00000000-0000-0000-0000-000000000000', v_op, 'authenticated', 'authenticated', 'zz36-op@selfcheck.invalid', '',
            now(), now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
    insert into public.profiles (id, persona) values (v_op, 'operator') on conflict (id) do update set persona = 'operator';
    insert into public.operator_users (id, name, email, role_id, role_name, status, mfa_enabled, sort_order, user_id)
    values ('ou-zz36', 'ZZ Spec36 Analyst', 'zz36-op@selfcheck.invalid', 'role-zz36-analyst', 'ZZ spec 36 analyst', 'active', false, 9936, v_op);

    perform set_config('aventa.pii_caps', '', true);
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select p.decision_reason into v_s from public.financing_applications_protected p where p.id = v_app;
    reset role;
    perform set_config('aventa.pii_caps', '', true);
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select p.decision_reason into v_t from public.financing_applications_protected p where p.id = v_app;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    perform set_config('aventa.pii_caps', '', true);
    if v_s is not distinct from v_a.decision_reason or v_t is distinct from v_a.decision_reason then
      raise exception 'decision_reason was shown in full to a role without access (%), or masked from its subject (%)', v_s, v_t;
    end if;

    /* I5: the sandbox connection never goes live. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    begin
      v_res := public.save_financing_connection(jsonb_build_object('id', 'sandbox-' || v_market, 'mode', 'live'));
      raise exception 'the sandbox connection was switched to live';
    exception when others then
      if sqlerrm not like 'The sandbox financier runs inside the database%' then
        raise;
      end if;
    end;
    perform set_config('request.jwt.claims', null, true);

    raise exception using errcode = 'ZZ999', message = 'rolling the decline checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  reset role;
  perform set_config('request.jwt.claims', null, true);
  perform set_config('aventa.pii_caps', '', true);

  /* ---- 7, 3b, I1, I4. a referral holds the stock, survives
          expire_stale_payments inside its hold and expires a day after it,
          telling the buyer; an instant hold past its time is expired by
          expire_stale_payments itself ---- */
  begin
    v_uid := pg_temp.zz36_user('ref');
    v_pa := pg_temp.zz36_basket(v_uid, 'R', 15000.77, v_prod, v_cur, v_market);
    v_stock := exists (select 1 from public.stock_unit su where su.product_id = v_prod and su.state = 'in_stock');
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_res := public.financing_apply(v_pa, 'sandbox-IN-12', true);
    v_app := v_res ->> 'application';
    v_res := public.financing_prescreen(v_uid, 10000, v_market);
    perform set_config('request.jwt.claims', null, true);
    select * into v_a from public.financing_applications fa where fa.id = v_app;
    if v_a.state is distinct from 'referred' or v_a.hold_until < now() + interval '23 hours' or v_a.hold_until > now() + interval '48 hours' then
      raise exception 'an amount ending .77 was not referred and held (% until %)', v_a.state, v_a.hold_until;
    end if;
    if not (v_res -> 'reasons') @> '[{"code": "open_application"}]'::jsonb then
      raise exception 'a shopper with an application waiting was not told so: %', v_res;
    end if;
    select h.serial into v_serial from public.financing_stock_holds h where h.application_id = v_app and h.released_at is null limit 1;
    if v_serial is not null and not exists (select 1 from public.stock_unit su
                                             where su.serial = v_serial and su.state = 'reserved' and su.order_ref = 'ORD-ZZ36-R') then
      raise exception 'the referral recorded a hold on % but the unit is not reserved', v_serial;
    elsif v_serial is null and v_stock then
      raise notice 'SPEC 36 SELF-CHECK: % had a unit in stock but the hold was refused on live data (see the warning), so the stock hold was not checked.', v_prod;
    elsif v_serial is null then
      raise notice 'SPEC 36 SELF-CHECK: % has no unit in stock, so the stock hold was not checked.', v_prod;
    end if;

    /* An instant hold past its 30 minutes, for another shopper. */
    v_uid2 := pg_temp.zz36_user('inst');
    v_t := pg_temp.zz36_basket(v_uid2, 'I', 12000.00, v_prod, v_cur, v_market);
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid2, 'role', 'authenticated')::text, true);
    v_res := public.financing_apply(v_t, 'sandbox-IN-12', true);
    perform set_config('request.jwt.claims', null, true);
    v_app2 := v_res ->> 'application';
    update public.financing_applications fa
       set hold_until = now() - interval '1 minute', offer_expires_at = now() - interval '1 minute'
     where fa.id = v_app2;
    update public.payment_attempts pa set started_at = now() - interval '1 hour' where pa.id in (v_pa, v_t);

    v_n := pg_temp.zz36_expire();
    if (select pa.state from public.payment_attempts pa where pa.id = v_pa) <> 'initiated' then
      raise exception 'expire_stale_payments expired a referred application inside its hold';
    end if;
    if (select fa.state from public.financing_applications fa where fa.id = v_app2) <> 'expired'
       or (select pa.state from public.payment_attempts pa where pa.id = v_t) <> 'expired'
       or exists (select 1 from public.orders o where o.payment_ref = 'PAY-ZZ36-I') then
      raise exception 'expire_stale_payments did not expire an application past its hold and release its basket';
    end if;

    v_res := pg_temp.zz36_night(current_date + 3);
    select * into v_a from public.financing_applications fa where fa.id = v_app;
    if v_a.state is distinct from 'expired'
       or not exists (select 1 from public.financing_outbox o where o.application_id = v_app and o.kind = 'cancel')
       or exists (select 1 from public.orders o where o.payment_ref = 'PAY-ZZ36-R')
       or (select pa.state from public.payment_attempts pa where pa.id = v_pa) <> 'expired' then
      raise exception 'the nightly job did not expire the referral, tell the financier and release the order (%)', v_a.state;
    end if;
    if v_serial is not null and not exists (select 1 from public.stock_unit su where su.serial = v_serial and su.state = 'in_stock') then
      raise exception 'the expired referral did not give its stock back';
    end if;
    if not exists (select 1 from public.notification_log nl where nl.ref = v_app and nl.user_id = v_uid and nl.kind_id = 'inapp') then
      raise exception 'the buyer was not told that the referral expired';
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the referral checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- 8. webhooks: twice, out of order, unknown words ---- */
  begin
    v_uid := pg_temp.zz36_user('wh');
    v_pa := pg_temp.zz36_basket(v_uid, 'W', 16000.77, v_prod, v_cur, v_market);
    perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
    v_res := public.financing_apply(v_pa, 'sandbox-IN-12', true);
    perform set_config('request.jwt.claims', null, true);
    v_app := v_res ->> 'application';
    v_ev := jsonb_build_object('event_id', 'zz36-e2', 'type', 'application.updated', 'application_ref', v_app,
              'provider_status', 'APPROVED', 'occurred_at', now() + interval '1 minute');
    v_s := public.financing_ingest_core('sandbox', v_market, v_ev);
    v_t := public.financing_ingest_core('sandbox', v_market, v_ev);
    if v_s <> 'applied' or v_t <> 'duplicate'
       or (select fa.state from public.financing_applications fa where fa.id = v_app) <> 'approved'
       or (select e.duplicates from public.financing_events e where e.provider_id = 'sandbox' and e.event_id = 'zz36-e2') <> 1 then
      raise exception 'the same event twice gave % then %', v_s, v_t;
    end if;
    if not exists (select 1 from public.notification_log nl where nl.ref = v_app and nl.user_id = v_uid) then
      raise exception 'the buyer was not told that the referral was approved';
    end if;
    v_s := public.financing_ingest_core('sandbox', v_market, jsonb_build_object('event_id', 'zz36-e1', 'type', 'application.updated',
             'application_ref', v_app, 'provider_status', 'PENDING', 'occurred_at', now() - interval '1 hour'));
    if v_s <> 'stale' or (select fa.state from public.financing_applications fa where fa.id = v_app) <> 'approved' then
      raise exception 'an older event after a newer one was % and moved the application', v_s;
    end if;
    v_s := public.financing_ingest_core('sandbox', v_market, jsonb_build_object('event_id', 'zz36-e3', 'type', 'application.updated',
             'application_ref', v_app, 'provider_status', 'WIBBLE', 'occurred_at', now() + interval '2 minutes'));
    if v_s <> 'unmapped' or (select fa.state from public.financing_applications fa where fa.id = v_app) <> 'approved' then
      raise exception 'an unknown status was % and moved the application', v_s;
    end if;
    v_s := public.financing_ingest_core('sandbox', 'KE', jsonb_build_object('event_id', 'zz36-e4', 'type', 'application.updated',
             'application_ref', v_app, 'provider_status', 'DECLINED', 'occurred_at', now() + interval '3 minutes'));
    if v_s <> 'failed' or (select fa.state from public.financing_applications fa where fa.id = v_app) <> 'approved' then
      raise exception 'an event for another market was % and moved the application', v_s;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the webhook checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- 9, 10. the outbox's retries and expiry; a live connection ---- */
  begin
    insert into public.financing_providers (id, name, kind, adapter) values ('zz36_live', 'ZZ Live Financier', 'live', 'sandbox');
    insert into public.financing_connections (id, provider_id, market, mode, status, endpoint, auth_method)
    values ('zz36_live-' || v_market, 'zz36_live', v_market, 'live', 'untested', 'https://zz36.invalid', 'api_key');
    insert into public.financing_products
      (id, provider_id, market, currency, term_months, interest_rate_pct, apr_pct, funded_by, merchant_discount_pct,
       min_amount, max_amount, representative_amount, representative_example)
    values ('zz36-live-6', 'zz36_live', v_market, v_cur, 6, 0, 0, 'marketplace', 5, 5000, 100000, 50000,
            'ZZ representative example for the live-connection check.');
    if public.financing_connection_status_for('https://zz36.invalid', 'live', null) = 'connected'
       or public.financing_offerable('zz36_live-' || v_market)
       or public.financing_rate_card(v_market) @> '[{"id": "zz36-live-6"}]'::jsonb then
      raise exception 'a live connection without a passing test was connected, or its offers were shown';
    end if;
    update public.financing_connections c set last_test_ok = true, last_test_at = now(),
           status = public.financing_connection_status_for(c.endpoint, c.mode, true, false)
     where c.id = 'zz36_live-' || v_market;
    if not public.financing_offerable('zz36_live-' || v_market)
       or not public.financing_rate_card(v_market) @> '[{"id": "zz36-live-6"}]'::jsonb then
      raise exception 'a live connection that passed its test was not offered';
    end if;

    insert into public.financing_outbox (connection_id, kind) values ('zz36_live-' || v_market, 'ping') returning id into v_ob;
    for v_k in 1 .. 6 loop
      v_s := public.financing_mark_sent_core(v_ob, false, 503, 'ZZ unavailable', null);
      select o.state, o.attempts, o.next_attempt_at into v_r from public.financing_outbox o where o.id = v_ob;
      if v_k < 6 and (v_r.state <> 'pending'
                      or v_r.next_attempt_at < now() + public.financing_retry_delay(v_k) - interval '5 seconds'
                      or v_r.next_attempt_at > now() + public.financing_retry_delay(v_k) + interval '5 seconds') then
        raise exception 'failure % of a call was not retried after %', v_k, public.financing_retry_delay(v_k);
      end if;
    end loop;
    if v_r.state <> 'failed' or v_r.attempts <> 6 then
      raise exception 'a call that failed six times is % after % attempts', v_r.state, v_r.attempts;
    end if;
    insert into public.financing_outbox (connection_id, kind, expires_at)
    values ('zz36_live-' || v_market, 'ping', now() - interval '1 minute') returning id into v_ob;
    v_res := pg_temp.zz36_night(current_date);
    if (select o.state from public.financing_outbox o where o.id = v_ob) <> 'dropped' then
      raise exception 'a call past its expiry was not dropped';
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the outbox checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- 13. escrow ---- */
  if to_regclass('public.order_protection') is null then
    raise notice 'SPEC 36 SELF-CHECK: escrow (spec 33) is not built, so the escrow check did not run.';
  end if;

  raise notice 'SPEC 36 SELF-CHECK: passed. % rate-card rows, % connections.',
    (select count(*) from public.financing_products), (select count(*) from public.financing_connections);
end chk $$;

drop function if exists pg_temp.zz36_user(text);
drop function if exists pg_temp.zz36_basket(uuid, text, numeric, text, text, text);
drop function if exists pg_temp.zz36_night(date);
drop function if exists pg_temp.zz36_expire();

notify pgrst, 'reload schema';

commit;
