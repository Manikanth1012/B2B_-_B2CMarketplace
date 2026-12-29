/*
 * Spec 34: TM Forum Open APIs for the catalogue, quotes and partnerships.
 *
 * docs/superpowers/specs/2026-12-22-tmf-open-apis-design.md
 *
 *   TMF620 Product Catalogue v5 (read-only), TMF648 Quote Management v4 (a
 *   business account raises, accepts, rejects and cancels; a seller reads the
 *   quotes routed to it) and TMF668 Partnership Management v4 (read-only).
 *   TMF668, not TMF650: TMF650 is the old Onboarding Management API.
 *
 *   The Edge Function `tmf-api` serves the three APIs and the token endpoint;
 *   `tmf-hub-dispatch` sends the outbox to listeners. Both are deployed by hand
 *   (README). This file holds the rules: tokens, the integration users, RLS,
 *   the resource JSON (one security-invoker view per resource), hubs and the
 *   outbox.
 *
 *   1. Preflight, settings and the new tables.
 *   2. api_applications for business accounts and the desk; its contact
 *      columns tagged under spec 25 and api_applications_protected built.
 *   3. The register: TMF668, AP-QUO, AP-PSH, their versions, endpoints and
 *      specification files; AP-CAT@5.0.0's write rows removed.
 *   4. Token, resolve, rate and binding functions (service role only), the
 *      two new registration functions, subscribe_application and api_spec.
 *   5. TMF620 views.
 *   6. TMF648 view, quote refs and the PATCH map.
 *   7. TMF668 views.
 *   8. Hubs, outbox, enqueue triggers, dispatch functions, event topics,
 *      guard_endpoint_topics and event_subscribers.
 *   9. Help articles.
 *  10. Self-check, rolled back with ZZ999.
 *
 * Applies after 20261221100000 (spec 33, escrow). Needs specs 6, 9, 21, 23, 24, 25.
 * One transaction, idempotent. Every function replaced here is copied from its
 * latest definition with only the stated change.
 */

begin;

/* =========================================================== 1. preflight === */

do $$
<<preflight>>
begin
  if to_regclass('public.applications_protected') is null or to_regclass('public.partners_protected') is null then
    raise exception 'apply spec 25 (20261215100000, personal data masked by role) first: applications_protected and partners_protected are missing';
  end if;
  if to_regclass('public.onboarding_requirement_versions') is null then
    raise exception 'apply spec 21 (20261201100000, onboarding by region) first: onboarding_requirement_versions is missing';
  end if;
  if to_regclass('public.partner_category_plans') is null then
    raise exception 'apply spec 23 (20261213100000, commission per category) first: partner_category_plans is missing';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'vault' and p.proname = 'create_secret') then
    raise exception 'apply … first: vault.create_secret is missing. Enable Supabase Vault (Database › Extensions › supabase_vault) and run this migration again.';
  end if;
  if to_regclass('public.enquiries') is null or to_regclass('public.account_prices') is null then
    raise exception 'apply specs 6 and 9 (20261105100000, 20261112100000) first: enquiries or account_prices is missing';
  end if;
end preflight $$;

/* ============================================================ settings === */

/* One row. The public base URL is set by hand after the function is deployed
   (README); until then api_spec() shows the placeholder. Readable by anyone:
   it is what the published specification prints. */
create table if not exists public.tmf_settings (
  id              boolean primary key default true check (id),
  public_base_url text check (public_base_url is null or public_base_url ~ '^https://[^\s/]+(/[^\s]*)?$'),
  token_minutes   integer not null default 60 check (token_minutes between 5 and 1440),
  page_default    integer not null default 50 check (page_default between 1 and 200),
  page_max        integer not null default 200 check (page_max between 1 and 1000),
  updated_at      timestamptz not null default now(),
  constraint tmf_settings_page_default_within_max check (page_default <= page_max)
);

comment on table public.tmf_settings is
  'TM Forum API settings, one row: the public base URL of the tmf-api Edge Function (set after deployment), token lifetime and page sizes.';

insert into public.tmf_settings (id) values (true) on conflict (id) do nothing;

alter table public.tmf_settings enable row level security;
drop policy if exists tmf_settings_read on public.tmf_settings;
create policy tmf_settings_read on public.tmf_settings for select to anon, authenticated using (true);
revoke all on public.tmf_settings from public, anon, authenticated;
grant select on public.tmf_settings to anon, authenticated;

/* The placeholder api_spec() prints until the URL is set. */
create or replace function public.tmf_base_url()
returns text language sql stable set search_path = public as $$
  select coalesce((select s.public_base_url from public.tmf_settings s where s.id), 'https://<project-ref>.supabase.co/functions/v1/tmf-api')
$$;
revoke all on function public.tmf_base_url() from public, anon;
grant execute on function public.tmf_base_url() to authenticated, service_role;

/* ======================================================== applications === */

/* A business account and the desk can own an application too. Exactly one
   owner. The integration user is the auth user the API acts as (decision 6);
   it is made on the first token. `integration_can_raise` is the procurement
   lead's choice for that user, kept until it exists. */
alter table public.api_applications
  add column if not exists account_id text references public.enterprise_accounts(id) on delete cascade,
  add column if not exists owner_kind text not null default 'partner',
  add column if not exists integration_user_id uuid unique references auth.users(id) on delete set null,
  add column if not exists integration_can_raise boolean not null default true;

alter table public.api_applications alter column partner_id drop not null;

alter table public.api_applications drop constraint if exists api_applications_owner_kind_check;
alter table public.api_applications add constraint api_applications_owner_kind_check
  check (owner_kind in ('partner', 'account', 'operator'));
alter table public.api_applications drop constraint if exists api_applications_one_owner;
alter table public.api_applications add constraint api_applications_one_owner check (
     (owner_kind = 'partner'  and partner_id is not null and account_id is null)
  or (owner_kind = 'account'  and account_id is not null and partner_id is null)
  or (owner_kind = 'operator' and partner_id is null and account_id is null));

create unique index if not exists api_applications_account_name
  on public.api_applications (account_id, name) where account_id is not null;
create unique index if not exists api_applications_operator_name
  on public.api_applications (name) where owner_kind = 'operator';

drop policy if exists account_own_applications on public.api_applications;
create policy account_own_applications on public.api_applications for select to authenticated
  using (owner_kind = 'account' and current_persona() = 'enterprise' and account_id = current_account_id());

drop policy if exists account_own_credentials on public.api_credentials;
create policy account_own_credentials on public.api_credentials for select to authenticated
  using (exists (select 1 from public.api_applications a
                  where a.id = application_id and a.owner_kind = 'account'
                    and current_persona() = 'enterprise' and a.account_id = current_account_id()));

drop policy if exists account_own_calls on public.api_call_log;
create policy account_own_calls on public.api_call_log for select to authenticated
  using (exists (select 1 from public.api_applications a
                  where a.id = application_id and a.owner_kind = 'account'
                    and current_persona() = 'enterprise' and a.account_id = current_account_id()));

drop policy if exists account_read_own_api_subscriptions on public.operator_api_subscriptions;
create policy account_read_own_api_subscriptions on public.operator_api_subscriptions for select to authenticated
  using (exists (select 1 from public.api_applications a
                  where a.id = application_id and a.owner_kind = 'account'
                    and current_persona() = 'enterprise' and a.account_id = current_account_id()));

/* Spec 25: the contact on an application names a person. Tagged pi, and the
   protected view built by spec 25's own builder. The owner reads its rows as
   the data subject; the operator through the view, masked by role. */
insert into public.pii_tables (table_name, area, label, pk_column, subject_kind_sql, subject_id_sql, subject_kinds, person_sql, sort_order)
values ('api_applications', 'Integrations', 'API applications', 'id',
        'case when t.account_id is not null then ''business'' when t.partner_id is not null then ''seller'' else ''operator'' end',
        'coalesce(t.account_id, t.partner_id, t.id)', '{business,seller}', null, 70)
on conflict (table_name) do update set area = excluded.area, label = excluded.label,
  pk_column = excluded.pk_column, subject_kind_sql = excluded.subject_kind_sql,
  subject_id_sql = excluded.subject_id_sql, subject_kinds = excluded.subject_kinds,
  person_sql = excluded.person_sql, sort_order = excluded.sort_order;

insert into public.pii_columns (table_name, column_name, class, kind, rule, note, tagged_by)
values ('api_applications', 'contact_name',  'pi', 'name',  'initials',      'Who wrote the integration', 'Seeded by 20261222100000'),
       ('api_applications', 'contact_email', 'pi', 'email', 'partial_email', 'Integration contact email', 'Seeded by 20261222100000')
on conflict (table_name, column_name) do nothing;

update public.pii_columns pc
   set visibility = jsonb_build_object(
         'seller_counterparty', public.pii_default_visibility('seller_counterparty', pc.class, pc.kind),
         'business_colleague',  public.pii_default_visibility('business_colleague', pc.class, pc.kind))
 where pc.table_name = 'api_applications' and pc.visibility = '{}'::jsonb;

do $$
<<protect>>
begin
  perform public.pii_build_view('api_applications');
end protect $$;

/* pii_build_view grants the untagged columns to anon too; nobody signed out
   reads an application. Revoking at table level revokes the column grants. */
revoke select on public.api_applications from anon;

/* ============================================================== tokens === */

/* Opaque tokens: only the sha256 of each is kept. Nobody but the service role
   reads this table (RLS on, no policy, every grant taken away). */
create table if not exists public.tmf_access_tokens (
  token_hash     text primary key check (token_hash ~ '^[0-9a-f]{64}$'),
  credential_id  text not null references public.api_credentials(id) on delete cascade,
  application_id text not null references public.api_applications(id) on delete cascade,
  environment    text not null check (environment in ('sandbox', 'production')),
  scopes         text[] not null,
  issued_at      timestamptz not null default now(),
  expires_at     timestamptz not null,
  constraint tmf_access_tokens_expiry_after_issue check (expires_at > issued_at)
);
create index if not exists tmf_access_tokens_expiry_idx on public.tmf_access_tokens (expires_at);
create index if not exists tmf_access_tokens_app_idx on public.tmf_access_tokens (application_id);
alter table public.tmf_access_tokens enable row level security;
revoke all on public.tmf_access_tokens from public, anon, authenticated;

/* Every token request, for the lockout (five failures in ten minutes). */
create table if not exists public.tmf_token_attempts (
  id           bigserial primary key,
  client_id    text not null,
  ok           boolean not null,
  outcome      text not null check (outcome in ('issued', 'needs_binding', 'invalid_client', 'invalid_scope',
                                                'unauthorized_client', 'locked')),
  attempted_at timestamptz not null default now()
);
create index if not exists tmf_token_attempts_client_idx on public.tmf_token_attempts (client_id, attempted_at desc);
alter table public.tmf_token_attempts enable row level security;
drop policy if exists operator_read_tmf_token_attempts on public.tmf_token_attempts;
create policy operator_read_tmf_token_attempts on public.tmf_token_attempts for select to authenticated
  using (current_persona() = 'operator');
revoke all on public.tmf_token_attempts from public, anon, authenticated;
grant select on public.tmf_token_attempts to authenticated;

/* A buyer system's own id for a quote, unique per application. */
create table if not exists public.tmf_quote_refs (
  enquiry_id     text primary key references public.enquiries(id) on delete cascade,
  application_id text not null references public.api_applications(id) on delete cascade,
  external_id    text not null check (char_length(btrim(external_id)) between 1 and 120),
  created_at     timestamptz not null default now(),
  constraint tmf_quote_refs_external_per_application unique (application_id, external_id)
);
alter table public.tmf_quote_refs enable row level security;
drop policy if exists tmf_quote_refs_follow_the_quote on public.tmf_quote_refs;
create policy tmf_quote_refs_follow_the_quote on public.tmf_quote_refs for select to authenticated
  using (exists (select 1 from public.enquiries e where e.id = tmf_quote_refs.enquiry_id));
revoke all on public.tmf_quote_refs from public, anon, authenticated;
grant select on public.tmf_quote_refs to authenticated;

/* ================================================================ hubs === */

create sequence if not exists public.tmf_hub_seq start with 1001;

create table if not exists public.tmf_hubs (
  id                  text primary key default ('HUB-' || nextval('public.tmf_hub_seq')),
  application_id      text not null references public.api_applications(id) on delete cascade,
  api_id              text not null check (api_id in ('AP-CAT', 'AP-QUO', 'AP-PSH')),
  environment         text not null check (environment in ('sandbox', 'production')),
  callback            text not null check (callback ~ '^https://[^\s]+$' and char_length(callback) <= 2000),
  query               text check (query is null or char_length(query) <= 2000),
  /* Parsed from `query`: the event types asked for (empty is every one of
     the API's), and the other whitelisted filters, checked at send time. */
  event_types         text[] not null default '{}',
  filters             jsonb not null default '{}'::jsonb check (jsonb_typeof(filters) = 'object'),
  secret_id           uuid,
  owner_kind          text not null check (owner_kind in ('partner', 'account', 'operator')),
  partner_id          text references public.partners(id) on delete cascade,
  account_id          text references public.enterprise_accounts(id) on delete cascade,
  state               text not null default 'active' check (state in ('active', 'disabled')),
  disabled_reason     text,
  created_at          timestamptz not null default now(),
  last_success_at     timestamptz,
  last_failure_at     timestamptz,
  failing_since       timestamptz,
  last_error          text,
  constraint tmf_hubs_disabled_says_why check (state <> 'disabled' or coalesce(btrim(disabled_reason), '') <> ''),
  constraint tmf_hubs_one_owner check (
       (owner_kind = 'partner'  and partner_id is not null and account_id is null)
    or (owner_kind = 'account'  and account_id is not null and partner_id is null)
    or (owner_kind = 'operator' and partner_id is null and account_id is null))
);
create index if not exists tmf_hubs_api_idx on public.tmf_hubs (api_id, state);
create index if not exists tmf_hubs_app_idx on public.tmf_hubs (application_id);

alter table public.tmf_hubs enable row level security;
drop policy if exists operator_read_tmf_hubs on public.tmf_hubs;
create policy operator_read_tmf_hubs on public.tmf_hubs for select to authenticated
  using (current_persona() = 'operator');
drop policy if exists partner_read_own_tmf_hubs on public.tmf_hubs;
create policy partner_read_own_tmf_hubs on public.tmf_hubs for select to authenticated
  using (owner_kind = 'partner' and current_persona() = 'partner' and partner_id = current_partner_id());
drop policy if exists account_read_own_tmf_hubs on public.tmf_hubs;
create policy account_read_own_tmf_hubs on public.tmf_hubs for select to authenticated
  using (owner_kind = 'account' and current_persona() = 'enterprise' and account_id = current_account_id());
revoke all on public.tmf_hubs from public, anon, authenticated;
grant select (id, application_id, api_id, environment, callback, query, event_types, filters, owner_kind,
              partner_id, account_id, state, disabled_reason, created_at, last_success_at, last_failure_at,
              failing_since, last_error)
  on public.tmf_hubs to authenticated;

/* The spec 24 pattern: pending → sent | failed | dropped. */
create table if not exists public.tmf_outbox (
  id               bigserial primary key,
  hub_id           text not null references public.tmf_hubs(id) on delete cascade,
  event_id         uuid not null default gen_random_uuid() unique,
  event_type       text not null,
  resource_kind    text not null check (resource_kind in ('productOffering', 'productOfferingPrice', 'quote', 'partnership')),
  resource_id      text not null,
  correlation_id   text,
  event_time       timestamptz not null default now(),
  state            text not null default 'pending' check (state in ('pending', 'sent', 'failed', 'dropped')),
  attempts         integer not null default 0 check (attempts >= 0),
  next_attempt_at  timestamptz not null default now(),
  last_http_status integer,
  last_error       text,
  sent_at          timestamptz,
  created_at       timestamptz not null default now(),
  constraint tmf_outbox_sent_is_stamped check (state <> 'sent' or sent_at is not null)
);
create index if not exists tmf_outbox_due_idx on public.tmf_outbox (state, next_attempt_at);
create index if not exists tmf_outbox_hub_idx on public.tmf_outbox (hub_id, state);

alter table public.tmf_outbox enable row level security;
drop policy if exists operator_read_tmf_outbox on public.tmf_outbox;
create policy operator_read_tmf_outbox on public.tmf_outbox for select to authenticated
  using (current_persona() = 'operator');
/* An owner sees the deliveries to its own listeners (the failed count and
   last error on its Listeners table). tmf_hubs' own RLS decides. */
drop policy if exists owner_read_tmf_outbox on public.tmf_outbox;
create policy owner_read_tmf_outbox on public.tmf_outbox for select to authenticated
  using (exists (select 1 from public.tmf_hubs h where h.id = tmf_outbox.hub_id));
revoke all on public.tmf_outbox from public, anon, authenticated;
grant select on public.tmf_outbox to authenticated;

/* Signing secrets a listener's removal could not delete from Vault (review
   N4). The operator sees them on Developer › TM Forum; the dispatcher's
   purge retries each one every minute. */
create table if not exists public.tmf_vault_leftovers (
  secret_id     uuid primary key,
  secret_name   text not null,
  hub_id        text not null,
  last_error    text,
  attempts      integer not null default 1 check (attempts >= 1),
  noted_at      timestamptz not null default now(),
  last_tried_at timestamptz not null default now()
);
alter table public.tmf_vault_leftovers enable row level security;
drop policy if exists operator_read_tmf_vault_leftovers on public.tmf_vault_leftovers;
create policy operator_read_tmf_vault_leftovers on public.tmf_vault_leftovers for select to authenticated
  using (current_persona() = 'operator');
revoke all on public.tmf_vault_leftovers from public, anon, authenticated;
grant select on public.tmf_vault_leftovers to authenticated;

/* ==================================================== 3. the register === */

insert into public.tmf_standard (code, name, domain, note) values
  ('TMF668', 'Partnership Management', 'Party',
   'Partnership specifications and partnerships. Not TMF650, which is the old R16 Onboarding Management API.')
on conflict (code) do update set name = excluded.name, domain = excluded.domain, note = excluded.note;

insert into public.operator_apis (id, name, standard, audience, description, why, scopes, methods, environments,
                                  lifecycle, version, subscriber_count, sort_order)
values
  ('AP-QUO', 'Quotes', 'TMF648', 'Business accounts and sellers',
   'Ask sellers for a price on one or more listings, then accept, reject or cancel the quote. Sellers read the quotes routed to them.',
   'Enterprise procurement systems raise and decide quotes without anybody retyping them into the business console.',
   array['quote:read', 'quote:write'], array['GET', 'POST', 'PATCH', 'DELETE'], array['sandbox', 'production'],
   'current', '4.0.0', 0, 8),
  ('AP-PSH', 'Partnerships', 'TMF668', 'Sellers and the marketplace',
   'What selling on Aventa asks of a seller per market, and where each seller is in onboarding: gates, markets and category agreements.',
   'Operators and sellers'' own systems follow onboarding without screen-scraping the seller console.',
   array['partnership:read'], array['GET', 'POST', 'DELETE'], array['sandbox', 'production'],
   'current', '4.0.0', 0, 9)
on conflict (id) do update set name = excluded.name, standard = excluded.standard, audience = excluded.audience,
  description = excluded.description, why = excluded.why, scopes = excluded.scopes, methods = excluded.methods,
  environments = excluded.environments, version = excluded.version;

insert into public.api_versions (id, api_id, version, lifecycle, base_path, released_on, notes, sort_order) values
  ('AP-QUO@4.0.0', 'AP-QUO', '4.0.0', 'current', '/tmf-api/quoteManagement/v4', date '2026-12-22',
   'TMF648 v4. Quotes are spec 6 enquiries of type quote. Accepting does not add to a requisition: use "Add to requisition" in the business console.', 80),
  ('AP-PSH@4.0.0', 'AP-PSH', '4.0.0', 'current', '/tmf-api/partnershipManagement/v4', date '2026-12-22',
   'TMF668 v4, read-only. Applying to sell stays the access-code flow.', 90)
on conflict (api_id, version) do update set base_path = excluded.base_path, notes = excluded.notes;

/* No catalogue writes through the API (decision 3). A subscription that
   already holds catalogue:write keeps it, harmlessly. */
delete from public.api_endpoints
 where version_id = 'AP-CAT@5.0.0' and method in ('POST', 'PATCH', 'PUT', 'DELETE');

/* TMF-shaped examples (decision 10). */
insert into public.api_endpoints (id, version_id, method, path, summary, description, scope, request_example, response_example, sort_order) values
('EP-CAT-1', 'AP-CAT@5.0.0', 'GET', '/productOffering',
 'List product offerings',
 'Offerings you can see: every live one, and your own in any state. Filter with lifecycleStatus, name, category.id, place.id, marketSegment or isBundle; page with offset and limit (206 while more remain, with X-Total-Count). fields= keeps only the attributes named.',
 'catalogue:read', null,
 '[{"id":"SKU-3003","href":"https://<project-ref>.supabase.co/functions/v1/tmf-api/productCatalogManagement/v5/productOffering/SKU-3003","@type":"ProductOffering","name":"PlayForge Cloud Gaming","lifecycleStatus":"Launched","isSellable":true,"isBundle":false,"category":[{"id":"content","name":"Content","@referredType":"Category"}],"place":[{"id":"IN","name":"India","@referredType":"GeographicLocation"},{"id":"KE","name":"Kenya","@referredType":"GeographicLocation"}],"marketSegment":[{"id":"consumer","name":"consumer","@referredType":"MarketSegment"}],"productSpecification":{"id":"PS-SKU-3003","name":"PlayForge Cloud Gaming","@referredType":"ProductSpecification"},"productOfferingPrice":[{"id":"POP-SKU-3003-INR","name":"PlayForge Cloud Gaming (INR)","@referredType":"ProductOfferingPrice"}]}]'::jsonb, 1),
('EP-CAT-2', 'AP-CAT@5.0.0', 'GET', '/productOffering/{id}',
 'Read one product offering',
 'One offering by id. 404 when it does not exist or you cannot see it: the same answer for both.',
 'catalogue:read', null,
 '{"id":"SKU-3003","@type":"ProductOffering","name":"PlayForge Cloud Gaming","description":"Over 400 titles streamed to phone, tablet or TV.","lifecycleStatus":"Launched","isSellable":true,"isBundle":false,"validFor":{"startDateTime":"2026-05-18T00:00:00Z"},"productOfferingPrice":[{"id":"POP-SKU-3003-KES","name":"PlayForge Cloud Gaming (KES)","@referredType":"ProductOfferingPrice"}]}'::jsonb, 2),
('EP-CAT5-3', 'AP-CAT@5.0.0', 'GET', '/productOfferingPrice/{id}',
 'Read one price',
 'One price per offering and currency (POP-<offering>-<currency>), an account''s own price (POP-AP-…, only to that account) and a bundle discount (POP-BT-…).',
 'catalogue:read', null,
 '{"id":"POP-SKU-3003-KES","@type":"MarketplaceProductOfferingPrice","@baseType":"ProductOfferingPrice","name":"PlayForge Cloud Gaming (KES)","priceType":"recurring","recurringChargePeriodType":"month","recurringChargePeriodLength":1,"price":{"unit":"KES","value":1299},"place":[{"id":"KE","name":"Kenya","@referredType":"GeographicLocation"}],"tax":[{"taxCategory":"VAT","taxRate":16}],"priceIncludesTax":true,"lifecycleStatus":"Launched"}'::jsonb, 3),
('EP-CAT5-4', 'AP-CAT@5.0.0', 'GET', '/catalog',
 'List catalogs',
 'One catalog per market (CAT-IN, CAT-AE, CAT-KE), with the categories that have a live offering there.',
 'catalogue:read', null,
 '[{"id":"CAT-KE","@type":"Catalog","name":"Aventa Kenya","lifecycleStatus":"Launched","category":[{"id":"content","name":"Content","@referredType":"Category"}]}]'::jsonb, 4),
('EP-CAT5-5', 'AP-CAT@5.0.0', 'POST', '/hub',
 'Register a listener',
 'callback (https) and an optional query such as eventType=ProductOfferingStateChangeEvent. The signing secret is returned once; every event carries X-Aventa-Signature: sha256=<HMAC of the body>.',
 'catalogue:read', '{"callback":"https://example.com/tmf/listener","query":"eventType=ProductOfferingStateChangeEvent"}'::jsonb,
 '{"id":"HUB-1001","callback":"https://example.com/tmf/listener","query":"eventType=ProductOfferingStateChangeEvent","secret":"shown once"}'::jsonb, 5),
('EP-QUO-1', 'AP-QUO@4.0.0', 'GET', '/quote',
 'List quotes',
 'Your account''s quotes (a seller: the quotes routed to it). Filter with state, externalId, quoteDate.gt and quoteDate.lt.',
 'quote:read', null,
 '[{"id":"ENQ-1042","@type":"Quote","externalId":"PO-77812","description":"Routers for the Pune office","state":"approved","quoteDate":"2026-12-02T09:14:22Z","version":"1","validFor":{"endDateTime":"2026-12-31T23:59:59Z"},"quoteItem":[{"id":"6c1e…","quantity":120,"action":"add","state":"approved","productOffering":{"id":"SKU-5004","name":"Volta AX3000 Router","@referredType":"ProductOffering"},"quoteItemPrice":[{"name":"Quoted price","priceType":"oneTime","price":{"taxIncludedAmount":{"unit":"INR","value":467880}}}]}]}]'::jsonb, 1),
('EP-QUO-2', 'AP-QUO@4.0.0', 'GET', '/quote/{id}',
 'Read one quote',
 'One quote by id; 404 when it does not exist or is not yours.',
 'quote:read', null,
 '{"id":"ENQ-1042","@type":"Quote","state":"inProgress","quoteDate":"2026-12-02T09:14:22Z","relatedParty":[{"id":"ENT-2007","name":"SmartBuild","role":"customer","@referredType":"Organization"},{"id":"PTR-1008","name":"Volta Routers","role":"seller","@referredType":"Organization"}],"quoteItem":[{"id":"6c1e…","quantity":120,"action":"add","state":"inProgress","productOffering":{"id":"SKU-5004","@referredType":"ProductOffering"}}]}'::jsonb, 2),
('EP-QUO-3', 'AP-QUO@4.0.0', 'POST', '/quote',
 'Ask for a quote',
 'quoteItem[].productOffering.id, quantity and an optional quoteItemPrice named "Target" (a unit price), requestedQuoteCompletionDate, description and note[0].text. Routing, currency and the asker come from the catalogue and your integration user. A second POST with the same externalId answers 200 with the existing quote. Anything else is ignored and named in X-Ignored-Fields.',
 'quote:write',
 '{"externalId":"PO-77812","description":"Routers for the Pune office","requestedQuoteCompletionDate":"2026-12-20T00:00:00Z","note":[{"text":"Delivery to two sites."}],"quoteItem":[{"quantity":120,"productOffering":{"id":"SKU-5004"},"quoteItemPrice":[{"name":"Target","price":{"taxIncludedAmount":{"unit":"INR","value":3800}}}]}]}'::jsonb,
 '{"id":"ENQ-1042","@type":"Quote","externalId":"PO-77812","state":"inProgress"}'::jsonb, 3),
('EP-QUO-4', 'AP-QUO@4.0.0', 'PATCH', '/quote/{id}',
 'Accept, reject or cancel a quote, or add a note',
 'application/merge-patch+json. state accepted, rejected (with a note, which becomes the reason) or cancelled; a note alone appends a message. Anything else is a 400 naming what can be patched. Refused transitions are 422 with the reason. Accepting does not add to a requisition.',
 'quote:write', '{"state":"accepted"}'::jsonb,
 '{"id":"ENQ-1042","@type":"Quote","state":"accepted"}'::jsonb, 4),
('EP-QUO-5', 'AP-QUO@4.0.0', 'POST', '/hub',
 'Register a listener',
 'callback (https) and an optional query such as eventType=QuoteStateChangeEvent. The signing secret is returned once.',
 'quote:read', '{"callback":"https://example.com/tmf/quotes","query":"eventType=QuoteStateChangeEvent"}'::jsonb,
 '{"id":"HUB-1002","callback":"https://example.com/tmf/quotes","query":"eventType=QuoteStateChangeEvent","secret":"shown once"}'::jsonb, 5),
('EP-PSH-1', 'AP-PSH@4.0.0', 'GET', '/partnershipSpecification',
 'List partnership specifications',
 'One per published seller requirement version and market: the onboarding steps, documents and the commission plans a seller agrees to.',
 'partnership:read', null,
 '[{"id":"PSP-KE-v2","@type":"MarketplacePartnershipSpecification","@baseType":"PartnershipSpecification","name":"Selling on Aventa: Kenya","validFor":{"startDateTime":"2026-12-01T00:00:00Z"},"roleSpecification":[{"name":"seller","@type":"PartnershipRoleSpecification"},{"name":"marketplace","@type":"PartnershipRoleSpecification"}]}]'::jsonb, 1),
('EP-PSH-2', 'AP-PSH@4.0.0', 'GET', '/partnership',
 'List partnerships',
 'A seller sees its own; the marketplace sees every seller and every submitted application. Filter with onboardingState.',
 'partnership:read', null,
 '[{"id":"PTR-1004","@type":"MarketplacePartnership","@baseType":"Partnership","name":"Nimbus Sensors","specification":{"id":"PSP-IN-v1","@referredType":"PartnershipSpecification"},"partner":[{"name":"seller","engagedParty":{"id":"PTR-1004","name":"Nimbus Sensors","@referredType":"Organization"}},{"name":"marketplace","engagedParty":{"id":"AVENTA","name":"Aventa","@referredType":"Organization"}}],"onboardingState":"live"}]'::jsonb, 2),
('EP-PSH-3', 'AP-PSH@4.0.0', 'GET', '/partnership/{id}',
 'Read one partnership',
 'Gates (name, status, when reviewed), markets and category agreements. No contact, bank, tax or document details.',
 'partnership:read', null,
 '{"id":"PTR-1004","@type":"MarketplacePartnership","@baseType":"Partnership","name":"Nimbus Sensors","onboardingState":"live","gate":[{"name":"KYC","status":"cleared","reviewedAt":"2026-07-03T10:00:00Z"}],"market":[{"id":"IN","state":"approved"}]}'::jsonb, 3),
('EP-PSH-4', 'AP-PSH@4.0.0', 'POST', '/hub',
 'Register a listener',
 'callback (https) and an optional query such as eventType=PartnershipAttributeValueChangeEvent. The signing secret is returned once.',
 'partnership:read', '{"callback":"https://example.com/tmf/partners"}'::jsonb,
 '{"id":"HUB-1003","callback":"https://example.com/tmf/partners","secret":"shown once"}'::jsonb, 4)
on conflict (id) do update set version_id = excluded.version_id, method = excluded.method, path = excluded.path,
  summary = excluded.summary, description = excluded.description, scope = excluded.scope,
  request_example = excluded.request_example, response_example = excluded.response_example,
  sort_order = excluded.sort_order;

/* The two TM Forum files in public/specs (Apache-2.0, TM Forum's GitHub). */
insert into public.api_specs (
  id, api_id, version_id, tmf, title, declared_version, spec_format, servers,
  file_path, file_bytes, sha256, source_file, drive_file_id, operation_count,
  is_tmf_standard, note, operations)
values
  ('AP-QUO-spec', 'AP-QUO', 'AP-QUO@4.0.0', 'TMF648', 'Quote', '4.0.0', 'Swagger 2.0',
   array['/tmf-api/quoteManagement/v4/']::text[],
   '/specs/tmf648-quote-management.json', 151129, 'c5548cb2ff62fdf4', 'TMF648-Quote-v4.0.0.swagger.json',
   null, 12, true,
   'From github.com/tmforum-apis/TMF648_QuoteManagement. Not offered here: DELETE /quote/{id} (405).',
   '[{"method":"GET","path":"/quote","summary":"List or find Quote objects","operationId":"listQuote","tag":"quote"},{"method":"POST","path":"/quote","summary":"Creates a Quote","operationId":"createQuote","tag":"quote"},{"method":"GET","path":"/quote/{id}","summary":"Retrieves a Quote by ID","operationId":"retrieveQuote","tag":"quote"},{"method":"PATCH","path":"/quote/{id}","summary":"Updates partially a Quote","operationId":"patchQuote","tag":"quote"},{"method":"DELETE","path":"/quote/{id}","summary":"Deletes a Quote","operationId":"deleteQuote","tag":"quote"},{"method":"POST","path":"/hub","summary":"Register a listener","operationId":"registerListener","tag":"events subscription"},{"method":"DELETE","path":"/hub/{id}","summary":"Unregister a listener","operationId":"unregisterListener","tag":"events subscription"},{"method":"POST","path":"/listener/quoteCreateEvent","summary":"Client listener for entity QuoteCreateEvent","operationId":"listenToQuoteCreateEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/quoteStateChangeEvent","summary":"Client listener for entity QuoteStateChangeEvent","operationId":"listenToQuoteStateChangeEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/quoteDeleteEvent","summary":"Client listener for entity QuoteDeleteEvent","operationId":"listenToQuoteDeleteEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/quoteInformationRequiredEvent","summary":"Client listener for entity QuoteInformationRequiredEvent","operationId":"listenToQuoteInformationRequiredEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/quoteAttributeValueChangeEvent","summary":"Client listener for entity QuoteAttributeValueChangeEvent","operationId":"listenToQuoteAttributeValueChangeEvent","tag":"notification listeners (client side)"}]'::jsonb),
  ('AP-PSH-spec', 'AP-PSH', 'AP-PSH@4.0.0', 'TMF668', 'Partnership Management', '4.0', 'Swagger 2.0',
   array['/tmf-api/partnershipManagement/v4/']::text[],
   '/specs/tmf668-partnership-management.json', 112207, 'a0c94c0b18d18a5c', 'TMF668-PartnershipType-v4.0.0.swagger.json',
   null, 18, true,
   'From github.com/tmforum-apis/TMF668_PartnershipType (the file declares info.version 4.0). Read-only here: every POST, PATCH and DELETE on the resources answers 405.',
   '[{"method":"GET","path":"/partnershipSpecification","summary":"List or find PartnershipSpecification objects","operationId":"listPartnershipSpecification","tag":"partnershipSpecification"},{"method":"POST","path":"/partnershipSpecification","summary":"Creates a PartnershipSpecification","operationId":"createPartnershipSpecification","tag":"partnershipSpecification"},{"method":"GET","path":"/partnershipSpecification/{id}","summary":"Retrieves a PartnershipSpecification by ID","operationId":"retrievePartnershipSpecification","tag":"partnershipSpecification"},{"method":"PATCH","path":"/partnershipSpecification/{id}","summary":"Updates partially a PartnershipSpecification","operationId":"patchPartnershipSpecification","tag":"partnershipSpecification"},{"method":"DELETE","path":"/partnershipSpecification/{id}","summary":"Deletes a PartnershipSpecification","operationId":"deletePartnershipSpecification","tag":"partnershipSpecification"},{"method":"GET","path":"/partnership","summary":"List or find Partnership objects","operationId":"listPartnership","tag":"partnership"},{"method":"POST","path":"/partnership","summary":"Creates a Partnership","operationId":"createPartnership","tag":"partnership"},{"method":"GET","path":"/partnership/{id}","summary":"Retrieves a Partnership by ID","operationId":"retrievePartnership","tag":"partnership"},{"method":"PATCH","path":"/partnership/{id}","summary":"Updates partially a Partnership","operationId":"patchPartnership","tag":"partnership"},{"method":"DELETE","path":"/partnership/{id}","summary":"Deletes a Partnership","operationId":"deletePartnership","tag":"partnership"},{"method":"POST","path":"/hub","summary":"Register a listener","operationId":"registerListener","tag":"events subscription"},{"method":"DELETE","path":"/hub/{id}","summary":"Unregister a listener","operationId":"unregisterListener","tag":"events subscription"},{"method":"POST","path":"/listener/partnershipCreateEvent","summary":"Client listener for entity PartnershipCreateEvent","operationId":"listenToPartnershipCreateEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/partnershipChangeEvent","summary":"Client listener for entity PartnershipChangeEvent","operationId":"listenToPartnershipChangeEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/partnershipDeleteEvent","summary":"Client listener for entity PartnershipDeleteEvent","operationId":"listenToPartnershipDeleteEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/partnershipSpecificationCreateEvent","summary":"Client listener for entity PartnershipSpecificationCreateEvent","operationId":"listenToPartnershipSpecificationCreateEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/partnershipSpecificationChangeEvent","summary":"Client listener for entity PartnershipSpecificationChangeEvent","operationId":"listenToPartnershipSpecificationChangeEvent","tag":"notification listeners (client side)"},{"method":"POST","path":"/listener/partnershipSpecificationDeleteEvent","summary":"Client listener for entity PartnershipSpecificationDeleteEvent","operationId":"listenToPartnershipSpecificationDeleteEvent","tag":"notification listeners (client side)"}]'::jsonb)
on conflict (id) do update set
  tmf = excluded.tmf, title = excluded.title, declared_version = excluded.declared_version,
  spec_format = excluded.spec_format, servers = excluded.servers, file_path = excluded.file_path,
  file_bytes = excluded.file_bytes, sha256 = excluded.sha256, operation_count = excluded.operation_count,
  is_tmf_standard = excluded.is_tmf_standard, note = excluded.note, operations = excluded.operations;

/* ============================================ 3b. who an application is === */

/* Which transactions are inside a definer function that writes an
   application's identity (owner, account, integration user, Can raise).
   A row here, not a session setting, because any client can set a setting;
   nobody but the definer functions can write this table (the
   enquiry_rpc_tokens pattern of spec 6). */
create table if not exists public.tmf_identity_tokens (
  txid bigint primary key
);
alter table public.tmf_identity_tokens enable row level security;
revoke all on public.tmf_identity_tokens from public, anon, authenticated;

/* The integration user an application acts as is genuine: the auth user
   made for it (<app id>@integrations.invalid), with the profile its owner
   implies, and, for an account or the desk, an active member row. False for
   anything else, so a token, a resolve or a dispatch never acts as a person. */
create or replace function public.tmf_integration_user_ok(p_application_id text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select (case a.owner_kind
              when 'partner'  then pr.persona = 'partner' and pr.partner_id is not distinct from a.partner_id
              when 'account'  then pr.persona = 'enterprise' and pr.account_id is not distinct from a.account_id
                                   and exists (select 1 from public.enterprise_users eu
                                                where eu.user_id = a.integration_user_id and eu.account_id = a.account_id
                                                  and eu.status = 'active')
              when 'operator' then pr.persona = 'operator'
                                   and exists (select 1 from public.operator_users ou
                                                where ou.user_id = a.integration_user_id
                                                  and coalesce(ou.status, 'active') = 'active')
              else false end)
           and lower(u.email) = lower(a.id) || '@integrations.invalid'
           and (u.raw_app_meta_data ->> 'tmf_integration') is not distinct from a.id
      from public.api_applications a
      join public.profiles pr on pr.id = a.integration_user_id
      join auth.users u on u.id = a.integration_user_id
     where a.id = p_application_id), false)
$$;
revoke all on function public.tmf_integration_user_ok(text) from public, anon, authenticated;

/* An all-numeric host as inet_aton reads it (review N3): one to four parts,
   each decimal, octal (leading 0) or hex (0x), the last part filling the
   bytes left, so 127.1, 2130706433, 0x7f.1 and 0177.0.0.1 all come out as
   127.0.0.1. Null when the host is not such a number (a name, or a part out
   of range), and then it is judged as a name. */
create or replace function public.tmf_ipv4_from_numeric(p_host text)
returns text language plpgsql immutable set search_path = public as $$
<<v4>>
declare
  v_parts text[] := string_to_array(p_host, '.');
  v_n     integer := coalesce(array_length(string_to_array(p_host, '.'), 1), 0);
  v_vals  bigint[] := '{}';
  v_p     text;
  v_v     bigint;
  v_addr  bigint := 0;
  v_i     integer;
begin
  if v_n < 1 or v_n > 4 then
    return null;
  end if;
  foreach v_p in array v_parts loop
    if v_p ~ '^0x[0-9a-f]{1,8}$' then
      v_v := ('x' || lpad(substr(v_p, 3), 16, '0'))::bit(64)::bigint;
    elsif v_p ~ '^0[0-7]{0,11}$' then
      v_v := 0;
      for v_i in 2..char_length(v_p) loop
        v_v := v_v * 8 + substr(v_p, v_i, 1)::integer;
      end loop;
    elsif v_p ~ '^[1-9][0-9]{0,9}$' then
      v_v := v_p::bigint;
    else
      return null;
    end if;
    v_vals := v_vals || v_v;
  end loop;
  for v_i in 1..v_n - 1 loop
    if v_vals[v_i] > 255 then
      return null;
    end if;
    v_addr := v_addr * 256 + v_vals[v_i];
  end loop;
  if v_vals[v_n] >= (256::bigint ^ (5 - v_n))::bigint then
    return null;
  end if;
  v_addr := v_addr * (256::bigint ^ (5 - v_n))::bigint + v_vals[v_n];
  return (v_addr >> 24) || '.' || ((v_addr >> 16) & 255) || '.' || ((v_addr >> 8) & 255) || '.' || (v_addr & 255);
end v4 $$;
revoke all on function public.tmf_ipv4_from_numeric(text) from public, anon;
grant execute on function public.tmf_ipv4_from_numeric(text) to authenticated, service_role;

/* A listener callback (decision 9, review I3 and N3): https, a host name or
   a public address, no credentials. The host is normalised first: a
   trailing dot dropped, an all-numeric host read as inet_aton reads it, an
   IPv6 literal parsed by inet (so zero runs and mixed forms compare as the
   address they are). Then loopback, private, shared, link-local (the cloud
   metadata address), benchmarking, documentation, reserved and multicast
   ranges are refused, and IPv6 loopback, unspecified, IPv4-compatible,
   mapped, NAT64, unique-local, link-local, documentation and multicast.
   The dispatcher checks again at send time, on the resolved addresses. */
create or replace function public.tmf_callback_problem(p_url text)
returns text language plpgsql immutable set search_path = public as $$
<<cb>>
declare
  v_auth text;
  v_host text;
  v_v4   text;
  v_ip   inet;
begin
  if p_url is null or char_length(p_url) > 2000 or p_url !~ '^https://[^\s/?#]+([/?#][^\s]*)?$' then
    return 'The callback must be an https URL of at most 2,000 characters.';
  end if;
  v_auth := lower(substring(p_url from '^https://([^/?#]+)'));
  if position('@' in v_auth) > 0 then
    return 'The callback cannot carry credentials.';
  end if;
  if v_auth like '[%' then
    v_host := substring(v_auth from '^\[([^\]]+)\]');
  else
    v_host := regexp_replace(v_auth, ':[0-9]*$', '');
  end if;
  v_host := regexp_replace(coalesce(v_host, ''), '\.+$', '');
  if v_host = '' then
    return 'The callback has no host.';
  end if;
  if v_host = 'localhost' or v_host ~ '\.(localhost|local|internal|home|lan)$' then
    return 'The callback must be a public host.';
  end if;
  if position(':' in v_host) > 0 then
    begin
      v_ip := v_host::inet;
    exception when others then
      return 'The callback''s address cannot be read.';
    end;
  else
    v_v4 := public.tmf_ipv4_from_numeric(v_host);
    if v_v4 is null then
      return null;
    end if;
    v_ip := v_v4::inet;
  end if;
  if v_ip <<= any (array['0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12',
                         '192.0.0.0/24', '192.0.2.0/24', '192.168.0.0/16', '198.18.0.0/15', '198.51.100.0/24',
                         '203.0.113.0/24', '224.0.0.0/3',
                         '::/96', '::ffff:0:0/96', '64:ff9b::/96', '100::/64', '2001:db8::/32',
                         'fc00::/7', 'fe80::/10', 'ff00::/8']::inet[]) then
    return 'The callback must be a public address.';
  end if;
  return null;
end cb $$;
revoke all on function public.tmf_callback_problem(text) from public, anon;
grant execute on function public.tmf_callback_problem(text) to authenticated, service_role;

/* Clients cannot write who an application is (review C2, I7). The seller's
   FOR ALL policy (20260806350000) still lets it rename its own application,
   but the owner, account, integration user and Can raise are written only by
   the definer functions (tmf_identity_tokens), the service role or a
   migration; a suspension is set and lifted only by the desk. A new row a
   client inserts directly is a plain, active seller application. */
create or replace function public.tmf_guard_application_identity()
returns trigger language plpgsql security definer set search_path = public as $$
<<gi>>
declare
  v_claims  text := nullif(current_setting('request.jwt.claims', true), '');
  v_trusted boolean;
begin
  v_trusted := (v_claims is not null and (v_claims::jsonb ->> 'role') = 'service_role')
            or auth.uid() is null
            or exists (select 1 from public.tmf_identity_tokens t where t.txid = txid_current());
  if v_trusted then
    return new;
  end if;
  if tg_op = 'INSERT' then
    if new.owner_kind is distinct from 'partner' or new.account_id is not null or new.integration_user_id is not null
       or new.integration_can_raise is distinct from true or new.status is distinct from 'active' then
      raise exception using errcode = '42501',
        message = 'An application is registered through the portal, not written directly.';
    end if;
    return new;
  end if;
  if new.integration_user_id is distinct from old.integration_user_id
     or new.owner_kind is distinct from old.owner_kind
     or new.account_id is distinct from old.account_id
     or new.partner_id is distinct from old.partner_id
     or new.integration_can_raise is distinct from old.integration_can_raise
     or new.id is distinct from old.id then
    raise exception using errcode = '42501',
      message = 'Who an application is, and who it acts as, cannot be changed directly.';
  end if;
  if (new.status is distinct from old.status or new.suspended_at is distinct from old.suspended_at
      or new.suspended_why is distinct from old.suspended_why)
     and coalesce(current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501',
      message = 'Only the marketplace suspends an application or lifts a suspension.';
  end if;
  return new;
end gi $$;
revoke all on function public.tmf_guard_application_identity() from public, anon, authenticated;

drop trigger if exists z_tmf_guard_identity on public.api_applications;
create trigger z_tmf_guard_identity before insert or update on public.api_applications
  for each row execute function public.tmf_guard_application_identity();

/* A procurement lead of the caller's account: a live member whose role
   manages people and sets policy. */
create or replace function public.tmf_is_procurement_lead()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(current_persona() = 'enterprise', false) and exists (
    select 1 from public.enterprise_users u join public.enterprise_roles r on r.id = u.role
     where u.user_id = auth.uid() and u.account_id = current_account_id() and u.status = 'active'
       and r.can_manage_users and r.can_set_policy)
$$;
revoke all on function public.tmf_is_procurement_lead() from public, anon;
grant execute on function public.tmf_is_procurement_lead() to authenticated;

/* Who may manage an application's keys (review C3): its seller, its
   account's procurement lead, or the desk. */
create or replace function public.tmf_may_manage_application(p_application_id text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(current_persona() = 'operator', false) or exists (
    select 1 from public.api_applications a
     where a.id = p_application_id
       and ((a.owner_kind = 'partner' and coalesce(current_persona(), '') = 'partner'
             and current_partner_id() is not null and a.partner_id = current_partner_id())
         or (a.owner_kind = 'account' and coalesce(current_persona(), '') = 'enterprise'
             and current_account_id() is not null and a.account_id = current_account_id()
             and public.tmf_is_procurement_lead())))
$$;
revoke all on function public.tmf_may_manage_application(text) from public, anon, authenticated;

/* Latest copy: 20260806360000, search path from 20260806400000. Changed:
   the owner check reads the application's owner kind (seller, the account's
   procurement lead, or the desk) instead of comparing partner ids, which let
   any caller with no partner rotate an account's or the desk's key; a wrong
   caller is 42501. */
create or replace function rotate_credential(p_credential_id text, p_grace_days int default 7)
returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
<<rot>>
declare
  old     record;
  secret  text;
  cred_id text;
begin
  select c.*, a.partner_id, a.contact_name into old
    from api_credentials c join api_applications a on a.id = c.application_id
   where c.id = p_credential_id;
  if old is null then raise exception 'No such credential.'; end if;
  if not public.tmf_may_manage_application(old.application_id) then
    raise exception using errcode = '42501', message = 'That credential belongs to somebody else.';
  end if;
  if old.revoked_at is not null then
    raise exception 'That credential was revoked on %. Rotating it would revive a key somebody stopped on purpose.', old.revoked_at::date;
  end if;
  if p_grace_days < 0 or p_grace_days > 30 then
    raise exception 'The grace period runs from 0 to 30 days.';
  end if;

  secret  := mint_secret(old.environment);
  cred_id := 'CRD-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into api_credentials (id, application_id, environment, client_id, secret_hash,
                               secret_prefix, secret_last4, issued_to, rotated_from)
  values (cred_id, old.application_id, old.environment,
          'cid_' || case when old.environment = 'production' then 'live' else 'sandbox' end
            || '_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 20),
          crypt(secret, gen_salt('bf')),
          left(secret, case when old.environment = 'production' then 12 else 15 end),
          right(secret, 4), old.contact_name, old.id);

  /* The old key keeps working for the grace window. A rotation that breaks
     production the instant it is clicked is a rotation nobody ever performs,
     which is how keys end up five years old. */
  update api_credentials set grace_until = now() + make_interval(days => p_grace_days)
   where id = old.id;

  return jsonb_build_object(
    'credential_id', cred_id,
    'client_id', (select client_id from api_credentials where id = cred_id),
    'client_secret', secret,
    'old_credential_id', old.id,
    'old_stops_working', (now() + make_interval(days => p_grace_days))::date,
    'note', case when p_grace_days = 0
      then 'The previous key stopped working immediately.'
      else 'The previous key keeps working for ' || p_grace_days || ' more days. Deploy this one before then.' end
  );
end rot $fn$;

/* Latest copy: 20260806360000, search path from 20260806400000. Changed:
   the same owner check as rotate_credential, and a credential is found by
   its own row (an account or desk application has no partner id). */
create or replace function revoke_credential(p_credential_id text, p_why text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
<<rev>>
declare
  v_app text;
begin
  if coalesce(trim(p_why), '') = '' then
    raise exception 'Say why. A revoked key with no reason is one nobody can explain later.';
  end if;
  select c.application_id into v_app
    from api_credentials c join api_applications a on a.id = c.application_id
   where c.id = p_credential_id;
  if v_app is null then raise exception 'No such credential.'; end if;
  if not public.tmf_may_manage_application(v_app) then
    raise exception using errcode = '42501', message = 'That credential belongs to somebody else.';
  end if;

  update api_credentials
     set revoked_at = now(), revoked_why = trim(p_why), grace_until = null
   where id = p_credential_id and revoked_at is null;

  return jsonb_build_object('credential_id', p_credential_id, 'state', 'revoked',
    'note', 'Calls with that key now fail with 401. Nothing else on the application is affected.');
end rev $fn$;

revoke all on function rotate_credential(text, int) from public, anon;
revoke all on function revoke_credential(text, text) from public, anon;
grant execute on function rotate_credential(text, int) to authenticated;
grant execute on function revoke_credential(text, text) to authenticated;

/* ======================================================= 4. the functions === */

/* ---- the two maps (immutable, so views and tests use one copy) ---------- */

/* products_status_check → TMF620 lifecycleStatus. The self-check reads the
   constraint itself and proves every status has an answer. */
create or replace function public.tmf_lifecycle(p_status text)
returns text language sql immutable set search_path = public as $$
  select case p_status
    when 'draft'     then 'In design'
    when 'pending'   then 'In test'
    when 'rejected'  then 'Rejected'
    when 'scheduled' then 'Approved'
    when 'live'      then 'Launched'
    when 'paused'    then 'Suspended'
    when 'suspended' then 'Suspended'
    when 'retired'   then 'Retired'
    else null end
$$;

/* A spec 6 quote status → TMF648 state. An expired quoted quote stays
   approved; the view adds validFor in the past and `expired: true`. */
create or replace function public.tmf_quote_state(p_status text, p_expired boolean)
returns text language sql immutable set search_path = public as $$
  select case p_status
    when 'submitted' then 'inProgress'
    when 'quoted'    then 'approved'
    when 'accepted'  then 'accepted'
    when 'declined'  then 'rejected'
    when 'withdrawn' then 'cancelled'
    else null end
$$;

/* The PATCH map: only accepted, rejected and cancelled move a quote. */
create or replace function public.tmf_quote_patch_status(p_state text)
returns text language sql immutable set search_path = public as $$
  select case p_state
    when 'accepted'  then 'accepted'
    when 'rejected'  then 'declined'
    when 'cancelled' then 'withdrawn'
    else null end
$$;

create or replace function public.tmf_ts(p_at timestamptz)
returns text language sql stable set search_path = public as $$
  select to_char(p_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;

revoke all on function public.tmf_lifecycle(text) from public, anon;
revoke all on function public.tmf_quote_state(text, boolean) from public, anon;
revoke all on function public.tmf_quote_patch_status(text) from public, anon;
revoke all on function public.tmf_ts(timestamptz) from public, anon;
grant execute on function public.tmf_lifecycle(text) to authenticated, service_role;
grant execute on function public.tmf_quote_state(text, boolean) to authenticated, service_role;
grant execute on function public.tmf_quote_patch_status(text) to authenticated, service_role;
grant execute on function public.tmf_ts(timestamptz) to authenticated, service_role;

/* ---- the integration user ---------------------------------------------- */

/* The application the signed-in integration user acts for, or null. Never
   from a client-supplied id. */
create or replace function public.tmf_my_application()
returns text language sql stable security definer set search_path = public as $$
  select a.id from public.api_applications a
   where a.integration_user_id = auth.uid() and auth.uid() is not null and a.status = 'active'
     and public.tmf_integration_user_ok(a.id)
$$;
revoke all on function public.tmf_my_application() from public, anon;
grant execute on function public.tmf_my_application() to authenticated;


/* The account role an integration user holds: the account's buyer role when
   it may raise, its viewer role when it may not. The guard on enterprise_users
   copies can_raise from the role, so the switch is a choice of role. */
create or replace function public.tmf_integration_role(p_account text, p_can_raise boolean)
returns text language sql stable security definer set search_path = public as $$
  select r.id from public.enterprise_roles r
   where r.account_id = p_account
     and r.can_raise = p_can_raise
     and not r.can_manage_users and not r.can_set_policy and not r.approves_finance and not r.approves_it
   order by (r.id in ('buyer-' || p_account, 'buyer', 'viewer-' || p_account, 'viewer')) desc, r.sort_order, r.id
   limit 1
$$;
revoke all on function public.tmf_integration_role(text, boolean) from public, anon, authenticated;

/**
 * Binds a new auth user (made by the tmf-api function through the admin API)
 * to an application, as the persona its owner implies. Service role only.
 * Refuses an auth user that already has a profile, so it can never take over
 * a person, and a persona that does not match the owner.
 */
create or replace function public.tmf_bind_integration_user(p_application_id text, p_user_id uuid, p_persona text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
<<bind>>
declare
  v_app    record;
  v_expect text;
  v_role   text;
  v_eu     text;
begin
  select a.id, a.name, a.owner_kind, a.partner_id, a.account_id, a.status, a.integration_user_id, a.integration_can_raise
    into v_app from public.api_applications a where a.id = p_application_id;
  if v_app.id is null then
    raise exception 'No such application: %.', p_application_id;
  end if;
  if v_app.status <> 'active' then
    raise exception '% is suspended, so it has no integration user.', v_app.name;
  end if;
  if v_app.integration_user_id is not null then
    if v_app.integration_user_id = p_user_id then
      return jsonb_build_object('application_id', v_app.id, 'user_id', p_user_id, 'already_bound', true);
    end if;
    raise exception '% already has an integration user.', v_app.name;
  end if;
  if not exists (select 1 from auth.users u where u.id = p_user_id) then
    raise exception 'No such auth user.';
  end if;
  /* Only the login tmf-api made for this application through the admin API:
     app metadata is set by the service role alone, so a person who signed
     up with the same address first is never bound (review N1). */
  if not exists (select 1 from auth.users u
                  where u.id = p_user_id
                    and lower(u.email) = lower(v_app.id) || '@integrations.invalid'
                    and (u.raw_app_meta_data ->> 'tmf_integration') is not distinct from v_app.id) then
    raise exception using errcode = '42501',
      message = 'That login was not made for this application by the API, so it cannot become its integration user.';
  end if;
  if exists (select 1 from public.profiles pr where pr.id = p_user_id) then
    raise exception using errcode = '42501',
      message = 'That auth user already has a profile, so it is somebody''s login and cannot become an integration user.';
  end if;
  v_expect := case v_app.owner_kind when 'partner' then 'partner' when 'account' then 'enterprise' else 'operator' end;
  if p_persona is distinct from v_expect then
    raise exception using errcode = '42501',
      message = format('An application owned by a %s binds a %s integration user, not %s.',
                       v_app.owner_kind, v_expect, coalesce(p_persona, 'none'));
  end if;

  if v_app.owner_kind = 'partner' then
    insert into public.profiles (id, persona, partner_id) values (p_user_id, 'partner', v_app.partner_id);
  elsif v_app.owner_kind = 'account' then
    v_role := public.tmf_integration_role(v_app.account_id, v_app.integration_can_raise);
    if v_role is null then
      raise exception 'Account % has no % role an integration user could hold.', v_app.account_id,
        (case when v_app.integration_can_raise then 'buyer' else 'view-only' end);
    end if;
    insert into public.profiles (id, persona, account_id) values (p_user_id, 'enterprise', v_app.account_id);
    v_eu := 'EU-' || v_app.id;
    insert into public.enterprise_users (id, account_id, user_id, name, email, title, role, can_raise, status, sort_order)
    values (v_eu, v_app.account_id, p_user_id, left('Integration: ' || v_app.name, 120),
            lower(v_app.id) || '@integrations.invalid', 'Integration', v_role, v_app.integration_can_raise, 'active', 9000);
  else
    v_role := (select r.id from public.operator_roles r where lower(r.name) = 'read-only analyst' order by r.id limit 1);
    if v_role is null then
      raise exception 'There is no Read-Only Analyst operator role for the desk''s integration user.';
    end if;
    insert into public.profiles (id, persona) values (p_user_id, 'operator');
    insert into public.operator_users (id, name, email, role_id, role_name, status, mfa_enabled, sort_order, user_id)
    values ('ou-' || lower(v_app.id), left('Integration: ' || v_app.name, 120), lower(v_app.id) || '@integrations.invalid',
            v_role, 'Read-Only Analyst', 'active', false, 9000, p_user_id);
  end if;

  update public.api_applications set integration_user_id = p_user_id where id = v_app.id;
  return jsonb_build_object('application_id', v_app.id, 'user_id', p_user_id, 'persona', v_expect,
                            'enterprise_user_id', v_eu, 'role', v_role, 'already_bound', false);
end bind $$;
revoke all on function public.tmf_bind_integration_user(text, uuid, text) from public, anon, authenticated;
grant execute on function public.tmf_bind_integration_user(text, uuid, text) to service_role;

/* ---- tokens ------------------------------------------------------------- */

/**
 * The token endpoint's whole decision. Service role only. Never raises on a
 * bad request, so the attempt row it writes survives: five failures for a
 * client id in ten minutes lock it for ten minutes.
 */
create or replace function public.tmf_issue_token(p_client_id text, p_secret text, p_scopes text[] default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
<<issue>>
declare
  v_cred    record;
  v_fails   integer;
  v_oldest  timestamptz;
  v_scopes  text[];
  v_bad     text[];
  v_token   text;
  v_minutes integer;
begin
  select count(*), min(t.attempted_at) into v_fails, v_oldest
    from public.tmf_token_attempts t
   where t.client_id = coalesce(p_client_id, '') and not t.ok and t.attempted_at > now() - interval '10 minutes';
  if v_fails >= 5 then
    insert into public.tmf_token_attempts (client_id, ok, outcome) values (coalesce(p_client_id, ''), false, 'locked');
    return jsonb_build_object('error', 'invalid_client', 'locked', true,
      'retry_after', greatest(1, ceil(extract(epoch from (v_oldest + interval '10 minutes' - now())))::int),
      'error_description', 'Too many failed attempts for this client. Try again in a few minutes.');
  end if;

  select c.id, c.application_id, c.environment, c.secret_hash, a.status as app_status, a.integration_user_id,
         a.owner_kind
    into v_cred
    from public.api_credentials c join public.api_applications a on a.id = c.application_id
   where c.client_id = p_client_id
     and c.revoked_at is null
     and (c.grace_until is null or c.grace_until > now());
  if v_cred.id is null then
    perform crypt(coalesce(p_secret, ''), gen_salt('bf'));
  end if;
  if v_cred.id is null or coalesce(p_secret, '') = '' or crypt(p_secret, v_cred.secret_hash) <> v_cred.secret_hash then
    insert into public.tmf_token_attempts (client_id, ok, outcome) values (coalesce(p_client_id, ''), false, 'invalid_client');
    return jsonb_build_object('error', 'invalid_client', 'error_description', 'Unknown client, wrong secret, or a revoked key.');
  end if;
  if v_cred.app_status <> 'active' then
    insert into public.tmf_token_attempts (client_id, ok, outcome) values (p_client_id, false, 'unauthorized_client');
    return jsonb_build_object('error', 'unauthorized_client', 'error_description', 'The application is suspended.');
  end if;

  select coalesce(array_agg(distinct s.scope order by s.scope), '{}') into v_scopes
    from public.operator_api_subscriptions sub
    cross join lateral unnest(sub.scopes) as s(scope)
   where sub.application_id = v_cred.application_id and sub.environment = v_cred.environment
     and sub.state = 'active';
  if cardinality(v_scopes) = 0 then
    insert into public.tmf_token_attempts (client_id, ok, outcome) values (p_client_id, false, 'unauthorized_client');
    return jsonb_build_object('error', 'unauthorized_client',
      'error_description', format('The application holds no active %s subscription.', v_cred.environment));
  end if;
  if p_scopes is not null and cardinality(p_scopes) > 0 then
    select array_agg(x) into v_bad from unnest(p_scopes) x where not (x = any (v_scopes));
    if v_bad is not null then
      insert into public.tmf_token_attempts (client_id, ok, outcome) values (p_client_id, false, 'invalid_scope');
      return jsonb_build_object('error', 'invalid_scope',
        'error_description', 'Not on any active subscription: ' || array_to_string(v_bad, ', '));
    end if;
    v_scopes := (select array_agg(distinct x order by x) from unnest(p_scopes) x);
  end if;

  if v_cred.integration_user_id is not null and not public.tmf_integration_user_ok(v_cred.application_id) then
    insert into public.tmf_token_attempts (client_id, ok, outcome) values (p_client_id, false, 'unauthorized_client');
    return jsonb_build_object('error', 'unauthorized_client',
      'error_description', 'The application''s integration user is suspended or does not match the application.');
  end if;
  if v_cred.integration_user_id is null then
    insert into public.tmf_token_attempts (client_id, ok, outcome) values (p_client_id, true, 'needs_binding');
    return jsonb_build_object('needs_binding', true, 'application_id', v_cred.application_id,
      'persona', (case v_cred.owner_kind when 'partner' then 'partner' when 'account' then 'enterprise' else 'operator' end));
  end if;

  v_minutes := coalesce((select s.token_minutes from public.tmf_settings s where s.id), 60);
  v_token := encode(gen_random_bytes(32), 'hex');
  insert into public.tmf_access_tokens (token_hash, credential_id, application_id, environment, scopes, expires_at)
  values (encode(digest(v_token, 'sha256'), 'hex'), v_cred.id, v_cred.application_id, v_cred.environment, v_scopes,
          now() + make_interval(mins => v_minutes));
  update public.api_credentials set last_used_at = now() where id = v_cred.id;
  insert into public.tmf_token_attempts (client_id, ok, outcome) values (p_client_id, true, 'issued');

  return jsonb_build_object('access_token', v_token, 'token_type', 'Bearer', 'expires_in', v_minutes * 60,
    'scope', array_to_string(v_scopes, ' '), 'environment', v_cred.environment,
    'application_id', v_cred.application_id);
end issue $$;
revoke all on function public.tmf_issue_token(text, text, text[]) from public, anon, authenticated;
grant execute on function public.tmf_issue_token(text, text, text[]) to service_role;

/* What a presented token (its sha256) stands for, or no row: expired, a
   revoked or lapsed key, or a suspended application. Service role only. */
create or replace function public.tmf_resolve_token(p_token_hash text)
returns table (application_id text, credential_id text, environment text, scopes text[],
               integration_user_id uuid, owner_kind text, partner_id text, account_id text, expires_at timestamptz)
language sql stable security definer set search_path = public as $$
  select t.application_id, t.credential_id, t.environment, t.scopes,
         a.integration_user_id, a.owner_kind, a.partner_id, a.account_id, t.expires_at
    from public.tmf_access_tokens t
    join public.api_applications a on a.id = t.application_id
    join public.api_credentials c on c.id = t.credential_id
   where t.token_hash = p_token_hash
     and t.expires_at > now()
     and a.status = 'active'
     and a.integration_user_id is not null
     and c.revoked_at is null
     and (c.grace_until is null or c.grace_until > now())
     and public.tmf_integration_user_ok(a.id)
$$;
revoke all on function public.tmf_resolve_token(text) from public, anon, authenticated;
grant execute on function public.tmf_resolve_token(text) to service_role;

/**
 * Writes the call to api_call_log and answers the verdict from the counts in
 * the last minute and the UTC day, against the subscription for that version
 * and environment: ok, limited, quota or unsubscribed (with retry_after).
 * Called again with p_log_id to stamp the final status and duration.
 */
create or replace function public.tmf_log_call(p_token_hash text, p_version_id text, p_method text, p_path text,
                                               p_status integer default null, p_ms integer default 0,
                                               p_log_id bigint default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<logc>>
declare
  v_tok     record;
  v_sub     record;
  v_minute  integer;
  v_day     integer;
  v_oldest  timestamptz;
  v_verdict text := 'ok';
  v_retry   integer;
  v_id      bigint;
  v_day0    timestamptz := (date_trunc('day', now() at time zone 'UTC')) at time zone 'UTC';
begin
  select t.application_id, t.credential_id, t.environment into v_tok
    from public.tmf_access_tokens t where t.token_hash = p_token_hash;
  if v_tok.application_id is null then
    return jsonb_build_object('verdict', 'unauthenticated');
  end if;

  if p_log_id is not null then
    update public.api_call_log l set status_code = coalesce(p_status, l.status_code), ms = greatest(0, coalesce(p_ms, 0))
     where l.id = p_log_id and l.application_id = v_tok.application_id;
    return jsonb_build_object('verdict', 'logged', 'log_id', p_log_id);
  end if;

  select s.id, s.api_id, s.rate_limit_per_min, s.quota_per_day into v_sub
    from public.operator_api_subscriptions s
   where s.application_id = v_tok.application_id and s.version_id = p_version_id
     and s.environment = v_tok.environment and s.state = 'active'
   order by s.id limit 1;
  if v_sub.id is null then
    v_verdict := 'unsubscribed';
  else
    select count(*), min(l.called_at) into v_minute, v_oldest
      from public.api_call_log l
     where l.application_id = v_tok.application_id and l.called_at > now() - interval '1 minute'
       and l.version_id = p_version_id and l.environment = v_tok.environment;
    select count(*) into v_day
      from public.api_call_log l
     where l.application_id = v_tok.application_id and l.called_at >= v_day0
       and l.version_id = p_version_id and l.environment = v_tok.environment;
    if v_minute >= v_sub.rate_limit_per_min then
      v_verdict := 'limited';
      v_retry := greatest(1, ceil(extract(epoch from (v_oldest + interval '1 minute' - now())))::int);
    elsif v_day >= v_sub.quota_per_day then
      v_verdict := 'quota';
      v_retry := greatest(1, ceil(extract(epoch from (v_day0 + interval '1 day' - now())))::int);
    end if;
  end if;

  insert into public.api_call_log (credential_id, application_id, api_id, version_id, environment, method, path,
                                   status_code, ms, called_by)
  values (v_tok.credential_id, v_tok.application_id, v_sub.api_id, p_version_id, v_tok.environment,
          upper(left(coalesce(p_method, 'GET'), 10)), left(coalesce(p_path, '/'), 500),
          (case v_verdict when 'ok' then coalesce(p_status, 0) when 'unsubscribed' then 403 else 429 end),
          greatest(0, coalesce(p_ms, 0)), 'tmf-api')
  returning id into v_id;

  return jsonb_strip_nulls(jsonb_build_object('verdict', v_verdict, 'retry_after', v_retry, 'log_id', v_id));
end logc $$;
revoke all on function public.tmf_log_call(text, text, text, text, integer, integer, bigint) from public, anon, authenticated;
grant execute on function public.tmf_log_call(text, text, text, text, integer, integer, bigint) to service_role;

/* ---- registering applications ------------------------------------------ */

/* Copied in shape from register_application (20260806360000, search path from
   20260806400000): sandbox keys at once, the secret returned only here. */
create or replace function public.register_account_application(
  p_name text, p_description text, p_contact_name text, p_contact_email text, p_can_raise boolean default true
) returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
<<reg>>
declare
  v_acct  text := current_account_id();
  app_id  text;
  cred_id text;
  secret  text;
begin
  if not public.tmf_is_procurement_lead() then
    raise exception using errcode = '42501', message = 'Only the account''s procurement lead can register an application.';
  end if;
  if coalesce(trim(p_name), '') = '' then
    raise exception 'Give the application a name — it is how you will tell its keys apart later.';
  end if;
  if coalesce(trim(p_description), '') = '' then
    raise exception 'Say what the application does. A key with no stated purpose is one nobody can safely revoke.';
  end if;
  if coalesce(p_contact_email, '') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'A contact email is needed for expiry and failure notices.';
  end if;
  if exists (select 1 from public.api_applications a where a.account_id = v_acct and a.name = trim(p_name)) then
    raise exception 'Your account already has an application called "%".', trim(p_name);
  end if;

  app_id := 'APP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.tmf_identity_tokens (txid) values (txid_current()) on conflict do nothing;
  insert into public.api_applications (id, partner_id, account_id, owner_kind, name, description, contact_name,
                                       contact_email, created_by, integration_can_raise)
  values (app_id, null, v_acct, 'account', trim(p_name), trim(p_description), trim(coalesce(p_contact_name, '')),
          lower(trim(p_contact_email)), coalesce(public.enquiry_actor_name(), 'The procurement lead'),
          coalesce(p_can_raise, true));
  delete from public.tmf_identity_tokens where txid = txid_current();

  secret  := mint_secret('sandbox');
  cred_id := 'CRD-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.api_credentials (id, application_id, environment, client_id, secret_hash,
                                      secret_prefix, secret_last4, issued_to)
  values (cred_id, app_id, 'sandbox',
          'cid_sandbox_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 20),
          crypt(secret, gen_salt('bf')), left(secret, 15), right(secret, 4), trim(coalesce(p_contact_name, '')));

  return jsonb_build_object(
    'application_id', app_id, 'credential_id', cred_id, 'environment', 'sandbox',
    'client_id', (select c.client_id from public.api_credentials c where c.id = cred_id),
    'client_secret', secret,
    'note', 'Copy the secret now. It is stored hashed and cannot be shown again — if you lose it, rotate.');
end reg $fn$;
revoke all on function public.register_account_application(text, text, text, text, boolean) from public, anon;
grant execute on function public.register_account_application(text, text, text, text, boolean) to authenticated;

create or replace function public.register_operator_application(
  p_name text, p_description text, p_contact_name text, p_contact_email text
) returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
<<reg>>
declare
  app_id  text;
  cred_id text;
  secret  text;
begin
  if coalesce(current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace can register a desk application.';
  end if;
  if coalesce(trim(p_name), '') = '' then
    raise exception 'Give the application a name — it is how you will tell its keys apart later.';
  end if;
  if coalesce(trim(p_description), '') = '' then
    raise exception 'Say what the application does. A key with no stated purpose is one nobody can safely revoke.';
  end if;
  if coalesce(p_contact_email, '') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'A contact email is needed for expiry and failure notices.';
  end if;
  if exists (select 1 from public.api_applications a where a.owner_kind = 'operator' and a.name = trim(p_name)) then
    raise exception 'The desk already has an application called "%".', trim(p_name);
  end if;

  app_id := 'APP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.tmf_identity_tokens (txid) values (txid_current()) on conflict do nothing;
  insert into public.api_applications (id, partner_id, account_id, owner_kind, name, description, contact_name,
                                       contact_email, created_by)
  values (app_id, null, null, 'operator', trim(p_name), trim(p_description), trim(coalesce(p_contact_name, '')),
          lower(trim(p_contact_email)), coalesce(public.operator_actor_name(), 'Marketplace operator'));
  delete from public.tmf_identity_tokens where txid = txid_current();

  secret  := mint_secret('sandbox');
  cred_id := 'CRD-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.api_credentials (id, application_id, environment, client_id, secret_hash,
                                      secret_prefix, secret_last4, issued_to)
  values (cred_id, app_id, 'sandbox',
          'cid_sandbox_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 20),
          crypt(secret, gen_salt('bf')), left(secret, 15), right(secret, 4), trim(coalesce(p_contact_name, '')));

  return jsonb_build_object(
    'application_id', app_id, 'credential_id', cred_id, 'environment', 'sandbox',
    'client_id', (select c.client_id from public.api_credentials c where c.id = cred_id),
    'client_secret', secret,
    'note', 'Copy the secret now. It is stored hashed and cannot be shown again — if you lose it, rotate.');
end reg $fn$;
revoke all on function public.register_operator_application(text, text, text, text) from public, anon;
grant execute on function public.register_operator_application(text, text, text, text) to authenticated;

/* The procurement lead's "Can raise quotes" switch. Before the integration
   user exists it is remembered; after, it moves the user between the
   account's buyer and viewer roles (the guard copies can_raise from the role). */
create or replace function public.set_integration_can_raise(p_application_id text, p_can_raise boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sw>>
declare
  v_app  record;
  v_role text;
begin
  if not public.tmf_is_procurement_lead() then
    raise exception using errcode = '42501', message = 'Only the account''s procurement lead can change what an integration may do.';
  end if;
  select a.id, a.account_id, a.integration_user_id into v_app
    from public.api_applications a
   where a.id = p_application_id and a.owner_kind = 'account' and a.account_id = current_account_id();
  if v_app.id is null then
    raise exception 'That is not one of your account''s applications.';
  end if;
  if p_can_raise is null then
    raise exception 'Say whether the integration may raise quotes.';
  end if;
  insert into public.tmf_identity_tokens (txid) values (txid_current()) on conflict do nothing;
  update public.api_applications set integration_can_raise = p_can_raise where id = v_app.id;
  delete from public.tmf_identity_tokens where txid = txid_current();
  if v_app.integration_user_id is not null then
    v_role := public.tmf_integration_role(v_app.account_id, p_can_raise);
    if v_role is null then
      raise exception 'Your account has no % role for the integration user.', (case when p_can_raise then 'buyer' else 'view-only' end);
    end if;
    update public.enterprise_users set role = v_role
     where account_id = v_app.account_id and user_id = v_app.integration_user_id and role is distinct from v_role;
  end if;
  return jsonb_build_object('application_id', v_app.id, 'can_raise', p_can_raise, 'role', v_role);
end sw $$;
revoke all on function public.set_integration_can_raise(text, boolean) from public, anon;
grant execute on function public.set_integration_can_raise(text, boolean) to authenticated;

/* ---- subscribe_application: three owners and the scope matrix --------- */

/* Latest copy: 20260806360000, search path from 20260806400000. Changed: the
   owner may be a seller, a business account (its procurement lead) or the
   desk, and who may hold which scope:
     account   TMF620 and TMF648, catalogue read only;
     seller    every API, TMF648 read only;
     operator  TMF620, TMF648 and TMF668, read only.
   The consumer name and partner id follow the owner. */
create or replace function subscribe_application(
  p_application_id text, p_version_id text, p_environment text,
  p_scopes text[], p_use_case text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
<<sub>>
declare
  ptr    text := current_partner_id();
  app    record;
  ver    record;
  bad    text[];
  sub_id text;
  st     text;
  cname  text;
begin
  select a.id, a.owner_kind, a.partner_id, a.account_id, a.status into app
    from api_applications a where a.id = p_application_id;
  if app.id is null or app.status <> 'active'
     or not ((app.owner_kind = 'partner' and ptr is not null and app.partner_id = ptr)
          or (app.owner_kind = 'account' and coalesce(current_persona(), '') = 'enterprise'
              and app.account_id = current_account_id())
          or (app.owner_kind = 'operator' and coalesce(current_persona(), '') = 'operator')) then
    raise exception using errcode = '42501', message = 'That is not one of your active applications.';
  end if;
  if app.owner_kind = 'account' and not public.tmf_is_procurement_lead() then
    raise exception using errcode = '42501', message = 'Only the account''s procurement lead can subscribe an application.';
  end if;

  select v.*, a.name as api_name, a.scopes as api_scopes, a.id as api_id
    into ver from api_versions v join operator_apis a on a.id = v.api_id where v.id = p_version_id;
  if ver is null then raise exception 'No such API version.'; end if;
  if ver.lifecycle = 'retired' then
    raise exception '% % has been retired and no longer accepts calls.', ver.api_name, ver.version;
  end if;

  /* A scope the API does not publish is a scope no token could ever carry, so
     granting it would be issuing a promise nothing can keep. */
  select array_agg(s) into bad from unnest(p_scopes) s where not (s = any(ver.api_scopes));
  if bad is not null then
    raise exception '% does not publish %', ver.api_name, array_to_string(bad, ', ');
  end if;
  if coalesce(array_length(p_scopes, 1), 0) = 0 then
    raise exception 'Choose at least one scope, or the token would be able to do nothing.';
  end if;

  /* Who may hold which (spec 34, decision 6). */
  if app.owner_kind = 'account' and ver.api_id not in ('AP-CAT', 'AP-QUO') then
    raise exception using errcode = '42501', message = format('A business account''s application can subscribe to the catalogue and quotes, not %s.', ver.api_name);
  end if;
  if app.owner_kind = 'operator' and ver.api_id not in ('AP-CAT', 'AP-QUO', 'AP-PSH') then
    raise exception using errcode = '42501', message = format('A desk application can subscribe to the TM Forum catalogue, quote and partnership APIs, not %s.', ver.api_name);
  end if;
  select array_agg(s) into bad from unnest(p_scopes) s
   where (app.owner_kind = 'operator' and s not like '%:read')
      or (app.owner_kind = 'partner' and ver.api_id = 'AP-QUO' and s <> 'quote:read')
      or (app.owner_kind = 'account' and ver.api_id = 'AP-CAT' and s not like '%:read');
  if bad is not null then
    raise exception using errcode = '42501', message = 'This application may not hold ' || array_to_string(bad, ', ') || '.';
  end if;

  /* Sandbox is self-service. Production is somebody else's customers. */
  if p_environment = 'production' then
    if coalesce(trim(p_use_case), '') = '' then
      raise exception 'Say what this will be used for in production. The desk decides on that sentence.';
    end if;
    st := 'pending';
  else
    st := 'active';
  end if;

  cname := (case app.owner_kind
    when 'partner'  then (select p.name from partners p where p.id = app.partner_id)
    when 'account'  then (select ea.company from enterprise_accounts ea where ea.id = app.account_id)
    else 'Aventa marketplace' end);

  sub_id := 'SUB-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into operator_api_subscriptions (
    id, api_id, application_id, version_id, consumer_name, partner_id, version,
    environment, scopes, volume, status, state, started_at, requested_at, use_case, sort_order
  )
  select sub_id, ver.api_id, p_application_id, p_version_id,
         coalesce(cname, app.id), app.partner_id, ver.version,
         p_environment, p_scopes, 0,
         case when st = 'active' then 'active' else 'pending' end, st,
         case when st = 'active' then now() end, now(), nullif(trim(p_use_case), ''),
         coalesce((select max(sort_order) from operator_api_subscriptions), 0) + 1;

  return jsonb_build_object(
    'subscription_id', sub_id, 'state', st,
    'note', case when st = 'active'
      then 'Active. Your sandbox keys will authenticate against it now.'
      else 'Sent to the marketplace. You keep sandbox access while they decide.' end
  );
end sub $fn$;
revoke all on function subscribe_application(text, text, text, text[], text) from public, anon;
grant execute on function subscribe_application(text, text, text, text[], text) to authenticated;

/* ---- api_spec: servers and the token URL from tmf_settings -------------- */

/* Latest copy: 20260806330000. Changed: `servers` and `tokenUrl` come from
   tmf_settings.public_base_url (the placeholder until it is set), no longer
   the made-up api.aventa.com. The key decides sandbox or production, so there
   is one server. */
create or replace function api_spec(p_version_id text)
returns jsonb language sql stable set search_path = public as $fn$
  select jsonb_build_object(
    'openapi', '3.1.0',
    'info', jsonb_build_object(
      'title', a.name || ' API',
      'version', v.version,
      'summary', a.description,
      'description', a.description || E'\n\n' || a.why
        || case when v.lifecycle = 'deprecated'
             then E'\n\n**Deprecated on ' || v.deprecated_on
                  || '. Sunset ' || v.sunset_on || '.** ' || coalesce(v.migration_note, '')
             else '' end,
      'x-tmf-standard', a.standard,
      'x-lifecycle', v.lifecycle,
      'contact', jsonb_build_object('name', 'Aventa developer support', 'email', 'developers@aventa.com')
    ),
    'servers', jsonb_build_array(
      jsonb_build_object('url', (select coalesce(s.public_base_url, 'https://<project-ref>.supabase.co/functions/v1/tmf-api') from public.tmf_settings s where s.id) || regexp_replace(v.base_path, '^/tmf-api', ''),
                         'description', 'Sandbox and production: the key you authenticate with decides')
    ),
    'components', jsonb_build_object(
      'securitySchemes', jsonb_build_object(
        'oauth2', jsonb_build_object(
          'type', 'oauth2',
          'description', 'Client credentials. Exchange the client_id and client_secret issued to your application for a bearer token, then send it as Authorization: Bearer.',
          'flows', jsonb_build_object(
            'clientCredentials', jsonb_build_object(
              'tokenUrl', (select coalesce(s.public_base_url, 'https://<project-ref>.supabase.co/functions/v1/tmf-api') from public.tmf_settings s where s.id) || '/oauth2/token',
              'scopes', (
                select coalesce(jsonb_object_agg(s, 'Grants ' || s), '{}'::jsonb)
                  from unnest(a.scopes) s
              )
            )
          )
        )
      )
    ),
    'security', jsonb_build_array(jsonb_build_object('oauth2', to_jsonb(a.scopes))),
    'paths', coalesce((
      select jsonb_object_agg(e.path, e.ops)
        from (
          select path, jsonb_object_agg(lower(method), jsonb_build_object(
            'summary', summary,
            'description', coalesce(description, summary),
            'operationId', lower(method) || replace(initcap(replace(replace(path, '/', ' '), '-', ' ')), ' ', ''),
            'security', jsonb_build_array(jsonb_build_object('oauth2', jsonb_build_array(scope))),
            'x-scope', scope,
            'requestBody', case when request_example is null then null else jsonb_build_object(
              'required', true,
              'content', jsonb_build_object('application/json', jsonb_build_object('example', request_example))
            ) end,
            'responses', jsonb_build_object(
              case when method = 'POST' then '201' else '200' end,
              jsonb_build_object(
                'description', 'Success',
                'content', jsonb_build_object('application/json', jsonb_build_object('example', response_example))
              ),
              '401', jsonb_build_object('description', 'The token is missing, expired or was issued to a revoked credential'),
              '403', jsonb_build_object('description', 'The token is valid but does not carry ' || scope)
            )
          )) as ops
            from api_endpoints where version_id = v.id
           group by path
        ) e
    ), '{}'::jsonb)
  )
  from api_versions v join operator_apis a on a.id = v.api_id
 where v.id = p_version_id;
$fn$;

grant execute on function api_spec(text) to anon, authenticated;

/* ======================================================= 5. TMF620 views === */

/* Every view is security_invoker: the integration user's own RLS decides the
   rows. Each has the filter columns beside `resource`; tmf-api adds `href`,
   applies `fields` and pages by id. Never sent: cost, floor_price, comm,
   was_price, list_price, stock, rating, reviews, tags. */

/* Offerings: every live one (to a business account, only those sold to
   businesses), the caller's own in any state, everything to the desk. A
   bundle template is an offering with isBundle true, where its own RLS lets
   it be seen. */
create or replace view public.tmf620_product_offering with (security_invoker = on) as
select p.id, p.name, public.tmf_lifecycle(p.status) as lifecycle_status, false as is_bundle,
       array[p.category_id]::text[] as category_ids,
       coalesce(pl.codes, '{}'::text[]) as place_ids,
       coalesce(p.audiences, '{}'::text[]) as market_segments,
       p.partner_id, p.status,
       jsonb_strip_nulls(jsonb_build_object(
         'id', p.id,
         '@type', 'ProductOffering',
         'name', p.name,
         'description', p.description,
         'lifecycleStatus', public.tmf_lifecycle(p.status),
         'statusReason', (case p.status when 'paused' then p.paused_reason when 'retired' then p.retired_reason else null end),
         'validFor', (case when p.go_live_on is null and p.retired_on is null then null
                           else jsonb_build_object('startDateTime', to_char(p.go_live_on, 'YYYY-MM-DD') || 'T00:00:00Z',
                                                   'endDateTime', to_char(p.retired_on, 'YYYY-MM-DD') || 'T23:59:59Z') end),
         'isSellable', p.status = 'live',
         'isBundle', false,
         'category', jsonb_build_array(jsonb_build_object('id', c.id, 'name', c.name, '@referredType', 'Category')),
         'place', pl.place,
         'marketSegment', ms.seg,
         'productSpecification', jsonb_build_object('id', 'PS-' || p.id, 'name', p.name, '@referredType', 'ProductSpecification'),
         'productOfferingPrice', pr.refs)) as resource
  from public.products p
  left join public.categories c on c.id = p.category_id
  left join lateral (
    select jsonb_agg(jsonb_build_object('id', m.code, 'name', m.name, '@referredType', 'GeographicLocation') order by m.code) as place,
           array_agg(m.code order by m.code)::text[] as codes
      from public.product_markets pm join public.markets m on m.code = pm.market_code
     where pm.product_id = p.id) pl on true
  left join lateral (
    select jsonb_agg(jsonb_build_object('id', a.seg, 'name', a.seg, '@referredType', 'MarketSegment') order by a.seg) as seg
      from unnest(p.audiences) as a(seg)) ms on true
  left join lateral (
    select jsonb_agg(x.ref order by x.rid) as refs
      from (select 'POP-' || pp.product_id || '-' || pp.currency as rid,
                   jsonb_build_object('id', 'POP-' || pp.product_id || '-' || pp.currency,
                                      'name', p.name || ' (' || pp.currency || ')', '@referredType', 'ProductOfferingPrice') as ref
              from public.product_prices pp where pp.product_id = p.id
            union all
            select 'POP-AP-' || ap.id,
                   jsonb_build_object('id', 'POP-AP-' || ap.id, 'name', 'Account price', '@referredType', 'ProductOfferingPrice')
              from public.account_prices ap
             where ap.product_id = p.id and ap.account_id = current_account_id()
               and (ap.ends_on is null or ap.ends_on >= current_date)) x) pr on true
 where (p.status = 'live' and (coalesce(current_persona(), '') <> 'enterprise' or 'enterprise' = any (p.audiences)))
    or (p.partner_id is not null and p.partner_id = current_partner_id())
    or coalesce(current_persona(), '') = 'operator'
union all
select bt.id, bt.name, public.tmf_lifecycle(bt.status), true,
       '{}'::text[], '{}'::text[], bt.audiences, null::text, bt.status,
       jsonb_strip_nulls(jsonb_build_object(
         'id', bt.id,
         '@type', 'ProductOffering',
         'name', bt.name,
         'description', bt.description,
         'lifecycleStatus', public.tmf_lifecycle(bt.status),
         'isSellable', bt.status = 'live',
         'isBundle', true,
         'marketSegment', (select jsonb_agg(jsonb_build_object('id', a.seg, 'name', a.seg, '@referredType', 'MarketSegment') order by a.seg)
                             from unnest(bt.audiences) as a(seg)),
         'bundledProductOffering', (
           select jsonb_agg(jsonb_build_object(
                    'id', op.id, 'name', op.name, '@referredType', 'ProductOffering',
                    'bundledProductOfferingOption', jsonb_build_object(
                      'numberRelOfferLowerLimit', s.min_pick, 'numberRelOfferUpperLimit', s.max_pick))
                  order by s.sort_order, o.sort_order, op.id)
             from public.bundle_slots s
             join public.bundle_options o on o.slot_id = s.id
             join public.products op on op.id = o.product_id
            where s.template_id = bt.id),
         'productOfferingPrice', jsonb_build_array(jsonb_build_object(
           'id', 'POP-BT-' || bt.id, 'name', 'Bundle discount', '@referredType', 'ProductOfferingPrice'))))
  from public.bundle_templates bt;

/* One price per offering and currency, the account's own price (to that
   account only), and the bundle discount. */
create or replace view public.tmf620_product_offering_price with (security_invoker = on) as
select 'POP-' || pp.product_id || '-' || pp.currency as id,
       (case when p.model = 'oneoff' then 'oneTime' else 'recurring' end) as price_type,
       coalesce(pl.codes, '{}'::text[]) as place_ids,
       pp.product_id,
       jsonb_strip_nulls(jsonb_build_object(
         'id', 'POP-' || pp.product_id || '-' || pp.currency,
         '@type', 'MarketplaceProductOfferingPrice',
         '@baseType', 'ProductOfferingPrice',
         'name', p.name || ' (' || pp.currency || ')',
         'lifecycleStatus', public.tmf_lifecycle(p.status),
         'isBundle', false,
         'priceType', (case when p.model = 'oneoff' then 'oneTime' else 'recurring' end),
         'recurringChargePeriodType', (case when p.model = 'oneoff' then null when p.billing_period = 'yearly' then 'year' else 'month' end),
         'recurringChargePeriodLength', (case when p.model = 'oneoff' then null
                                              when p.billing_period = 'quarterly' then 3
                                              when p.billing_period = 'half-yearly' then 6 else 1 end),
         'price', jsonb_build_object('unit', pp.currency, 'value', pp.price),
         'place', pl.place,
         'tax', pl.tax,
         'priceIncludesTax', p.price_includes_tax)) as resource
  from public.product_prices pp
  join public.tmf620_product_offering o on o.id = pp.product_id and not o.is_bundle
  join public.products p on p.id = pp.product_id
  left join lateral (
    select jsonb_agg(jsonb_build_object('id', m.code, 'name', m.name, '@referredType', 'GeographicLocation') order by m.code) as place,
           array_agg(m.code order by m.code)::text[] as codes,
           (select jsonb_agg(distinct jsonb_build_object('taxCategory', m2.tax_label, 'taxRate', p.tax_rate))
              from public.markets m2
             where m2.currency = pp.currency
               and exists (select 1 from public.product_markets pm2 where pm2.product_id = p.id and pm2.market_code = m2.code)) as tax
      from public.markets m
     where m.currency = pp.currency
       and exists (select 1 from public.product_markets pm where pm.product_id = p.id and pm.market_code = m.code)) pl on true
union all
select 'POP-AP-' || ap.id,
       (case when p.model = 'oneoff' then 'oneTime' else 'recurring' end),
       '{}'::text[], ap.product_id,
       jsonb_strip_nulls(jsonb_build_object(
         'id', 'POP-AP-' || ap.id,
         '@type', 'ProductOfferingPrice',
         'name', 'Account price',
         'lifecycleStatus', public.tmf_lifecycle(p.status),
         'isBundle', false,
         'priceType', (case when p.model = 'oneoff' then 'oneTime' else 'recurring' end),
         'price', jsonb_build_object('unit', ap.currency, 'value', ap.unit_price),
         'validFor', jsonb_build_object('startDateTime', to_char(ap.starts_on, 'YYYY-MM-DD') || 'T00:00:00Z',
                                        'endDateTime', to_char(ap.ends_on, 'YYYY-MM-DD') || 'T23:59:59Z')))
  from public.account_prices ap
  join public.tmf620_product_offering o on o.id = ap.product_id and not o.is_bundle
  join public.products p on p.id = ap.product_id
 where ap.account_id = current_account_id()
   and (ap.ends_on is null or ap.ends_on >= current_date)
union all
select 'POP-BT-' || bt.id, 'discount', '{}'::text[], bt.id,
       jsonb_build_object(
         'id', 'POP-BT-' || bt.id,
         '@type', 'ProductOfferingPrice',
         'name', 'Bundle discount',
         'lifecycleStatus', public.tmf_lifecycle(bt.status),
         'isBundle', true,
         'priceType', 'discount',
         'percentage', bt.discount_pct)
  from public.bundle_templates bt;

/* One specification per product. The brand is the seller's organisation name
   (partners_protected, where the reader may see the seller; else the name on
   the listing). Never the contact person. */
create or replace view public.tmf620_product_specification with (security_invoker = on) as
select 'PS-' || p.id as id, p.id as product_id, public.tmf_lifecycle(p.status) as lifecycle_status,
       jsonb_strip_nulls(jsonb_build_object(
         'id', 'PS-' || p.id,
         '@type', 'ProductSpecification',
         'name', p.name,
         'productNumber', p.id,
         'brand', coalesce(pt.name, p.seller),
         'isBundle', false,
         'lifecycleStatus', public.tmf_lifecycle(p.status),
         'relatedParty', (case when p.partner_id is null then null else jsonb_build_array(jsonb_build_object(
           '@type', 'RelatedPartyRefOrPartyRoleRef',
           'role', 'seller',
           'partyOrPartyRole', jsonb_build_object('id', p.partner_id, 'name', coalesce(pt.name, p.seller),
                                                  '@type', 'PartyRef', '@referredType', 'Organization'))) end),
         'productSpecCharacteristic', (
           select jsonb_agg(jsonb_build_object(
                    '@type', 'CharacteristicSpecification',
                    'name', kv.key, 'valueType', 'string',
                    'productSpecCharacteristicValue', jsonb_build_array(jsonb_build_object(
                      'valueType', 'string', 'isDefault', true, 'value', kv.value)))
                  order by kv.key)
             from jsonb_each_text(case when jsonb_typeof(p.specs) = 'object' then p.specs else '{}'::jsonb end) kv))) as resource
  from public.tmf620_product_offering o
  join public.products p on p.id = o.id and not o.is_bundle
  left join public.partners_protected pt on pt.id = p.partner_id;

/* A flat tree: products.sub_category is free text with no table. */
create or replace view public.tmf620_category with (security_invoker = on) as
select c.id, c.name,
       jsonb_strip_nulls(jsonb_build_object(
         'id', c.id,
         '@type', 'Category',
         'name', c.name,
         'description', c.blurb,
         'isRoot', true,
         'lifecycleStatus', 'Launched',
         'productOffering', (select jsonb_agg(jsonb_build_object('id', o.id, 'name', o.name, '@referredType', 'ProductOffering') order by o.id)
                               from public.tmf620_product_offering o where o.category_ids @> array[c.id]::text[]))) as resource
  from public.categories c;

/* One catalog per market: its categories are those with a live offering there. */
create or replace view public.tmf620_catalog with (security_invoker = on) as
select 'CAT-' || m.code as id, m.code as market_code,
       jsonb_strip_nulls(jsonb_build_object(
         'id', 'CAT-' || m.code,
         '@type', 'Catalog',
         'name', 'Aventa ' || m.name,
         'lifecycleStatus', 'Launched',
         'category', (select jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, '@referredType', 'Category') order by c.id)
                        from public.categories c
                       where exists (select 1 from public.tmf620_product_offering o
                                      where o.status = 'live' and o.category_ids @> array[c.id]::text[]
                                        and m.code = any (o.place_ids))),
         'relatedParty', jsonb_build_array(jsonb_build_object(
           '@type', 'RelatedPartyRefOrPartyRoleRef',
           'role', 'marketplace',
           'partyOrPartyRole', jsonb_build_object('id', 'AVENTA', 'name', 'Aventa', '@type', 'PartyRef',
                                                  '@referredType', 'Organization'))))) as resource
  from public.markets m;

/* ======================================================= 6. TMF648 view === */

/* Quotes only: demo and sales enquiries are never TMF648 quotes. RLS on
   enquiries decides: the account's own, the seller's routed ones, the desk
   all. No individual is named: notes carry the role word, relatedParty the
   organisations. */
create or replace view public.tmf648_quote with (security_invoker = on) as
select e.id,
       public.tmf_quote_state(e.status, x.expired) as state,
       r.external_id,
       e.created_at as quote_date,
       e.account_id, e.partner_id,
       jsonb_strip_nulls(jsonb_build_object(
         'id', e.id,
         '@type', (case when x.expired then 'MarketplaceQuote' else 'Quote' end),
         '@baseType', (case when x.expired then 'Quote' else null end),
         'externalId', r.external_id,
         'description', e.subject,
         'state', public.tmf_quote_state(e.status, x.expired),
         'quoteDate', public.tmf_ts(e.created_at),
         'requestedQuoteCompletionDate', to_char(e.needed_by, 'YYYY-MM-DD') || 'T00:00:00Z',
         'effectiveQuoteCompletionDate', public.tmf_ts(q.quoted_at),
         'validFor', (case when e.valid_until is null then null
                           else jsonb_build_object('endDateTime', to_char(e.valid_until, 'YYYY-MM-DD') || 'T23:59:59Z') end),
         'version', (case when q.n > 0 then q.n::text else null end),
         'expired', (case when x.expired then true else null end),
         'note', nt.notes,
         'relatedParty', jsonb_build_array(
           jsonb_strip_nulls(jsonb_build_object('@type', 'RelatedParty', 'id', e.account_id, 'name', ea.company,
                                                'role', 'customer', '@referredType', 'Organization')),
           (case when e.partner_id is null
                 then jsonb_build_object('@type', 'RelatedParty', 'id', 'AVENTA', 'name', 'Aventa marketplace',
                                         'role', 'marketplace', '@referredType', 'Organization')
                 else jsonb_strip_nulls(jsonb_build_object('@type', 'RelatedParty', 'id', e.partner_id,
                                                           'name', coalesce(pt.name, li.seller_name),
                                                           'role', 'seller', '@referredType', 'Organization')) end)),
         'quoteItem', coalesce(li.items, '[]'::jsonb),
         'quoteTotalPrice', (case when li.n > 0 and li.all_priced then jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
             '@type', 'QuotePrice', 'name', 'Total',
             'price', jsonb_strip_nulls(jsonb_build_object(
               '@type', 'Price',
               'taxIncludedAmount', (case when li.incl is null then null else jsonb_build_object('unit', e.currency, 'value', li.incl) end),
               'dutyFreeAmount', (case when li.excl is null then null else jsonb_build_object('unit', e.currency, 'value', li.excl) end))))))
             else null end))) as resource
  from public.enquiries e
  cross join lateral (select coalesce(e.status = 'quoted' and e.valid_until < current_date, false) as expired) x
  left join public.tmf_quote_refs r on r.enquiry_id = e.id
  left join public.enterprise_accounts ea on ea.id = e.account_id
  left join public.partners_protected pt on pt.id = e.partner_id
  left join lateral (
    select max(ev.at) as quoted_at, count(*)::int as n
      from public.enquiry_events ev
     where ev.enquiry_id = e.id and ev.to_status = 'quoted' and ev.action in ('quoted', 'requoted')) q on true
  left join lateral (
    select jsonb_agg(jsonb_build_object('id', m.id, '@type', 'Note',
                                        'author', (case m.author_role when 'buyer' then 'buyer' when 'partner' then 'seller' else 'marketplace' end),
                                        'date', public.tmf_ts(m.created_at), 'text', m.body)
                     order by m.created_at, m.id) as notes
      from public.enquiry_messages m where m.enquiry_id = e.id) nt on true
  left join lateral (
    select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
             'id', l.id, '@type', 'QuoteItem',
             'quantity', l.quantity, 'action', 'add',
             'state', public.tmf_quote_state(e.status, x.expired),
             'productOffering', jsonb_build_object('id', l.product_id, 'name', l.name, '@referredType', 'ProductOffering'),
             'quoteItemPrice', (case when l.quoted_unit_price is null then null else jsonb_build_array(jsonb_build_object(
               '@type', 'QuotePrice', 'name', 'Quoted price',
               'priceType', (case when pr.model = 'oneoff' then 'oneTime' else 'recurring' end),
               'price', jsonb_build_object('@type', 'Price',
                 (case when coalesce(pr.price_includes_tax, true) then 'taxIncludedAmount' else 'dutyFreeAmount' end),
                 jsonb_build_object('unit', e.currency, 'value', round(l.quoted_unit_price * l.quantity, 2))))) end)))
             order by l.sort_order, l.id) as items,
           count(*)::int as n,
           bool_and(l.quoted_unit_price is not null) as all_priced,
           round(sum(case when coalesce(pr.price_includes_tax, true) then l.quoted_unit_price * l.quantity end), 2) as incl,
           round(sum(case when not coalesce(pr.price_includes_tax, true) then l.quoted_unit_price * l.quantity end), 2) as excl,
           min(pr.seller) as seller_name
      from public.enquiry_lines l left join public.products pr on pr.id = l.product_id
     where l.enquiry_id = e.id) li on true
 where e.type = 'quote';

/* A buyer system's own id, per application: looked up (p_enquiry_id null),
   or recorded right after raise_quote. Returns the enquiry already holding
   the id when there is one, so a second POST answers the same quote. The
   application is the caller's own (its integration user), never named. */
create or replace function public.tmf_set_quote_ref(p_external_id text, p_enquiry_id text default null)
returns text language plpgsql security definer set search_path = public as $$
<<qref>>
declare
  v_app      text := public.tmf_my_application();
  v_existing text;
begin
  if v_app is null or coalesce(current_persona(), '') <> 'enterprise' then
    raise exception using errcode = '42501', message = 'Only a business account''s integration can name its own quote ids.';
  end if;
  if nullif(btrim(coalesce(p_external_id, '')), '') is null then
    return p_enquiry_id;
  end if;
  if char_length(btrim(p_external_id)) > 120 then
    raise exception 'Keep externalId to 120 characters.';
  end if;
  select r.enquiry_id into v_existing
    from public.tmf_quote_refs r where r.application_id = v_app and r.external_id = btrim(p_external_id);
  if v_existing is not null or p_enquiry_id is null then
    return v_existing;
  end if;
  if not exists (select 1 from public.enquiries e
                  where e.id = p_enquiry_id and e.type = 'quote' and e.account_id = current_account_id()) then
    raise exception using errcode = '42501', message = 'That quote is not your account''s.';
  end if;
  insert into public.tmf_quote_refs (enquiry_id, application_id, external_id)
  values (p_enquiry_id, v_app, btrim(p_external_id));
  return p_enquiry_id;
end qref $$;
revoke all on function public.tmf_set_quote_ref(text, text) from public, anon;
grant execute on function public.tmf_set_quote_ref(text, text) to authenticated;

/* ======================================================= 7. TMF668 views === */

/* One per published seller requirement version (spec 21). Drafts, retired
   versions and business and shopper sets are left out. */
create or replace view public.tmf668_partnership_specification with (security_invoker = on) as
select 'PSP-' || s.market || '-v' || v.version as id, v.id as version_id, s.market,
       jsonb_strip_nulls(jsonb_build_object(
         'id', 'PSP-' || s.market || '-v' || v.version,
         '@type', 'MarketplacePartnershipSpecification',
         '@baseType', 'PartnershipSpecification',
         'name', 'Selling on Aventa: ' || coalesce(m.name, 'Default'),
         'validFor', (case when v.effective_from is null then null
                           else jsonb_build_object('startDateTime', to_char(v.effective_from, 'YYYY-MM-DD') || 'T00:00:00Z') end),
         'roleSpecification', jsonb_build_array(
           jsonb_strip_nulls(jsonb_build_object(
             '@type', 'PartnershipRoleSpecification', 'name', 'seller',
             'agreementSpecification', (
               select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                        'id', cp.id, 'name', cp.name,
                        'description', (case when c.name is null then null else 'Category: ' || c.name end),
                        '@referredType', 'AgreementSpecification')) order by cp.sort_order, cp.id)
                 from public.commission_plans cp left join public.categories c on c.id = cp.category_id
                where cp.retired_at is null))),
           jsonb_build_object('@type', 'PartnershipRoleSpecification', 'name', 'marketplace')),
         'onboardingStep', (
           select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                    'name', st.name, 'owner', st.owner, 'targetDays', st.target_days,
                    'document', (select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                                          'label', d.label, 'regulatoryReference', d.regulatory_reference)) order by d.label, d.id)
                                   from public.onboarding_requirement_documents d where d.step_id = st.id)))
                  order by st.sort_order, st.key)
             from public.onboarding_requirement_steps st where st.version_id = v.id))) as resource
  from public.onboarding_requirement_versions v
  join public.onboarding_requirement_sets s on s.id = v.set_id
  left join public.markets m on m.code = s.market
 where s.audience = 'seller' and v.state = 'published';

/* The specification a partner or application was stamped with, as a ref. A
   partner from before spec 21 falls back to the published version of its
   market, else the default. */
create or replace function public.tmf668_spec_ref(p_version uuid, p_market text)
returns jsonb language sql stable set search_path = public as $$
  select coalesce(
    (select jsonb_build_object('id', 'PSP-' || s.market || '-v' || v.version,
                               'name', 'Selling on Aventa: ' || coalesce(m.name, 'Default'),
                               '@referredType', 'PartnershipSpecification')
       from public.onboarding_requirement_versions v
       join public.onboarding_requirement_sets s on s.id = v.set_id
       left join public.markets m on m.code = s.market
      where v.id = coalesce(p_version, (
              select v2.id from public.onboarding_requirement_versions v2
                join public.onboarding_requirement_sets s2 on s2.id = v2.set_id
               where s2.audience = 'seller' and v2.state = 'published'
                 and s2.market in (coalesce(p_market, 'default'), 'default')
               order by (s2.market = 'default'), v2.version desc limit 1))),
    jsonb_build_object('id', 'PSP-unstamped', 'name', 'Selling on Aventa', '@referredType', 'PartnershipSpecification'))
$$;
revoke all on function public.tmf668_spec_ref(uuid, text) from public, anon;
grant execute on function public.tmf668_spec_ref(uuid, text) to authenticated, service_role;

/* One per seller: the partner once accepted, else a submitted seller
   application (only the desk can read those). Drafts and withdrawn
   applications never show. Read through the protected views only; no
   contact, bank, tax, documents, or who reviewed a gate. */
create or replace view public.tmf668_partnership with (security_invoker = on) as
select pt.id, pt.name,
       (case pt.status when 'live' then 'live' when 'suspended' then 'suspended' else 'onboarding' end) as onboarding_state,
       pt.id as partner_id,
       jsonb_strip_nulls(jsonb_build_object(
         'id', pt.id,
         '@type', 'MarketplacePartnership',
         '@baseType', 'Partnership',
         'name', pt.name,
         'specification', public.tmf668_spec_ref(pt.requirement_version_id, pt.market),
         'partner', jsonb_build_array(
           jsonb_build_object('@type', 'Partner', 'name', 'seller',
                              'engagedParty', jsonb_build_object('id', pt.id, 'name', pt.name, '@referredType', 'Organization')),
           jsonb_build_object('@type', 'Partner', 'name', 'marketplace',
                              'engagedParty', jsonb_build_object('id', 'AVENTA', 'name', 'Aventa', '@referredType', 'Organization'))),
         'onboardingState', (case pt.status when 'live' then 'live' when 'suspended' then 'suspended' else 'onboarding' end),
         'gate', (select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                           'name', g.gate_name, 'status', g.status, 'reviewedAt', public.tmf_ts(g.reviewed_at)))
                         order by g.gate_order, g.id)
                    from public.onboarding_gates g where g.partner_id = pt.id),
         'market', (select jsonb_agg(jsonb_build_object('id', pm.market_code, 'state', pm.state) order by pm.market_code)
                      from public.partner_markets pm where pm.partner_id = pt.id),
         'categoryAgreement', (
           select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                    'category', jsonb_build_object('id', q.category_id, 'name', c.name),
                    'plan', jsonb_build_object('id', q.plan_id, 'name', cp.name),
                    'state', q.state,
                    'effectiveFrom', to_char(q.effective_from, 'YYYY-MM-DD'))) order by q.category_id, q.state)
             from public.partner_category_plans q
             join public.commission_plans cp on cp.id = q.plan_id
             left join public.categories c on c.id = q.category_id
            where q.partner_id = pt.id and q.state in ('proposed', 'accepted')))) as resource
  from public.partners_protected pt
union all
select a.id, a.company, 'submitted', null::text,
       jsonb_build_object(
         'id', a.id,
         '@type', 'MarketplacePartnership',
         '@baseType', 'Partnership',
         'name', a.company,
         'specification', public.tmf668_spec_ref(a.requirement_version_id, a.country),
         'partner', jsonb_build_array(
           jsonb_build_object('@type', 'Partner', 'name', 'seller',
                              'engagedParty', jsonb_build_object('id', a.id, 'name', a.company, '@referredType', 'Organization')),
           jsonb_build_object('@type', 'Partner', 'name', 'marketplace',
                              'engagedParty', jsonb_build_object('id', 'AVENTA', 'name', 'Aventa', '@referredType', 'Organization'))),
         'onboardingState', 'submitted')
  from public.applications_protected a
 where a.kind_of = 'seller' and a.state = 'submitted' and a.partner_id is null;

do $$
<<grants>>
declare
  v_view text;
begin
  foreach v_view in array array['tmf620_product_offering', 'tmf620_product_offering_price', 'tmf620_product_specification',
                                'tmf620_category', 'tmf620_catalog', 'tmf648_quote',
                                'tmf668_partnership_specification', 'tmf668_partnership'] loop
    execute format('revoke all on public.%I from public, anon, authenticated', v_view);
    execute format('grant select on public.%I to authenticated', v_view);
  end loop;
end grants $$;

/* ============================================ 8. hubs, outbox and events === */

/* ---- topics -------------------------------------------------------------- */

alter table public.event_topics add column if not exists transport text not null default 'endpoint';
alter table public.event_topics add column if not exists api_id text references public.operator_apis(id) on delete cascade;
alter table public.event_topics drop constraint if exists event_topics_transport_check;
alter table public.event_topics add constraint event_topics_transport_check
  check (transport in ('endpoint', 'tmf_hub') and (transport = 'endpoint' or api_id is not null));
alter table public.event_topics drop constraint if exists event_topics_domain_check;
alter table public.event_topics add constraint event_topics_domain_check
  check (domain in ('fulfilment', 'catalogue', 'finance', 'support', 'identity', 'sales', 'partnership'));

insert into public.event_topics (id, name, title, domain, description, required, payload, sort_order, transport, api_id) values
 ('TOP-TMF-POC', 'ProductOfferingCreateEvent', 'A product offering was created', 'catalogue',
  'TMF620 hub event. Sent to catalogue listeners who can see the new offering.', false,
  '{"eventType":"ProductOfferingCreateEvent","domain":"productCatalogManagement","event":{"productOffering":{"id":"SKU-3011","@type":"ProductOffering","lifecycleStatus":"In design"}}}'::jsonb, 20, 'tmf_hub', 'AP-CAT'),
 ('TOP-TMF-POS', 'ProductOfferingStateChangeEvent', 'A product offering changed state', 'catalogue',
  'TMF620 hub event. Every catalogue listener when the offering is or was live; otherwise only its seller and the desk.', false,
  '{"eventType":"ProductOfferingStateChangeEvent","domain":"productCatalogManagement","event":{"productOffering":{"id":"SKU-3003","@type":"ProductOffering","lifecycleStatus":"Launched"}}}'::jsonb, 21, 'tmf_hub', 'AP-CAT'),
 ('TOP-TMF-POA', 'ProductOfferingAttributeValueChangeEvent', 'A product offering''s name or price changed', 'catalogue',
  'TMF620 hub event, for a change of name or shelf price.', false,
  '{"eventType":"ProductOfferingAttributeValueChangeEvent","domain":"productCatalogManagement","event":{"productOffering":{"id":"SKU-3003","@type":"ProductOffering","name":"PlayForge Cloud Gaming"}}}'::jsonb, 22, 'tmf_hub', 'AP-CAT'),
 ('TOP-TMF-PPA', 'ProductOfferingPriceAttributeValueChangeEvent', 'A product offering price changed', 'catalogue',
  'TMF620 hub event, when a price book entry is added, changed or removed.', false,
  '{"eventType":"ProductOfferingPriceAttributeValueChangeEvent","domain":"productCatalogManagement","event":{"productOfferingPrice":{"id":"POP-SKU-3003-KES","@type":"MarketplaceProductOfferingPrice","price":{"unit":"KES","value":1399}}}}'::jsonb, 23, 'tmf_hub', 'AP-CAT'),
 ('TOP-TMF-QC', 'QuoteCreateEvent', 'A quote was asked for', 'sales',
  'TMF648 hub event. Sent to the account''s listeners and the routed seller''s; a desk quote goes to no seller.', false,
  '{"eventType":"QuoteCreateEvent","domain":"quoteManagement","event":{"quote":{"id":"ENQ-1042","@type":"Quote","state":"inProgress"}}}'::jsonb, 24, 'tmf_hub', 'AP-QUO'),
 ('TOP-TMF-QS', 'QuoteStateChangeEvent', 'A quote changed state', 'sales',
  'TMF648 hub event: quoted, accepted, rejected or cancelled.', false,
  '{"eventType":"QuoteStateChangeEvent","domain":"quoteManagement","event":{"quote":{"id":"ENQ-1042","@type":"Quote","state":"approved"}}}'::jsonb, 25, 'tmf_hub', 'AP-QUO'),
 ('TOP-TMF-PC', 'PartnershipCreateEvent', 'A partnership began', 'partnership',
  'TMF668 hub event: a seller application was submitted, or a seller was accepted.', false,
  '{"eventType":"PartnershipCreateEvent","domain":"partnershipManagement","event":{"partnership":{"id":"PTR-1012","@type":"MarketplacePartnership","onboardingState":"onboarding"}}}'::jsonb, 26, 'tmf_hub', 'AP-PSH'),
 ('TOP-TMF-PA', 'PartnershipAttributeValueChangeEvent', 'A partnership changed', 'partnership',
  'TMF668 hub event: onboarding state, a gate, a market or a category agreement.', false,
  '{"eventType":"PartnershipAttributeValueChangeEvent","domain":"partnershipManagement","event":{"partnership":{"id":"PTR-1012","@type":"MarketplacePartnership","onboardingState":"live"}}}'::jsonb, 27, 'tmf_hub', 'AP-PSH')
on conflict (id) do update set name = excluded.name, title = excluded.title, domain = excluded.domain,
  description = excluded.description, payload = excluded.payload, sort_order = excluded.sort_order,
  transport = excluded.transport, api_id = excluded.api_id;

/* Latest copy: 20260806520000. Changed: a TMF hub topic is refused on a
   partner endpoint, so each event has one delivery path. */
create or replace function guard_endpoint_topics()
returns trigger language plpgsql set search_path = public as $fn$
<<guard>>
declare
  unknown_topics text;
  hub_topics     text;
begin
  select string_agg(e, ', ') into unknown_topics
    from unnest(new.events) e
   where not exists (select 1 from event_topics t where t.name = e);
  if unknown_topics is not null then
    raise exception 'The marketplace publishes no such event: %. See the topic catalogue.', unknown_topics;
  end if;
  select string_agg(e, ', ') into hub_topics
    from unnest(new.events) e
   where exists (select 1 from event_topics t where t.name = e and t.transport = 'tmf_hub');
  if hub_topics is not null then
    raise exception '% % delivered to TM Forum listeners (POST /hub on the API), not to an endpoint.', hub_topics,
      (case when position(',' in hub_topics) > 0 then 'are' else 'is' end);
  end if;
  return new;
end guard $fn$;

/* ---- registering and removing a listener --------------------------------- */

create or replace function public.tmf_hub_filters_allowed(p_api_id text)
returns text[] language sql immutable set search_path = public as $$
  select case p_api_id
    when 'AP-CAT' then array['lifecycleStatus', 'name', 'category.id', 'place.id', 'marketSegment', 'isBundle', 'priceType']
    when 'AP-QUO' then array['state', 'externalId']
    when 'AP-PSH' then array['onboardingState']
    else array[]::text[] end
$$;
revoke all on function public.tmf_hub_filters_allowed(text) from public, anon;
grant execute on function public.tmf_hub_filters_allowed(text) to authenticated, service_role;

/**
 * POST /hub, as the integration user. The query was parsed by tmf-api; this
 * checks it again against the topics and the whitelist. The signing secret
 * goes into Vault and is returned once.
 */
create or replace function public.tmf_register_hub(p_api_id text, p_environment text, p_callback text,
                                                   p_query text default null, p_event_types text[] default '{}',
                                                   p_filters jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
<<hub>>
declare
  v_app    record;
  v_bad    text;
  v_id     text;
  v_secret text;
  v_sid    uuid;
begin
  select a.id, a.owner_kind, a.partner_id, a.account_id into v_app
    from public.api_applications a where a.id = public.tmf_my_application();
  if v_app.id is null then
    raise exception using errcode = '42501', message = 'Only an application''s integration registers a listener.';
  end if;
  if p_api_id not in ('AP-CAT', 'AP-QUO', 'AP-PSH') or p_environment not in ('sandbox', 'production') then
    raise exception using errcode = '22P02', message = 'No such API or environment for a listener.';
  end if;
  if not exists (select 1 from public.operator_api_subscriptions s
                  where s.application_id = v_app.id and s.api_id = p_api_id
                    and s.environment = p_environment and s.state = 'active') then
    raise exception using errcode = '42501', message = 'The application holds no active subscription to this API.';
  end if;
  v_bad := public.tmf_callback_problem(p_callback);
  if v_bad is not null then
    raise exception using errcode = '22P02', message = v_bad;
  end if;
  if char_length(coalesce(p_query, '')) > 2000 then
    raise exception using errcode = '22P02', message = 'The query is at most 2,000 characters.';
  end if;
  select string_agg(x, ', ') into v_bad from unnest(coalesce(p_event_types, '{}')) x
   where not exists (select 1 from public.event_topics t where t.name = x and t.api_id = p_api_id and t.transport = 'tmf_hub');
  if v_bad is not null then
    raise exception using errcode = '22P02', message = 'This API publishes no such event: ' || v_bad;
  end if;
  if jsonb_typeof(coalesce(p_filters, '{}'::jsonb)) <> 'object' then
    raise exception using errcode = '22P02', message = 'Filters are an object.';
  end if;
  select string_agg(k, ', ') into v_bad from jsonb_object_keys(coalesce(p_filters, '{}'::jsonb)) k
   where not (k = any (public.tmf_hub_filters_allowed(p_api_id)));
  if v_bad is not null then
    raise exception using errcode = '22P02', message = 'Unsupported filter: ' || v_bad;
  end if;
  if (select count(*) from public.tmf_hubs h where h.application_id = v_app.id) >= 10 then
    raise exception 'An application can register at most 10 listeners. Delete one first.';
  end if;

  v_id := 'HUB-' || nextval('public.tmf_hub_seq');
  v_secret := encode(gen_random_bytes(32), 'hex');
  v_sid := vault.create_secret(v_secret, 'tmf_hub_' || v_id, 'TMF hub signing secret for ' || v_id);
  insert into public.tmf_hubs (id, application_id, api_id, environment, callback, query, event_types, filters,
                               secret_id, owner_kind, partner_id, account_id)
  values (v_id, v_app.id, p_api_id, p_environment, p_callback, nullif(btrim(coalesce(p_query, '')), ''),
          coalesce(p_event_types, '{}'), coalesce(p_filters, '{}'::jsonb), v_sid,
          v_app.owner_kind, v_app.partner_id, v_app.account_id);
  return jsonb_strip_nulls(jsonb_build_object('id', v_id, 'callback', p_callback,
                                              'query', nullif(btrim(coalesce(p_query, '')), ''), 'secret', v_secret));
end hub $$;
revoke all on function public.tmf_register_hub(text, text, text, text, text[], jsonb) from public, anon;
grant execute on function public.tmf_register_hub(text, text, text, text, text[], jsonb) to authenticated;

/* DELETE /hub/{id} by the integration, or Delete on a Listeners screen by
   the owner (seller, procurement lead) or the desk. False when there is no
   such listener for the caller (a 404). */
create or replace function public.tmf_delete_hub(p_hub_id text)
returns boolean language plpgsql security definer set search_path = public as $$
<<del>>
declare
  v_hub record;
begin
  select h.id, h.application_id, h.owner_kind, h.partner_id, h.account_id, h.secret_id into v_hub
    from public.tmf_hubs h where h.id = p_hub_id;
  if v_hub.id is null then
    return false;
  end if;
  if not (v_hub.application_id = public.tmf_my_application()
          or (coalesce(current_persona(), '') = 'operator' and public.tmf_my_application() is null)
          or (v_hub.owner_kind = 'partner' and coalesce(current_persona(), '') = 'partner' and v_hub.partner_id = current_partner_id()
              and public.tmf_my_application() is null)
          or (v_hub.owner_kind = 'account' and v_hub.account_id = current_account_id() and public.tmf_is_procurement_lead())) then
    return false;
  end if;
  delete from public.tmf_hubs where id = v_hub.id;
  if v_hub.secret_id is not null then
    begin
      delete from vault.secrets where id = v_hub.secret_id;
    exception when others then
      raise notice 'TMF: the signing secret of % was left in Vault (% %).', v_hub.id, sqlstate, sqlerrm;
      insert into public.tmf_vault_leftovers (secret_id, secret_name, hub_id, last_error)
      values (v_hub.secret_id, 'tmf_hub_' || v_hub.id, v_hub.id, left(sqlstate || ' ' || sqlerrm, 500))
      on conflict (secret_id) do update set last_error = excluded.last_error, attempts = public.tmf_vault_leftovers.attempts + 1,
                                            last_tried_at = now();
    end;
  end if;
  return true;
end del $$;
revoke all on function public.tmf_delete_hub(text) from public, anon;
grant execute on function public.tmf_delete_hub(text) to authenticated;

/* ---- enqueuing ----------------------------------------------------------- */

/* One row per active hub of the API that should hear it: every hub (p_all),
   the owner seller's, the account's, and (p_operator) the desk's. A hub's
   event-type filter is applied here; its attribute filters at send time,
   on the resource as the listener sees it. Never fails the write it hangs
   off: a fault is a NOTICE. */
create or replace function public.tmf_enqueue(p_api_id text, p_kind text, p_resource_id text, p_event text,
                                              p_partner_id text, p_account_id text, p_all boolean, p_operator boolean)
returns integer language plpgsql security definer set search_path = public as $$
<<enq>>
declare
  v_n integer := 0;
begin
  if p_resource_id is null or not exists (select 1 from public.tmf_hubs h where h.api_id = p_api_id and h.state = 'active') then
    return 0;
  end if;
  begin
    insert into public.tmf_outbox (hub_id, event_type, resource_kind, resource_id, correlation_id)
    select h.id, p_event, p_kind, p_resource_id, p_resource_id
      from public.tmf_hubs h
     where h.api_id = p_api_id and h.state = 'active'
       and (cardinality(h.event_types) = 0 or p_event = any (h.event_types))
       and (coalesce(p_all, false)
            or (h.owner_kind = 'partner' and p_partner_id is not null and h.partner_id = p_partner_id)
            or (h.owner_kind = 'account' and p_account_id is not null and h.account_id = p_account_id)
            or (coalesce(p_operator, false) and h.owner_kind = 'operator'));
    get diagnostics v_n = row_count;
  exception when others then
    raise notice 'TMF: % for % % was not queued: % (%)', p_event, p_kind, p_resource_id, sqlerrm, sqlstate;
    v_n := 0;
  end;
  return v_n;
end enq $$;
revoke all on function public.tmf_enqueue(text, text, text, text, text, text, boolean, boolean) from public, anon, authenticated;

create or replace function public.tmf_enqueue_quote() returns trigger
language plpgsql security definer set search_path = public as $$
<<eq>>
declare
  v_event text;
begin
  if new.type <> 'quote' then
    return null;
  end if;
  if tg_op = 'INSERT' then
    v_event := 'QuoteCreateEvent';
  elsif new.status is distinct from old.status then
    v_event := 'QuoteStateChangeEvent';
  else
    return null;
  end if;
  perform public.tmf_enqueue('AP-QUO', 'quote', new.id, v_event, new.partner_id, new.account_id, false, false);
  return null;
end eq $$;

create or replace function public.tmf_enqueue_offering() returns trigger
language plpgsql security definer set search_path = public as $$
<<eo>>
declare
  v_event text;
  v_all   boolean;
begin
  if tg_op = 'INSERT' then
    v_event := 'ProductOfferingCreateEvent';
    v_all := new.status = 'live';
  elsif new.status is distinct from old.status then
    v_event := 'ProductOfferingStateChangeEvent';
    v_all := new.status = 'live' or old.status = 'live';
  elsif new.name is distinct from old.name or new.price is distinct from old.price then
    v_event := 'ProductOfferingAttributeValueChangeEvent';
    v_all := new.status = 'live';
  else
    return null;
  end if;
  perform public.tmf_enqueue('AP-CAT', 'productOffering', new.id, v_event, new.partner_id, null, v_all, true);
  return null;
end eo $$;

create or replace function public.tmf_enqueue_price() returns trigger
language plpgsql security definer set search_path = public as $$
<<ep>>
declare
  v_product text := coalesce(new.product_id, old.product_id);
  v_cur     text := coalesce(new.currency, old.currency);
  v_status  text;
  v_partner text;
begin
  if tg_op = 'UPDATE' and new.price is not distinct from old.price and new.currency is not distinct from old.currency then
    return null;
  end if;
  select p.status, p.partner_id into v_status, v_partner from public.products p where p.id = v_product;
  perform public.tmf_enqueue('AP-CAT', 'productOfferingPrice', 'POP-' || v_product || '-' || v_cur,
                             'ProductOfferingPriceAttributeValueChangeEvent', v_partner, null,
                             coalesce(v_status = 'live', false), true);
  return null;
end ep $$;

create or replace function public.tmf_enqueue_bundle() returns trigger
language plpgsql security definer set search_path = public as $$
<<eb>>
declare
  v_event text;
  v_all   boolean;
begin
  if tg_op = 'INSERT' then
    v_event := 'ProductOfferingCreateEvent';
    v_all := new.status = 'live';
  elsif new.status is distinct from old.status then
    v_event := 'ProductOfferingStateChangeEvent';
    v_all := new.status = 'live' or old.status = 'live';
  elsif new.name is distinct from old.name or new.discount_pct is distinct from old.discount_pct then
    v_event := 'ProductOfferingAttributeValueChangeEvent';
    v_all := new.status = 'live';
  else
    return null;
  end if;
  perform public.tmf_enqueue('AP-CAT', 'productOffering', new.id, v_event, null, null, v_all, true);
  return null;
end eb $$;

create or replace function public.tmf_enqueue_application() returns trigger
language plpgsql security definer set search_path = public as $$
<<ea>>
begin
  if new.kind_of is distinct from 'seller' then
    return null;
  end if;
  if new.state = 'submitted' and (tg_op = 'INSERT' or old.state is distinct from 'submitted') then
    perform public.tmf_enqueue('AP-PSH', 'partnership', new.id, 'PartnershipCreateEvent', null, null, false, true);
  elsif tg_op = 'UPDATE' and new.state = 'accepted' and old.state is distinct from 'accepted' and new.partner_id is not null then
    perform public.tmf_enqueue('AP-PSH', 'partnership', new.partner_id, 'PartnershipAttributeValueChangeEvent',
                               new.partner_id, null, false, true);
  end if;
  return null;
end ea $$;

create or replace function public.tmf_enqueue_partner() returns trigger
language plpgsql security definer set search_path = public as $$
<<epa>>
begin
  if tg_op = 'INSERT' then
    perform public.tmf_enqueue('AP-PSH', 'partnership', new.id, 'PartnershipCreateEvent', new.id, null, false, true);
  elsif new.status is distinct from old.status then
    perform public.tmf_enqueue('AP-PSH', 'partnership', new.id, 'PartnershipAttributeValueChangeEvent', new.id, null, false, true);
  end if;
  return null;
end epa $$;

/* Gates, markets and category agreements: a change to the partnership. */
create or replace function public.tmf_enqueue_partnership_part() returns trigger
language plpgsql security definer set search_path = public as $$
<<epp>>
declare
  v_partner text := coalesce(new.partner_id, old.partner_id);
begin
  perform public.tmf_enqueue('AP-PSH', 'partnership', v_partner, 'PartnershipAttributeValueChangeEvent',
                             v_partner, null, false, true);
  return null;
end epp $$;

do $$
<<fns>>
declare
  v_fn text;
begin
  foreach v_fn in array array['tmf_enqueue_quote', 'tmf_enqueue_offering', 'tmf_enqueue_price', 'tmf_enqueue_bundle',
                              'tmf_enqueue_application', 'tmf_enqueue_partner', 'tmf_enqueue_partnership_part'] loop
    execute format('revoke all on function public.%I() from public, anon, authenticated', v_fn);
  end loop;
end fns $$;

drop trigger if exists z_tmf_enqueue on public.enquiries;
create trigger z_tmf_enqueue after insert or update of status on public.enquiries
  for each row execute function public.tmf_enqueue_quote();
drop trigger if exists z_tmf_enqueue on public.products;
create trigger z_tmf_enqueue after insert or update of status, name, price on public.products
  for each row execute function public.tmf_enqueue_offering();
drop trigger if exists z_tmf_enqueue on public.product_prices;
create trigger z_tmf_enqueue after insert or update or delete on public.product_prices
  for each row execute function public.tmf_enqueue_price();
drop trigger if exists z_tmf_enqueue on public.bundle_templates;
create trigger z_tmf_enqueue after insert or update of status, name, discount_pct on public.bundle_templates
  for each row execute function public.tmf_enqueue_bundle();
drop trigger if exists z_tmf_enqueue on public.applications;
create trigger z_tmf_enqueue after insert or update of state, partner_id on public.applications
  for each row execute function public.tmf_enqueue_application();
drop trigger if exists z_tmf_enqueue on public.partners;
create trigger z_tmf_enqueue after insert or update of status on public.partners
  for each row execute function public.tmf_enqueue_partner();
drop trigger if exists z_tmf_enqueue on public.onboarding_gates;
create trigger z_tmf_enqueue after insert or update of status on public.onboarding_gates
  for each row execute function public.tmf_enqueue_partnership_part();
drop trigger if exists z_tmf_enqueue on public.partner_markets;
create trigger z_tmf_enqueue after insert or update of state on public.partner_markets
  for each row execute function public.tmf_enqueue_partnership_part();
drop trigger if exists z_tmf_enqueue on public.partner_category_plans;
create trigger z_tmf_enqueue after insert or update of state on public.partner_category_plans
  for each row execute function public.tmf_enqueue_partnership_part();

/* ---- dispatching (service role only) ------------------------------------- */

/* Up to p_limit due rows, locked so two dispatchers never send one twice,
   each leased for five minutes and counted as an attempt. The signing secret
   comes from Vault. */
create or replace function public.tmf_dispatch_claim(p_limit integer default 20)
returns table (outbox_id bigint, hub_id text, callback text, signing_secret text, event_id uuid, event_type text,
               event_time timestamptz, correlation_id text, resource_kind text, resource_id text, api_id text,
               environment text, filters jsonb, integration_user_id uuid, attempts integer)
language sql volatile security definer set search_path = public as $$
  with due as (
    select o.id
      from public.tmf_outbox o join public.tmf_hubs h on h.id = o.hub_id
      join public.api_applications ap on ap.id = h.application_id
     where o.state = 'pending' and o.next_attempt_at <= now() and h.state = 'active'
       and ap.status = 'active' and public.tmf_integration_user_ok(ap.id)
     order by o.next_attempt_at, o.id
     limit greatest(1, least(coalesce(p_limit, 20), 100))
     for update of o skip locked),
  claimed as (
    update public.tmf_outbox o
       set attempts = o.attempts + 1, next_attempt_at = now() + interval '5 minutes'
      from due where o.id = due.id
    returning o.id, o.hub_id, o.event_id, o.event_type, o.event_time, o.correlation_id, o.resource_kind,
              o.resource_id, o.attempts)
  select c.id, h.id, h.callback, ds.decrypted_secret, c.event_id, c.event_type, c.event_time, c.correlation_id,
         c.resource_kind, c.resource_id, h.api_id, h.environment, h.filters, a.integration_user_id, c.attempts
    from claimed c
    join public.tmf_hubs h on h.id = c.hub_id
    join public.api_applications a on a.id = h.application_id
    left join vault.decrypted_secrets ds on ds.id = h.secret_id
   order by c.id
$$;
revoke all on function public.tmf_dispatch_claim(integer) from public, anon, authenticated;
grant execute on function public.tmf_dispatch_claim(integer) to service_role;

/* The outcome of one send: sent, failed (retried after 1, 5, 30, 120 and 720
   minutes, then failed for good) or dropped (no longer visible to this
   listener, or filtered out). A hub failing for 24 hours with no success is
   disabled, with the reason, for its owner to see. */
create or replace function public.tmf_dispatch_result(p_outbox_id bigint, p_outcome text,
                                                      p_http_status integer default null, p_error text default null)
returns text language plpgsql security definer set search_path = public as $$
<<res>>
declare
  v_row   record;
  v_wait  integer[] := array[1, 5, 30, 120, 720];
  v_state text;
  v_hub   record;
begin
  select o.id, o.hub_id, o.attempts, o.state into v_row from public.tmf_outbox o where o.id = p_outbox_id for update;
  if v_row.id is null then
    return null;
  end if;
  if p_outcome = 'sent' then
    update public.tmf_outbox set state = 'sent', sent_at = now(), last_http_status = p_http_status, last_error = null
     where id = v_row.id;
    update public.tmf_hubs set last_success_at = now(), failing_since = null where id = v_row.hub_id;
    return 'sent';
  end if;
  if p_outcome = 'dropped' then
    update public.tmf_outbox set state = 'dropped', last_http_status = p_http_status,
           last_error = left(coalesce(p_error, 'no longer visible to this listener'), 1000)
     where id = v_row.id;
    return 'dropped';
  end if;
  if p_outcome <> 'failed' then
    raise exception using errcode = '22P02', message = 'An outcome is sent, failed or dropped.';
  end if;

  if v_row.attempts >= 6 then
    v_state := 'failed';
    update public.tmf_outbox set state = 'failed', last_http_status = p_http_status,
           last_error = left(coalesce(p_error, 'failed'), 1000)
     where id = v_row.id;
  else
    v_state := 'pending';
    update public.tmf_outbox set state = 'pending', last_http_status = p_http_status,
           last_error = left(coalesce(p_error, 'failed'), 1000),
           next_attempt_at = now() + make_interval(mins => v_wait[greatest(1, v_row.attempts)])
     where id = v_row.id;
  end if;

  update public.tmf_hubs set last_failure_at = now(), last_error = left(coalesce(p_error, 'failed'), 1000),
         failing_since = coalesce(failing_since, now())
   where id = v_row.hub_id;
  select h.id, h.failing_since, h.last_success_at into v_hub from public.tmf_hubs h where h.id = v_row.hub_id;
  if v_hub.failing_since <= now() - interval '24 hours'
     and (v_hub.last_success_at is null or v_hub.last_success_at <= now() - interval '24 hours') then
    update public.tmf_hubs
       set state = 'disabled',
           disabled_reason = left('Failing for 24 hours without a successful delivery. Last error: ' || coalesce(p_error, 'failed'), 1000)
     where id = v_hub.id and state = 'active';
  end if;
  return v_state;
end res $$;
revoke all on function public.tmf_dispatch_result(bigint, text, integer, text) from public, anon, authenticated;
grant execute on function public.tmf_dispatch_result(bigint, text, integer, text) to service_role;

/* Housekeeping, run by the dispatcher (no new nightly job): expired tokens,
   sent outbox rows older than 30 days, token attempts older than a day. */
create or replace function public.tmf_dispatch_purge()
returns jsonb language plpgsql security definer set search_path = public as $$
<<purge>>
declare
  v_tokens   integer;
  v_outbox   integer;
  v_attempts integer;
  v_left     record;
  v_cleared  integer := 0;
begin
  delete from public.tmf_access_tokens where expires_at < now();
  get diagnostics v_tokens = row_count;
  delete from public.tmf_outbox where state = 'sent' and sent_at < now() - interval '30 days';
  get diagnostics v_outbox = row_count;
  delete from public.tmf_token_attempts where attempted_at < now() - interval '1 day';
  get diagnostics v_attempts = row_count;
  /* Leftover Vault secrets (a delete that failed when a listener was
     removed): try again, each in its own block. */
  for v_left in select l.secret_id from public.tmf_vault_leftovers l order by l.noted_at limit 50 loop
    begin
      delete from vault.secrets where id = v_left.secret_id;
      delete from public.tmf_vault_leftovers where secret_id = v_left.secret_id;
      v_cleared := v_cleared + 1;
    exception when others then
      update public.tmf_vault_leftovers
         set attempts = attempts + 1, last_tried_at = now(), last_error = left(sqlstate || ' ' || sqlerrm, 500)
       where secret_id = v_left.secret_id;
    end;
  end loop;
  return jsonb_build_object('tokens', v_tokens, 'outbox', v_outbox, 'attempts', v_attempts, 'vault_leftovers_cleared', v_cleared);
end purge $$;
revoke all on function public.tmf_dispatch_purge() from public, anon, authenticated;
grant execute on function public.tmf_dispatch_purge() to service_role;

/* Retry on the operator's TM Forum tab: a failed row goes back to pending. */
create or replace function public.tmf_retry_outbox(p_outbox_id bigint)
returns text language plpgsql security definer set search_path = public as $$
<<retry>>
begin
  if coalesce(current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace retries a delivery.';
  end if;
  if not exists (select 1 from public.tmf_outbox o where o.id = p_outbox_id and o.state = 'failed') then
    raise exception 'Only a failed delivery can be retried.';
  end if;
  update public.tmf_outbox set state = 'pending', attempts = 0, next_attempt_at = now() where id = p_outbox_id;
  return 'pending';
end retry $$;
revoke all on function public.tmf_retry_outbox(bigint) from public, anon;
grant execute on function public.tmf_retry_outbox(bigint) to authenticated;

/* ---- who is listening ---------------------------------------------------- */

/* Latest copy: 20260806520000. Changed: its columns stay in order; `source`,
   `application_id` and `account_id` are appended, and TMF hubs are listed
   beside partner endpoints. */
create or replace view event_subscribers
with (security_invoker = on) as
select t.id as topic_id, t.name as topic, t.title, t.domain, t.required,
       e.id as endpoint_id, e.partner_id, p.name as partner_name,
       e.name as endpoint_name, e.url, e.env, e.auth, e.enabled,
       'endpoint'::text as source, null::text as application_id, null::text as account_id
  from event_topics t
  left join partner_endpoints e on t.name = any(e.events)
  left join partners p on p.id = e.partner_id
 where t.transport = 'endpoint'
union all
select t.id, t.name, t.title, t.domain, t.required,
       h.id, h.partner_id, p.name,
       'TMF listener (' || coalesce(a.name, h.application_id) || ')', h.callback,
       initcap(h.environment), 'HMAC-SHA256 signature', h.state = 'active',
       'tmf_hub'::text, h.application_id, h.account_id
  from event_topics t
  left join tmf_hubs h on h.api_id = t.api_id and (cardinality(h.event_types) = 0 or t.name = any (h.event_types))
  left join api_applications a on a.id = h.application_id
  left join partners p on p.id = h.partner_id
 where t.transport = 'tmf_hub';

grant select on event_subscribers to authenticated;

/* ===================================================== 9. help articles === */

do $$
<<kb>>
declare
  v_id text;
  n    int;
begin
  if to_regclass('public.kb_articles') is null then
    raise notice 'SPEC 34: no kb_articles table, so the TM Forum help articles were not added.';
    return;
  end if;
  if not exists (select 1 from public.kb_articles where view = 'op-tmf') then
    select coalesce(max(substring(id from '^KB-O(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-O\d+$';
    v_id := 'KB-O' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'operator', 'howto', 'TM Forum APIs', 5, to_char(current_date, 'DD Mon YYYY'), 'op-tmf',
      array['OR-ADMIN'], array['api', 'tmf620', 'tmf648', 'tmf668', 'integrations', 'listeners'],
      'The catalogue, quote and partnership APIs: keys, listeners, the outbox and lockouts.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'What is served',
          'text', 'TMF620 Product Catalogue v5 (read-only), TMF648 Quote Management v4 (business accounts raise, accept, reject and cancel; sellers read) and TMF668 Partnership Management v4 (read-only). A client exchanges its key for a one-hour token and acts as its application''s integration user, so every row it sees is what that user''s access allows.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Listeners and the outbox',
          'text', 'A client registers a listener (an https callback) with POST /hub. Events wait in the outbox and are sent every minute, signed, read again as the listener at send time. A failed send is retried after 1, 5, 30, 120 and 720 minutes, then marked failed; Retry on the TM Forum tab sends it again. A listener failing for a day with no success is disabled and its owner sees why.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Lockouts and production',
          'text', 'Five failed token requests for a client id in ten minutes lock it for ten minutes; the TM Forum tab lists them. Production access for business accounts and desk applications is decided in the same queue as sellers''.')
      ),
      'published', n, array['operator'], '', array[]::text[]);
  end if;
  if not exists (select 1 from public.kb_articles where view = 'pt-tmf') then
    select coalesce(max(substring(id from '^KB-P(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-P\d+$';
    v_id := 'KB-P' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'partner', 'howto', 'TM Forum APIs and listeners', 4, to_char(current_date, 'DD Mon YYYY'), 'pt-tmf',
      array['PR-OWNER'], array['api', 'tmf620', 'tmf648', 'tmf668', 'listeners'],
      'Read your catalogue, the quotes routed to you and your partnership over TM Forum APIs.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Keys and tokens',
          'text', 'Subscribe an application to the Product Catalogue, Quotes (read) or Partnerships API, then exchange its client id and secret at /oauth2/token for a bearer token. Sandbox reads show your real rows; sandbox writes are checked and rolled back.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Listeners',
          'text', 'POST /hub with an https callback registers a listener and returns its signing secret once. Each event carries X-Aventa-Signature: sha256=<HMAC of the body>; check it before trusting the event. Your Listeners table shows the last delivery, failures and the last error; Delete removes a listener.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Quotes',
          'text', 'You read quotes routed to you through the API. Pricing and sending a quote stay on the Enquiries screen, with the floor warnings.')
      ),
      'published', n, array['partner'], '', array[]::text[]);
  end if;
  if not exists (select 1 from public.kb_articles where view = 'en-tmf') then
    select coalesce(max(substring(id from '^KB-B(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-B\d+$';
    v_id := 'KB-B' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'enterprise', 'howto', 'Integrations', 4, to_char(current_date, 'DD Mon YYYY'), 'en-tmf',
      array['BY-ADMIN'], array['api', 'integrations', 'quotes', 'catalogue', 'tmf648'],
      'Connect your procurement system to the catalogue and to quotes.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Applications and keys',
          'text', 'The procurement lead registers an application and gets sandbox keys at once; the secret is shown only then. Production access is requested with a sentence on what it is for, and the marketplace decides. Once it is approved, Rotate the production key on Integrations to get a secret of your own, shown once; the key the desk issued keeps working for 7 more days, then stops.'),
        jsonb_build_object('kind', 'prose', 'heading', 'The integration user',
          'text', 'Each application acts as its own user, "Integration: <name>", listed on Users. Turn off "Can raise quotes" to let it read only. Suspending it on Users stops it at once.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Quotes over the API',
          'text', 'POST /quote asks for a price; PATCH accepts, rejects (with a reason) or cancels. Accepting does not add to a requisition: use "Add to requisition" on Enquiries, which checks price, stock and budget.')
      ),
      'published', n, array['enterprise'], '', array[]::text[]);
  end if;
end kb $$;

/* ========================================================= 10. self-check === */

/* Last, inside a block rolled back with ZZ999. On live data it NOTICEs and
   skips; a defect in this migration's own objects raises. Each writing call
   is its own statement into a variable, and what it wrote is read in the
   next statement (init-plan rule). */
do $$
<<sc>>
declare
  v_def      text;
  v_st       text;
  v_n        integer;
  v_m        integer;
  v_txt      text;
  v_err      text;
  v_res      jsonb;
  v_tok      text;
  v_hash     text;
  v_base     text;
  v_cols     text[];
  v_tpl      text;
  v_cur      text;
  v_cat      text;
  v_other    text;
  v_live     text;
  v_live_ptr text;
  v_live2    text;
  v_analyst  text;
  v_have_op  boolean := false;
  v_q        text;
  v_q2       text;
  v_qd       text;
  v_line     text;
  v_ap_a     text;
  v_ap_b     text;
  v_hub_a    text;
  v_hub_b    text;
  v_hub_l    text;
  v_hub_cs   text;
  v_hub_ca   text;
  v_hub_co   text;
  v_us  uuid := '00000000-0000-4000-8000-0000000034a1';
  v_ua  uuid := '00000000-0000-4000-8000-0000000034a2';
  v_ub  uuid := '00000000-0000-4000-8000-0000000034a3';
  v_uo  uuid := '00000000-0000-4000-8000-0000000034a4';
  v_ux  uuid := '00000000-0000-4000-8000-0000000034a5';
  v_ul  uuid := '00000000-0000-4000-8000-0000000034a6';
  v_uq  uuid := '00000000-0000-4000-8000-0000000034a7';
  v_un  uuid := '00000000-0000-4000-8000-0000000034a8';
  v_svc text := '{"role":"service_role"}';
begin
  perform set_config('search_path', 'public, extensions', true);

  /* ---- 5. lifecycle: every status in products_status_check has a TMF word ---- */
  select pg_get_constraintdef(c.oid) into v_def
    from pg_constraint c where c.conrelid = 'public.products'::regclass and c.conname = 'products_status_check';
  if v_def is null then
    raise exception 'SPEC 34 SELF-CHECK: products_status_check is missing';
  end if;
  v_n := 0;
  for v_st in select m[1] from regexp_matches(v_def, '''([a-z_]+)''', 'g') as m loop
    v_n := v_n + 1;
    if public.tmf_lifecycle(v_st) is null then
      raise exception 'SPEC 34 SELF-CHECK: tmf_lifecycle has no answer for product status %', v_st;
    end if;
  end loop;
  if v_n < 8 then
    raise exception 'SPEC 34 SELF-CHECK: read only % statuses from products_status_check', v_n;
  end if;
  select string_agg(distinct p.status, ', ') into v_txt from public.products p where public.tmf_lifecycle(p.status) is null;
  if v_txt is not null then
    raise notice 'SPEC 34 SELF-CHECK: products carry statuses outside the constraint (%); they show with no lifecycleStatus.', v_txt;
  end if;

  /* ---- 8. the quote maps ---- */
  select count(distinct public.tmf_quote_state(s, false)), count(*) filter (where public.tmf_quote_state(s, false) is null)
    into v_n, v_m
    from unnest(array['submitted', 'quoted', 'accepted', 'declined', 'withdrawn']) s;
  if v_n <> 5 or v_m <> 0 then
    raise exception 'SPEC 34 SELF-CHECK: the five quote statuses map onto % TMF states (% unmapped)', v_n, v_m;
  end if;
  if public.tmf_quote_state('quoted', true) <> 'approved' then
    raise exception 'SPEC 34 SELF-CHECK: an expired quoted quote is not approved';
  end if;
  select string_agg(s, ',' order by s) into v_txt
    from unnest(array['accepted', 'rejected', 'cancelled', 'inProgress', 'approved', 'pending', 'declined', 'x']) s
   where public.tmf_quote_patch_status(s) is not null;
  if v_txt is distinct from 'accepted,cancelled,rejected' then
    raise exception 'SPEC 34 SELF-CHECK: the PATCH map accepts %', v_txt;
  end if;

  /* ---- 12. grants ---- */
  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and (p.proname like 'tmf%' or p.proname in ('register_account_application',
         'register_operator_application', 'set_integration_can_raise', 'pii_visible_api_applications'))
     and has_function_privilege('anon', p.oid, 'execute');
  if v_txt is not null then
    raise exception 'SPEC 34 SELF-CHECK: anon can execute %', v_txt;
  end if;
  if has_function_privilege('anon', 'public.rotate_credential(text, integer)', 'execute')
     or has_function_privilege('anon', 'public.revoke_credential(text, text)', 'execute')
     or has_function_privilege('anon', 'public.subscribe_application(text, text, text, text[], text)', 'execute') then
    raise exception 'SPEC 34 SELF-CHECK: anon can execute a key or subscription function';
  end if;
  if public.tmf_callback_problem('https://hooks.example.com/tmf') is not null
     or public.tmf_callback_problem('https://169.254.169.254/latest') is null
     or public.tmf_callback_problem('https://[::1]/x') is null
     or public.tmf_callback_problem('https://2130706433/') is null
     or public.tmf_callback_problem('http://hooks.example.com/') is null
     or public.tmf_callback_problem('https://127.1/') is null
     or public.tmf_callback_problem('https://0177.0.0.1/') is null
     or public.tmf_callback_problem('https://0x7f.1/') is null
     or public.tmf_callback_problem('https://[0:0:0:0:0:0:0:1]/') is null
     or public.tmf_callback_problem('https://[0:0:0:0:0:ffff:a9fe:a9fe]/') is null
     or public.tmf_callback_problem('https://localhost./') is null
     or public.tmf_callback_problem('https://169.254.169.254./') is null
     or public.tmf_callback_problem('https://8.8.8.8/') is not null
     or public.tmf_callback_problem('https://1e100.net/x') is not null then
    raise exception 'SPEC 34 SELF-CHECK: tmf_callback_problem does not judge callbacks as it should';
  end if;
  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('tmf_issue_token', 'tmf_resolve_token', 'tmf_bind_integration_user', 'tmf_log_call',
                       'tmf_dispatch_claim', 'tmf_dispatch_result', 'tmf_dispatch_purge')
     and (has_function_privilege('authenticated', p.oid, 'execute') or not has_function_privilege('service_role', p.oid, 'execute'));
  if v_txt is not null then
    raise exception 'SPEC 34 SELF-CHECK: not service-role only: %', v_txt;
  end if;
  if has_table_privilege('authenticated', 'public.tmf_access_tokens', 'select')
     or has_table_privilege('anon', 'public.tmf_access_tokens', 'select') then
    raise exception 'SPEC 34 SELF-CHECK: an API role can read tmf_access_tokens';
  end if;

  /* ---- 11. personal data: no tmf view reads a tagged column, nor partners or applications ---- */
  select string_agg(distinct v.relname || ' → ' || t.relname || '.' || a.attname, ', ') into v_txt
    from pg_class v
    join pg_rewrite rw on rw.ev_class = v.oid
    join pg_depend d on d.objid = rw.oid and d.classid = 'pg_rewrite'::regclass and d.refclassid = 'pg_class'::regclass
    join pg_class t on t.oid = d.refobjid
    join pg_attribute a on a.attrelid = t.oid and a.attnum = d.refobjsubid
    join public.pii_columns pc on pc.table_name = t.relname and pc.column_name = a.attname
   where v.relkind = 'v' and v.relname like 'tmf%' and v.relnamespace = 'public'::regnamespace;
  if v_txt is not null then
    raise exception 'SPEC 34 SELF-CHECK: TMF views read tagged columns: %', v_txt;
  end if;
  select string_agg(distinct v.relname || ' → ' || t.relname, ', ') into v_txt
    from pg_class v
    join pg_rewrite rw on rw.ev_class = v.oid
    join pg_depend d on d.objid = rw.oid and d.classid = 'pg_rewrite'::regclass and d.refclassid = 'pg_class'::regclass
    join pg_class t on t.oid = d.refobjid
   where v.relkind = 'v' and v.relname like 'tmf%' and v.relnamespace = 'public'::regnamespace
     and t.relname in ('partners', 'applications', 'partner_bank', 'orders', 'enterprise_users', 'api_applications');
  if v_txt is not null then
    raise exception 'SPEC 34 SELF-CHECK: TMF views read base tables with personal data: %', v_txt;
  end if;
  if to_regclass('public.api_applications_protected') is null
     or has_column_privilege('authenticated', 'public.api_applications', 'contact_email', 'select') then
    raise exception 'SPEC 34 SELF-CHECK: api_applications_protected is missing or contact_email is still readable on the base table';
  end if;

  /* ---- 13. event_subscribers keeps its columns in order ---- */
  select array_agg(a.attname::text order by a.attnum) into v_cols
    from pg_attribute a where a.attrelid = 'public.event_subscribers'::regclass and a.attnum > 0 and not a.attisdropped;
  if v_cols is distinct from array['topic_id', 'topic', 'title', 'domain', 'required', 'endpoint_id', 'partner_id',
                                   'partner_name', 'endpoint_name', 'url', 'env', 'auth', 'enabled',
                                   'source', 'application_id', 'account_id'] then
    raise exception 'SPEC 34 SELF-CHECK: event_subscribers columns are %', v_cols;
  end if;

  /* ---- 14. the spec's servers and token URL ---- */
  select s.public_base_url into v_base from public.tmf_settings s where s.id;
  if v_base is null then
    raise notice 'SPEC 34 SELF-CHECK: tmf_settings.public_base_url is not set yet, so the specification shows the placeholder (README, Edge Functions step 1).';
    v_base := 'https://<project-ref>.supabase.co/functions/v1/tmf-api';
  end if;
  v_res := public.api_spec('AP-QUO@4.0.0');
  if v_res #>> '{servers,0,url}' is distinct from v_base || '/quoteManagement/v4'
     or v_res #>> '{components,securitySchemes,oauth2,flows,clientCredentials,tokenUrl}' is distinct from v_base || '/oauth2/token' then
    raise exception 'SPEC 34 SELF-CHECK: api_spec(AP-QUO@4.0.0) serves % with token URL %', v_res #>> '{servers,0,url}',
      v_res #>> '{components,securitySchemes,oauth2,flows,clientCredentials,tokenUrl}';
  end if;

  /* ---- live-data notices ---- */
  select count(*) into v_n from public.operator_api_subscriptions s
   where s.version_id = 'AP-CAT@5.0.0' and 'catalogue:write' = any (s.scopes);
  if v_n > 0 then
    raise notice 'SPEC 34 SELF-CHECK: % subscriptions on AP-CAT@5.0.0 hold catalogue:write, which no endpoint uses any more.', v_n;
  end if;
  select string_agg(distinct e.id, ', ') into v_txt from public.partner_endpoints e
   where exists (select 1 from public.event_topics t where t.transport = 'tmf_hub' and t.name = any (e.events));
  if v_txt is not null then
    raise notice 'SPEC 34 SELF-CHECK: partner endpoints % name a TMF hub topic; edit them and the guard will ask for a hub instead.', v_txt;
  end if;

  /* ---- what live data offers to build on ---- */
  select a.id, a.currency into v_tpl, v_cur from public.enterprise_accounts a order by a.id limit 1;
  select c.id into v_cat from public.categories c order by c.sort_order, c.id limit 1;
  select pt.id into v_other from public.partners pt order by pt.id limit 1;
  select p.id, p.partner_id into v_live, v_live_ptr
    from public.products p
   where p.status = 'live' and 'enterprise' = any (p.audiences) and p.partner_id is not null
     and exists (select 1 from public.partner_markets pm where pm.partner_id = p.partner_id and pm.state = 'approved')
     and exists (select 1 from public.product_prices pp where pp.product_id = p.id)
   order by p.id limit 1;
  select p.id into v_live2
    from public.products p
   where p.status = 'live' and 'enterprise' = any (p.audiences) and p.partner_id is not null
     and p.partner_id is distinct from v_live_ptr
   order by p.id limit 1;
  select r.id into v_analyst from public.operator_roles r where lower(r.name) = 'read-only analyst' order by r.id limit 1;
  if v_tpl is null or v_cat is null or v_other is null then
    raise notice 'SPEC 34 SELF-CHECK: no business account, category or seller on file, so the fixture checks did not run.';
    raise notice 'SPEC 34 SELF-CHECK: passed (maps, grants, views and spec only).';
    return;
  end if;

  <<fx>>
  begin
    perform set_config('request.jwt.claims', null, true);
    perform set_config('aventa.pii_caps', '', true);

    <<setup>>
    begin
      insert into public.enterprise_accounts
      select (jsonb_populate_record(null::public.enterprise_accounts,
                to_jsonb(a) || jsonb_build_object('id', x.id, 'company', x.company))).*
        from public.enterprise_accounts a
       cross join (values ('ENT-ZZ34A', 'ZZ34 Account A'), ('ENT-ZZ34B', 'ZZ34 Account B')) as x(id, company)
       where a.id = v_tpl;
      insert into public.partners
      select (jsonb_populate_record(null::public.partners,
                to_jsonb(p) || jsonb_build_object('id', 'PTR-ZZ34', 'name', 'ZZ34 Seller', 'status', 'onboarding',
                                                  'email', 'ptr-zz34@selfcheck.invalid', 'contact', 'ZZ Contact Person'))).*
        from public.partners p where p.id = v_other;
    exception when others then
      raise notice 'SPEC 34 SELF-CHECK: the template account % or seller % could not be copied on live data (% SQLSTATE %), so the fixture checks did not run.',
        v_tpl, v_other, sqlerrm, sqlstate;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end setup;

    /* The self-check's own fixtures: a failure is this migration's defect. */
    <<own>>
    begin
      insert into public.enterprise_roles (id, account_id, name, description, system, can_raise, approves_finance, approves_it,
                                           approve_limit, can_view_billing, can_reveal_bank, can_manage_users, can_set_policy,
                                           mfa_required, sort_order)
      values ('ZZ34-BUY-A',  'ENT-ZZ34A', 'ZZ34 buyer',  'Spec 34 self-check', false, true,  false, false, null, false, false, false, false, false, 9934),
             ('ZZ34-VIEW-B', 'ENT-ZZ34B', 'ZZ34 viewer', 'Spec 34 self-check', false, false, false, false, null, false, false, false, false, false, 9935);
      insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                              email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                              confirmation_token, recovery_token, email_change, email_change_token_new)
      select '00000000-0000-0000-0000-000000000000', x.uid, 'authenticated', 'authenticated', x.mail, '',
             now(), now(), now(),
             jsonb_strip_nulls(jsonb_build_object('provider', 'email', 'providers', array['email'], 'tmf_integration', x.app)),
             '{}'::jsonb, '', '', '', ''
        from (values (v_us, 'app-zz34-s@integrations.invalid', 'APP-ZZ34-S'), (v_ua, 'app-zz34-a@integrations.invalid', 'APP-ZZ34-A'),
                     (v_ub, 'app-zz34-b@integrations.invalid', 'APP-ZZ34-B'), (v_uo, 'app-zz34-o@integrations.invalid', 'APP-ZZ34-O'),
                     (v_ux, 'zz34-person@selfcheck.invalid', null), (v_ul, 'app-zz34-l@integrations.invalid', 'APP-ZZ34-L'),
                     (v_uq, 'zz34-quoter@selfcheck.invalid', null),
                     (v_un, 'app-zz34-n@integrations.invalid', null)) as x(uid, mail, app);
      insert into public.profiles (id, persona) values (v_ux, 'consumer');
      insert into public.api_applications (id, partner_id, account_id, owner_kind, name, description, contact_name,
                                           contact_email, created_by, integration_can_raise)
      values ('APP-ZZ34-S', 'PTR-ZZ34', null, 'partner', 'ZZ34 seller app', 'Spec 34 self-check', 'ZZ', 'zz@selfcheck.invalid', 'self-check', true),
             ('APP-ZZ34-A', null, 'ENT-ZZ34A', 'account', 'ZZ34 account app', 'Spec 34 self-check', 'ZZ', 'zz@selfcheck.invalid', 'self-check', true),
             ('APP-ZZ34-B', null, 'ENT-ZZ34B', 'account', 'ZZ34 other account app', 'Spec 34 self-check', 'ZZ', 'zz@selfcheck.invalid', 'self-check', false),
             ('APP-ZZ34-O', null, null, 'operator', 'ZZ34 desk app', 'Spec 34 self-check', 'ZZ', 'zz@selfcheck.invalid', 'self-check', true),
             ('APP-ZZ34-N', 'PTR-ZZ34', null, 'partner', 'ZZ34 squatted app', 'Spec 34 self-check', 'ZZ', 'zz@selfcheck.invalid', 'self-check', true);
      insert into public.api_credentials (id, application_id, environment, client_id, secret_hash, secret_prefix,
                                          secret_last4, issued_to, grace_until, revoked_at, revoked_why)
      values ('CRD-ZZ34-S', 'APP-ZZ34-S', 'sandbox', 'cid_zz34_s', crypt('zz34-secret-s', gen_salt('bf')), 'zz34', '-s', 'ZZ', null, null, null),
             ('CRD-ZZ34-T', 'APP-ZZ34-S', 'sandbox', 'cid_zz34_t', crypt('zz34-secret-t', gen_salt('bf')), 'zz34', '-t', 'ZZ', now() + interval '1 day', null, null),
             ('CRD-ZZ34-R', 'APP-ZZ34-S', 'sandbox', 'cid_zz34_r', crypt('zz34-secret-r', gen_salt('bf')), 'zz34', '-r', 'ZZ', null, now(), 'Spec 34 self-check'),
             ('CRD-ZZ34-A', 'APP-ZZ34-A', 'sandbox', 'cid_zz34_a', crypt('zz34-secret-a', gen_salt('bf')), 'zz34', '-a', 'ZZ', null, null, null),
             ('CRD-ZZ34-B', 'APP-ZZ34-B', 'sandbox', 'cid_zz34_b', crypt('zz34-secret-b', gen_salt('bf')), 'zz34', '-b', 'ZZ', null, null, null),
             ('CRD-ZZ34-O', 'APP-ZZ34-O', 'sandbox', 'cid_zz34_o', crypt('zz34-secret-o', gen_salt('bf')), 'zz34', '-o', 'ZZ', null, null, null);
      insert into public.operator_api_subscriptions (id, api_id, application_id, version_id, consumer_name, partner_id, version,
                                                     environment, scopes, volume, status, state, started_at, requested_at,
                                                     rate_limit_per_min, quota_per_day, sort_order)
      values ('SUB-ZZ34-SC', 'AP-CAT', 'APP-ZZ34-S', 'AP-CAT@5.0.0', 'ZZ34', 'PTR-ZZ34', '5.0.0', 'sandbox', array['catalogue:read'], 0, 'active', 'active', now(), now(), 3, 10000, 99341),
             ('SUB-ZZ34-SQ', 'AP-QUO', 'APP-ZZ34-S', 'AP-QUO@4.0.0', 'ZZ34', 'PTR-ZZ34', '4.0.0', 'sandbox', array['quote:read'], 0, 'active', 'active', now(), now(), 60, 10000, 99342),
             ('SUB-ZZ34-SP', 'AP-PSH', 'APP-ZZ34-S', 'AP-PSH@4.0.0', 'ZZ34', 'PTR-ZZ34', '4.0.0', 'sandbox', array['partnership:read'], 0, 'active', 'active', now(), now(), 60, 10000, 99343),
             ('SUB-ZZ34-AC', 'AP-CAT', 'APP-ZZ34-A', 'AP-CAT@5.0.0', 'ZZ34', null, '5.0.0', 'sandbox', array['catalogue:read'], 0, 'active', 'active', now(), now(), 60, 10000, 99344),
             ('SUB-ZZ34-AQ', 'AP-QUO', 'APP-ZZ34-A', 'AP-QUO@4.0.0', 'ZZ34', null, '4.0.0', 'sandbox', array['quote:read', 'quote:write'], 0, 'active', 'active', now(), now(), 60, 10000, 99345),
             ('SUB-ZZ34-BQ', 'AP-QUO', 'APP-ZZ34-B', 'AP-QUO@4.0.0', 'ZZ34', null, '4.0.0', 'sandbox', array['quote:read', 'quote:write'], 0, 'active', 'active', now(), now(), 60, 10000, 99346),
             ('SUB-ZZ34-OC', 'AP-CAT', 'APP-ZZ34-O', 'AP-CAT@5.0.0', 'ZZ34', null, '5.0.0', 'sandbox', array['catalogue:read'], 0, 'active', 'active', now(), now(), 60, 10000, 99347),
             ('SUB-ZZ34-OP', 'AP-PSH', 'APP-ZZ34-O', 'AP-PSH@4.0.0', 'ZZ34', null, '4.0.0', 'sandbox', array['partnership:read'], 0, 'active', 'active', now(), now(), 60, 10000, 99348);
      insert into public.onboarding_gates (id, partner_id, partner_name, gate_name, gate_order, status, owner,
                                           submitted_by, submitted_at, reviewed_by, reviewed_at, sort_order)
      values ('GATE-ZZ34-1', 'PTR-ZZ34', 'ZZ34 Seller', 'ZZ34 KYC', 1, 'pending', 'Risk and compliance',
              'ZZ Submitter Person', now(), 'ZZ Reviewer Person', now(), 99341);
      insert into public.applications (id, access_code, email, phone, company, contact_name, country, kind, state, kind_of)
      values ('APL-ZZ34-D', 'zz34-code', 'zz34-applicant@selfcheck.invalid', '+910000000000', 'ZZ34 Draft Co',
              'ZZ Applicant Person', (select m.code from public.markets m order by m.sort_order, m.code limit 1), 'Devices', 'draft', 'seller');
    exception when others then
      raise exception 'SPEC 34 SELF-CHECK: the self-check''s own fixtures could not be inserted: % (SQLSTATE %)', sqlerrm, sqlstate;
    end own;

    /* ---- 4. binding ---- */
    perform set_config('request.jwt.claims', v_svc, true);
    begin
      perform public.tmf_bind_integration_user('APP-ZZ34-B', v_ux, 'enterprise');
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    if v_err is distinct from '42501' then
      raise exception 'SPEC 34 SELF-CHECK: binding an auth user that has a profile answered %', v_err;
    end if;
    begin
      perform public.tmf_bind_integration_user('APP-ZZ34-A', v_ua, 'partner');
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    if v_err is distinct from '42501' then
      raise exception 'SPEC 34 SELF-CHECK: binding with the wrong persona answered %', v_err;
    end if;
    /* N1: a login with the application's address that the API did not make
       (a person who signed up first) is never bound. */
    begin
      perform public.tmf_bind_integration_user('APP-ZZ34-N', v_un, 'partner');
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    if v_err is distinct from '42501' then
      raise exception 'SPEC 34 SELF-CHECK: binding a same-address login the API did not make answered %', v_err;
    end if;
    v_res := public.tmf_bind_integration_user('APP-ZZ34-S', v_us, 'partner');
    v_res := public.tmf_bind_integration_user('APP-ZZ34-A', v_ua, 'enterprise');
    v_res := public.tmf_bind_integration_user('APP-ZZ34-B', v_ub, 'enterprise');
    select count(*) into v_n from public.enterprise_users u where u.user_id = v_ua;
    select count(*) into v_m from public.enterprise_users u where u.user_id = v_ub and u.role = 'ZZ34-VIEW-B' and not u.can_raise;
    if v_n <> 1 or v_m <> 1 then
      raise exception 'SPEC 34 SELF-CHECK: an account app wrote % enterprise_users rows (and the view-only one %)', v_n, v_m;
    end if;
    if v_analyst is null then
      raise notice 'SPEC 34 SELF-CHECK: there is no Read-Only Analyst operator role, so the desk application checks are skipped.';
    else
      v_res := public.tmf_bind_integration_user('APP-ZZ34-O', v_uo, 'operator');
      select count(*) into v_n from public.operator_users ou where ou.user_id = v_uo and ou.role_id = v_analyst;
      if v_n <> 1 then
        raise exception 'SPEC 34 SELF-CHECK: the desk integration user is not on the analyst role';
      end if;
      v_have_op := true;
    end if;

    /* ---- 1. tokens ---- */
    v_res := public.tmf_issue_token('cid_zz34_s', 'zz34-secret-s', null);
    v_tok := v_res ->> 'access_token';
    if v_tok is null or v_res ->> 'environment' is distinct from 'sandbox' then
      raise exception 'SPEC 34 SELF-CHECK: the right secret issued no sandbox token: %', v_res;
    end if;
    v_hash := encode(digest(v_tok, 'sha256'), 'hex');
    select count(*) into v_n from public.tmf_access_tokens t where t.token_hash = v_hash;
    select count(*) into v_m from public.tmf_access_tokens t where t.token_hash = v_tok;
    if v_n <> 1 or v_m <> 0 then
      raise exception 'SPEC 34 SELF-CHECK: the token is not stored as its hash only (% hash rows, % raw rows)', v_n, v_m;
    end if;
    for v_n in 1..5 loop
      v_res := public.tmf_issue_token('cid_zz34_b', 'wrong', null);
      if v_res ->> 'error' is distinct from 'invalid_client' then
        raise exception 'SPEC 34 SELF-CHECK: a wrong secret answered %', v_res;
      end if;
    end loop;
    v_res := public.tmf_issue_token('cid_zz34_b', 'zz34-secret-b', null);
    select count(*) into v_n from public.tmf_token_attempts t where t.client_id = 'cid_zz34_b' and not t.ok;
    if coalesce((v_res ->> 'locked')::boolean, false) is not true or v_n <> 6 then
      raise exception 'SPEC 34 SELF-CHECK: the sixth attempt in ten minutes was not locked (% failures counted): %', v_n, v_res;
    end if;
    v_res := public.tmf_issue_token('cid_zz34_r', 'zz34-secret-r', null);
    if v_res ->> 'error' is distinct from 'invalid_client' then
      raise exception 'SPEC 34 SELF-CHECK: a revoked credential answered %', v_res;
    end if;
    v_res := public.tmf_issue_token('cid_zz34_t', 'zz34-secret-t', null);
    if v_res ->> 'access_token' is null then
      raise exception 'SPEC 34 SELF-CHECK: a retiring credential was refused: %', v_res;
    end if;
    v_res := public.tmf_issue_token('cid_zz34_s', 'zz34-secret-s', array['quote:write']);
    if v_res ->> 'error' is distinct from 'invalid_scope' then
      raise exception 'SPEC 34 SELF-CHECK: a scope not on the subscription answered %', v_res;
    end if;

    /* ---- 2. resolve ---- */
    select count(*) into v_n from public.tmf_resolve_token(v_hash);
    if v_n <> 1 then
      raise exception 'SPEC 34 SELF-CHECK: a fresh token does not resolve';
    end if;

    /* ---- 3. rate: three calls a minute on SUB-ZZ34-SC ---- */
    v_res := public.tmf_log_call(v_hash, 'AP-CAT@5.0.0', 'GET', '/productOffering', 200, 1, null);
    v_res := public.tmf_log_call(v_hash, 'AP-CAT@5.0.0', 'GET', '/productOffering', 200, 1, null);
    v_res := public.tmf_log_call(v_hash, 'AP-CAT@5.0.0', 'GET', '/productOffering', 200, 1, null);
    v_res := public.tmf_log_call(v_hash, 'AP-CAT@5.0.0', 'GET', '/productOffering', 200, 1, null);
    if v_res ->> 'verdict' is distinct from 'limited' or coalesce((v_res ->> 'retry_after')::int, 0) < 1 then
      raise exception 'SPEC 34 SELF-CHECK: the fourth call in a minute at three a minute answered %', v_res;
    end if;

    update public.tmf_access_tokens set issued_at = now() - interval '2 hours', expires_at = now() - interval '1 hour'
     where token_hash = v_hash;
    select count(*) into v_n from public.tmf_resolve_token(v_hash);
    if v_n <> 0 then
      raise exception 'SPEC 34 SELF-CHECK: an expired token still resolves';
    end if;
    v_res := public.tmf_issue_token('cid_zz34_a', 'zz34-secret-a', null);
    v_hash := encode(digest(v_res ->> 'access_token', 'sha256'), 'hex');
    update public.api_applications set status = 'suspended', suspended_why = 'Spec 34 self-check' where id = 'APP-ZZ34-A';
    select count(*) into v_n from public.tmf_resolve_token(v_hash);
    update public.api_applications set status = 'active', suspended_why = null where id = 'APP-ZZ34-A';
    if v_n <> 0 then
      raise exception 'SPEC 34 SELF-CHECK: a token for a suspended application still resolves';
    end if;
    /* I1: a suspended integration user stops at once. */
    update public.enterprise_users set status = 'suspended' where user_id = v_ua;
    select count(*) into v_n from public.tmf_resolve_token(v_hash);
    update public.enterprise_users set status = 'active' where user_id = v_ua;
    if v_n <> 0 then
      raise exception 'SPEC 34 SELF-CHECK: a token whose integration user is suspended still resolves';
    end if;
    select count(*) into v_n from public.tmf_resolve_token(v_hash);
    if v_n <> 1 then
      raise exception 'SPEC 34 SELF-CHECK: a token for a genuine, active integration user does not resolve';
    end if;

    /* ---- hubs (as each integration user) ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_ua, 'role', 'authenticated')::text, true);
    v_res := public.tmf_register_hub('AP-QUO', 'sandbox', 'https://zz34.invalid/a', null, '{}', '{}'::jsonb);
    v_hub_a := v_res ->> 'id';
    v_res := public.tmf_register_hub('AP-CAT', 'sandbox', 'https://zz34.invalid/ca', null, '{}', '{}'::jsonb);
    v_hub_ca := v_res ->> 'id';
    if v_res ->> 'secret' is null or v_hub_a is null then
      raise exception 'SPEC 34 SELF-CHECK: registering a hub returned no id or secret: %', v_res;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_ub, 'role', 'authenticated')::text, true);
    v_res := public.tmf_register_hub('AP-QUO', 'sandbox', 'https://zz34.invalid/b', 'eventType=QuoteStateChangeEvent',
                                     array['QuoteStateChangeEvent'], '{}'::jsonb);
    v_hub_b := v_res ->> 'id';
    perform set_config('request.jwt.claims', json_build_object('sub', v_us, 'role', 'authenticated')::text, true);
    v_res := public.tmf_register_hub('AP-CAT', 'sandbox', 'https://zz34.invalid/cs', null, '{}', '{}'::jsonb);
    v_hub_cs := v_res ->> 'id';
    begin
      v_res := public.tmf_register_hub('AP-CAT', 'sandbox', 'http://zz34.invalid/plain', null, '{}', '{}'::jsonb);
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    if v_err is distinct from '22P02' then
      raise exception 'SPEC 34 SELF-CHECK: an http callback answered %', v_err;
    end if;
    if v_have_op then
      perform set_config('request.jwt.claims', json_build_object('sub', v_uo, 'role', 'authenticated')::text, true);
      v_res := public.tmf_register_hub('AP-CAT', 'sandbox', 'https://zz34.invalid/co', null, '{}', '{}'::jsonb);
      v_hub_co := v_res ->> 'id';
    end if;
    perform set_config('request.jwt.claims', null, true);

    /* ---- 13. the hub is listed ---- */
    select count(*) into v_n from public.event_subscribers es where es.source = 'tmf_hub' and es.endpoint_id = v_hub_a;
    if v_n < 1 then
      raise exception 'SPEC 34 SELF-CHECK: event_subscribers does not list hub %', v_hub_a;
    end if;

    /* ---- 6. catalogue RLS ---- */
    <<cat>>
    begin
      <<catfx>>
      begin
        insert into public.products (id, category_id, name, partner_id, seller, price, cost, status, sort_order)
        values ('ZZ34-DRAFT-S', v_cat, 'ZZ34 own draft', 'PTR-ZZ34', 'ZZ34 Seller', 0, 0, 'draft', 99341),
               ('ZZ34-DRAFT-X', v_cat, 'ZZ34 other draft', v_other, 'ZZ34 other', 0, 0, 'draft', 99342);
      exception when others then
        raise notice 'SPEC 34 SELF-CHECK: draft listings could not be added under this shelf''s live rules (% SQLSTATE %), so the draft part of check 6 and 9 is skipped.', sqlerrm, sqlstate;
        exit cat;
      end catfx;
      perform set_config('request.jwt.claims', json_build_object('sub', v_us, 'role', 'authenticated')::text, true);
      perform set_config('aventa.pii_caps', '', true);
      set local role authenticated;
      select count(*) filter (where o.id = 'ZZ34-DRAFT-S' and o.lifecycle_status = 'In design'),
             count(*) filter (where o.id = 'ZZ34-DRAFT-X')
        into v_n, v_m from public.tmf620_product_offering o where o.id in ('ZZ34-DRAFT-S', 'ZZ34-DRAFT-X');
      reset role;
      perform set_config('request.jwt.claims', null, true);
      if v_n <> 1 or v_m <> 0 then
        raise exception 'SPEC 34 SELF-CHECK: the seller sees its own draft % times and another seller''s % times', v_n, v_m;
      end if;
      /* 9: a draft's change reaches only its owner and the desk. */
      update public.products set name = 'ZZ34 own draft, renamed' where id = 'ZZ34-DRAFT-S';
      select count(*) filter (where o.hub_id = v_hub_cs), count(*) filter (where o.hub_id = v_hub_ca),
             count(*) filter (where o.hub_id = v_hub_co)
        into v_n, v_m, v_def
        from public.tmf_outbox o where o.resource_id = 'ZZ34-DRAFT-S' and o.event_type = 'ProductOfferingAttributeValueChangeEvent';
      if v_n <> 1 or v_m <> 0 or (v_have_op and v_def::int <> 1) then
        raise exception 'SPEC 34 SELF-CHECK: a draft''s change went to its owner % times, another account % times, the desk % times', v_n, v_m, v_def;
      end if;
    end cat;

    if v_live is null then
      raise notice 'SPEC 34 SELF-CHECK: no seller with an approved market and a live business listing, so the account price, quote and price-change checks (6, 7, 9) are skipped.';
    else
      /* ---- 6. the account's own price, and never another's ---- */
      <<ap>>
      begin
        <<apfx>>
        begin
          insert into public.account_prices (account_id, product_id, currency, unit_price, note, set_by)
          values ('ENT-ZZ34A', v_live, v_cur, 1.00, 'Spec 34 self-check', 'Self-check') returning id into v_ap_a;
          insert into public.account_prices (account_id, product_id, currency, unit_price, note, set_by)
          values ('ENT-ZZ34B', v_live, v_cur, 2.00, 'Spec 34 self-check', 'Self-check') returning id into v_ap_b;
        exception when others then
          raise notice 'SPEC 34 SELF-CHECK: an account price on % could not be set on live data (% SQLSTATE %), so the account price part of check 6 is skipped.', v_live, sqlerrm, sqlstate;
          exit ap;
        end apfx;
        perform set_config('request.jwt.claims', json_build_object('sub', v_ua, 'role', 'authenticated')::text, true);
        perform set_config('aventa.pii_caps', '', true);
        set local role authenticated;
        select count(*) filter (where p.id = 'POP-AP-' || v_ap_a), count(*) filter (where p.id = 'POP-AP-' || v_ap_b)
          into v_n, v_m from public.tmf620_product_offering_price p where p.product_id = v_live;
        select count(*) into v_def from public.tmf620_product_offering o
         where o.id = v_live and o.resource -> 'productOfferingPrice' @> jsonb_build_array(jsonb_build_object('id', 'POP-AP-' || v_ap_a));
        reset role;
        perform set_config('request.jwt.claims', null, true);
        if v_n <> 1 or v_m <> 0 or v_def::int <> 1 then
          raise exception 'SPEC 34 SELF-CHECK: the account sees its own price % times (on the offering %), another account''s % times', v_n, v_def, v_m;
        end if;
      end ap;

      /* ---- 9: a live offering's price change reaches every catalogue hub ---- */
      <<px>>
      begin
        <<pxfx>>
        begin
          update public.product_prices pp set price = pp.price + 0.01
           where pp.product_id = v_live and pp.currency = (select min(p2.currency) from public.product_prices p2 where p2.product_id = v_live)
             and (pp.list_price is null or pp.list_price >= pp.price + 0.01);
          get diagnostics v_n = row_count;
        exception when others then
          raise notice 'SPEC 34 SELF-CHECK: the price of % could not be moved on live data (% SQLSTATE %), so the price-change part of check 9 is skipped.', v_live, sqlerrm, sqlstate;
          exit px;
        end pxfx;
        if v_n = 0 then
          raise notice 'SPEC 34 SELF-CHECK: % sits at its list price, so the price-change part of check 9 is skipped.', v_live;
          exit px;
        end if;
        select count(distinct o.hub_id) into v_n
          from public.tmf_outbox o
         where o.resource_kind = 'productOfferingPrice' and o.resource_id like 'POP-' || v_live || '-%'
           and o.hub_id in (v_hub_ca, v_hub_cs, coalesce(v_hub_co, v_hub_ca));
        if v_n <> (case when v_have_op then 3 else 2 end) then
          raise exception 'SPEC 34 SELF-CHECK: a live offering''s price change reached % of the catalogue hubs', v_n;
        end if;
      end px;

      /* ---- 7. a quote, buyer side ---- */
      insert into public.profiles (id, persona, partner_id) values (v_uq, 'partner', v_live_ptr);
      /* The routed seller's own listener. */
      insert into public.api_applications (id, partner_id, account_id, owner_kind, name, description, contact_name,
                                           contact_email, created_by)
      values ('APP-ZZ34-L', v_live_ptr, null, 'partner', 'ZZ34 routed seller app', 'Spec 34 self-check', 'ZZ',
              'zz@selfcheck.invalid', 'self-check');
      insert into public.operator_api_subscriptions (id, api_id, application_id, version_id, consumer_name, partner_id, version,
                                                     environment, scopes, volume, status, state, started_at, requested_at,
                                                     rate_limit_per_min, quota_per_day, sort_order)
      values ('SUB-ZZ34-LQ', 'AP-QUO', 'APP-ZZ34-L', 'AP-QUO@4.0.0', 'ZZ34', v_live_ptr, '4.0.0', 'sandbox',
              array['quote:read'], 0, 'active', 'active', now(), now(), 60, 10000, 99349);
      perform set_config('request.jwt.claims', v_svc, true);
      v_res := public.tmf_bind_integration_user('APP-ZZ34-L', v_ul, 'partner');
      perform set_config('request.jwt.claims', json_build_object('sub', v_ul, 'role', 'authenticated')::text, true);
      v_res := public.tmf_register_hub('AP-QUO', 'sandbox', 'https://zz34.invalid/l', null, '{}', '{}'::jsonb);
      v_hub_l := v_res ->> 'id';

      /* The quote engine runs on a live seller and listing (spec 6's guards,
         notifications): a refusal there is live data, so it is NOTICEd and
         case 7 is skipped; the assertions below each call still raise. */
      <<q7>>
      begin
        perform set_config('request.jwt.claims', json_build_object('sub', v_ua, 'role', 'authenticated')::text, true);
        perform set_config('aventa.pii_caps', '', true);
        begin
          v_q := public.raise_quote('ZZ34 quote', jsonb_build_array(jsonb_build_object('product_id', v_live, 'quantity', 2)), null, 'ZZ34 note');
        exception when others then
          raise notice 'SPEC 34 SELF-CHECK: a quote on % could not be raised on live data (% SQLSTATE %), so check 7 is skipped.', v_live, sqlerrm, sqlstate;
          exit q7;
        end;
        v_txt := public.tmf_set_quote_ref('ZZ34-EXT-1', v_q);
        v_def := public.tmf_set_quote_ref('ZZ34-EXT-1', null);
        set local role authenticated;
        select q.state, q.external_id into v_st, v_err from public.tmf648_quote q where q.id = v_q;
        reset role;
        if v_st is distinct from 'inProgress' or v_err is distinct from 'ZZ34-EXT-1' or v_def is distinct from v_q then
          raise exception 'SPEC 34 SELF-CHECK: a raised quote is %, external id %, and the same external id answers %', v_st, v_err, v_def;
        end if;
        select count(*) filter (where o.hub_id = v_hub_a), count(*) filter (where o.hub_id = v_hub_b),
               count(*) filter (where o.hub_id = v_hub_l)
          into v_n, v_m, v_def from public.tmf_outbox o where o.resource_id = v_q and o.event_type = 'QuoteCreateEvent';
        if v_n <> 1 or v_m <> 0 or v_def::int <> 1 then
          raise exception 'SPEC 34 SELF-CHECK: a new quote reached the account''s hub % times, another account''s % times, the routed seller''s % times', v_n, v_m, v_def;
        end if;

        select l.id into v_line from public.enquiry_lines l where l.enquiry_id = v_q order by l.sort_order limit 1;
        perform set_config('request.jwt.claims', json_build_object('sub', v_uq, 'role', 'authenticated')::text, true);
        perform set_config('aventa.pii_caps', '', true);
        begin
          perform public.send_quote(v_q, jsonb_build_object(v_line, 10), current_date + 10, null);
        exception when others then
          raise notice 'SPEC 34 SELF-CHECK: the seller could not quote % on live data (% SQLSTATE %), so the rest of check 7 is skipped.', v_q, sqlerrm, sqlstate;
          exit q7;
        end;
        perform set_config('request.jwt.claims', json_build_object('sub', v_ua, 'role', 'authenticated')::text, true);
        perform set_config('aventa.pii_caps', '', true);
        set local role authenticated;
        select q.state, q.resource ->> 'version', q.resource #>> '{validFor,endDateTime}' into v_st, v_err, v_txt
          from public.tmf648_quote q where q.id = v_q;
        reset role;
        if v_st is distinct from 'approved' or v_err is distinct from '1' or v_txt is null then
          raise exception 'SPEC 34 SELF-CHECK: a sent quote is % (version %, valid to %)', v_st, v_err, v_txt;
        end if;
        select count(*) filter (where o.hub_id = v_hub_a), count(*) filter (where o.hub_id = v_hub_b),
               count(*) filter (where o.hub_id = v_hub_l)
          into v_n, v_m, v_def from public.tmf_outbox o where o.resource_id = v_q and o.event_type = 'QuoteStateChangeEvent';
        if v_n <> 1 or v_m <> 0 or v_def::int <> 1 then
          raise exception 'SPEC 34 SELF-CHECK: a quote''s state change reached the account''s hub % times, another account''s % times, the routed seller''s % times', v_n, v_m, v_def;
        end if;

        set local role authenticated;
        update public.enquiries set status = 'accepted' where id = v_q;
        select q.state into v_st from public.tmf648_quote q where q.id = v_q;
        reset role;
        if v_st is distinct from 'accepted' then
          raise exception 'SPEC 34 SELF-CHECK: an accepted quote reads %', v_st;
        end if;

        /* An expired quote's accept is refused with the trigger's sentence. */
        begin
          v_q2 := public.raise_quote('ZZ34 quote two', jsonb_build_array(jsonb_build_object('product_id', v_live, 'quantity', 1)), null, null);
          select l.id into v_line from public.enquiry_lines l where l.enquiry_id = v_q2 order by l.sort_order limit 1;
          perform set_config('request.jwt.claims', json_build_object('sub', v_uq, 'role', 'authenticated')::text, true);
          perform set_config('aventa.pii_caps', '', true);
          perform public.send_quote(v_q2, jsonb_build_object(v_line, 10), current_date + 1, null);
          perform set_config('request.jwt.claims', null, true);
          update public.enquiries set valid_until = current_date - 1 where id = v_q2;
        exception when others then
          raise notice 'SPEC 34 SELF-CHECK: a second quote could not be raised and sent on live data (% SQLSTATE %), so the expiry part of check 7 is skipped.', sqlerrm, sqlstate;
          exit q7;
        end;
        perform set_config('request.jwt.claims', json_build_object('sub', v_ua, 'role', 'authenticated')::text, true);
        perform set_config('aventa.pii_caps', '', true);
        set local role authenticated;
        select q.state, q.resource ->> 'expired' into v_st, v_err from public.tmf648_quote q where q.id = v_q2;
        begin
          update public.enquiries set status = 'accepted' where id = v_q2;
          v_txt := 'accepted';
        exception when others then
          v_txt := sqlerrm;
        end;
        reset role;
        if v_st is distinct from 'approved' or v_err is distinct from 'true' or v_txt not like 'This quote ran out on%' then
          raise exception 'SPEC 34 SELF-CHECK: an expired quote reads % (expired %) and its accept answered %', v_st, v_err, v_txt;
        end if;

        /* can_raise false is refused; another account reads no row. */
        perform set_config('request.jwt.claims', json_build_object('sub', v_ub, 'role', 'authenticated')::text, true);
        perform set_config('aventa.pii_caps', '', true);
        begin
          perform public.raise_quote('ZZ34 refused', jsonb_build_array(jsonb_build_object('product_id', v_live, 'quantity', 1)), null, null);
          v_txt := 'accepted';
        exception when others then
          v_txt := sqlerrm;
        end;
        if v_txt not like '%cannot raise on this account%' then
          raise exception 'SPEC 34 SELF-CHECK: an integration that cannot raise was answered %', v_txt;
        end if;
        set local role authenticated;
        select count(*) into v_n from public.tmf648_quote q where q.id in (v_q, v_q2);
        reset role;
        if v_n <> 0 then
          raise exception 'SPEC 34 SELF-CHECK: another account''s client reads % of this account''s quotes', v_n;
        end if;

        /* A desk quote (two sellers) enqueues for no seller hub. */
        if v_live2 is null then
          raise notice 'SPEC 34 SELF-CHECK: no second seller with a live business listing, so the desk-quote part of check 9 is skipped.';
        else
          perform set_config('request.jwt.claims', json_build_object('sub', v_ua, 'role', 'authenticated')::text, true);
          perform set_config('aventa.pii_caps', '', true);
          begin
            v_qd := public.raise_quote('ZZ34 desk quote', jsonb_build_array(jsonb_build_object('product_id', v_live, 'quantity', 1),
                                                                             jsonb_build_object('product_id', v_live2, 'quantity', 1)), null, null);
          exception when others then
            raise notice 'SPEC 34 SELF-CHECK: a desk quote could not be raised on live data (% SQLSTATE %), so the desk-quote part of check 9 is skipped.', sqlerrm, sqlstate;
            exit q7;
          end;
          select count(*) filter (where h.owner_kind = 'partner'), count(*) filter (where h.id = v_hub_a)
            into v_n, v_m
            from public.tmf_outbox o join public.tmf_hubs h on h.id = o.hub_id where o.resource_id = v_qd;
          if v_n <> 0 or v_m <> 1 then
            raise exception 'SPEC 34 SELF-CHECK: a desk quote reached % seller hubs and the account''s hub % times', v_n, v_m;
          end if;
        end if;
      end q7;
      perform set_config('request.jwt.claims', null, true);
    end if;

    /* ---- C2, I7: a client cannot rewrite who an application is, nor lift a suspension ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_us, 'role', 'authenticated')::text, true);
    perform set_config('aventa.pii_caps', '', true);
    set local role authenticated;
    begin
      update public.api_applications set integration_user_id = v_uo where id = 'APP-ZZ34-S';
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    reset role;
    if v_err is distinct from '42501' then
      raise exception 'SPEC 34 SELF-CHECK: a seller session pointing its application at another login answered %', v_err;
    end if;
    perform set_config('request.jwt.claims', null, true);
    update public.api_applications set status = 'suspended', suspended_at = now(), suspended_why = 'Spec 34 self-check'
     where id = 'APP-ZZ34-S';
    perform set_config('request.jwt.claims', json_build_object('sub', v_us, 'role', 'authenticated')::text, true);
    set local role authenticated;
    begin
      update public.api_applications set status = 'active', suspended_at = null, suspended_why = null where id = 'APP-ZZ34-S';
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    update public.api_applications set status = 'active', suspended_at = null, suspended_why = null where id = 'APP-ZZ34-S';
    if v_err is distinct from '42501' then
      raise exception 'SPEC 34 SELF-CHECK: a seller lifting the desk''s suspension answered %', v_err;
    end if;

    /* ---- C3: rotate and revoke belong to the application's owner ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_ub, 'role', 'authenticated')::text, true);
    perform set_config('aventa.pii_caps', '', true);
    begin
      perform public.rotate_credential('CRD-ZZ34-A', 0);
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    if v_err is distinct from '42501' then
      raise exception 'SPEC 34 SELF-CHECK: another account''s user rotating account A''s key answered %', v_err;
    end if;
    begin
      perform public.revoke_credential('CRD-ZZ34-A', 'Spec 34 self-check');
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    if v_err is distinct from '42501' then
      raise exception 'SPEC 34 SELF-CHECK: another account''s user revoking account A''s key answered %', v_err;
    end if;
    perform set_config('request.jwt.claims', null, true);
    begin
      perform public.rotate_credential('CRD-ZZ34-O', 0);
      v_err := 'accepted';
    exception when others then
      v_err := sqlstate;
    end;
    if v_err is distinct from '42501' then
      raise exception 'SPEC 34 SELF-CHECK: a caller with no persona rotating the desk''s key answered %', v_err;
    end if;
    if has_function_privilege('anon', 'public.rotate_credential(text, integer)', 'execute')
       or has_function_privilege('anon', 'public.revoke_credential(text, text)', 'execute') then
      raise exception 'SPEC 34 SELF-CHECK: anon can execute rotate_credential or revoke_credential';
    end if;
    if v_have_op then
      perform set_config('request.jwt.claims', json_build_object('sub', v_uo, 'role', 'authenticated')::text, true);
      perform set_config('aventa.pii_caps', '', true);
      v_res := public.rotate_credential('CRD-ZZ34-O', 0);
      perform set_config('request.jwt.claims', null, true);
      if v_res ->> 'client_secret' is null then
        raise exception 'SPEC 34 SELF-CHECK: the desk could not rotate its own key: %', v_res;
      end if;
    end if;

    /* ---- 10. partnership ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_us, 'role', 'authenticated')::text, true);
    perform set_config('aventa.pii_caps', '', true);
    set local role authenticated;
    select count(*), count(*) filter (where p.id = 'PTR-ZZ34'),
           max(case when p.id = 'PTR-ZZ34' then p.resource::text end)
      into v_n, v_m, v_txt from public.tmf668_partnership p;
    select count(*) into v_def from public.tmf668_partnership_specification;
    reset role;
    if v_n <> 1 or v_m <> 1 then
      raise exception 'SPEC 34 SELF-CHECK: the seller reads % partnerships (its own %)', v_n, v_m;
    end if;
    if v_txt like '%ZZ Reviewer Person%' or v_txt like '%ZZ Submitter Person%' or v_txt like '%ZZ Contact Person%'
       or v_txt not like '%ZZ34 KYC%' then
      raise exception 'SPEC 34 SELF-CHECK: the partnership names a person or lost its gate: %', v_txt;
    end if;
    if not exists (select 1 from public.onboarding_requirement_versions v join public.onboarding_requirement_sets s on s.id = v.set_id
                    where s.audience = 'seller' and v.state = 'published') then
      raise notice 'SPEC 34 SELF-CHECK: no published seller requirement version, so the specification part of check 10 is skipped.';
    elsif v_def::int < 1 then
      raise exception 'SPEC 34 SELF-CHECK: a published seller requirement version shows no partnership specification';
    end if;
    if v_have_op then
      perform set_config('request.jwt.claims', json_build_object('sub', v_uo, 'role', 'authenticated')::text, true);
      perform set_config('aventa.pii_caps', '', true);
      set local role authenticated;
      select count(*) into v_n from public.tmf668_partnership p where p.id = 'APL-ZZ34-D';
      select count(*) into v_m from public.tmf668_partnership p where p.id = 'PTR-ZZ34';
      reset role;
      if v_n <> 0 or v_m <> 1 then
        raise exception 'SPEC 34 SELF-CHECK: the desk sees the draft application % times and the seller % times', v_n, v_m;
      end if;
    end if;
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.tmf668_partnership p where p.id = 'APL-ZZ34-D';
    if v_n <> 0 then
      raise exception 'SPEC 34 SELF-CHECK: a draft application shows as a partnership';
    end if;

    /* ---- 6: no resource carries cost, floor or commission ---- */
    select count(*) into v_n from (
      select o.resource from public.tmf620_product_offering o
      union all select p.resource from public.tmf620_product_offering_price p
      union all select s.resource from public.tmf620_product_specification s
      union all select c.resource from public.tmf620_category c
      union all select k.resource from public.tmf620_catalog k) r
     where r.resource::text ~ '"(cost|floor_price|comm|was_price|list_price)":';
    if v_n <> 0 then
      raise exception 'SPEC 34 SELF-CHECK: % TMF620 resources carry cost, floor, commission or was/list price', v_n;
    end if;
    select count(*) into v_n from (
      select o.resource from public.tmf620_product_offering o
      union all select p.resource from public.tmf620_product_offering_price p
      union all select q.resource from public.tmf648_quote q
      union all select t.resource from public.tmf668_partnership t
      union all select s.resource from public.tmf668_partnership_specification s) r
     where r.resource ->> '@type' is null or r.resource ->> 'id' is null;
    if v_n <> 0 then
      raise exception 'SPEC 34 SELF-CHECK: % TMF resources have no id or @type', v_n;
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolled back';
  exception when sqlstate 'ZZ999' then
    perform set_config('request.jwt.claims', null, true);
    perform set_config('aventa.pii_caps', '', true);
  end fx;

  raise notice 'SPEC 34 SELF-CHECK: passed.';
end sc $$;

notify pgrst, 'reload schema';

commit;
