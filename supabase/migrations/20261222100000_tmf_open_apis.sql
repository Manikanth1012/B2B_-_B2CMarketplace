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
 * Applies after 20261220100000 (ledger gap). Needs specs 6, 9, 21, 23, 24, 25.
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
revoke all on function public.tmf_base_url() from public;
grant execute on function public.tmf_base_url() to anon, authenticated;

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

-- @@PART2@@
