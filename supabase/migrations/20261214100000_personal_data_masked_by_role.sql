/*
 * Spec 25: personal data tagged, masked in the database by role, unmasked
 * with a reason.
 *
 * docs/superpowers/specs/2026-12-14-gdpr-pii-masking-design.md
 *
 *   1. Capabilities `pii.view_pi` and `pii.view_pii`, the roles that hold them,
 *      the `Data protection` audit category, and `operator_can(capability)` —
 *      the first SQL check of an operator role's capabilities.
 *
 *   2. `pii_mask(kind, rule, value)` and `pii_mask_json` — the fixed rules:
 *      partial_email, partial_phone, initials, city_only, last4, redact, hash.
 *
 *   3. `pii_tables` (which tables hold personal data and whose it is) and
 *      `pii_columns` (the tags: class pi / pii, kind, rule), seeded.
 *
 *   4. For every tagged table a security-barrier view `<table>_protected`,
 *      built by `pii_build_view(table)`:
 *        - every column of the table, tagged ones through `pii_reveal`;
 *        - rows: exactly what the caller's own RLS lets them see on the base
 *          table (an invoker check per row, `pii_visible_<table>`), so a
 *          subject or counterpart sees what they saw before, unmasked;
 *        - the API column grants on tagged columns are revoked from anon and
 *          authenticated; untagged columns stay granted, so writes, joins and
 *          narrow reads keep working on the base table.
 *      Who sees a tagged value unmasked (`pii_reveal`):
 *        - the scheduler, the service role and definer functions (invoices,
 *          statements, nightly jobs read the base tables, never these views);
 *        - every signed-in non-operator persona, for the rows their RLS
 *          already scopes to them (their own, their account's, their own
 *          seller records or the orders they supply);
 *        - an operator whose role holds `pii.view_pi` (for pi) or
 *          `pii.view_pii` (for pii);
 *        - an operator with an active, unexpired unmask grant for the subject.
 *      Anybody else gets the masked value.
 *
 *   5. Unmask grants: `request_pii_unmask`, `approve_pii_unmask`,
 *      `refuse_pii_unmask`, `revoke_pii_unmask`, `open_pii_grant`. pi grants
 *      are active at once; pii grants wait for a second operator holding
 *      `pii.view_pii`. `pii_access_log` records each unmasked pii read under a
 *      grant once per viewer, subject, column and grant.
 *
 *   6. The security-invoker views that read tagged columns read the protected
 *      views instead; `my_personal_data` (own row only) reads as its owner.
 *
 *   7. Catalogue edits from the Data protection screen: `tag_pii_column`,
 *      `untag_pii_column`. Every change is audited under Data protection.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* =============================================== 1. capabilities, roles === */

insert into public.operator_audit_categories (id, label, covers, sort_order) values
  ('Data protection', 'Data protection',
   'Personal data tags, unmask requests and their approvals, and reads of sensitive values.', 16)
on conflict (id) do update set label = excluded.label, covers = excluded.covers,
  sort_order = excluded.sort_order;

insert into public.operator_capabilities (id, label, area, covers, scopable, sort_order) values
  ('pii.view_pi',  'See personal information', 'Access & security',
   'Names, contact emails and phones, and addresses, unmasked on every screen.', false, 75),
  ('pii.view_pii', 'See sensitive personal data', 'Access & security',
   'Government and tax IDs, bank accounts, KYC documents and dates of birth unmasked; approves other operators'' requests to see them.', false, 76)
on conflict (id) do update set label = excluded.label, area = excluded.area,
  covers = excluded.covers, scopable = excluded.scopable, sort_order = excluded.sort_order;

/* The seed, by role name. A key already on a role is the operator's choice and
   is left alone, so a re-run never undoes an edit made on the Roles screen. */
update public.operator_roles r
   set capabilities = r.capabilities || jsonb_build_object('pii.view_pi',
         case when lower(r.name) in ('operator admin', 'compliance officer', 'support agent', 'finance auditor')
              then 'full' else 'none' end)
 where not (r.capabilities ? 'pii.view_pi');

update public.operator_roles r
   set capabilities = r.capabilities || jsonb_build_object('pii.view_pii',
         case when lower(r.name) in ('operator admin', 'compliance officer')
              then 'full' else 'none' end)
 where not (r.capabilities ? 'pii.view_pii');

/* The current operator's role: operator_users joined to the signed-in user by
   email, the same link risk_operator_name uses. Only for the operator persona,
   and not for a suspended or removed operator. */
create or replace function public.current_operator_role_id()
returns text language sql stable security definer set search_path = public as $$
  select ou.role_id
    from public.operator_users ou
    join auth.users au on lower(au.email) = lower(ou.email)
   where au.id = auth.uid()
     and coalesce(public.current_persona(), '') = 'operator'
     and coalesce(ou.status, 'active') not in ('suspended', 'removed', 'disabled', 'revoked', 'deactivated')
   order by ou.sort_order, ou.id
   limit 1
$$;

comment on function public.current_operator_role_id() is
  'The operator_roles id of the signed-in operator, or null for anybody else.';

/* Held at any level other than none. Callers that need full rather than read
   compare the level themselves; for the pii capabilities, holding is seeing. */
create or replace function public.operator_can(p_capability text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select coalesce(r.capabilities ->> p_capability, 'none') <> 'none'
      from public.operator_roles r
     where r.id = public.current_operator_role_id()), false)
$$;

comment on function public.operator_can(text) is
  'True when the signed-in operator''s role holds the capability at any level but none. False for every other caller.';

revoke all on function public.current_operator_role_id() from public, anon;
revoke all on function public.operator_can(text) from public, anon;
grant execute on function public.current_operator_role_id() to authenticated;
grant execute on function public.operator_can(text) to authenticated;

/* ======================================================= 2. masking === */

create or replace function public.pii_mask(p_kind text, p_rule text, p_value text)
returns text language plpgsql immutable set search_path = public as $$
<<pm>>
declare
  v_at     integer;
  v_digits text;
  v_alnum  text;
  v_words  text[];
  v_word   text;
  v_out    text := '';
  v_n      integer := 0;
  v_parts  text[];
begin
  if p_value is null then
    return null;
  end if;
  if btrim(p_value) = '' then
    return p_value;
  end if;

  if p_rule = 'partial_email' then
    v_at := position('@' in p_value);
    if v_at > 1 then
      return left(p_value, 1) || '•••' || substr(p_value, v_at);
    end if;
    return left(p_value, 1) || '•••';

  elsif p_rule = 'partial_phone' then
    v_digits := regexp_replace(p_value, '[^0-9]', '', 'g');
    if length(v_digits) < 4 then
      return '•••• ••';
    end if;
    return '•••• ••' || right(v_digits, 2);

  elsif p_rule = 'initials' then
    v_words := regexp_split_to_array(btrim(p_value), '\s+');
    foreach v_word in array v_words loop
      if v_word <> '' and v_n < 3 then
        if v_out <> '' then
          v_out := v_out || ' ';
        end if;
        v_out := v_out || upper(left(v_word, 1)) || '.';
        v_n := v_n + 1;
      end if;
    end loop;
    return v_out;

  elsif p_rule = 'city_only' then
    v_parts := regexp_split_to_array(p_value, '\s*,\s*');
    if coalesce(array_length(v_parts, 1), 0) >= 3 then
      return btrim(v_parts[array_length(v_parts, 1) - 1]) || ', ' || btrim(v_parts[array_length(v_parts, 1)]);
    end if;
    if coalesce(array_length(v_parts, 1), 0) = 2 then
      return btrim(v_parts[2]);
    end if;
    return '[hidden]';

  elsif p_rule = 'last4' then
    v_alnum := regexp_replace(p_value, '[^A-Za-z0-9]', '', 'g');
    if length(v_alnum) <= 4 then
      return '••••';
    end if;
    return '•••• ' || right(v_alnum, 4);

  elsif p_rule = 'hash' then
    return '#' || left(md5(lower(btrim(p_value))), 8);
  end if;

  /* redact, and anything not in the fixed set: when in doubt, hide. */
  return '[hidden]';
end $$;

comment on function public.pii_mask(text, text, text) is
  'The fixed masking rules: partial_email, partial_phone, initials, city_only, last4, redact, hash. Anything else redacts.';

/* An address held as an object keeps its shape, so a screen that reads
   `.city` still can; everything else in it is dropped. */
create or replace function public.pii_mask_json(p_kind text, p_rule text, p_value jsonb)
returns jsonb language plpgsql immutable set search_path = public as $$
<<pj>>
begin
  if p_value is null then
    return null;
  end if;
  if jsonb_typeof(p_value) = 'object' and p_rule = 'city_only' then
    return jsonb_strip_nulls(jsonb_build_object('city', p_value -> 'city', 'country', p_value -> 'country'));
  end if;
  if jsonb_typeof(p_value) = 'string' then
    return to_jsonb(public.pii_mask(p_kind, p_rule, p_value #>> '{}'));
  end if;
  if jsonb_typeof(p_value) = 'object' then
    return jsonb_build_object('address', '[hidden]');
  end if;
  return to_jsonb('[hidden]'::text);
end $$;

revoke all on function public.pii_mask(text, text, text) from public;
revoke all on function public.pii_mask_json(text, text, jsonb) from public;
grant execute on function public.pii_mask(text, text, text) to anon, authenticated;
grant execute on function public.pii_mask_json(text, text, jsonb) to anon, authenticated;

/* ==================================================== 3. the catalogue === */

/* Which tables hold personal data and whose it is. Written by migrations
   only: the subject expressions are SQL over the row (alias `t`) and are
   compiled into the protected view, so no client may write them. */
create table if not exists public.pii_tables (
  table_name       text primary key,
  area             text not null,
  label            text not null,
  pk_column        text not null,
  subject_kind_sql text not null,
  subject_id_sql   text not null,
  subject_kinds    text[] not null,
  sort_order       integer not null default 0
);

create table if not exists public.pii_columns (
  table_name  text not null references public.pii_tables(table_name) on delete cascade,
  column_name text not null,
  class       text not null check (class in ('pi', 'pii')),
  kind        text not null check (kind in ('name', 'email', 'phone', 'address', 'gov_id', 'bank', 'document', 'free_text')),
  rule        text not null check (rule in ('partial_email', 'partial_phone', 'initials', 'city_only', 'last4', 'redact', 'hash')),
  note        text,
  tagged_by   text not null default 'Seeded by 20261214100000',
  tagged_at   timestamptz not null default now(),
  primary key (table_name, column_name)
);

comment on table public.pii_columns is
  'Personal data, tagged: pi identifies a person in context, pii is sensitive or regulated. Each tagged column is masked by its rule in <table>_protected unless the reader may see it. Edited on Governance › Data protection; every change in operator_audit_log.';

alter table public.pii_tables enable row level security;
alter table public.pii_columns enable row level security;

drop policy if exists operator_read_pii_tables on public.pii_tables;
create policy operator_read_pii_tables on public.pii_tables for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists operator_read_pii_columns on public.pii_columns;
create policy operator_read_pii_columns on public.pii_columns for select to authenticated
  using (public.current_persona() = 'operator');

revoke all on public.pii_tables from public, anon, authenticated;
revoke all on public.pii_columns from public, anon, authenticated;
grant select on public.pii_tables to authenticated;
grant select on public.pii_columns to authenticated;

insert into public.pii_tables (table_name, area, label, pk_column, subject_kind_sql, subject_id_sql, subject_kinds, sort_order) values
  ('consumer_profile',         'Shoppers',           'Shopper profile',        'id',         '''shopper''', 't.user_id::text', '{shopper}', 1),
  ('consumer_addresses',       'Shoppers',           'Address book',           'id',         '''shopper''', 't.user_id::text', '{shopper}', 2),
  ('consumer_household',       'Shoppers',           'Household members',      'id',         '''shopper''', 't.user_id::text', '{shopper}', 3),
  ('consumer_payment_methods', 'Shoppers',           'Payment methods',        'id',         '''shopper''', 't.user_id::text', '{shopper}', 4),
  ('consumer_documents',       'Shoppers',           'Shopper documents',      'id',         '''shopper''', 't.user_id::text', '{shopper}', 5),
  ('orders',                   'Orders',             'Orders',                 'id',
     'case when t.account_id is not null then ''business'' else ''shopper'' end',
     'coalesce(t.account_id, t.user_id::text)', '{business,shopper}', 10),
  ('support_tickets',          'Tickets',            'Support tickets',        'id',
     'case when t.account_id is not null then ''business'' when t.partner_id is not null then ''seller'' else ''shopper'' end',
     'coalesce(t.account_id, t.partner_id, t.user_id::text)', '{business,seller,shopper}', 20),
  ('enterprise_users',         'Business buyers',    'Business users',         'id',         '''business''', 't.account_id', '{business}', 30),
  ('enterprise_billing',       'Business buyers',    'Billing and bank',       'account_id', '''business''', 't.account_id', '{business}', 31),
  ('partners',                 'Sellers',            'Seller records',         'id',         '''seller''',   't.id',         '{seller}', 40),
  ('partner_users',            'Sellers',            'Seller users',           'id',         '''seller''',   't.partner_id', '{seller}', 41),
  ('partner_bank',             'Sellers',            'Seller bank and tax',    'partner_id', '''seller''',   't.partner_id', '{seller}', 42),
  ('partner_contacts',         'Sellers',            'Seller contacts',        'id',         '''seller''',   't.partner_id', '{seller}', 43),
  ('onboarding_documents',     'Sellers',            'Onboarding documents',   'id',         '''seller''',   't.partner_id', '{seller}', 44),
  ('applications',             'Applications',       'Applications',           'id',         '''application''', 't.id',             '{application}', 50),
  ('application_documents',    'Applications',       'Application documents',  'id',         '''application''', 't.application_id', '{application}', 51),
  ('telco_identities',         'Network identities', 'Telco identities',       'subject',    '''telco''',    't.subject',    '{telco}', 60)
on conflict (table_name) do update set area = excluded.area, label = excluded.label,
  pk_column = excluded.pk_column, subject_kind_sql = excluded.subject_kind_sql,
  subject_id_sql = excluded.subject_id_sql, subject_kinds = excluded.subject_kinds,
  sort_order = excluded.sort_order;

/* The curated tags. Only columns that exist here are tagged; a tag the
   operator has since changed or removed on the screen is not re-imposed by a
   re-run unless the row is missing. */
insert into public.pii_columns (table_name, column_name, class, kind, rule, note)
select v.t, v.c, v.cls, v.k, v.r, v.n
  from (values
    ('consumer_profile',         'name',             'pi',  'name',      'initials',      'Shopper''s name'),
    ('consumer_profile',         'email',            'pi',  'email',     'partial_email', 'Shopper''s sign-in and contact email'),
    ('consumer_profile',         'msisdn',           'pi',  'phone',     'partial_phone', 'Shopper''s mobile number'),
    ('consumer_profile',         'dob',              'pii', 'free_text', 'redact',        'Date of birth'),
    ('consumer_addresses',       'line1',            'pi',  'address',   'redact',        'Street address'),
    ('consumer_addresses',       'pin',              'pi',  'address',   'redact',        'Postcode'),
    ('consumer_addresses',       'phone',            'pi',  'phone',     'partial_phone', 'Delivery phone'),
    ('consumer_household',       'name',             'pi',  'name',      'initials',      'Household member''s name'),
    ('consumer_household',       'email',            'pi',  'email',     'partial_email', 'Household member''s email'),
    ('consumer_payment_methods', 'holder',           'pi',  'name',      'initials',      'Card or account holder'),
    ('consumer_documents',       'path',             'pii', 'document',  'redact',        'Where the shopper''s document is stored'),
    ('orders',                   'buyer_name',       'pi',  'name',      'initials',      'Buyer''s name'),
    ('orders',                   'buyer_email',      'pi',  'email',     'partial_email', 'Buyer''s email'),
    ('orders',                   'shipping_address', 'pi',  'address',   'city_only',     'Delivery address'),
    ('support_tickets',          'opened_by',        'pi',  'name',      'initials',      'Who raised the ticket'),
    ('enterprise_users',         'name',             'pi',  'name',      'initials',      'Business user''s name'),
    ('enterprise_users',         'email',            'pi',  'email',     'partial_email', 'Business user''s email'),
    ('enterprise_users',         'phone',            'pi',  'phone',     'partial_phone', 'Business user''s phone'),
    ('enterprise_billing',       'holder',           'pi',  'name',      'initials',      'Bank account holder'),
    ('enterprise_billing',       'account_number',   'pii', 'bank',      'last4',         'Bank account number'),
    ('enterprise_billing',       'mandate_signed_by','pi',  'name',      'initials',      'Who signed the debit mandate'),
    ('enterprise_billing',       'billing_contact',  'pi',  'email',     'partial_email', 'Billing contact'),
    ('partners',                 'contact',          'pi',  'name',      'initials',      'Seller''s contact person'),
    ('partners',                 'email',            'pi',  'email',     'partial_email', 'Seller''s contact email'),
    ('partner_users',            'name',             'pi',  'name',      'initials',      'Seller user''s name'),
    ('partner_users',            'email',            'pi',  'email',     'partial_email', 'Seller user''s email'),
    ('partner_bank',             'holder',           'pi',  'name',      'initials',      'Bank account holder'),
    ('partner_bank',             'account',          'pii', 'bank',      'last4',         'Bank account number'),
    ('partner_bank',             'iban',             'pii', 'bank',      'last4',         'IBAN'),
    ('partner_bank',             'tax_id',           'pii', 'gov_id',    'last4',         'Tax registration number'),
    ('partner_bank',             'pending_holder',   'pi',  'name',      'initials',      'Requested new account holder'),
    ('partner_bank',             'pending_account',  'pii', 'bank',      'last4',         'Requested new account number'),
    ('partner_contacts',         'value',            'pi',  'free_text', 'redact',        'Contact email or phone'),
    ('onboarding_documents',     'path',             'pii', 'document',  'redact',        'Where the onboarding document is stored'),
    ('applications',             'contact_name',     'pi',  'name',      'initials',      'Applicant''s name'),
    ('applications',             'email',            'pi',  'email',     'partial_email', 'Applicant''s email'),
    ('applications',             'phone',            'pi',  'phone',     'partial_phone', 'Applicant''s phone'),
    ('application_documents',    'path',             'pii', 'document',  'redact',        'Where the application document is stored'),
    ('telco_identities',         'name',             'pi',  'name',      'initials',      'Subscriber''s name'),
    ('telco_identities',         'email',            'pi',  'email',     'partial_email', 'Subscriber''s email'),
    ('telco_identities',         'msisdn',           'pi',  'phone',     'partial_phone', 'Subscriber''s number'),
    ('telco_identities',         'line1',            'pi',  'address',   'redact',        'Subscriber''s street address'),
    ('telco_identities',         'pin',              'pi',  'address',   'redact',        'Subscriber''s postcode'),
    ('telco_identities',         'dob',              'pii', 'free_text', 'redact',        'Date of birth'),
    ('telco_identities',         'kyc_id_masked',    'pii', 'gov_id',    'last4',         'Identity document number')
  ) as v(t, c, cls, k, r, n)
  join information_schema.columns ic
    on ic.table_schema = 'public' and ic.table_name = v.t and ic.column_name = v.c
on conflict (table_name, column_name) do nothing;

/* ============================================ 4. grants and the access log === */

create table if not exists public.pii_unmask_grants (
  id                uuid primary key default gen_random_uuid(),
  requested_by      uuid not null,
  requested_by_name text not null,
  subject_kind      text not null check (subject_kind in ('shopper', 'business', 'seller', 'application', 'telco')),
  subject_id        text not null,
  scope             text not null check (scope in ('field', 'record')),
  table_name        text,
  column_name       text,
  class             text not null check (class in ('pi', 'pii')),
  reason            text not null check (char_length(btrim(reason)) >= 10),
  minutes           integer not null check (minutes in (15, 60, 1440)),
  status            text not null default 'pending' check (status in ('pending', 'active', 'refused', 'revoked')),
  requested_at      timestamptz not null default now(),
  decided_by        uuid,
  decided_by_name   text,
  decided_at        timestamptz,
  decision_note     text,
  starts_at         timestamptz,
  expires_at        timestamptz,
  revoked_by_name   text,
  revoked_at        timestamptz,
  check (scope = 'record' or (table_name is not null and column_name is not null)),
  check (status <> 'active' or (starts_at is not null and expires_at is not null))
);

create index if not exists pii_unmask_grants_lookup
  on public.pii_unmask_grants (requested_by, subject_kind, subject_id, status);

comment on table public.pii_unmask_grants is
  'A reasoned, time-limited permission for one operator to see one subject''s masked data: one field or the whole record, 15 minutes to a day. pii grants wait for a second operator holding pii.view_pii.';

create table if not exists public.pii_access_log (
  id           bigint generated always as identity primary key,
  viewer       uuid not null,
  viewer_name  text not null,
  subject_kind text not null,
  subject_id   text not null,
  table_name   text not null,
  column_name  text not null,
  grant_id     uuid references public.pii_unmask_grants(id) on delete set null,
  read_at      timestamptz not null default now(),
  unique (grant_id, viewer, subject_kind, subject_id, table_name, column_name)
);

comment on table public.pii_access_log is
  'Each unmasked pii value read under a grant: who, whose, which column, when, under which grant. Logged once per viewer, subject, column and grant.';

alter table public.pii_unmask_grants enable row level security;
alter table public.pii_access_log enable row level security;

drop policy if exists operator_read_pii_unmask_grants on public.pii_unmask_grants;
create policy operator_read_pii_unmask_grants on public.pii_unmask_grants for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists operator_read_pii_access_log on public.pii_access_log;
create policy operator_read_pii_access_log on public.pii_access_log for select to authenticated
  using (public.current_persona() = 'operator');

revoke all on public.pii_unmask_grants from public, anon, authenticated;
revoke all on public.pii_access_log from public, anon, authenticated;
grant select on public.pii_unmask_grants to authenticated;
grant select on public.pii_access_log to authenticated;

/* ============================================== 5. who sees it unmasked === */

create or replace function public.pii_reveal(p_class text, p_subject_kind text, p_subject_id text,
                                             p_table text, p_column text)
returns boolean language plpgsql volatile security definer set search_path = public as $$
<<rv>>
declare
  v_uid     uuid := auth.uid();
  v_claims  text := nullif(current_setting('request.jwt.claims', true), '');
  v_cache   text;
  v_persona text;
  v_pi      boolean;
  v_pii     boolean;
  v_grant   uuid;
begin
  /* The service role, and the schedule (pg_cron, the SQL editor). */
  if v_claims is not null and (v_claims::jsonb ->> 'role') = 'service_role' then
    return true;
  end if;
  if v_uid is null then
    return public.is_scheduler();
  end if;

  /* Once per transaction per user: who they are and what their role holds. */
  v_cache := current_setting('aventa.pii_caps', true);
  if v_cache is not null and split_part(v_cache, '|', 1) = v_uid::text then
    v_persona := split_part(v_cache, '|', 2);
    v_pi := split_part(v_cache, '|', 3) = 'true';
    v_pii := split_part(v_cache, '|', 4) = 'true';
  else
    v_persona := coalesce(public.current_persona(), '');
    v_pi := public.operator_can('pii.view_pi');
    v_pii := public.operator_can('pii.view_pii');
    perform set_config('aventa.pii_caps',
      v_uid::text || '|' || v_persona || '|' || v_pi::text || '|' || v_pii::text, true);
  end if;

  if v_persona = '' then
    return false;
  end if;
  /* A shopper, business user or seller reads only what their RLS already
     scopes to them: their own rows, their account's, the orders they supply. */
  if v_persona <> 'operator' then
    return true;
  end if;
  if p_class = 'pi' and v_pi then
    return true;
  end if;
  if p_class = 'pii' and v_pii then
    return true;
  end if;
  if p_subject_id is null or p_subject_kind is null then
    return false;
  end if;

  select g.id into v_grant
    from public.pii_unmask_grants g
   where g.requested_by = v_uid
     and g.subject_kind = p_subject_kind
     and g.subject_id = p_subject_id
     and g.status = 'active'
     and g.expires_at > now()
     and (g.scope = 'record' or (g.table_name = p_table and g.column_name = p_column))
     and (p_class = 'pi' or g.class = 'pii')
   order by g.expires_at desc
   limit 1;
  if v_grant is null then
    return false;
  end if;
  if p_class <> 'pii' then
    return true;
  end if;

  /* A pii value under a grant is shown only once its read is on the log.
     A read-only request (a GET) cannot write the log, so it sees the value
     only after open_pii_grant, or an earlier read, has logged it. */
  if exists (select 1 from public.pii_access_log l
              where l.grant_id = v_grant and l.viewer = v_uid
                and l.subject_kind = p_subject_kind and l.subject_id = p_subject_id
                and l.table_name = p_table and l.column_name = p_column) then
    return true;
  end if;
  if coalesce(current_setting('transaction_read_only', true), 'off') = 'on' then
    return false;
  end if;
  insert into public.pii_access_log (viewer, viewer_name, subject_kind, subject_id, table_name, column_name, grant_id)
  values (v_uid, public.risk_operator_name(), p_subject_kind, p_subject_id, p_table, p_column, v_grant)
  on conflict do nothing;
  return true;
end $$;

comment on function public.pii_reveal(text, text, text, text, text) is
  'Whether the caller sees a tagged value unmasked: the schedule or service role; any non-operator persona (RLS already scopes their rows); an operator holding pii.view_pi / pii.view_pii; an operator with an active grant (pii reads under a grant are logged).';

revoke all on function public.pii_reveal(text, text, text, text, text) from public, anon;
grant execute on function public.pii_reveal(text, text, text, text, text) to authenticated;

/* ============================================= 6. the protected views === */

/* Builds `<table>_protected` and narrows the base table's API grants. Rows:
   exactly those the caller could select from the base table (an invoker
   check per row, under their own RLS). Columns: every column, in table order;
   tagged ones through pii_reveal and the column's rule. Re-runnable: a new
   column on the table is appended, a tag or untag on a text or jsonb column
   keeps the view's shape. */
create or replace function public.pii_build_view(p_table text)
returns void language plpgsql security definer set search_path = public as $build$
<<bv>>
declare
  v_t      record;
  v_c      record;
  v_rel    regclass;
  v_pktype text;
  v_select text := '';
  v_open   text := '';
  v_tagged text := '';
  v_view   text := p_table || '_protected';
  v_fn     text := 'pii_visible_' || p_table;
begin
  select * into v_t from public.pii_tables pt where pt.table_name = p_table;
  if not found then
    raise exception 'pii_build_view: % is not in pii_tables', p_table;
  end if;
  v_rel := to_regclass('public.' || quote_ident(p_table));
  if v_rel is null then
    raise notice 'PII: table % does not exist here, so it has no protected view.', p_table;
    return;
  end if;

  select format_type(a.atttypid, a.atttypmod) into v_pktype
    from pg_attribute a
   where a.attrelid = v_rel and a.attname = v_t.pk_column and a.attnum > 0 and not a.attisdropped;
  if v_pktype is null then
    raise exception 'pii_build_view: % has no column %', p_table, v_t.pk_column;
  end if;

  /* The row check, as the caller: their RLS on the base table decides. */
  execute format($f$create or replace function public.%I(p_key %s) returns boolean
    language plpgsql stable set search_path = public as $b$
    <<vis>>
    begin
      return exists (select 1 from public.%I x where x.%I = p_key);
    end $b$ $f$, v_fn, v_pktype, p_table, v_t.pk_column);
  execute format('revoke all on function public.%I(%s) from public, anon', v_fn, v_pktype);
  execute format('grant execute on function public.%I(%s) to authenticated', v_fn, v_pktype);

  for v_c in
    select a.attname::text as col, format_type(a.atttypid, a.atttypmod) as typ,
           pc.class, pc.kind, pc.rule
      from pg_attribute a
      left join public.pii_columns pc on pc.table_name = p_table and pc.column_name = a.attname::text
     where a.attrelid = v_rel and a.attnum > 0 and not a.attisdropped
     order by a.attnum
  loop
    if v_select <> '' then
      v_select := v_select || ', ';
    end if;
    if v_c.class is null then
      v_select := v_select || format('t.%I', v_c.col);
      if v_open <> '' then
        v_open := v_open || ', ';
      end if;
      v_open := v_open || quote_ident(v_c.col);
    else
      if v_c.col = v_t.pk_column then
        raise exception 'pii_build_view: %.% is the key and cannot be tagged', p_table, v_c.col;
      end if;
      if v_tagged <> '' then
        v_tagged := v_tagged || ', ';
      end if;
      v_tagged := v_tagged || quote_ident(v_c.col);
      if v_c.typ = 'jsonb' then
        v_select := v_select || format(
          'case when public.pii_reveal(%L, %s, %s, %L, %L) then t.%I else public.pii_mask_json(%L, %L, t.%I) end as %I',
          v_c.class, v_t.subject_kind_sql, v_t.subject_id_sql, p_table, v_c.col,
          v_c.col, v_c.kind, v_c.rule, v_c.col, v_c.col);
      else
        v_select := v_select || format(
          'case when public.pii_reveal(%L, %s, %s, %L, %L) then t.%I::text else public.pii_mask(%L, %L, t.%I::text) end as %I',
          v_c.class, v_t.subject_kind_sql, v_t.subject_id_sql, p_table, v_c.col,
          v_c.col, v_c.kind, v_c.rule, v_c.col, v_c.col);
      end if;
    end if;
  end loop;

  execute format('create or replace view public.%I with (security_barrier = true) as select %s from public.%I t where public.%I(t.%I)',
                 v_view, v_select, p_table, v_fn, v_t.pk_column);
  execute format('comment on view public.%I is %L', v_view,
    'Every column of ' || p_table || ', personal data masked unless the reader may see it (pii_reveal). Rows: what the reader may select from ' || p_table || '. Built by pii_build_view.');
  execute format('revoke all on public.%I from public, anon, authenticated', v_view);
  execute format('grant select on public.%I to authenticated', v_view);

  /* The base table: tagged columns are no longer readable through the API.
     Untagged ones stay granted, so writes, filters, joins and narrow reads
     work as before. */
  execute format('revoke select on table public.%I from anon, authenticated', p_table);
  if v_tagged <> '' then
    execute format('revoke select (%s) on table public.%I from anon, authenticated', v_tagged, p_table);
  end if;
  if v_open <> '' then
    execute format('grant select (%s) on table public.%I to anon, authenticated', v_open, p_table);
  end if;
end $build$;

comment on function public.pii_build_view(text) is
  'Builds <table>_protected from pii_tables and pii_columns and narrows the base table''s column grants. Call it after adding a column to a tagged table, or the new column is not readable through the API.';

revoke all on function public.pii_build_view(text) from public, anon, authenticated;

do $$
<<build>>
declare
  v_t record;
begin
  for v_t in select pt.table_name from public.pii_tables pt order by pt.sort_order loop
    perform public.pii_build_view(v_t.table_name);
  end loop;
end $$;

/* ================================ 7. views that read tagged columns === */

/* Security-invoker views read their sources with the caller's grants, so the
   ones that name a tagged column read the protected view instead: same rows,
   masked for an operator who may not see them. Definitions copied from their
   latest migrations with only the source changed. */

/* 20260806290000 + 20260806300000 (security_invoker). */
create or replace view market_consistency
with (security_invoker = on) as
with mc as (select market_code, currency from market_currencies)

  select 'listing priced into a market its seller cannot sell in' as finding,
         p.id as subject,
         p.seller || ' is not approved anywhere trading ' || pp.currency as detail
    from products p
    join product_prices pp on pp.product_id = p.id
   where p.partner_id is not null
     and not exists (
       select 1 from partner_markets pm join mc on mc.market_code = pm.market_code
        where pm.partner_id = p.partner_id and pm.state = 'approved' and mc.currency = pp.currency)

union all
  select 'listed in a market it has no price for',
         pmk.product_id,
         'listed in ' || pmk.market_code || ' with no price in any currency that market trades'
    from product_markets pmk
   where not exists (
     select 1 from product_prices pp join mc on mc.currency = pp.currency
      where pp.product_id = pmk.product_id and mc.market_code = pmk.market_code)

union all
  select 'settled in a currency no market it is linked to trades',
         s.id,
         s.partner_name || ' settled in ' || s.currency
    from settlement_statements s
   where s.partner_id is not null
     and not exists (
       select 1 from partner_markets pm join mc on mc.market_code = pm.market_code
        where pm.partner_id = s.partner_id and mc.currency = s.currency)

union all
  select 'converted on payout with no rate recorded',
         s.id,
         s.currency || ' to ' || s.payout_currency || ' and no fx_rate or fx_as_of'
    from settlement_statements s
   where s.payout_currency is not null and s.payout_currency <> s.currency
     and (s.fx_rate is null or s.fx_as_of is null)

union all
  select 'consumer order in a currency their market does not trade',
         o.order_ref,
         o.buyer_name || ' in ' || o.market || ' paid ' || o.currency
    from public.orders_protected o
   where o.market is not null and o.currency is not null
     and not exists (select 1 from mc where mc.market_code = o.market and mc.currency = o.currency)

union all
  select 'enterprise invoice in a currency their market does not take',
         i.id,
         a.company || ' in ' || i.market || ' billed ' || i.currency
    from enterprise_invoices i
    join enterprise_accounts a on a.id = i.account_id
   where not exists (select 1 from mc where mc.market_code = i.market and mc.currency = i.currency)

union all
  select 'loyalty movement in a currency its member does not hold',
         l.id,
         m.name || ' holds ' || m.currency || ', movement in ' || l.currency
    from loyalty_ledger l join loyalty_members m on m.id = l.member
   where l.currency <> m.currency

union all
  select 'live listing behind a seller that is not live',
         p.id,
         pt.name || ' is ' || pt.status
    from products p join partners pt on pt.id = p.partner_id
   where p.status = 'live' and pt.status <> 'live'

union all
  select 'market approval outliving the seller''s own standing',
         pm.partner_id,
         pt.name || ' is ' || pt.status || ' but ' || pm.market_code || ' is ' || pm.state
    from partner_markets pm join partners pt on pt.id = pm.partner_id
   where pt.status <> 'live' and pm.state = 'approved'

union all
  select 'approved to sell with nowhere to be paid',
         pt.id,
         pt.name || ' has approved markets and no bank account'
    from partners pt
   where pt.status = 'live'
     and exists (select 1 from partner_markets pm where pm.partner_id = pt.id and pm.state = 'approved')
     and not exists (select 1 from partner_bank b where b.partner_id = pt.id);

/* 20260807100000. */
create or replace view public.notification_recipient
with (security_invoker = on) as
  select 'user'::text                     as scope,
         cp.user_id::text                 as key,
         cp.name                          as name,
         'consumer'::text                 as persona,
         cp.customer_id                   as ref,
         coalesce(cp.city, cp.market, '') as detail
    from public.consumer_profile_protected cp
   where cp.user_id is not null

  union all

  select 'user',
         eu.user_id::text,
         eu.name,
         'enterprise',
         coalesce(eu.user_ref, eu.account_id),
         coalesce(eu.title || ' · ', '') || coalesce(ea.company, eu.account_id)
    from public.enterprise_users_protected eu
    left join public.enterprise_accounts ea on ea.id = eu.account_id
   where eu.user_id is not null

  union all

  select 'partner',
         p.id,
         p.name,
         'partner',
         p.id,
         coalesce(p.tier, '') || case when p.country is not null then ' · ' || p.country else '' end
    from public.partners p

  union all

  select 'user',
         ou.id,
         ou.name,
         'operator',
         ou.id,
         coalesce(ou.role_name, '')
    from public.operator_users ou;

/* 20260807170000. */
create or replace view public.number_holder
with (security_invoker = on) as
  select n.*,
         coalesce(
           n.holder_name,
           (select cp.name from public.consumer_profile_protected cp where cp.user_id = n.user_id),
           (select eu.name from public.enterprise_users_protected eu where eu.user_id = n.user_id),
           (select ea.company from public.enterprise_accounts ea where ea.id = n.account_id)
         ) as holder,
         (select p.name from public.stock_unit su join public.products p on p.id = su.product_id
           where su.serial = n.stock_serial) as device,
         (select su.order_ref from public.stock_unit su where su.serial = n.stock_serial) as device_order
    from public.number_resource n;

/* 20260807230000. */
create or replace view public.customer_network_status
with (security_invoker = on) as
  select cp.user_id, cp.name, cp.customer_id, cp.market,
         il.subject,
         (il.subject is not null) as on_network,
         t.customer_since as network_since,
         case when t.customer_since is null then null
              else (current_date - t.customer_since) end as days_on_network,
         t.kyc_level, t.kyc_id_kind,
         (select count(*) from public.number_resource n
           where n.user_id = cp.user_id and n.purpose = 'retail'
             and n.state in ('assigned','suspended')) as personal_lines
    from public.consumer_profile_protected cp
    left join public.identity_links il on il.user_id = cp.user_id
    left join public.telco_identities t on t.subject = il.subject
   where cp.user_id is not null;

/* 20260810240000. */
create or replace view public.renewal_watch
with (security_invoker = on) as
  select s.ref,
         s.product_id,
         s.product_name,
         p.partner_id                       as vendor_id,
         coalesce(pt.name, s.seller)        as vendor,
         s.cycle,
         s.price,
         s.currency,
         s.user_id,
         cp.name                            as customer,
         s.next_renewal                     as due,
         (current_date - s.next_renewal)    as days_late,
         case
           when current_date - s.next_renewal >= 30 then 'escalate'
           when current_date - s.next_renewal >= 7  then 'chase'
           else 'watch'
         end                                as band
    from public.subscriptions s
    join public.products p on p.id = s.product_id
    left join public.partners pt on pt.id = p.partner_id
    left join public.consumer_profile_protected cp on cp.user_id = s.user_id
    left join public.subscription_charge c
           on c.subscription_id = s.id and c.period_start = s.next_renewal
   where s.status = 'active'
     and s.auto_renew
     and s.next_renewal is not null
     and s.next_renewal <= current_date
     and p.partner_id is not null
     and c.id is null
     and (s.ends_at is null or s.ends_at > s.next_renewal);

/* `my_personal_data` is the caller's own row (`where cp.user_id = auth.uid()`)
   and keeps `dob` a date, so it reads as its owner rather than through the
   protected view, whose dob is text. Nobody else's row can come back. */
alter view public.my_personal_data set (security_invoker = off, security_barrier = true);

/* A trigger that names the shopper in its refusal read consumer_profile.name
   with the caller's grants. */
alter function public.guard_personal_line() security definer;
alter function public.guard_personal_line() set search_path = public;

/* ===================================================== 8. unmasking === */

create or replace function public.pii_audit(p_action text, p_object text, p_before text, p_after text, p_severity text)
returns void language plpgsql security definer set search_path = public as $$
<<au>>
begin
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-PII-' || replace(gen_random_uuid()::text, '-', ''), now(), public.risk_operator_name(),
     coalesce((select r.name from public.operator_roles r where r.id = public.current_operator_role_id()),
              'Marketplace operations'),
     p_action, p_object, 'Data protection', coalesce(p_severity, 'info'), p_before, p_after, 'success');
end $$;

revoke all on function public.pii_audit(text, text, text, text, text) from public, anon, authenticated;

/* Asking. pi: active at once for the requester. pii (a pii field, or a whole
   record, which includes pii): waits for a second operator. An open request
   for the same thing is returned rather than repeated. */
create or replace function public.request_pii_unmask(p_subject_kind text, p_subject_id text, p_scope text,
                                                     p_reason text, p_minutes integer,
                                                     p_table text default null, p_column text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rq>>
declare
  v_uid    uuid := auth.uid();
  v_class  text;
  v_table  text;
  v_column text;
  v_row    public.pii_unmask_grants;
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only an operator can ask to see masked personal data.';
  end if;
  if p_subject_kind is null or p_subject_kind not in ('shopper', 'business', 'seller', 'application', 'telco') then
    raise exception using errcode = '22023', message = 'Say whose data: shopper, business, seller, application or telco.';
  end if;
  if nullif(btrim(coalesce(p_subject_id, '')), '') is null then
    raise exception using errcode = '22023', message = 'Say which person or account.';
  end if;
  if p_scope is null or p_scope not in ('field', 'record') then
    raise exception using errcode = '22023', message = 'The scope is this field or this person''s record.';
  end if;
  if char_length(btrim(coalesce(p_reason, ''))) < 10 then
    raise exception using errcode = '22023', message = 'Give a reason of at least 10 characters.';
  end if;
  if p_minutes is null or p_minutes not in (15, 60, 1440) then
    raise exception using errcode = '22023', message = 'Ask for 15 minutes, an hour or a day.';
  end if;

  if p_scope = 'field' then
    v_table := p_table;
    v_column := p_column;
    select pc.class into v_class from public.pii_columns pc
     where pc.table_name = p_table and pc.column_name = p_column;
    if v_class is null then
      raise exception using errcode = '22023', message = format('%s.%s is not tagged as personal data.', p_table, p_column);
    end if;
  else
    v_class := 'pii';
  end if;

  select * into v_row from public.pii_unmask_grants g
   where g.requested_by = v_uid and g.subject_kind = p_subject_kind and g.subject_id = p_subject_id
     and g.scope = p_scope
     and g.table_name is not distinct from v_table and g.column_name is not distinct from v_column
     and (g.status = 'pending' or (g.status = 'active' and g.expires_at > now()))
   order by g.requested_at desc
   limit 1;
  if found then
    return jsonb_build_object('id', v_row.id, 'status', v_row.status, 'class', v_row.class,
                              'expires_at', v_row.expires_at, 'existing', true);
  end if;

  if v_class = 'pi' then
    insert into public.pii_unmask_grants
      (requested_by, requested_by_name, subject_kind, subject_id, scope, table_name, column_name, class,
       reason, minutes, status, starts_at, expires_at)
    values
      (v_uid, public.risk_operator_name(), p_subject_kind, btrim(p_subject_id), p_scope, v_table, v_column, v_class,
       btrim(p_reason), p_minutes, 'active', now(), now() + make_interval(mins => p_minutes))
    returning * into v_row;
  else
    insert into public.pii_unmask_grants
      (requested_by, requested_by_name, subject_kind, subject_id, scope, table_name, column_name, class,
       reason, minutes, status)
    values
      (v_uid, public.risk_operator_name(), p_subject_kind, btrim(p_subject_id), p_scope, v_table, v_column, v_class,
       btrim(p_reason), p_minutes, 'pending')
    returning * into v_row;
  end if;

  perform public.pii_audit('Unmask requested', 'pii_unmask_grants:' || v_row.id, null,
    format('%s %s, %s%s, %s minutes, %s: %s', v_row.subject_kind, v_row.subject_id, v_row.scope,
           coalesce(' ' || v_row.table_name || '.' || v_row.column_name, ''), v_row.minutes, v_row.status, v_row.reason),
    'info');

  return jsonb_build_object('id', v_row.id, 'status', v_row.status, 'class', v_row.class,
                            'expires_at', v_row.expires_at, 'existing', false);
end $$;

/* The second operator. Holds pii.view_pii, and is not the requester. */
create or replace function public.approve_pii_unmask(p_grant uuid, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ap>>
declare
  v_uid uuid := auth.uid();
  v_row public.pii_unmask_grants;
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only an operator can approve an unmask request.';
  end if;
  if not public.operator_can('pii.view_pii') then
    raise exception using errcode = '42501', message = 'Approving needs a role that sees sensitive personal data (pii.view_pii).';
  end if;
  select * into v_row from public.pii_unmask_grants g where g.id = p_grant for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'There is no such unmask request.';
  end if;
  if v_row.status <> 'pending' then
    raise exception using errcode = '22023', message = format('This request is %s, not waiting for approval.', v_row.status);
  end if;
  if v_row.requested_by = v_uid then
    raise exception using errcode = '42501', message = 'A second operator has to approve your own request.';
  end if;

  update public.pii_unmask_grants g
     set status = 'active', decided_by = v_uid, decided_by_name = public.risk_operator_name(),
         decided_at = now(), decision_note = nullif(btrim(coalesce(p_note, '')), ''),
         starts_at = now(), expires_at = now() + make_interval(mins => g.minutes)
   where g.id = p_grant
  returning * into v_row;

  perform public.pii_audit('Unmask approved', 'pii_unmask_grants:' || v_row.id, 'pending',
    format('active until %s for %s', to_char(v_row.expires_at, 'YYYY-MM-DD HH24:MI TZ'), v_row.requested_by_name),
    'warning');
  return jsonb_build_object('id', v_row.id, 'status', v_row.status, 'expires_at', v_row.expires_at);
end $$;

create or replace function public.refuse_pii_unmask(p_grant uuid, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rf>>
declare
  v_uid uuid := auth.uid();
  v_row public.pii_unmask_grants;
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only an operator can refuse an unmask request.';
  end if;
  if not public.operator_can('pii.view_pii') then
    raise exception using errcode = '42501', message = 'Refusing needs a role that sees sensitive personal data (pii.view_pii).';
  end if;
  select * into v_row from public.pii_unmask_grants g where g.id = p_grant for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'There is no such unmask request.';
  end if;
  if v_row.status <> 'pending' then
    raise exception using errcode = '22023', message = format('This request is %s, not waiting for approval.', v_row.status);
  end if;

  update public.pii_unmask_grants g
     set status = 'refused', decided_by = v_uid, decided_by_name = public.risk_operator_name(),
         decided_at = now(), decision_note = nullif(btrim(coalesce(p_note, '')), '')
   where g.id = p_grant
  returning * into v_row;

  perform public.pii_audit('Unmask refused', 'pii_unmask_grants:' || v_row.id, 'pending',
    coalesce('refused: ' || v_row.decision_note, 'refused'), 'info');
  return jsonb_build_object('id', v_row.id, 'status', v_row.status);
end $$;

/* Ending a grant early: the requester, or anybody holding pii.view_pii. */
create or replace function public.revoke_pii_unmask(p_grant uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rk>>
declare
  v_uid uuid := auth.uid();
  v_row public.pii_unmask_grants;
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only an operator can revoke an unmask grant.';
  end if;
  select * into v_row from public.pii_unmask_grants g where g.id = p_grant for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'There is no such unmask grant.';
  end if;
  if v_row.requested_by <> v_uid and not public.operator_can('pii.view_pii') then
    raise exception using errcode = '42501', message = 'Only the requester, or an operator who sees sensitive personal data, can revoke this.';
  end if;
  if v_row.status not in ('pending', 'active') then
    raise exception using errcode = '22023', message = format('This grant is already %s.', v_row.status);
  end if;

  update public.pii_unmask_grants g
     set status = 'revoked', revoked_by_name = public.risk_operator_name(), revoked_at = now()
   where g.id = p_grant
  returning * into v_row;

  perform public.pii_audit('Unmask revoked', 'pii_unmask_grants:' || v_row.id, 'active', 'revoked', 'info');
  return jsonb_build_object('id', v_row.id, 'status', v_row.status);
end $$;

/* Opening an active pii grant: logs the reads it covers, so a following GET
   (which cannot write) shows the values. Returns how many were logged. */
create or replace function public.open_pii_grant(p_grant uuid)
returns integer language plpgsql security definer set search_path = public as $$
<<og>>
declare
  v_uid  uuid := auth.uid();
  v_row  public.pii_unmask_grants;
  v_n    integer := 0;
begin
  if v_uid is null or coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only an operator can open an unmask grant.';
  end if;
  select * into v_row from public.pii_unmask_grants g where g.id = p_grant;
  if not found or v_row.requested_by <> v_uid then
    raise exception using errcode = '42501', message = 'This grant is not yours.';
  end if;
  if v_row.status <> 'active' or v_row.expires_at <= now() then
    raise exception using errcode = '22023', message = 'This grant is not active.';
  end if;
  if v_row.class <> 'pii' then
    return 0;
  end if;

  insert into public.pii_access_log (viewer, viewer_name, subject_kind, subject_id, table_name, column_name, grant_id)
  select v_uid, public.risk_operator_name(), v_row.subject_kind, v_row.subject_id, pc.table_name, pc.column_name, v_row.id
    from public.pii_columns pc
    join public.pii_tables pt on pt.table_name = pc.table_name
   where pc.class = 'pii'
     and v_row.subject_kind = any (pt.subject_kinds)
     and (v_row.scope = 'record' or (pc.table_name = v_row.table_name and pc.column_name = v_row.column_name))
  on conflict do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

/* ============================================ 9. editing the catalogue === */

/* Tag a column, or change a tag's class, kind, rule or note. A new tag must be
   on a text or jsonb column, so the protected view keeps its shape; anything
   else is tagged in a migration. */
create or replace function public.tag_pii_column(p_table text, p_column text, p_class text, p_kind text,
                                                 p_rule text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<tg>>
declare
  v_t      public.pii_tables;
  v_typ    text;
  v_before public.pii_columns;
  v_after  public.pii_columns;
begin
  if coalesce(public.current_persona(), '') <> 'operator' or not public.operator_can('pii.view_pii') then
    raise exception using errcode = '42501', message = 'Tagging personal data needs a role that sees sensitive personal data (pii.view_pii).';
  end if;
  select * into v_t from public.pii_tables pt where pt.table_name = p_table;
  if not found then
    raise exception using errcode = '22023', message = format('%s is not a table the data protection catalogue covers.', p_table);
  end if;
  if p_column = v_t.pk_column then
    raise exception using errcode = '22023', message = 'The key column identifies the row and cannot be masked.';
  end if;
  if p_class not in ('pi', 'pii')
     or p_kind not in ('name', 'email', 'phone', 'address', 'gov_id', 'bank', 'document', 'free_text')
     or p_rule not in ('partial_email', 'partial_phone', 'initials', 'city_only', 'last4', 'redact', 'hash') then
    raise exception using errcode = '22023', message = 'Class, kind or rule is not one the catalogue knows.';
  end if;
  select format_type(a.atttypid, a.atttypmod) into v_typ
    from pg_attribute a
   where a.attrelid = to_regclass('public.' || quote_ident(p_table)) and a.attname = p_column
     and a.attnum > 0 and not a.attisdropped;
  if v_typ is null then
    raise exception using errcode = '22023', message = format('%s has no column %s.', p_table, p_column);
  end if;

  select * into v_before from public.pii_columns pc where pc.table_name = p_table and pc.column_name = p_column;
  if v_before.table_name is null and v_typ not in ('text', 'jsonb') then
    raise exception using errcode = '22023', message = format('%s.%s is %s; only text and jsonb columns are tagged from the screen.', p_table, p_column, v_typ);
  end if;

  insert into public.pii_columns (table_name, column_name, class, kind, rule, note, tagged_by, tagged_at)
  values (p_table, p_column, p_class, p_kind, p_rule, nullif(btrim(coalesce(p_note, '')), ''),
          public.risk_operator_name(), now())
  on conflict (table_name, column_name) do update
     set class = excluded.class, kind = excluded.kind, rule = excluded.rule, note = excluded.note,
         tagged_by = excluded.tagged_by, tagged_at = excluded.tagged_at
  returning * into v_after;

  perform public.pii_build_view(p_table);
  perform public.pii_audit(case when v_before.table_name is null then 'Column tagged' else 'Tag changed' end,
    'pii_columns:' || p_table || '.' || p_column,
    case when v_before.table_name is null then null
         else format('%s %s %s', v_before.class, v_before.kind, v_before.rule) end,
    format('%s %s %s', v_after.class, v_after.kind, v_after.rule), 'warning');
  return to_jsonb(v_after);
end $$;

create or replace function public.untag_pii_column(p_table text, p_column text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ut>>
declare
  v_before public.pii_columns;
  v_typ    text;
begin
  if coalesce(public.current_persona(), '') <> 'operator' or not public.operator_can('pii.view_pii') then
    raise exception using errcode = '42501', message = 'Untagging personal data needs a role that sees sensitive personal data (pii.view_pii).';
  end if;
  select * into v_before from public.pii_columns pc where pc.table_name = p_table and pc.column_name = p_column;
  if not found then
    raise exception using errcode = 'P0002', message = format('%s.%s is not tagged.', p_table, p_column);
  end if;
  if char_length(btrim(coalesce(p_note, ''))) < 10 then
    raise exception using errcode = '22023', message = 'Say why this is no longer personal data (at least 10 characters).';
  end if;
  select format_type(a.atttypid, a.atttypmod) into v_typ
    from pg_attribute a
   where a.attrelid = to_regclass('public.' || quote_ident(p_table)) and a.attname = p_column
     and a.attnum > 0 and not a.attisdropped;
  if v_typ is not null and v_typ not in ('text', 'jsonb') then
    raise exception using errcode = '22023', message = format('%s.%s is %s; untag it in a migration.', p_table, p_column, v_typ);
  end if;

  delete from public.pii_columns pc where pc.table_name = p_table and pc.column_name = p_column;
  perform public.pii_build_view(p_table);
  perform public.pii_audit('Column untagged', 'pii_columns:' || p_table || '.' || p_column,
    format('%s %s %s', v_before.class, v_before.kind, v_before.rule), btrim(p_note), 'warning');
  return jsonb_build_object('table_name', p_table, 'column_name', p_column, 'untagged', true);
end $$;

revoke all on function public.request_pii_unmask(text, text, text, text, integer, text, text) from public, anon;
revoke all on function public.approve_pii_unmask(uuid, text) from public, anon;
revoke all on function public.refuse_pii_unmask(uuid, text) from public, anon;
revoke all on function public.revoke_pii_unmask(uuid) from public, anon;
revoke all on function public.open_pii_grant(uuid) from public, anon;
revoke all on function public.tag_pii_column(text, text, text, text, text, text) from public, anon;
revoke all on function public.untag_pii_column(text, text, text) from public, anon;
grant execute on function public.request_pii_unmask(text, text, text, text, integer, text, text) to authenticated;
grant execute on function public.approve_pii_unmask(uuid, text) to authenticated;
grant execute on function public.refuse_pii_unmask(uuid, text) to authenticated;
grant execute on function public.revoke_pii_unmask(uuid) to authenticated;
grant execute on function public.open_pii_grant(uuid) to authenticated;
grant execute on function public.tag_pii_column(text, text, text, text, text, text) to authenticated;
grant execute on function public.untag_pii_column(text, text, text) to authenticated;

notify pgrst, 'reload schema';

commit;
