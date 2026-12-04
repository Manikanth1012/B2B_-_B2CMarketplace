/*
 * Spec 21: onboarding steps and documents by region, managed by the operator.
 *
 * docs/superpowers/specs/2026-12-01-onboarding-requirements-by-region-design.md
 *
 *   1. Requirement sets per audience (seller, business, shopper) and market
 *      (a market code or 'default'), versioned: `onboarding_requirement_sets`,
 *      `onboarding_requirement_versions` (draft, published, retired; one
 *      published and at most one draft per set), `onboarding_requirement_steps`
 *      (a seller's tasks inside the step, as jsonb) and
 *      `onboarding_requirement_documents` (with a regulatory reference, a
 *      plain-words condition, validity in months, file types and size, and
 *      whether it is sensitive). A market with no published set of its own
 *      uses 'default': `resolve_requirement_version(audience, market)`.
 *
 *   2. Guards. Only the operator writes (row level security, and a guard that
 *      names the refusal); a published or retired version, and its steps and
 *      documents, never change; a version is published only by
 *      `publish_requirement_version` and retired only by
 *      `retire_requirement_version`. Every write is in `operator_audit_log`.
 *
 *   3. Publishing a version that adds or changes a required document can
 *      apply it to everyone already approved in the set's market (or every
 *      market still on default): one "Document needed" row each in the new
 *      `onboarding_followups` (no existing table fits: `onboarding_tasks`
 *      belongs to a gate on an onboarding seller and has a text due, and
 *      `enterprise_onboarding` steps are counted as gates). The night's
 *      `documents` job marks a missed deadline overdue (it flags; it never
 *      suspends) and raises a follow-up for a seller's onboarding document
 *      older than its version's validity.
 *
 *   4. Stamping. `applications`, `partners`, `enterprise_accounts` and
 *      `consumer_profile` carry `requirement_version_id`, set on insert from
 *      the published version of their market's set. Rows already there stay
 *      null, which means version 1 of default (`effective_requirement_version`).
 *      `accept_application` carries the application's version to the partner
 *      or account it makes, so an in-progress application keeps its version.
 *
 *   5. Readers moved onto the stamped version, with version 1 equal to today's
 *      ladders so nothing changes on the day: `open_partner_journey` (latest
 *      20260803010000), `submit_application` and `record_application_document`
 *      (latest 20260803040000), `accept_application` (latest 20260810210000),
 *      `lapse_expired_documents` (latest 20261112700000). The foreign key from
 *      `application_documents.kind_id` to `application_document_kinds` goes:
 *      a document key now belongs to the application's version.
 *
 *   6. Seed: version 1 of default for each audience, published, from
 *      `onboarding_gate_ladder` + `onboarding_task_ladder` +
 *      `application_document_kinds` (seller) and `business_onboarding_ladder`
 *      + `application_document_kinds` (business). Shoppers: registration asks
 *      for no document today, so version 1 has one step and no documents. No
 *      market set is created. The old ladder tables stay as they are and are
 *      made read-only.
 *
 *   7. Templates for IN, AE and KE (`onboarding_requirement_templates`):
 *      suggestions the screen can start a draft from, never published by
 *      themselves; every regulatory reference says it is to be confirmed by
 *      the operator.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ====================================================== 1. the tables -- */

create table if not exists public.onboarding_requirement_sets (
  id         uuid primary key default gen_random_uuid(),
  audience   text not null check (audience in ('seller', 'business', 'shopper')),
  /* A market code, or 'default' for every market without a published set. */
  market     text not null,
  created_at timestamptz not null default now(),
  created_by text,
  constraint requirement_set_per_audience_market unique (audience, market)
);

comment on table public.onboarding_requirement_sets is
  'What an applicant is asked, per audience (seller, business, shopper) and market (or ''default''). A market without a published set of its own uses default. Written by the operator only; every change is in operator_audit_log.';

create table if not exists public.onboarding_requirement_versions (
  id             uuid primary key default gen_random_uuid(),
  set_id         uuid not null references public.onboarding_requirement_sets(id),
  version        integer not null check (version >= 1),
  state          text not null default 'draft' check (state in ('draft', 'published', 'retired')),
  effective_from date,
  /* What the draft was copied from: a version, and the template if any. */
  based_on       uuid references public.onboarding_requirement_versions(id),
  template_id    text,
  note           text,
  created_at     timestamptz not null default now(),
  created_by     text,
  published_at   timestamptz,
  published_by   text,
  retired_at     timestamptz,
  retired_by     text,
  constraint requirement_version_number_per_set unique (set_id, version),
  constraint requirement_version_publish_stamped
    check (state = 'draft' or (published_at is not null and published_by is not null)),
  constraint requirement_version_retire_stamped
    check (state <> 'retired' or retired_at is not null)
);

create unique index if not exists onboarding_requirement_one_published
  on public.onboarding_requirement_versions (set_id) where state = 'published';
create unique index if not exists onboarding_requirement_one_draft
  on public.onboarding_requirement_versions (set_id) where state = 'draft';

comment on table public.onboarding_requirement_versions is
  'Numbered versions of a requirement set. Exactly one is published per set; a published or retired version never changes (a change is a new version). Published only by publish_requirement_version.';

/* A seller's tasks, as jsonb on the step: [{key, title, detail, owner
   ('Partner' or 'Marketplace'), days}], in order. They are only ever read and
   written whole with their step (one drawer), nothing points at them, and the
   gate's onboarding_tasks copy their text. A child table would need its own
   guard, audit, copy and key check for no gain; the shape is checked here. */
create or replace function public.requirement_tasks_valid(p_tasks jsonb)
returns boolean language sql immutable set search_path = public as $$
  /* The type first, in a CASE, so a non-array fails the check rather than
     erroring in jsonb_array_elements. */
  select case when p_tasks is null or jsonb_typeof(p_tasks) <> 'array' then false else (
     not exists (
       select 1 from jsonb_array_elements(p_tasks) t
        where jsonb_typeof(t) <> 'object'
           or coalesce(btrim(t ->> 'key'), '') !~ '^[a-z0-9][a-z0-9_-]*$'
           or coalesce(btrim(t ->> 'title'), '') = ''
           or coalesce(t ->> 'owner', '') not in ('Partner', 'Marketplace')
           or coalesce(t ->> 'days', '') !~ '^[0-9]+$')
     and (select count(*) from jsonb_array_elements(p_tasks))
       = (select count(distinct t ->> 'key') from jsonb_array_elements(p_tasks) t)
  ) end
$$;

create table if not exists public.onboarding_requirement_steps (
  id           uuid primary key default gen_random_uuid(),
  version_id   uuid not null references public.onboarding_requirement_versions(id) on delete cascade,
  key          text not null check (key ~ '^[a-z0-9][a-z0-9_-]*$'),
  name         text not null check (btrim(name) <> ''),
  purpose      text,
  /* Who has to act: the applicant, or the marketplace alone. */
  owner        text not null default 'applicant' check (owner in ('applicant', 'marketplace')),
  /* The desk team that decides it (a seller gate's owner today, e.g. "Risk and compliance"). */
  decided_by   text,
  /* False for a diary entry (the business's annual credit review), which is
     not a gate and is not counted as one. */
  is_gate      boolean not null default true,
  target_days  integer not null default 0 check (target_days >= 0),
  dual_control boolean not null default false,
  waivable     boolean not null default false,
  sort_order   integer not null default 0,
  tasks        jsonb not null default '[]'::jsonb,
  constraint requirement_step_key_per_version unique (version_id, key),
  constraint requirement_step_tasks_shape check (public.requirement_tasks_valid(tasks))
);

create table if not exists public.onboarding_requirement_documents (
  id                   uuid primary key default gen_random_uuid(),
  step_id              uuid not null references public.onboarding_requirement_steps(id) on delete cascade,
  /* Set from the step by the guard, so a key is unique across the version:
     an application keeps one file per key. */
  version_id           uuid not null references public.onboarding_requirement_versions(id) on delete cascade,
  key                  text not null check (key ~ '^[a-z0-9][a-z0-9_-]*$'),
  label                text not null check (btrim(label) <> ''),
  applicant_note       text,
  regulatory_reference text,
  /* Required, unless a condition is given: then the desk decides whether it
     applies, and the form never refuses to submit over it. */
  required             boolean not null default true,
  condition            text,
  validity_months      integer check (validity_months is null or validity_months >= 1),
  /* What the evidence bucket (20260801880000) stores: a type or size it
     refuses would be a document nobody can upload. */
  accepted_types       text[] not null default array['pdf', 'jpg', 'png'],
  max_mb               numeric not null default 15,
  sensitive            boolean not null default false,
  /* Shoppers: what holding it unlocks, e.g. "eSIM activation". */
  unlocks              text,
  sort_order           integer not null default 0,
  constraint requirement_document_key_per_version unique (version_id, key),
  constraint requirement_document_types_given check (cardinality(accepted_types) >= 1),
  constraint requirement_document_types_storable
    check (accepted_types <@ array['pdf', 'png', 'jpg', 'jpeg', 'txt', 'csv', 'xlsx']::text[]),
  constraint requirement_document_size_storable check (max_mb > 0 and max_mb <= 20)
);

create index if not exists onboarding_requirement_documents_step_idx
  on public.onboarding_requirement_documents (step_id);

create table if not exists public.onboarding_followups (
  id             uuid primary key default gen_random_uuid(),
  audience       text not null check (audience in ('seller', 'business')),
  partner_id     text references public.partners(id) on delete cascade,
  account_id     text references public.enterprise_accounts(id) on delete cascade,
  market         text,
  version_id     uuid not null references public.onboarding_requirement_versions(id),
  document_key   text not null,
  document_label text not null,
  /* 'Document needed' (a newly published requirement) or 'Expired' (past its validity). */
  reason         text not null default 'Document needed',
  due_on         date not null,
  state          text not null default 'open' check (state in ('open', 'done', 'overdue')),
  note           text,
  created_at     timestamptz not null default now(),
  created_by     text,
  done_at        timestamptz,
  done_by        text,
  constraint onboarding_followup_one_party check ((partner_id is null) <> (account_id is null)),
  constraint onboarding_followup_party_is_audience check ((audience = 'seller') = (partner_id is not null)),
  constraint onboarding_followup_done_stamped check (state <> 'done' or done_at is not null)
);

/* One open ask per account and document. */
create unique index if not exists onboarding_followup_one_open
  on public.onboarding_followups (coalesce(partner_id, ''), coalesce(account_id, ''), document_key)
  where state <> 'done';

comment on table public.onboarding_followups is
  'A document an approved seller or business has been asked for after approval (a new required document, or one past its validity), with a deadline. Overdue flags the account; it never suspends it. Written by the operator and the night.';

create table if not exists public.onboarding_requirement_templates (
  id         text primary key,
  audience   text not null check (audience in ('seller', 'business', 'shopper')),
  market     text not null references public.markets(code),
  name       text not null,
  note       text not null,
  /* {"remove": [document keys], "add": [{step, key, label, applicant_note,
     regulatory_reference, required, condition, validity_months, sensitive,
     unlocks}]}, applied to a copy of default's published version. */
  content    jsonb not null,
  created_at timestamptz not null default now()
);

comment on table public.onboarding_requirement_templates is
  'Starting points for a market''s first draft. Never a set or a version, never published by themselves; every regulatory reference is to be confirmed by the operator against current regulation.';

/* ================================================= 2. who is writing -- */

create or replace function public.requirement_actor()
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select ou.name from public.operator_users ou
       join auth.users au on lower(au.email) = lower(ou.email)
      where au.id = auth.uid() limit 1),
    (select au.email::text from auth.users au where au.id = auth.uid()),
    'Database session')
$$;

/* Executable by the API roles because the guards below run as the caller. */
revoke all on function public.requirement_actor() from public;
grant execute on function public.requirement_actor() to anon, authenticated;

/* A client (the API's roles) writes only as the operator. Row level security
   says so too; this says it in words, and covers a policy someone loosens. */
create or replace function public.requirement_client_check()
returns void language plpgsql stable set search_path = public as $$
<<rc>>
begin
  if current_user::text in ('anon', 'authenticated')
     and public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace changes onboarding requirements.';
  end if;
end $$;

revoke all on function public.requirement_client_check() from public;
grant execute on function public.requirement_client_check() to anon, authenticated;

/* ========================================================= 3. guards -- */

/* The guards run as the caller (not security definer), so the client check
   above sees who is really writing. The publishing functions set
   `aventa.requirement_publish` around the one update that changes a state. */

create or replace function public.guard_requirement_set() returns trigger
language plpgsql set search_path = public as $$
<<gs>>
begin
  perform public.requirement_client_check();
  if tg_op = 'DELETE' then
    if old.market = 'default' then
      raise exception 'The default % requirements cannot be removed: every market without its own uses them.', old.audience;
    end if;
    if exists (select 1 from public.onboarding_requirement_versions v
                where v.set_id = old.id and v.state <> 'draft') then
      raise exception 'The % requirements for % have been published, so they are kept. Retire the version instead.', old.audience, old.market;
    end if;
    return old;
  end if;
  if tg_op = 'UPDATE' and (new.audience is distinct from old.audience or new.market is distinct from old.market) then
    raise exception 'A requirement set belongs to one audience and one market.';
  end if;
  if new.market is null or (new.market <> 'default'
                            and not exists (select 1 from public.markets m where m.code = new.market)) then
    raise exception 'Requirements are set for a market or as the default, and % is neither.', coalesce(new.market, 'nothing');
  end if;
  if tg_op = 'INSERT' then
    new.created_at := now();
    new.created_by := coalesce(new.created_by, public.requirement_actor());
  end if;
  return new;
end $$;

drop trigger if exists onboarding_requirement_sets_guard on public.onboarding_requirement_sets;
create trigger onboarding_requirement_sets_guard
  before insert or update or delete on public.onboarding_requirement_sets
  for each row execute function public.guard_requirement_set();

create or replace function public.guard_requirement_version() returns trigger
language plpgsql set search_path = public as $$
<<gv>>
declare
  v_publishing boolean := coalesce(current_setting('aventa.requirement_publish', true), '') = 'on';
begin
  perform public.requirement_client_check();

  if tg_op = 'DELETE' then
    if old.state <> 'draft' then
      raise exception 'Version % is %, and a version that has been published is kept. Retire it instead.', old.version, old.state;
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    if new.state <> 'draft' then
      raise exception 'A version starts as a draft and is published with publish_requirement_version.';
    end if;
    if new.version is null then
      new.version := coalesce((select max(v.version) from public.onboarding_requirement_versions v
                                where v.set_id = new.set_id), 0) + 1;
    end if;
    new.created_at := now();
    new.created_by := coalesce(new.created_by, public.requirement_actor());
    new.published_at := null; new.published_by := null;
    new.retired_at := null;   new.retired_by := null;
    return new;
  end if;

  /* UPDATE */
  if new.set_id is distinct from old.set_id or new.version is distinct from old.version
     or new.created_at is distinct from old.created_at or new.created_by is distinct from old.created_by then
    raise exception 'A version keeps its set, its number and who made it.';
  end if;

  if old.state in ('published', 'retired') then
    /* Only published to retired, by retiring or by publishing its successor,
       and nothing else about it. */
    if not (v_publishing and old.state = 'published' and new.state = 'retired')
       or (new.effective_from, new.based_on, new.template_id, new.note, new.published_at, new.published_by)
          is distinct from
          (old.effective_from, old.based_on, old.template_id, old.note, old.published_at, old.published_by) then
      raise exception 'Version % is % and cannot be changed. Make a new version from it.', old.version, old.state;
    end if;
    return new;
  end if;

  /* A draft. */
  if new.state <> 'draft' then
    if not (v_publishing and new.state = 'published') then
      raise exception 'A draft is published with publish_requirement_version, which retires the version before it and records who and when.';
    end if;
  else
    new.published_at := null; new.published_by := null;
    new.retired_at := null;   new.retired_by := null;
  end if;
  return new;
end $$;

drop trigger if exists onboarding_requirement_versions_guard on public.onboarding_requirement_versions;
create trigger onboarding_requirement_versions_guard
  before insert or update or delete on public.onboarding_requirement_versions
  for each row execute function public.guard_requirement_version();

/* The state of a version, read past row level security so the guard of a
   step or document can always see it. */
create or replace function public.requirement_version_state(p_version uuid)
returns text language sql stable security definer set search_path = public as $$
  select v.state from public.onboarding_requirement_versions v where v.id = p_version
$$;

revoke all on function public.requirement_version_state(uuid) from public;
grant execute on function public.requirement_version_state(uuid) to anon, authenticated;

create or replace function public.guard_requirement_step() returns trigger
language plpgsql set search_path = public as $$
<<gst>>
declare v_state text;
begin
  perform public.requirement_client_check();
  if tg_op in ('UPDATE', 'DELETE') then
    /* Null when the version itself is being removed (a discarded draft). */
    v_state := public.requirement_version_state(old.version_id);
    if v_state is not null and v_state <> 'draft' then
      raise exception 'Step % belongs to a % version and cannot be changed. Make a new version.', old.key, v_state;
    end if;
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  v_state := public.requirement_version_state(new.version_id);
  if v_state is distinct from 'draft' then
    raise exception 'Steps are added and changed on a draft, and this version is %.', coalesce(v_state, 'missing');
  end if;
  new.key := btrim(new.key);
  new.name := btrim(new.name);
  return new;
end $$;

drop trigger if exists onboarding_requirement_steps_guard on public.onboarding_requirement_steps;
create trigger onboarding_requirement_steps_guard
  before insert or update or delete on public.onboarding_requirement_steps
  for each row execute function public.guard_requirement_step();

create or replace function public.guard_requirement_document() returns trigger
language plpgsql set search_path = public as $$
<<gd>>
declare v_state text; v_version uuid;
begin
  perform public.requirement_client_check();
  if tg_op in ('UPDATE', 'DELETE') then
    v_state := public.requirement_version_state(old.version_id);
    if v_state is not null and v_state <> 'draft' then
      raise exception 'Document % belongs to a % version and cannot be changed. Make a new version.', old.key, v_state;
    end if;
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  select s.version_id into v_version from public.onboarding_requirement_steps s where s.id = new.step_id;
  if v_version is null then
    raise exception 'A document is filed under a step, and that step does not exist.';
  end if;
  if tg_op = 'UPDATE' and v_version is distinct from old.version_id then
    raise exception 'Document % moves between steps of its own version only.', old.key;
  end if;
  new.version_id := v_version;
  v_state := public.requirement_version_state(v_version);
  if v_state is distinct from 'draft' then
    raise exception 'Documents are added and changed on a draft, and this version is %.', coalesce(v_state, 'missing');
  end if;
  new.key := btrim(new.key);
  new.label := btrim(new.label);
  new.condition := nullif(btrim(coalesce(new.condition, '')), '');
  new.accepted_types := array(select distinct lower(btrim(t)) from unnest(new.accepted_types) t where btrim(t) <> '');
  return new;
end $$;

drop trigger if exists onboarding_requirement_documents_guard on public.onboarding_requirement_documents;
create trigger onboarding_requirement_documents_guard
  before insert or update or delete on public.onboarding_requirement_documents
  for each row execute function public.guard_requirement_document();

create or replace function public.guard_onboarding_followup() returns trigger
language plpgsql set search_path = public as $$
<<gf>>
begin
  if current_user::text in ('anon', 'authenticated')
     and public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace changes a follow-up.';
  end if;
  if tg_op = 'DELETE' then
    /* Refused through the API only. A partner or account removed by the
       operator (or a session with nobody signed in) takes its follow-ups
       with it: the cascade runs as the table owner, one trigger level down. */
    if current_user::text in ('anon', 'authenticated') and pg_trigger_depth() <= 1 then
      raise exception 'A follow-up is closed (done), never removed.';
    end if;
    return old;
  end if;
  if tg_op = 'INSERT' then
    new.created_at := now();
    new.created_by := coalesce(new.created_by, public.requirement_actor());
  elsif (new.audience, new.partner_id, new.account_id, new.version_id, new.document_key)
        is distinct from (old.audience, old.partner_id, old.account_id, old.version_id, old.document_key) then
    raise exception 'A follow-up keeps who it is for and what it asks for.';
  end if;
  if new.state = 'done' and (tg_op = 'INSERT' or old.state <> 'done') then
    new.done_at := now();
    new.done_by := public.requirement_actor();
  elsif new.state <> 'done' then
    new.done_at := null;
    new.done_by := null;
  end if;
  return new;
end $$;

drop trigger if exists onboarding_followups_guard on public.onboarding_followups;
create trigger onboarding_followups_guard
  before insert or update or delete on public.onboarding_followups
  for each row execute function public.guard_onboarding_followup();

/* Every change, in the operator's audit log. The migration's own seed
   (`aventa.seeding`) is not a change anybody made; publishing and retiring
   write their own, clearer line, so the version row's state change is not
   logged twice. */
create or replace function public.audit_onboarding_requirements() returns trigger
language plpgsql security definer set search_path = public as $$
<<ar>>
declare
  v_before text;
  v_after  text;
  v_object text;
  v_what   text;
begin
  if coalesce(current_setting('aventa.seeding', true), '') = 'on'
     or coalesce(current_setting('aventa.requirement_publish', true), '') = 'on'
     or coalesce(current_setting('aventa.requirement_quiet', true), '') = 'on' then
    return null;
  end if;
  if tg_op <> 'INSERT' then v_before := to_jsonb(old)::text; end if;
  if tg_op <> 'DELETE' then v_after := to_jsonb(new)::text; end if;
  if tg_op = 'UPDATE' and v_before = v_after then
    return null;
  end if;
  v_what := case tg_table_name
    when 'onboarding_requirement_sets'      then 'requirement set'
    when 'onboarding_requirement_versions'  then 'requirement version'
    when 'onboarding_requirement_steps'     then 'requirement step'
    when 'onboarding_requirement_documents' then 'requirement document'
    when 'onboarding_followups'             then 'onboarding follow-up'
    else tg_table_name end;
  if tg_op = 'DELETE' then
    v_object := tg_table_name || ':' || (to_jsonb(old) ->> 'id');
  else
    v_object := tg_table_name || ':' || (to_jsonb(new) ->> 'id');
  end if;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-ONB-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     'Marketplace operations',
     initcap(v_what) || case tg_op when 'INSERT' then ' added' when 'UPDATE' then ' changed' else ' removed' end,
     v_object, 'Onboarding', 'info', v_before, v_after, 'success');
  return null;
end $$;

revoke all on function public.audit_onboarding_requirements() from public, anon, authenticated;

drop trigger if exists onboarding_requirement_sets_audit on public.onboarding_requirement_sets;
create trigger onboarding_requirement_sets_audit after insert or update or delete on public.onboarding_requirement_sets
  for each row execute function public.audit_onboarding_requirements();
drop trigger if exists onboarding_requirement_versions_audit on public.onboarding_requirement_versions;
create trigger onboarding_requirement_versions_audit after insert or update or delete on public.onboarding_requirement_versions
  for each row execute function public.audit_onboarding_requirements();
drop trigger if exists onboarding_requirement_steps_audit on public.onboarding_requirement_steps;
create trigger onboarding_requirement_steps_audit after insert or update or delete on public.onboarding_requirement_steps
  for each row execute function public.audit_onboarding_requirements();
drop trigger if exists onboarding_requirement_documents_audit on public.onboarding_requirement_documents;
create trigger onboarding_requirement_documents_audit after insert or update or delete on public.onboarding_requirement_documents
  for each row execute function public.audit_onboarding_requirements();
drop trigger if exists onboarding_followups_audit on public.onboarding_followups;
create trigger onboarding_followups_audit after insert or update or delete on public.onboarding_followups
  for each row execute function public.audit_onboarding_requirements();
drop trigger if exists onboarding_requirement_templates_audit on public.onboarding_requirement_templates;
create trigger onboarding_requirement_templates_audit after insert or update or delete on public.onboarding_requirement_templates
  for each row execute function public.audit_onboarding_requirements();

/* =================================================== 4. who may read -- */

alter table public.onboarding_requirement_sets      enable row level security;
alter table public.onboarding_requirement_versions  enable row level security;
alter table public.onboarding_requirement_steps     enable row level security;
alter table public.onboarding_requirement_documents enable row level security;
alter table public.onboarding_followups             enable row level security;
alter table public.onboarding_requirement_templates enable row level security;

/* Published and retired versions are public, like the application form they
   describe; a draft is the operator's. */
drop policy if exists "read_requirement_sets"         on public.onboarding_requirement_sets;
drop policy if exists "operator_all_requirement_sets" on public.onboarding_requirement_sets;
create policy "read_requirement_sets" on public.onboarding_requirement_sets
  for select to anon, authenticated using (true);
create policy "operator_all_requirement_sets" on public.onboarding_requirement_sets
  for all to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');

drop policy if exists "read_requirement_versions"         on public.onboarding_requirement_versions;
drop policy if exists "operator_all_requirement_versions" on public.onboarding_requirement_versions;
create policy "read_requirement_versions" on public.onboarding_requirement_versions
  for select to anon, authenticated using (state <> 'draft' or public.current_persona() = 'operator');
create policy "operator_all_requirement_versions" on public.onboarding_requirement_versions
  for all to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');

drop policy if exists "read_requirement_steps"         on public.onboarding_requirement_steps;
drop policy if exists "operator_all_requirement_steps" on public.onboarding_requirement_steps;
create policy "read_requirement_steps" on public.onboarding_requirement_steps
  for select to anon, authenticated
  using (public.requirement_version_state(version_id) <> 'draft' or public.current_persona() = 'operator');
create policy "operator_all_requirement_steps" on public.onboarding_requirement_steps
  for all to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');

drop policy if exists "read_requirement_documents"         on public.onboarding_requirement_documents;
drop policy if exists "operator_all_requirement_documents" on public.onboarding_requirement_documents;
create policy "read_requirement_documents" on public.onboarding_requirement_documents
  for select to anon, authenticated
  using (public.requirement_version_state(version_id) <> 'draft' or public.current_persona() = 'operator');
create policy "operator_all_requirement_documents" on public.onboarding_requirement_documents
  for all to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');

/* A seller reads their own follow-ups; the operator all of them. */
drop policy if exists "operator_all_onboarding_followups" on public.onboarding_followups;
drop policy if exists "partner_read_onboarding_followups" on public.onboarding_followups;
create policy "operator_all_onboarding_followups" on public.onboarding_followups
  for all to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');
create policy "partner_read_onboarding_followups" on public.onboarding_followups
  for select to authenticated using (partner_id is not null and partner_id = public.current_partner_id());
/* A business account reads its own. */
drop policy if exists "account_read_onboarding_followups" on public.onboarding_followups;
create policy "account_read_onboarding_followups" on public.onboarding_followups
  for select to authenticated using (account_id is not null and account_id = public.current_account_id());

drop policy if exists "operator_all_requirement_templates" on public.onboarding_requirement_templates;
create policy "operator_all_requirement_templates" on public.onboarding_requirement_templates
  for all to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');

grant execute on function public.requirement_tasks_valid(jsonb) to anon, authenticated;

/* Table privileges, said explicitly rather than left to the platform's
   defaults (as 20261127400000 does). Row level security and the guards still
   decide which rows and which changes. */
revoke all on public.onboarding_requirement_sets, public.onboarding_requirement_versions,
              public.onboarding_requirement_steps, public.onboarding_requirement_documents from anon;
grant select on public.onboarding_requirement_sets, public.onboarding_requirement_versions,
                public.onboarding_requirement_steps, public.onboarding_requirement_documents to anon;
grant select, insert, update, delete on public.onboarding_requirement_sets, public.onboarding_requirement_versions,
                public.onboarding_requirement_steps, public.onboarding_requirement_documents to authenticated;
revoke all on public.onboarding_followups from anon;
revoke insert, delete, truncate, references, trigger on public.onboarding_followups from authenticated;
grant select, update on public.onboarding_followups to authenticated;
revoke all on public.onboarding_requirement_templates from anon;
grant all on public.onboarding_requirement_templates to authenticated;

/* The old ladders stay, as version 1's source, and are read-only from now on:
   their operator write policies go (reads stay open), so nobody edits a list
   nothing reads any more. */
drop policy if exists operator_all_gate_ladder      on public.onboarding_gate_ladder;
drop policy if exists operator_all_task_ladder      on public.onboarding_task_ladder;
drop policy if exists operator_all_document_kinds   on public.application_document_kinds;
drop policy if exists operator_all_business_ladder  on public.business_onboarding_ladder;

comment on table public.onboarding_gate_ladder is
  'Read-only since 20261201100000: the source of version 1 of the default seller requirements. Steps now live in onboarding_requirement_steps.';
comment on table public.onboarding_task_ladder is
  'Read-only since 20261201100000: the source of version 1 of the default seller requirements. Tasks now live on onboarding_requirement_steps.tasks.';
comment on table public.application_document_kinds is
  'Read-only since 20261201100000: the source of version 1 of the default seller and business requirements. Documents now live in onboarding_requirement_documents.';
comment on table public.business_onboarding_ladder is
  'Read-only since 20261201100000: the source of version 1 of the default business requirements. Steps now live in onboarding_requirement_steps.';

/* ===================================== 5. which version applies to whom -- */

/* The published version of the market's set, else default's. */
create or replace function public.resolve_requirement_version(p_audience text, p_market text)
returns uuid language sql stable security definer set search_path = public as $$
  select coalesce(
    (select v.id from public.onboarding_requirement_versions v
       join public.onboarding_requirement_sets s on s.id = v.set_id
      where s.audience = p_audience and s.market = coalesce(nullif(btrim(p_market), ''), 'default')
        and v.state = 'published'),
    (select v.id from public.onboarding_requirement_versions v
       join public.onboarding_requirement_sets s on s.id = v.set_id
      where s.audience = p_audience and s.market = 'default' and v.state = 'published'))
$$;

/* Version 1 of default: what a row stamped before this migration (null) was
   asked, because it was asked today's ladders. */
create or replace function public.legacy_requirement_version(p_audience text)
returns uuid language sql stable security definer set search_path = public as $$
  select v.id from public.onboarding_requirement_versions v
    join public.onboarding_requirement_sets s on s.id = v.set_id
   where s.audience = p_audience and s.market = 'default' and v.version = 1
$$;

create or replace function public.effective_requirement_version(p_version uuid, p_audience text)
returns uuid language sql stable security definer set search_path = public as $$
  select coalesce(p_version, public.legacy_requirement_version(p_audience))
$$;

/* A version's documents with the step each is filed under. */
create or replace function public.requirement_documents_of(p_version uuid)
returns table (key text, label text, step_key text, required boolean, condition text,
               validity_months integer, sensitive boolean, sort_order integer, step_sort integer)
language sql stable security definer set search_path = public as $$
  select d.key, d.label, s.key, d.required, d.condition, d.validity_months, d.sensitive,
         d.sort_order, s.sort_order
    from public.onboarding_requirement_documents d
    join public.onboarding_requirement_steps s on s.id = d.step_id
   where d.version_id = p_version
     and (public.requirement_version_state(p_version) <> 'draft'
          or public.current_persona() = 'operator' or public.is_scheduler())
$$;

revoke all on function public.resolve_requirement_version(text, text) from public;
revoke all on function public.legacy_requirement_version(text) from public;
revoke all on function public.effective_requirement_version(uuid, text) from public;
revoke all on function public.requirement_documents_of(uuid) from public;
grant execute on function public.resolve_requirement_version(text, text) to anon, authenticated;
grant execute on function public.legacy_requirement_version(text) to anon, authenticated;
grant execute on function public.effective_requirement_version(uuid, text) to anon, authenticated;
/* Not to anon: a draft's documents are the operator's. The applicant's own
   list comes through application_requirement_documents below. */
grant execute on function public.requirement_documents_of(uuid) to authenticated;

/* Stamped on the application, and on what it becomes. */
alter table public.applications        add column if not exists requirement_version_id uuid references public.onboarding_requirement_versions(id);
alter table public.partners            add column if not exists requirement_version_id uuid references public.onboarding_requirement_versions(id);
alter table public.enterprise_accounts add column if not exists requirement_version_id uuid references public.onboarding_requirement_versions(id);
alter table public.consumer_profile    add column if not exists requirement_version_id uuid references public.onboarding_requirement_versions(id);

comment on column public.applications.requirement_version_id is
  'The requirement version this application is asked against, stamped when it starts and kept. Null: started before 20261201100000, which is version 1 of default.';
comment on column public.partners.requirement_version_id is
  'The requirement version the seller was onboarded against. Null: before 20261201100000 (version 1 of default).';
comment on column public.enterprise_accounts.requirement_version_id is
  'The requirement version the business was onboarded against. Null: before 20261201100000 (version 1 of default).';
comment on column public.consumer_profile.requirement_version_id is
  'The shopper requirement version in force when they registered. Null: before 20261201100000 (version 1 of default).';

/* A country as somebody wrote it, as a market code: the code itself, the
   market's name, or a common alias ('UAE'), trimmed and in any case. Null
   when it is none of the marketplace's markets. */
create or replace function public.market_code_of(p_country text)
returns text language sql stable security definer set search_path = public as $$
  select m.code
    from public.markets m
   where upper(btrim(coalesce(p_country, ''))) <> ''
     and (upper(m.code) = upper(btrim(p_country))
          or lower(m.name) = lower(btrim(p_country))
          or m.code = (select a.code from (values
               ('UAE', 'AE'), ('U.A.E.', 'AE'), ('U.A.E', 'AE'), ('EMIRATES', 'AE'), ('UNITED ARAB EMIRATES', 'AE'),
               ('INDIA', 'IN'), ('BHARAT', 'IN'), ('KENYA', 'KE')) as a(alias, code)
                        where a.alias = upper(btrim(p_country))))
   order by (upper(m.code) = upper(btrim(p_country))) desc, m.code
   limit 1
$$;

revoke all on function public.market_code_of(text) from public;
grant execute on function public.market_code_of(text) to anon, authenticated;

create or replace function public.stamp_requirement_version() returns trigger
language plpgsql security definer set search_path = public as $$
<<sv>>
declare v_market text;
begin
  if new.requirement_version_id is not null then
    return new;
  end if;
  if tg_table_name = 'applications' then
    new.requirement_version_id := public.resolve_requirement_version(new.kind_of, new.country);
  elsif tg_table_name = 'partners' then
    v_market := coalesce(new.market, public.market_code_of(new.country));
    new.requirement_version_id := public.resolve_requirement_version('seller', v_market);
  elsif tg_table_name = 'enterprise_accounts' then
    new.requirement_version_id := public.resolve_requirement_version('business', new.market);
  elsif tg_table_name = 'consumer_profile' then
    new.requirement_version_id := public.resolve_requirement_version('shopper', new.market);
  end if;
  return new;
end $$;

revoke all on function public.stamp_requirement_version() from public, anon, authenticated;

drop trigger if exists applications_stamp_requirement_version on public.applications;
create trigger applications_stamp_requirement_version before insert on public.applications
  for each row execute function public.stamp_requirement_version();
drop trigger if exists partners_stamp_requirement_version on public.partners;
create trigger partners_stamp_requirement_version before insert on public.partners
  for each row execute function public.stamp_requirement_version();
drop trigger if exists enterprise_accounts_stamp_requirement_version on public.enterprise_accounts;
create trigger enterprise_accounts_stamp_requirement_version before insert on public.enterprise_accounts
  for each row execute function public.stamp_requirement_version();
drop trigger if exists consumer_profile_stamp_requirement_version on public.consumer_profile;
create trigger consumer_profile_stamp_requirement_version before insert on public.consumer_profile
  for each row execute function public.stamp_requirement_version();

/* Sellers accepted from an application were never given a market (only a
   country). Backfilled once, by the same resolver accept_application now
   uses; a seller whose country is none of the markets stays null. */
update public.partners p
   set market = public.market_code_of(p.country)
 where p.market is null and public.market_code_of(p.country) is not null;

/* What an applicant is asked to upload, for their own application. */
create or replace function public.application_requirement_documents(p_ref text, p_code text)
returns table (key text, label text, step_key text, applicant_note text, regulatory_reference text,
               required boolean, condition text, accepted_types text[], max_mb numeric,
               sensitive boolean, sort_order integer,
               step_name text, step_purpose text, step_sort integer)
language plpgsql stable security definer set search_path = public as $$
<<ard>>
declare app applications; v_ver uuid;
begin
  app := public.application_for(p_ref, p_code);
  if app.id is null then
    raise exception 'No open application matches that reference and access code.';
  end if;
  v_ver := public.effective_requirement_version(app.requirement_version_id, app.kind_of);
  return query
    select d.key, d.label, s.key, d.applicant_note, d.regulatory_reference, d.required, d.condition,
           d.accepted_types, d.max_mb, d.sensitive, d.sort_order,
           s.name, s.purpose, s.sort_order
      from public.onboarding_requirement_documents d
      join public.onboarding_requirement_steps s on s.id = d.step_id
     where d.version_id = v_ver
     order by s.sort_order, d.sort_order;
end $$;

revoke all on function public.application_requirement_documents(text, text) from public, anon, authenticated;
grant execute on function public.application_requirement_documents(text, text) to anon, authenticated;

/* ============================================ 6. the seed: version 1 -- */

/* Today's ladders become version 1 of default, published, once per audience:
   only while a default set has no version at all, so a re-run after the
   operator's edits neither duplicates nor overwrites anything. Each version
   is filled as a draft and then published, because a published version
   cannot be added to. No market set is made: every market uses default,
   which is exactly today's behaviour.

   Sensitive (masked later under GDPR): a director's identification, the
   beneficial ownership declaration (both identify people) and the bank
   details (a cancelled cheque, a signed mandate). */
select set_config('aventa.seeding', 'on', true);

do $$
<<seed>>
declare
  v_set uuid;
  v_ver uuid;
  v_by  text := 'Seeded by 20261201100000 from today''s ladders';
begin
  insert into public.onboarding_requirement_sets (audience, market, created_by)
  select a, 'default', seed.v_by
    from unnest(array['seller', 'business', 'shopper']) a
   where not exists (select 1 from public.onboarding_requirement_sets s
                      where s.audience = a and s.market = 'default');

  /* ---- sellers: seven gates, their tasks, their documents ---- */
  select s.id into v_set from public.onboarding_requirement_sets s
   where s.audience = 'seller' and s.market = 'default';
  if not exists (select 1 from public.onboarding_requirement_versions v where v.set_id = v_set) then
    insert into public.onboarding_requirement_versions (set_id, version, state, effective_from, note, created_by)
    values (v_set, 1, 'draft', current_date,
            'Version 1: the seller ladder as it was (onboarding_gate_ladder, onboarding_task_ladder, application_document_kinds).',
            seed.v_by)
    returning id into v_ver;

    insert into public.onboarding_requirement_steps
      (version_id, key, name, purpose, owner, decided_by, is_gate, target_days, dual_control, waivable, sort_order, tasks)
    select v_ver, g.id, g.name, null,
           case when exists (select 1 from public.onboarding_task_ladder t
                              where t.gate_id = g.id and t.owner = 'Partner')
                then 'applicant' else 'marketplace' end,
           g.owner, true, g.target_days, g.dual_control, g.waivable, g.gate_order,
           coalesce((select jsonb_agg(jsonb_build_object('key', t.id, 'title', t.title, 'detail', t.detail,
                                                          'owner', t.owner, 'days', t.days)
                                      order by t.sort_order)
                       from public.onboarding_task_ladder t where t.gate_id = g.id), '[]'::jsonb)
      from public.onboarding_gate_ladder g;

    insert into public.onboarding_requirement_documents
      (step_id, version_id, key, label, applicant_note, regulatory_reference, required, condition,
       validity_months, accepted_types, max_mb, sensitive, unlocks, sort_order)
    select s.id, v_ver, k.id, k.label, k.note, null, k.required, null,
           null, array['pdf', 'jpg', 'png'], 15,
           k.id in ('doc-kyc-id', 'doc-kyc-ubo', 'doc-finance-bank'), null, k.sort_order
      from public.application_document_kinds k
      join public.onboarding_requirement_steps s on s.version_id = v_ver and s.key = k.gate_id
     where k.kind_of = 'seller';

    perform set_config('aventa.requirement_publish', 'on', true);
    update public.onboarding_requirement_versions
       set state = 'published', published_at = now(), published_by = seed.v_by
     where id = v_ver;
    perform set_config('aventa.requirement_publish', '', true);
  end if;

  /* ---- businesses: six steps (five gates and the annual review), their documents ---- */
  select s.id into v_set from public.onboarding_requirement_sets s
   where s.audience = 'business' and s.market = 'default';
  if not exists (select 1 from public.onboarding_requirement_versions v where v.set_id = v_set) then
    insert into public.onboarding_requirement_versions (set_id, version, state, effective_from, note, created_by)
    values (v_set, 1, 'draft', current_date,
            'Version 1: the business ladder as it was (business_onboarding_ladder, application_document_kinds).',
            seed.v_by)
    returning id into v_ver;

    insert into public.onboarding_requirement_steps
      (version_id, key, name, purpose, owner, decided_by, is_gate, target_days, dual_control, waivable, sort_order, tasks)
    select v_ver, l.id, l.name, l.detail,
           case when l.gate_id is null then 'marketplace' else 'applicant' end,
           null, l.gate_id is not null, coalesce(l.due_days, 30), false, false, l.sort_order, '[]'::jsonb
      from public.business_onboarding_ladder l;

    insert into public.onboarding_requirement_documents
      (step_id, version_id, key, label, applicant_note, regulatory_reference, required, condition,
       validity_months, accepted_types, max_mb, sensitive, unlocks, sort_order)
    select s.id, v_ver, k.id, k.label, k.note, null, k.required, null,
           null, array['pdf', 'jpg', 'png'], 15,
           k.id in ('bizdoc-mandate'), null, k.sort_order
      from public.application_document_kinds k
      join public.business_onboarding_ladder l on l.gate_id = k.gate_id
      join public.onboarding_requirement_steps s on s.version_id = v_ver and s.key = l.id
     where k.kind_of = 'business';

    perform set_config('aventa.requirement_publish', 'on', true);
    update public.onboarding_requirement_versions
       set state = 'published', published_at = now(), published_by = seed.v_by
     where id = v_ver;
    perform set_config('aventa.requirement_publish', '', true);
  end if;

  /* ---- shoppers: registration asks for no document today, so none ---- */
  select s.id into v_set from public.onboarding_requirement_sets s
   where s.audience = 'shopper' and s.market = 'default';
  if not exists (select 1 from public.onboarding_requirement_versions v where v.set_id = v_set) then
    insert into public.onboarding_requirement_versions (set_id, version, state, effective_from, note, created_by)
    values (v_set, 1, 'draft', current_date,
            'Version 1: registration asks a shopper for no document (register_as_consumer takes a name, number, city and market).',
            seed.v_by)
    returning id into v_ver;

    /* A shopper set lists documents only; they are filed under this one step,
       which the screen does not show. */
    insert into public.onboarding_requirement_steps
      (version_id, key, name, purpose, owner, is_gate, target_days, sort_order)
    values (v_ver, 'documents', 'Documents', 'What a shopper holds before what it unlocks.', 'applicant', false, 0, 1);

    perform set_config('aventa.requirement_publish', 'on', true);
    update public.onboarding_requirement_versions
       set state = 'published', published_at = now(), published_by = seed.v_by
     where id = v_ver;
    perform set_config('aventa.requirement_publish', '', true);
  end if;
end $$;

/* ------------------------------------------------- the templates -- */

/* Suggestions for a market's first draft, applied to a copy of default's
   published version. Inserted only where missing: an operator's edit to a
   template is kept on a re-run. */
insert into public.onboarding_requirement_templates (id, audience, market, name, note, content)
select v.id, v.audience, v.market, v.name, v.note, v.content::jsonb
  from (values
  ('seller-IN', 'seller', 'IN', 'India: GSTIN, PAN, CIN, cancelled cheque',
   'Typical documents for a seller registered in India. Check every reference against current regulation before publishing.',
   '{"remove": ["doc-kyc-inc", "doc-finance-tax", "doc-finance-bank"],
     "add": [
       {"step": "kyc", "key": "in-cin", "label": "Certificate of incorporation showing the CIN", "applicant_note": "Issued by the Registrar of Companies.", "regulatory_reference": "Companies Act 2013 (to be confirmed by the operator)", "required": true, "sort_order": 20},
       {"step": "kyc", "key": "in-pan", "label": "PAN card of the company", "applicant_note": "The company''s Permanent Account Number.", "regulatory_reference": "Income-tax Act 1961, s.139A (to be confirmed by the operator)", "required": true, "sort_order": 25},
       {"step": "finance", "key": "in-gstin", "label": "GST registration certificate (GSTIN)", "applicant_note": "Form GST REG-06 for each state you supply from.", "regulatory_reference": "GST registration (CGST Act 2017) (to be confirmed by the operator)", "required": true, "sort_order": 100},
       {"step": "finance", "key": "in-cheque", "label": "Cancelled cheque", "applicant_note": "In the company''s name, for the settlement account.", "regulatory_reference": "To be confirmed by the operator", "required": true, "sensitive": true, "sort_order": 90}
     ]}'),
  ('seller-AE', 'seller', 'AE', 'UAE: trade licence, TRN certificate, Emirates ID of the signatory',
   'Typical documents for a seller registered in the UAE. Check every reference against current regulation before publishing.',
   '{"remove": ["doc-finance-tax"],
     "add": [
       {"step": "kyc", "key": "ae-trade-licence", "label": "Trade licence", "applicant_note": "Issued by the Department of Economic Development or your free zone authority, and in date.", "regulatory_reference": "Trade licence (UAE DED or free zone authority) (to be confirmed by the operator)", "required": true, "validity_months": 12, "sort_order": 22},
       {"step": "kyc", "key": "ae-emirates-id", "label": "Emirates ID of the signatory", "applicant_note": "Front and back. Redact anything the marketplace does not need.", "regulatory_reference": "To be confirmed by the operator", "required": true, "sensitive": true, "sort_order": 42},
       {"step": "finance", "key": "ae-trn", "label": "TRN certificate", "applicant_note": "Your VAT Tax Registration Number certificate from the Federal Tax Authority.", "regulatory_reference": "Federal Decree-Law No. 8 of 2017 on VAT (to be confirmed by the operator)", "required": true, "sort_order": 100}
     ]}'),
  ('seller-KE', 'seller', 'KE', 'Kenya: KRA PIN, certificate of incorporation, CR12',
   'Typical documents for a seller registered in Kenya. Check every reference against current regulation before publishing.',
   '{"remove": ["doc-finance-tax"],
     "add": [
       {"step": "kyc", "key": "ke-cr12", "label": "CR12", "applicant_note": "The official search of directors and shareholders from the Business Registration Service, recent.", "regulatory_reference": "Companies Act 2015 (to be confirmed by the operator)", "required": true, "sort_order": 32},
       {"step": "finance", "key": "ke-kra-pin", "label": "KRA PIN certificate", "applicant_note": "The company''s PIN certificate from the Kenya Revenue Authority.", "regulatory_reference": "Tax Procedures Act 2015 (to be confirmed by the operator)", "required": true, "sort_order": 100}
     ]}'),
  ('business-IN', 'business', 'IN', 'India: GSTIN, PAN, CIN',
   'Typical documents for a business buyer in India. Check every reference against current regulation before publishing.',
   '{"remove": ["bizdoc-inc", "bizdoc-tax"],
     "add": [
       {"step": "verify", "key": "in-cin", "label": "Certificate of incorporation showing the CIN", "applicant_note": "Issued by the Registrar of Companies.", "regulatory_reference": "Companies Act 2013 (to be confirmed by the operator)", "required": true, "sort_order": 10},
       {"step": "verify", "key": "in-pan", "label": "PAN card of the company", "applicant_note": "The company''s Permanent Account Number.", "regulatory_reference": "Income-tax Act 1961, s.139A (to be confirmed by the operator)", "required": true, "sort_order": 15},
       {"step": "tax", "key": "in-gstin", "label": "GST registration certificate (GSTIN)", "applicant_note": "The place of supply on it sets the rate on every invoice.", "regulatory_reference": "GST registration (CGST Act 2017) (to be confirmed by the operator)", "required": true, "sort_order": 30}
     ]}'),
  ('business-AE', 'business', 'AE', 'UAE: trade licence, TRN certificate, Emirates ID of the signatory',
   'Typical documents for a business buyer in the UAE. Check every reference against current regulation before publishing.',
   '{"remove": ["bizdoc-tax"],
     "add": [
       {"step": "verify", "key": "ae-trade-licence", "label": "Trade licence", "applicant_note": "In date, from the DED or your free zone authority.", "regulatory_reference": "Trade licence (UAE DED or free zone authority) (to be confirmed by the operator)", "required": true, "validity_months": 12, "sort_order": 15},
       {"step": "tax", "key": "ae-trn", "label": "TRN certificate", "applicant_note": "From the Federal Tax Authority.", "regulatory_reference": "Federal Decree-Law No. 8 of 2017 on VAT (to be confirmed by the operator)", "required": true, "sort_order": 30},
       {"step": "mandate", "key": "ae-emirates-id", "label": "Emirates ID of the signatory", "applicant_note": "The person who signs the mandate.", "regulatory_reference": "To be confirmed by the operator", "required": true, "sensitive": true, "sort_order": 75}
     ]}'),
  ('business-KE', 'business', 'KE', 'Kenya: KRA PIN, certificate of incorporation, CR12',
   'Typical documents for a business buyer in Kenya. Check every reference against current regulation before publishing.',
   '{"remove": ["bizdoc-tax"],
     "add": [
       {"step": "verify", "key": "ke-cr12", "label": "CR12", "applicant_note": "Recent official search of directors and shareholders.", "regulatory_reference": "Companies Act 2015 (to be confirmed by the operator)", "required": true, "sort_order": 25},
       {"step": "tax", "key": "ke-kra-pin", "label": "KRA PIN certificate", "applicant_note": "From the Kenya Revenue Authority.", "regulatory_reference": "Tax Procedures Act 2015 (to be confirmed by the operator)", "required": true, "sort_order": 30}
     ]}'),
  ('shopper-KE', 'shopper', 'KE', 'Kenya: national ID before an eSIM is activated',
   'SIM registration in Kenya asks for identity before a line is activated. Check the reference before publishing.',
   '{"remove": [],
     "add": [
       {"step": "documents", "key": "ke-national-id", "label": "National ID or passport", "applicant_note": "Checked before an eSIM can be activated.", "regulatory_reference": "SIM registration (Kenya Information and Communications Act) (to be confirmed by the operator)", "required": true, "sensitive": true, "unlocks": "eSIM activation", "sort_order": 10}
     ]}')
  ) as v(id, audience, market, name, note, content)
 where not exists (select 1 from public.onboarding_requirement_templates t where t.id = v.id)
   and exists (select 1 from public.markets m where m.code = v.market);

select set_config('aventa.seeding', '', true);

/* ============================== 7. drafting, publishing and retiring -- */

/* A draft for (audience, market): a copy of p_from (default: the set's
   published version, else what the market uses now, i.e. default's), or of
   default's published version with a template applied. Makes the set if the
   market has none ("Create rules for this market"). One draft per set. */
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
  if p_audience not in ('seller', 'business', 'shopper') then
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

/* Which of a version's documents ask an approved account for something new
   compared with p_old: required (and unconditional), and either absent from
   p_old, not required there, or different in what it is (label, condition,
   validity, regulatory reference). The TypeScript diff says the same
   (onboardingRequirements.ts, `repaperKeys`). */
create or replace function public.requirement_repaper_keys(p_new uuid, p_old uuid)
returns table (key text, label text)
language sql stable security definer set search_path = public as $$
  select n.key, n.label
    from public.onboarding_requirement_documents n
   where n.version_id = p_new and n.required and n.condition is null
     and (public.requirement_version_state(p_new) <> 'draft'
          or public.current_persona() = 'operator' or public.is_scheduler())
     and (p_old is null or public.requirement_version_state(p_old) <> 'draft'
          or public.current_persona() = 'operator' or public.is_scheduler())
     and not exists (
       select 1 from public.onboarding_requirement_documents o
        where o.version_id = p_old and o.key = n.key and o.required and o.condition is null
          and o.label = n.label
          and o.validity_months is not distinct from n.validity_months
          and o.regulatory_reference is not distinct from n.regulatory_reference)
   order by n.sort_order, n.key
$$;

create or replace function public.publish_requirement_version(
  p_version uuid, p_note text, p_apply_to_existing boolean, p_deadline_days integer default 30
) returns jsonb language plpgsql security definer set search_path = public as $$
<<pub>>
declare
  v       public.onboarding_requirement_versions;
  s       public.onboarding_requirement_sets;
  v_prev  public.onboarding_requirement_versions;
  v_cmp   uuid;
  v_actor text := public.requirement_actor();
  v_n     integer;
  v_keys  jsonb;
  v_follow integer := 0;
  v_scope text[];
  v_unplaced jsonb := '[]'::jsonb;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace publishes onboarding requirements.';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception 'Say what changed and why. The note is what the audit log keeps.';
  end if;
  if p_deadline_days is null or p_deadline_days < 1 or p_deadline_days > 365 then
    raise exception 'A deadline is between 1 and 365 days.';
  end if;

  select * into v from public.onboarding_requirement_versions x where x.id = p_version for update;
  if v.id is null then raise exception 'There is no such version.'; end if;
  if v.state <> 'draft' then
    raise exception 'Version % is already %. Only a draft is published.', v.version, v.state;
  end if;
  select * into s from public.onboarding_requirement_sets x where x.id = v.set_id;

  select count(*) into v_n from public.onboarding_requirement_steps st where st.version_id = v.id;
  if v_n = 0 then
    raise exception 'A version needs at least one step.';
  end if;

  select * into v_prev from public.onboarding_requirement_versions x
   where x.set_id = v.set_id and x.state = 'published' for update;
  /* What the accounts in scope were asked until now: the version this one
     replaces, or for a market's first version, default's. */
  v_cmp := coalesce(v_prev.id, public.resolve_requirement_version(s.audience, 'default'));

  perform set_config('aventa.requirement_publish', 'on', true);
  if v_prev.id is not null then
    update public.onboarding_requirement_versions
       set state = 'retired', retired_at = now(), retired_by = v_actor
     where id = v_prev.id;
  end if;
  /* Takes effect on publish: scheduled publishing (a future effective date)
     is not supported yet, so whatever the draft held is overwritten. */
  update public.onboarding_requirement_versions
     set state = 'published', published_at = now(), published_by = v_actor,
         effective_from = current_date,
         note = btrim(p_note)
   where id = v.id;
  perform set_config('aventa.requirement_publish', '', true);

  select coalesce(jsonb_agg(jsonb_build_object('key', r.key, 'label', r.label)), '[]'::jsonb)
    into v_keys from public.requirement_repaper_keys(v.id, v_cmp) r;

  if p_apply_to_existing and jsonb_array_length(v_keys) > 0 and s.audience in ('seller', 'business') then
    /* The markets the set speaks for: its own, or every market still on default. */
    if s.market = 'default' then
      select array_agg(m.code) into v_scope from public.markets m
       where not exists (select 1 from public.onboarding_requirement_sets ms
                           join public.onboarding_requirement_versions mv on mv.set_id = ms.id
                          where ms.audience = s.audience and ms.market = m.code and mv.state = 'published');
    else
      v_scope := array[s.market];
    end if;

    /* Accounts whose market cannot be told. A default set speaks for them
       too (they are on default, having no market of their own); a market's
       set cannot place them, and the result names them either way. */
    if s.audience = 'seller' then
      select coalesce(jsonb_agg(p0.id order by p0.id), '[]'::jsonb) into v_unplaced
        from public.partners p0
       where p0.status = 'live' and coalesce(p0.market, public.market_code_of(p0.country)) is null;
    else
      select coalesce(jsonb_agg(a0.id order by a0.id), '[]'::jsonb) into v_unplaced
        from public.enterprise_accounts a0
       where a0.status = 'active' and a0.market is null;
    end if;

    /* One audit line for the publish (below), not one per follow-up. */
    perform set_config('aventa.requirement_quiet', 'on', true);
    if s.audience = 'seller' then
      insert into public.onboarding_followups
        (audience, partner_id, market, version_id, document_key, document_label, reason, due_on, state, created_by)
      select 'seller', p.id, p.mkt, v.id, k ->> 'key', k ->> 'label', 'Document needed',
             current_date + p_deadline_days, 'open', v_actor
        from (select p0.id, coalesce(p0.market, public.market_code_of(p0.country)) as mkt
                from public.partners p0 where p0.status = 'live') p
        cross join jsonb_array_elements(v_keys) k
       where (p.mkt = any (v_scope) or (p.mkt is null and s.market = 'default'))
         and not exists (select 1 from public.onboarding_followups f
                          where f.partner_id = p.id and f.document_key = k ->> 'key' and f.state <> 'done');
    else
      insert into public.onboarding_followups
        (audience, account_id, market, version_id, document_key, document_label, reason, due_on, state, created_by)
      select 'business', a.id, a.market, v.id, k ->> 'key', k ->> 'label', 'Document needed',
             current_date + p_deadline_days, 'open', v_actor
        from public.enterprise_accounts a
        cross join jsonb_array_elements(v_keys) k
       where a.status = 'active'
         and (a.market = any (v_scope) or (a.market is null and s.market = 'default'))
         and not exists (select 1 from public.onboarding_followups f
                          where f.account_id = a.id and f.document_key = k ->> 'key' and f.state <> 'done');
    end if;
    get diagnostics v_follow = row_count;
    perform set_config('aventa.requirement_quiet', '', true);
  end if;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-ONB-' || replace(gen_random_uuid()::text, '-', ''), now(), v_actor, 'Marketplace operations',
     'Onboarding requirements published',
     'onboarding_requirements:' || s.audience || ':' || s.market, 'Onboarding', 'info',
     case when v_prev.id is null then 'none published' else 'version ' || v_prev.version end,
     format('version %s: %s (%s required document(s) new or changed; %s follow-up(s) due in %s days; %s account(s) with no market)',
            v.version, btrim(p_note), jsonb_array_length(v_keys), v_follow, p_deadline_days, jsonb_array_length(v_unplaced)),
     'success');

  return jsonb_build_object('version_id', v.id, 'version', v.version, 'audience', s.audience, 'market', s.market,
                            'retired', v_prev.id, 'repaper', v_keys, 'followups', v_follow,
                            'unplaced', v_unplaced, 'unplaced_included', s.market = 'default');
end $$;

/* Retire a published version: the market falls back to default. Default's own
   is never retired (every market without its own uses it); publish a new one
   instead. */
create or replace function public.retire_requirement_version(p_version uuid, p_note text)
returns void language plpgsql security definer set search_path = public as $$
<<ret>>
declare
  v       public.onboarding_requirement_versions;
  s       public.onboarding_requirement_sets;
  v_actor text := public.requirement_actor();
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace retires onboarding requirements.';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception 'Say why. The note is what the audit log keeps.';
  end if;
  select * into v from public.onboarding_requirement_versions x where x.id = p_version for update;
  if v.id is null then raise exception 'There is no such version.'; end if;
  if v.state <> 'published' then
    raise exception 'Version % is %; only the published version is retired.', v.version, v.state;
  end if;
  select * into s from public.onboarding_requirement_sets x where x.id = v.set_id;
  if s.market = 'default' then
    raise exception 'The default % requirements are what every other market falls back to. Publish a new version instead of retiring this one.', s.audience;
  end if;

  perform set_config('aventa.requirement_publish', 'on', true);
  update public.onboarding_requirement_versions
     set state = 'retired', retired_at = now(), retired_by = v_actor
   where id = v.id;
  perform set_config('aventa.requirement_publish', '', true);

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-ONB-' || replace(gen_random_uuid()::text, '-', ''), now(), v_actor, 'Marketplace operations',
     'Onboarding requirements retired',
     'onboarding_requirements:' || s.audience || ':' || s.market, 'Onboarding', 'info',
     'version ' || v.version || ' published',
     'retired: ' || btrim(p_note) || '. The market now uses default.', 'success');
end $$;

revoke all on function public.create_requirement_draft(text, text, uuid, text, text) from public, anon, authenticated;
revoke all on function public.requirement_repaper_keys(uuid, uuid) from public, anon, authenticated;
revoke all on function public.publish_requirement_version(uuid, text, boolean, integer) from public, anon, authenticated;
revoke all on function public.retire_requirement_version(uuid, text) from public, anon, authenticated;
grant execute on function public.create_requirement_draft(text, text, uuid, text, text) to authenticated;
grant execute on function public.requirement_repaper_keys(uuid, uuid) to authenticated;
grant execute on function public.publish_requirement_version(uuid, text, boolean, integer) to authenticated;
grant execute on function public.retire_requirement_version(uuid, text) to authenticated;

/* ===================== 8. the application flow reads the stamped version -- */

/* A document an application holds is one its version asks for, and a
   version's keys are not rows of application_document_kinds any more. */
do $$
<<fk>>
declare r record;
begin
  for r in
    select c.conname from pg_constraint c
     where c.conrelid = 'public.application_documents'::regclass and c.contype = 'f'
       and c.confrelid = 'public.application_document_kinds'::regclass
  loop
    execute format('alter table public.application_documents drop constraint %I', r.conname);
  end loop;
end $$;

/* `open_partner_journey`, copied from 20260803010000 (its latest definition).
   Changed only: the gates and tasks come from the partner's stamped version
   (version 1 of default when null) instead of onboarding_gate_ladder and
   onboarding_task_ladder; the first gate is the first step rather than
   'apply' by name. Version 1 is those ladders, so the journey is the same. */
create or replace function public.open_partner_journey(
  p_partner text, p_note text,
  p_submitted_by text default null, p_submitted_at timestamptz default null,
  p_evidence text[] default '{}'::text[]
) returns void language plpgsql security definer set search_path = public as $$
declare v_ver uuid; v_first text;
begin
  select public.effective_requirement_version(p.requirement_version_id, 'seller') into v_ver
    from partners p where p.id = p_partner;
  v_ver := coalesce(v_ver, public.legacy_requirement_version('seller'));
  select s.key into v_first from onboarding_requirement_steps s
   where s.version_id = v_ver and s.is_gate order by s.sort_order, s.key limit 1;

  insert into onboarding_gates (
    id, partner_id, gate_name, gate_order, status, owner, target_days,
    dual_control, waivable, submitted_by, submitted_at, evidence, notes, sort_order)
  select 'og-' || p_partner || '-' || g.key, p_partner, g.name, g.n,
         case when g.n = 1 then 'current' else 'pending' end,
         coalesce(g.decided_by, 'Marketplace onboarding desk'), g.target_days, g.dual_control, g.waivable,
         /* Only the application gate can already be submitted, and only when
            somebody actually submitted something — a desk-opened journey passes
            nothing here, because nobody has. A gate marked submitted with no
            submitter is a queue lying about who it waits on. */
         case when g.n = 1 then p_submitted_by end,
         case when g.n = 1 then p_submitted_at end,
         case when g.n = 1 then p_evidence else '{}'::text[] end,
         p_note, g.n
    from (select s.*, (row_number() over (order by s.sort_order, s.key))::integer as n
            from onboarding_requirement_steps s
           where s.version_id = v_ver and s.is_gate) g;

  insert into onboarding_tasks (id, partner_id, gate_id, title, detail, owner, due)
  select 'OB-' || replace(p_partner, 'PTR-', '') || '-' || (t.value ->> 'key'),
         p_partner, s.key, t.value ->> 'title', coalesce(t.value ->> 'detail', ''), t.value ->> 'owner',
         /* Only the open gate's tasks carry a date. A due date on a gate that
            has not started is a deadline nobody agreed to, and it makes the
            chase list wrong from the first day. */
         case when s.key = v_first
              then case when (t.value ->> 'days')::integer <= 1 then 'Today'
                        else 'In ' || (t.value ->> 'days') || ' days' end
         end
    from onboarding_requirement_steps s
    cross join lateral jsonb_array_elements(s.tasks) t
   where s.version_id = v_ver and s.is_gate;
end $$;

/* `submit_application`, copied from 20260803040000 (its latest definition).
   Changed only: the documents outstanding are the required, unconditional
   ones of the application's version (a conditional one is the desk's call)
   instead of application_document_kinds. */
create or replace function public.submit_application(p_ref text, p_code text)
returns text language plpgsql security definer set search_path = public as $$
declare app applications; missing text;
begin
  app := application_for(p_ref, p_code);
  if app.id is null then
    raise exception 'No open application matches that reference and access code.';
  end if;
  if app.state <> 'draft' then
    raise exception 'This application is already with the desk.';
  end if;

  select string_agg(x.label, '; ' order by x.sort_order) into missing from (
    select f.label, f.sort_order
      from application_fields f
     where f.required and f.kind_of = app.kind_of
       and not exists (select 1 from application_answers a
                        where a.application_id = app.id and a.field_id = f.id)
    union all
    select k.label, 1000 + k.sort_order
      from public.requirement_documents_of(
             public.effective_requirement_version(app.requirement_version_id, app.kind_of)) k
     where k.required and k.condition is null
       and not exists (select 1 from application_documents d
                        where d.application_id = app.id and d.kind_id = k.key)
  ) x;
  if missing is not null then
    raise exception 'Still outstanding: %', missing;
  end if;

  update applications
     set state = 'submitted', submitted_on = now(), last_saved = now(),
         reached = (select max(sort_order) from application_fields where kind_of = app.kind_of)
   where id = app.id;
  return app.id;
end $$;

/* `record_application_document`, copied from 20260803040000 (its latest
   definition). Changed only: the kind has to be a document of the
   application's version instead of a row of application_document_kinds. */
create or replace function public.record_application_document(
  p_ref text, p_code text, p_kind text, p_name text, p_mime text, p_bytes bigint, p_path text
) returns text language plpgsql security definer set search_path = public as $$
declare app applications; v_id text; v_old text;
begin
  app := application_for(p_ref, p_code);
  if app.id is null then
    raise exception 'No open application matches that reference and access code.';
  end if;
  if app.state <> 'draft' then
    raise exception 'This application is with the desk. Ask them to reopen it before changing anything.';
  end if;
  if not exists (select 1 from public.requirement_documents_of(
                   public.effective_requirement_version(app.requirement_version_id, app.kind_of)) k
                  where k.key = p_kind) then
    raise exception 'The desk does not ask for a document called %.', p_kind;
  end if;
  if p_path not like app.id || '/' || app.access_code || '/%' then
    raise exception 'That file was not uploaded against this application.';
  end if;

  select d.path into v_old from application_documents d
   where d.application_id = app.id and d.kind_id = p_kind;
  delete from application_documents
   where application_id = app.id and kind_id = p_kind;

  v_id := 'APD-' || replace(app.id, 'APP-', '') || '-' || p_kind;
  insert into application_documents (id, application_id, kind_id, name, mime, bytes, path)
  values (v_id, app.id, p_kind, p_name, p_mime, p_bytes, p_path);

  update applications set last_saved = now() where id = app.id;
  return coalesce(v_old, '');
end $$;

/* `accept_application`, copied from 20260810210000 (its latest definition).
   Changed only: the version. The application's stamped version (version 1
   of default when null, i.e. started before this migration) decides the
   documents required, where each is filed and the business steps, and is
   stamped on the partner or account made; the seller's gates and tasks
   follow from that stamp in open_partner_journey. */
CREATE OR REPLACE FUNCTION public.accept_application(p_ref text, p_note text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  app applications;
  v_partner text;
  v_account text;
  v_actor text;
  v_country text;
  v_markets text[];
  v_currency text;
  n integer;
  answer text;
  v_ver uuid;
  v_first text;
begin
  if current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace can accept an application.';
  end if;

  select * into app from applications where id = upper(trim(p_ref));
  if app.id is null then raise exception 'No application called %.', p_ref; end if;
  if app.state = 'accepted' then
    raise exception '% was already accepted, and is now %.', app.id,
      coalesce(app.partner_id, app.account_id);
  end if;
  if app.state <> 'submitted' then
    raise exception '% is %, so there is nothing to accept yet.', app.id, app.state;
  end if;

  select count(*) into n from application_fields f
   where f.required and f.kind_of = app.kind_of
     and not exists (select 1 from application_answers a
                      where a.application_id = app.id and a.field_id = f.id);
  if n > 0 then
    raise exception '% is missing % required answers. Send it back rather than accepting it.', app.id, n;
  end if;

  v_ver := public.effective_requirement_version(app.requirement_version_id, app.kind_of);
  select s.key into v_first from onboarding_requirement_steps s
   where s.version_id = v_ver and s.is_gate order by s.sort_order, s.key limit 1;

  select count(*) into n from public.requirement_documents_of(v_ver) k
   where k.required and k.condition is null
     and not exists (select 1 from application_documents d
                      where d.application_id = app.id and d.kind_id = k.key);
  if n > 0 then
    raise exception '% is missing % required documents. Send it back rather than accepting it.', app.id, n;
  end if;

  v_actor := coalesce(current_setting('request.jwt.claims', true)::jsonb ->> 'email', 'the onboarding desk');
  select m.name into v_country from markets m where m.code = app.country;
  select mc.currency into v_currency from market_currencies mc
   where mc.market_code = app.country order by mc.is_default desc, mc.sort_order limit 1;

  if app.kind_of = 'business' then
    v_account := 'ENT-' || nextval('account_ref_seq')::text;

    insert into enterprise_accounts (
      id, company, legal_name, segment, industry, sites, staff, terms, currency,
      fy_starts, budget_year, reg_type, registration, place_of_supply,
      po_required, reverse_charge, cost_centre_on_invoice, tax_exempt,
      status, sort_order, market, requirement_version_id
    ) values (
      v_account, app.company,
      coalesce(nullif(trim(answer_of(app.id, 'biz-legal')), ''), app.company),
      /* Segment from headcount rather than asked for. A company that picks its
         own segment picks the one with the best terms. */
      case when coalesce(nullif(regexp_replace(answer_of(app.id, 'biz-staff'), '\D', '', 'g'), '')::integer, 0) >= 1000 then 'large'
           when coalesce(nullif(regexp_replace(answer_of(app.id, 'biz-staff'), '\D', '', 'g'), '')::integer, 0) >= 100 then 'mid'
           else 'small' end,
      coalesce(nullif(answer_of(app.id, 'biz-industry'), ''), 'Other'),
      coalesce(nullif(regexp_replace(answer_of(app.id, 'biz-sites'), '\D', '', 'g'), '')::integer, 1),
      coalesce(nullif(regexp_replace(answer_of(app.id, 'biz-staff'), '\D', '', 'g'), '')::integer, 1),
      /* The terms they asked for are what they asked for. The credit gate is
         where that becomes a decision, so the account opens on the shortest
         terms and is moved after the assessment. */
      'Net 30', v_currency,
      coalesce(nullif(answer_of(app.id, 'biz-fy'), '')::date, date_trunc('year', now())::date),
      /* No budget until somebody sets one. Their expected spend is what they
         said, not what the marketplace has agreed to carry. */
      0,
      coalesce(nullif(answer_of(app.id, 'biz-regtype'), ''), 'Not registered'),
      /* The tax number, which is what this column holds — ENT-2007's is a
         GSTIN. The company registration number is a separate answer the desk
         reads at verification and the account has nowhere to put. */
      nullif(answer_of(app.id, 'biz-taxid'), ''),
      coalesce(nullif(answer_of(app.id, 'biz-supply'), ''), v_country),
      answer_of(app.id, 'biz-po') = 'Yes',
      answer_of(app.id, 'biz-reverse') = 'Yes',
      answer_of(app.id, 'biz-cc') = 'Yes',
      answer_of(app.id, 'biz-exempt') = 'Yes',
      /* `on-hold`, which is the only value in this column's check constraint
         that means "exists and cannot trade". There is no 'onboarding' status
         on an account the way there is on a partner, and inventing one would
         have needed the constraint widening for a state the rest of the
         screens do not understand. The ladder below is what says why it is
         held: an account that could buy before its credit assessment is an
         account with no limit. */
      'on-hold', 0, app.country, v_ver
    );

    /* The steps, from the ladder, with the documents filed against the one that
       reads each. `documents` is the jsonb the screens render and
       `document_paths` is what opens them — both, because the existing rows
       carry both and a step with one and not the other renders a name that
       clicks through to nothing. */
    insert into enterprise_onboarding (id, account_id, name, detail, state, due_on,
                                       documents, document_paths, sort_order, gate_id)
    select 'BO-' || replace(v_account, 'ENT-', '') || '-' || l.n,
           v_account, l.name, coalesce(l.purpose, ''),
           /* All due. `enterprise_onboarding.state` allows done, due or
              overdue and nothing else — there is no "in progress" on this
              table, and which step the desk is working is read off the due
              dates, which is why they are staggered rather than all the same.
              A second constraint ties `done` to having a date and a name on it,
              so nothing can be marked finished by nobody. */
           'due',
           (now() + make_interval(days => coalesce(l.target_days, 30)))::date,
           coalesce((select jsonb_agg(jsonb_build_object(
                       'kind', upper(coalesce(nullif(split_part(d.mime, '/', 2), ''), 'FILE')),
                       'name', k.label,
                       'size', case when d.bytes < 1048576
                                    then to_char(round(d.bytes / 1024.0, 0), 'FM999999') || ' KB'
                                    else to_char(round(d.bytes / 1048576.0, 1), 'FM999990.9') || ' MB' end)
                       order by k.sort_order)
                      from application_documents d
                      join public.requirement_documents_of(v_ver) k on k.key = d.kind_id
                     where d.application_id = app.id and k.step_key = l.key), '[]'::jsonb),
           coalesce((select array_agg(d.path order by k.sort_order)
                       from application_documents d
                       join public.requirement_documents_of(v_ver) k on k.key = d.kind_id
                      where d.application_id = app.id and k.step_key = l.key), '{}'::text[]),
           l.n,
           case when l.is_gate then l.key end
      from (select s.*, (row_number() over (order by s.sort_order, s.key))::integer as n
              from onboarding_requirement_steps s where s.version_id = v_ver) l;

    /* A policy, so the approvals screen has something to read. The threshold is
       what they asked for; self-approval is off and stays off until somebody
       decides otherwise. */
    insert into enterprise_approval_policy (account_id, threshold, security_signoff,
                                            duplicate_flag, auto_approve_renewals, self_approve, note)
    values (v_account,
            coalesce(nullif(regexp_replace(answer_of(app.id, 'biz-threshold'), '\D', '', 'g'), '')::numeric, 100000),
            true, true, false, false,
            'Opened from ' || app.id || '. Asked for by the applicant and not yet reviewed.')
    on conflict (account_id) do nothing;

    update applications
       set state = 'accepted', account_id = v_account, last_saved = now()
     where id = app.id;
    return v_account;
  end if;

  /* ---- a seller, which is what this function used to only do ---- */
  v_partner := 'PTR-' || nextval('partner_ref_seq')::text;

  insert into partners (id, name, type, status, country, contact, email, joined, tier, tier_id, requirement_version_id, market)
  values (v_partner, app.company, app.kind, 'onboarding', v_country,
          app.contact_name, app.email, to_char(now(), 'DD Mon YYYY'), 'Bronze', 'bronze', v_ver,
          public.market_code_of(app.country));

  perform open_partner_journey(
    v_partner,
    'Opened from ' || app.id || ' by ' || v_actor
      || case when coalesce(trim(p_note), '') = '' then '' else ': ' || trim(p_note) end,
    app.contact_name, app.submitted_on,
    array(select f.label from application_fields f
           where f.gate_id = v_first and f.required and f.kind_of = 'seller'
           order by f.sort_order));

  insert into onboarding_documents (id, gate_id, partner_id, name, kind, size, uploaded_by, uploaded_at, sort_order, path)
  select 'doc-' || v_partner || '-' || d.kind_id,
         'og-' || v_partner || '-' || k.step_key,
         v_partner, k.label,
         upper(coalesce(nullif(split_part(d.mime, '/', 2), ''), 'FILE')),
         case when d.bytes < 1048576
              then to_char(round(d.bytes / 1024.0, 0), 'FM999999') || ' KB'
              else to_char(round(d.bytes / 1048576.0, 1), 'FM999990.9') || ' MB' end,
         app.contact_name, d.uploaded_at, k.sort_order, d.path
    from application_documents d
    join public.requirement_documents_of(v_ver) k on k.key = d.kind_id
   where d.application_id = app.id;

  insert into onboarding_tasks (id, partner_id, gate_id, title, detail, owner, due)
  select 'OB-' || replace(v_partner, 'PTR-', '') || '-' || (t.value ->> 'key'),
         v_partner, s.key, t.value ->> 'title', coalesce(t.value ->> 'detail', ''), t.value ->> 'owner',
         case when s.key = v_first
              then case when (t.value ->> 'days')::integer <= 1 then 'Today' else 'In ' || (t.value ->> 'days') || ' days' end
         end
    from onboarding_requirement_steps s
    cross join lateral jsonb_array_elements(s.tasks) t
   where s.version_id = v_ver and s.is_gate
     and not exists (select 1 from onboarding_tasks o
                      where o.id = 'OB-' || replace(v_partner, 'PTR-', '') || '-' || (t.value ->> 'key'));

  v_markets := string_to_array(coalesce(answer_of(app.id, 'apply-markets'), ''), ',');
  insert into partner_markets (partner_id, market_code, state, note)
  select v_partner, m.code, 'requested',
         'Asked for on ' || app.id || '. Approved at the compliance gate, not before.'
    from markets m
   where m.name = any (select trim(x) from unnest(v_markets) x)
  on conflict do nothing;

  insert into partner_contacts (id, partner_id, kind, value, purpose, label, verified, sort_order)
  values (v_partner || '-email', v_partner, 'email', app.email, 'signin', app.contact_name, false, 1),
         (v_partner || '-phone', v_partner, 'phone', app.phone, 'escalation', app.contact_name, false, 2)
  on conflict (id) do nothing;

  insert into partner_lifecycle_events (id, partner_id, from_status, to_status, reason, actor, at)
  values (v_partner || '-accepted', v_partner, null, 'onboarding',
          'Accepted from ' || app.id
            || case when coalesce(trim(p_note), '') = '' then '.' else ': ' || trim(p_note) end,
          v_actor, now());

  update applications
     set state = 'accepted', partner_id = v_partner, last_saved = now()
   where id = app.id;
  return v_partner;
end $function$
;

/* ================================== 9. the night's documents job -- */

/* `lapse_expired_documents`, copied from 20261112700000 (its latest
   definition). The category evidence lapse is unchanged. Added after it:
     - a live seller's onboarding document (`doc-<partner>-<key>`, as
       accept_application files it) older than its version's
       validity_months gets one open 'Expired' follow-up, due in 30 days;
       (not again once the operator has closed one after that upload expired);
     - an open follow-up past its deadline is marked overdue, which flags the
       account and suspends nothing.
   Seeded versions give no document a validity, so the first is empty until
   the operator publishes one. */
create or replace function public.lapse_expired_documents(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare lapsed jsonb; v_expired integer := 0; v_overdue integer := 0;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the marketplace lapses a seller''s documents.';
  end if;

  with done as (
    update public.partner_category_evidence
       set state = 'submitted',
           note  = format('Expired on %s. Renewal requested from the seller; existing listings continue while it is outstanding, new ones are held.',
                          to_char(expires_on, 'FMDD Mon YYYY'))
     where state = 'accepted' and expires_on < p_as_of
    returning id, partner_id, category_id, rule_id, expires_on)
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'partner_id', partner_id,
                    'category_id', category_id, 'rule_id', rule_id, 'expired_on', expires_on)), '[]'::jsonb)
    into lapsed from done;

  insert into public.onboarding_followups
    (audience, partner_id, market, version_id, document_key, document_label, reason, due_on, state, created_by, note)
  select distinct on (x.partner_id, x.key)
         'seller', x.partner_id, x.market, x.version_id, x.key, x.label, 'Expired', p_as_of + 30, 'open',
         'Nightly schedule',
         format('Uploaded %s; valid for %s months.', to_char(x.uploaded_at, 'FMDD Mon YYYY'), x.validity_months)
    from (select p.id as partner_id, p.market, v.ver as version_id, k.key, k.label, k.validity_months, od.uploaded_at
            from public.partners p
            cross join lateral (select public.effective_requirement_version(p.requirement_version_id, 'seller') as ver) v
            join public.requirement_documents_of(v.ver) k on k.validity_months is not null
            join public.onboarding_documents od
              on od.partner_id = p.id and od.id = 'doc-' || p.id || '-' || k.key
           where p.status = 'live' and od.uploaded_at is not null
             and (od.uploaded_at + make_interval(months => k.validity_months))::date < p_as_of) x
   where not exists (select 1 from public.onboarding_followups f
                      where f.partner_id = x.partner_id and f.document_key = x.key and f.state <> 'done')
     /* Closed by the operator after this upload had expired: the desk has
        dealt with it, and the night does not ask again for the same file. */
     and not exists (select 1 from public.onboarding_followups f
                      where f.partner_id = x.partner_id and f.document_key = x.key and f.state = 'done'
                        and f.done_at > x.uploaded_at + make_interval(months => x.validity_months))
   order by x.partner_id, x.key;
  get diagnostics v_expired = row_count;

  update public.onboarding_followups f
     set state = 'overdue'
   where f.state = 'open' and f.due_on < p_as_of;
  get diagnostics v_overdue = row_count;

  return jsonb_build_object('ran_on', p_as_of, 'lapsed', lapsed,
                            'onboarding_expired', v_expired, 'followups_overdue', v_overdue);
end $$;

revoke all on function public.lapse_expired_documents(date) from public, anon, authenticated;

/* ===================================================== 10. self-check -- */

do $$
<<chk>>
declare
  v_n       integer;
  v_m       integer;
  s1        text;
  s2        text;
  v_aud     text;
  v_sel     uuid;
  v_biz     uuid;
  v_shop    uuid;
  v_cur     uuid;
  v_op      uuid;
  v_cons    uuid;
  v_draft   uuid;
  v_step    uuid;
  v_res     jsonb;
  v_mkt     text;
  v_partner text;
  v_ver2    integer;
  v_scope   text[];
  v_lp      record;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.onboarding_requirement_sets') is null
     or to_regclass('public.onboarding_requirement_versions') is null
     or to_regclass('public.onboarding_requirement_steps') is null
     or to_regclass('public.onboarding_requirement_documents') is null
     or to_regclass('public.onboarding_followups') is null
     or to_regclass('public.onboarding_requirement_templates') is null then
    raise exception 'a requirements table is missing';
  end if;
  if has_function_privilege('anon', 'public.publish_requirement_version(uuid,text,boolean,integer)', 'execute')
     or has_function_privilege('anon', 'public.retire_requirement_version(uuid,text)', 'execute')
     or has_function_privilege('anon', 'public.create_requirement_draft(text,text,uuid,text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.stamp_requirement_version()', 'execute') then
    raise exception 'an anonymous caller can change the requirements, or a client can call the stamp';
  end if;
  if not has_function_privilege('anon', 'public.application_requirement_documents(text,text)', 'execute')
     or not has_function_privilege('anon', 'public.resolve_requirement_version(text,text)', 'execute') then
    raise exception 'an applicant cannot read what they are asked for';
  end if;
  select string_agg(x.proname || ' x' || x.n, ', ') into s1 from (
    select p.proname, count(*) as n
      from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
     where ns.nspname = 'public'
       and p.proname in ('accept_application', 'submit_application', 'record_application_document',
                         'open_partner_journey', 'lapse_expired_documents', 'publish_requirement_version',
                         'create_requirement_draft', 'resolve_requirement_version')
     group by p.proname having count(*) > 1) x;
  if s1 is not null then raise exception 'these functions have more than one signature: %', s1; end if;
  if exists (select 1 from pg_constraint c
              where c.conrelid = 'public.application_documents'::regclass and c.contype = 'f'
                and c.confrelid = 'public.application_document_kinds'::regclass) then
    raise exception 'application_documents still ties a document to application_document_kinds';
  end if;
  select count(*) into v_n from pg_policies p
   where p.schemaname = 'public' and p.cmd <> 'SELECT'
     and p.tablename in ('onboarding_gate_ladder', 'onboarding_task_ladder', 'application_document_kinds', 'business_onboarding_ladder');
  if v_n > 0 then raise exception 'an old ladder can still be written (% policies)', v_n; end if;

  /* ---- 1: version 1 of default is today's ladders ---- */
  v_sel  := public.legacy_requirement_version('seller');
  v_biz  := public.legacy_requirement_version('business');
  v_shop := public.legacy_requirement_version('shopper');
  if v_sel is null or v_biz is null or v_shop is null then
    raise exception 'version 1 of default is missing (seller %, business %, shopper %)', v_sel, v_biz, v_shop;
  end if;
  foreach v_aud in array array['seller', 'business', 'shopper'] loop
    if public.resolve_requirement_version(v_aud, 'default') is null then
      raise exception 'nothing is published for % in default', v_aud;
    end if;
  end loop;

  select string_agg(s.key, ',' order by s.key) into s1 from public.onboarding_requirement_steps s where s.version_id = v_sel;
  select string_agg(g.id, ',' order by g.id) into s2 from public.onboarding_gate_ladder g;
  if s1 is distinct from s2 then raise exception 'seller steps % are not the gates %', s1, s2; end if;
  select count(*) into v_n from public.onboarding_gate_ladder g
   where not exists (select 1 from public.onboarding_requirement_steps s
                      where s.version_id = v_sel and s.key = g.id and s.name = g.name and s.sort_order = g.gate_order
                        and s.decided_by = g.owner and s.target_days = g.target_days
                        and s.dual_control = g.dual_control and s.waivable = g.waivable and s.is_gate);
  if v_n > 0 then raise exception '% seller steps differ from their gate', v_n; end if;

  select string_agg(t ->> 'key', ',' order by t ->> 'key') into s1
    from public.onboarding_requirement_steps s cross join lateral jsonb_array_elements(s.tasks) t
   where s.version_id = v_sel;
  select string_agg(t.id, ',' order by t.id) into s2 from public.onboarding_task_ladder t;
  if s1 is distinct from s2 then raise exception 'seller tasks % are not the task ladder %', s1, s2; end if;
  select count(*) into v_n from public.onboarding_task_ladder lt
   where not exists (select 1 from public.onboarding_requirement_steps s cross join lateral jsonb_array_elements(s.tasks) t
                      where s.version_id = v_sel and s.key = lt.gate_id and t ->> 'key' = lt.id
                        and t ->> 'title' = lt.title and t ->> 'detail' = lt.detail
                        and t ->> 'owner' = lt.owner and (t ->> 'days')::integer = lt.days);
  if v_n > 0 then raise exception '% seller tasks differ from the task ladder', v_n; end if;

  select string_agg(k.key || ':' || k.step_key || ':' || k.required || ':' || k.label, ',' order by k.key) into s1
    from public.requirement_documents_of(v_sel) k;
  select string_agg(k.id || ':' || k.gate_id || ':' || k.required || ':' || k.label, ',' order by k.id) into s2
    from public.application_document_kinds k where k.kind_of = 'seller';
  if s1 is distinct from s2 then raise exception 'seller documents differ from application_document_kinds: % / %', s1, s2; end if;

  select string_agg(s.key || ':' || s.name || ':' || s.target_days || ':' || s.is_gate || ':' || s.sort_order, ',' order by s.key) into s1
    from public.onboarding_requirement_steps s where s.version_id = v_biz;
  select string_agg(l.id || ':' || l.name || ':' || coalesce(l.due_days, 30) || ':' || (l.gate_id is not null) || ':' || l.sort_order, ',' order by l.id) into s2
    from public.business_onboarding_ladder l;
  if s1 is distinct from s2 then raise exception 'business steps differ from business_onboarding_ladder: % / %', s1, s2; end if;
  select string_agg(k.key || ':' || k.step_key || ':' || k.required, ',' order by k.key) into s1
    from public.requirement_documents_of(v_biz) k;
  select string_agg(k.id || ':' || l.id || ':' || k.required, ',' order by k.id) into s2
    from public.application_document_kinds k join public.business_onboarding_ladder l on l.gate_id = k.gate_id
   where k.kind_of = 'business';
  if s1 is distinct from s2 then raise exception 'business documents differ from application_document_kinds: % / %', s1, s2; end if;
  select count(*) into v_n from public.application_document_kinds k where k.kind_of in ('seller', 'business');
  select count(*) into v_m from public.onboarding_requirement_documents d where d.version_id in (v_sel, v_biz);
  if v_n <> v_m then raise exception 'version 1 holds % documents and the old list %', v_m, v_n; end if;

  select count(*) into v_n from public.onboarding_requirement_documents d where d.version_id = v_shop;
  if v_n <> 0 then raise exception 'a shopper''s version 1 asks for % documents, and registration asks for none', v_n; end if;

  /* No market set is seeded; templates are not sets. */
  select count(*) into v_n from public.onboarding_requirement_sets s
   where s.market <> 'default' and s.created_by like 'Seeded by 20261201100000%';
  if v_n > 0 then raise exception 'the seed made % market sets', v_n; end if;
  select count(*) into v_n from public.onboarding_requirement_templates t
   where t.content::text not like '%to be confirmed by the operator%' and t.content::text not like '%To be confirmed by the operator%';
  if v_n > 0 then raise exception '% templates give a regulatory reference without saying it is to be confirmed', v_n; end if;

  /* ---- 2: a market without its own published set uses default ---- */
  foreach v_aud in array array['seller', 'business', 'shopper'] loop
    select count(*) into v_n from public.markets m
     where not exists (select 1 from public.onboarding_requirement_sets ms
                         join public.onboarding_requirement_versions mv on mv.set_id = ms.id
                        where ms.audience = v_aud and ms.market = m.code and mv.state = 'published')
       and public.resolve_requirement_version(v_aud, m.code) is distinct from public.resolve_requirement_version(v_aud, 'default');
    if v_n > 0 then raise exception '% markets do not fall back to default for %', v_n, v_aud; end if;
    if public.resolve_requirement_version(v_aud, 'ZZ') is distinct from public.resolve_requirement_version(v_aud, 'default') then
      raise exception 'an unknown market does not fall back to default for %', v_aud;
    end if;
  end loop;

  /* ---- 3 to 7: rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    select pr.id into v_cons from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
    if v_op is null or v_cons is null then
      raise notice 'REQUIREMENTS SELF-CHECK SKIPPED: no operator or shopper profile, so immutability, publishing, follow-ups, persona and in-progress checks did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_cur := public.resolve_requirement_version('seller', 'default');

    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);

    /* 3: a published version, its steps and its documents never change. */
    begin
      update public.onboarding_requirement_versions v set note = 'Self-check' where v.id = v_cur;
      raise exception 'a published version was changed';
    exception when raise_exception then
      if sqlerrm not like '%cannot be changed. Make a new version%' then raise; end if;
    end;
    begin
      update public.onboarding_requirement_steps s set target_days = s.target_days + 1 where s.version_id = v_cur;
      raise exception 'a published version''s step was changed';
    exception when raise_exception then
      if sqlerrm not like '%cannot be changed. Make a new version%' then raise; end if;
    end;
    begin
      insert into public.onboarding_requirement_documents (step_id, version_id, key, label)
      select s.id, s.version_id, 'zz-selfcheck-late', 'Self-check' from public.onboarding_requirement_steps s
       where s.version_id = v_cur order by s.sort_order limit 1;
      raise exception 'a document was added to a published version';
    exception when raise_exception then
      if sqlerrm not like 'Documents are added and changed on a draft%' then raise; end if;
    end;
    begin
      delete from public.onboarding_requirement_versions v where v.id = v_cur;
      raise exception 'a published version was deleted';
    exception when raise_exception then
      if sqlerrm not like '%a version that has been published is kept%' then raise; end if;
    end;

    /* 7 (set-up): an application in progress, stamped with what is published now. */
    select m.code into v_mkt from public.markets m
     where public.resolve_requirement_version('seller', m.code) = v_cur
     order by m.sort_order, m.code limit 1;
    if v_mkt is null then
      raise notice 'REQUIREMENTS SELF-CHECK: no market uses the default seller requirements, so the in-progress check runs on none.';
    else
      insert into public.applications (id, access_code, email, phone, company, contact_name, country, kind, kind_of, state, submitted_on)
      values ('APP-SELFCHECK-RQ', 'SELFCHK', 'selfcheck-rq@example.com', '+000 000', 'Self-check Requirements Ltd',
              'Self Check', v_mkt, 'Retailer', 'seller', 'submitted', now());
      if (select a.requirement_version_id from public.applications a where a.id = 'APP-SELFCHECK-RQ') is distinct from v_cur then
        raise exception 'a new application was not stamped with the published version';
      end if;
      insert into public.application_answers (application_id, field_id, value)
      select 'APP-SELFCHECK-RQ', f.id, 'Self-check' from public.application_fields f
       where f.required and f.kind_of = 'seller';
      insert into public.application_documents (id, application_id, kind_id, name, mime, bytes, path)
      select 'APD-SELFCHECK-RQ-' || k.key, 'APP-SELFCHECK-RQ', k.key, k.key || '.pdf', 'application/pdf', 1024,
             'APP-SELFCHECK-RQ/SELFCHK/' || k.key || '.pdf'
        from public.requirement_documents_of(v_cur) k where k.required and k.condition is null;
    end if;

    /* 4: a draft from the published version, one required document more,
       published: version n+1, the old one retired, audited. */
    /* An operator's draft in progress is set aside (rolled back with the rest). */
    delete from public.onboarding_requirement_versions v
     where v.state = 'draft'
       and v.set_id = (select s.id from public.onboarding_requirement_sets s
                        where s.audience = 'seller' and s.market = 'default');
    v_draft := public.create_requirement_draft('seller', 'default', null, null, 'Self-check draft');
    select v.version into v_ver2 from public.onboarding_requirement_versions v where v.id = v_draft;
    begin
      update public.onboarding_requirement_versions v
         set state = 'published', published_at = now(), published_by = 'Self-check' where v.id = v_draft;
      raise exception 'a draft was published without publish_requirement_version';
    exception when raise_exception then
      if sqlerrm not like 'A draft is published with publish_requirement_version%' then raise; end if;
    end;
    if (select count(*) from public.onboarding_requirement_documents d where d.version_id = v_draft)
       <> (select count(*) from public.onboarding_requirement_documents d where d.version_id = v_cur) then
      raise exception 'the draft is not a copy of the published version';
    end if;
    select s.id into v_step from public.onboarding_requirement_steps s
     where s.version_id = v_draft order by s.sort_order limit 1;
    insert into public.onboarding_requirement_documents (step_id, version_id, key, label, required, validity_months, sort_order)
    values (v_step, v_draft, 'zz-selfcheck-doc', 'Self-check certificate', true, 12, 999);
    update public.onboarding_requirement_versions v set effective_from = current_date + 40 where v.id = v_draft;

    /* Who apply-to-existing should reach: live sellers in every market on default. */
    select array_agg(m.code) into v_scope from public.markets m
     where not exists (select 1 from public.onboarding_requirement_sets ms
                         join public.onboarding_requirement_versions mv on mv.set_id = ms.id
                        where ms.audience = 'seller' and ms.market = m.code and mv.state = 'published');
    select count(*) into v_m from public.partners p
     where p.status = 'live'
       and (coalesce(p.market, public.market_code_of(p.country)) = any (coalesce(v_scope, '{}'::text[]))
            or coalesce(p.market, public.market_code_of(p.country)) is null)
       and not exists (select 1 from public.onboarding_followups f
                        where f.partner_id = p.id and f.document_key = 'zz-selfcheck-doc' and f.state <> 'done');

    v_res := public.publish_requirement_version(v_draft, 'Self-check: one more document', true, 30);

    if (select v.state from public.onboarding_requirement_versions v where v.id = v_draft) <> 'published'
       or (select v.published_by from public.onboarding_requirement_versions v where v.id = v_draft) is null
       or (select v.state from public.onboarding_requirement_versions v where v.id = v_cur) <> 'retired'
       or (select v.retired_at from public.onboarding_requirement_versions v where v.id = v_cur) is null
       or (v_res ->> 'version')::integer <> v_ver2
       or public.resolve_requirement_version('seller', 'default') is distinct from v_draft
       or (select v.effective_from from public.onboarding_requirement_versions v where v.id = v_draft) is distinct from current_date
       or not (v_res ? 'unplaced') or (v_res ->> 'unplaced_included')::boolean is distinct from true then
      raise exception 'publishing did not make the draft version % the published one and retire the last (%)', v_ver2, v_res;
    end if;
    if not exists (select 1 from public.operator_audit_log a
                    where a.object = 'onboarding_requirements:seller:default'
                      and a.action = 'Onboarding requirements published' and a.category = 'Onboarding'
                      and a.after_val like 'version ' || v_ver2 || ': Self-check: one more document%') then
      raise exception 'publishing is not in the audit log';
    end if;
    if exists (select 1 from public.operator_audit_log a
                where a.category = 'Onboarding' and a.object like 'onboarding_followups:%'
                  and a.after_val like '%zz-selfcheck-doc%') then
      raise exception 'publishing wrote an audit line per follow-up as well as its summary';
    end if;
    if jsonb_array_length(v_res -> 'repaper') <> 1 or (v_res -> 'repaper' -> 0 ->> 'key') <> 'zz-selfcheck-doc' then
      raise exception 'publishing did not find exactly the one new required document (%)', v_res;
    end if;
    begin
      update public.onboarding_requirement_versions v set note = 'Self-check' where v.id = v_draft;
      raise exception 'the version just published was changed';
    exception when raise_exception then
      if sqlerrm not like '%cannot be changed. Make a new version%' then raise; end if;
    end;

    /* 5: apply to everyone already approved. */
    if (v_res ->> 'followups')::integer <> v_m
       or (select count(*) from public.onboarding_followups f
            where f.document_key = 'zz-selfcheck-doc' and f.version_id = v_draft and f.state = 'open'
              and f.reason = 'Document needed' and f.due_on = current_date + 30) <> v_m then
      raise exception 'apply-to-existing made % follow-ups for % live sellers (%)', v_res ->> 'followups', v_m, v_res;
    end if;
    if v_m = 0 then
      raise notice 'REQUIREMENTS SELF-CHECK: no live seller in a market on default, so apply-to-existing was proved only to make none.';
    end if;

    /* 7: the application in progress keeps its version, is accepted without
       the new document, and its partner carries the version it applied on. */
    if v_mkt is not null then
      if (select a.requirement_version_id from public.applications a where a.id = 'APP-SELFCHECK-RQ') is distinct from v_cur then
        raise exception 'publishing moved an application in progress to the new version';
      end if;
      v_partner := public.accept_application('APP-SELFCHECK-RQ', 'Self-check');
      if (select p.requirement_version_id from public.partners p where p.id = v_partner) is distinct from v_cur then
        raise exception 'the accepted seller does not carry the version they applied on';
      end if;
      if (select count(*) from public.onboarding_gates g where g.partner_id = v_partner)
         <> (select count(*) from public.onboarding_requirement_steps s where s.version_id = v_cur and s.is_gate)
         or (select count(*) from public.onboarding_tasks t where t.partner_id = v_partner)
         <> (select coalesce(sum(jsonb_array_length(s.tasks)), 0) from public.onboarding_requirement_steps s where s.version_id = v_cur)
         or (select count(*) from public.onboarding_documents d where d.partner_id = v_partner)
         <> (select count(*) from public.application_documents d where d.application_id = 'APP-SELFCHECK-RQ')
         or not exists (select 1 from public.onboarding_gates g
                         where g.partner_id = v_partner and g.gate_order = 1 and g.status = 'current') then
        raise exception 'the accepted seller''s journey is not the one their version describes';
      end if;

      /* And a new application now takes the new version. */
      insert into public.applications (id, access_code, email, phone, company, contact_name, country, kind, kind_of)
      values ('APP-SELFCHECK-RQ2', 'SELFCHK', 'selfcheck-rq2@example.com', '+000 000', 'Self-check Two Ltd',
              'Self Check', v_mkt, 'Retailer', 'seller');
      if (select a.requirement_version_id from public.applications a where a.id = 'APP-SELFCHECK-RQ2') is distinct from v_draft then
        raise exception 'a new application did not take the newly published version';
      end if;
    end if;

    /* The night marks a missed deadline overdue. */
    insert into public.onboarding_followups (audience, partner_id, version_id, document_key, document_label, due_on)
    select 'seller', p.id, v_draft, 'zz-selfcheck-late', 'Self-check', current_date - 1
      from public.partners p order by p.id limit 1;
    if found then
      perform set_config('request.jwt.claims', null, true);
      v_res := public.lapse_expired_documents(current_date);
      if (select f.state from public.onboarding_followups f where f.document_key = 'zz-selfcheck-late') <> 'overdue' then
        raise exception 'the night did not mark a missed deadline overdue (%)', v_res;
      end if;
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    end if;

    /* The night asks for an expired upload once, and not again after the
       operator closes it. On a live seller stamped with the new version
       (whose self-check document is valid for 12 months), holding that
       document uploaded two years ago. */
    select p.id, g.id as gate into v_lp
      from public.partners p join public.onboarding_gates g on g.partner_id = p.id
     where p.status = 'live' order by p.id, g.id limit 1;
    if v_lp.id is null then
      raise notice 'REQUIREMENTS SELF-CHECK: no live seller with a gate, so the expiry re-open check did not run.';
    else
      perform set_config('request.jwt.claims', null, true);
      update public.partners p set requirement_version_id = v_draft where p.id = v_lp.id;
      insert into public.onboarding_documents (id, gate_id, partner_id, name, kind, size, uploaded_by, uploaded_at, sort_order)
      values ('doc-' || v_lp.id || '-zz-selfcheck-doc', v_lp.gate, v_lp.id, 'Self-check certificate', 'PDF', '1 KB',
              'Self-check', now() - interval '2 years', 999)
      on conflict (id) do update set uploaded_at = excluded.uploaded_at;
      delete from public.onboarding_followups f where f.partner_id = v_lp.id and f.document_key = 'zz-selfcheck-doc';
      v_res := public.lapse_expired_documents(current_date);
      if (select count(*) from public.onboarding_followups f
           where f.partner_id = v_lp.id and f.document_key = 'zz-selfcheck-doc' and f.reason = 'Expired' and f.state = 'open') <> 1 then
        raise exception 'the night did not ask for an expired upload (%)', v_res;
      end if;
      update public.onboarding_followups f set state = 'done'
       where f.partner_id = v_lp.id and f.document_key = 'zz-selfcheck-doc';
      v_res := public.lapse_expired_documents(current_date);
      if (select count(*) from public.onboarding_followups f
           where f.partner_id = v_lp.id and f.document_key = 'zz-selfcheck-doc' and f.state <> 'done') <> 0 then
        raise exception 'the night re-opened an expired upload the operator had closed (%)', v_res;
      end if;
    end if;

    /* 6: a shopper reads the published requirements and writes nothing. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_cons, 'role', 'authenticated')::text, true);
    set local role authenticated;
    if (select count(*) from public.onboarding_requirement_versions v where v.state = 'published') = 0 then
      reset role;
      raise exception 'a shopper cannot read the published requirements, so the refusals below prove nothing';
    end if;
    begin
      insert into public.onboarding_requirement_sets (audience, market) values ('shopper', coalesce(v_mkt, 'KE'));
      reset role;
      raise exception 'a shopper made a requirement set';
    exception when raise_exception or insufficient_privilege then
      reset role;
      if sqlstate = 'P0001' and sqlerrm not like 'Only the marketplace%' then raise; end if;
    end;
    set local role authenticated;
    update public.onboarding_requirement_versions v set note = 'Self-check' where v.id = v_draft;
    get diagnostics v_n = row_count;
    if v_n <> 0 then reset role; raise exception 'a shopper changed a version'; end if;
    update public.onboarding_requirement_documents d set label = 'Self-check' where d.version_id = v_draft;
    get diagnostics v_n = row_count;
    if v_n <> 0 then reset role; raise exception 'a shopper changed a document'; end if;
    begin
      perform public.create_requirement_draft('seller', 'default', null, null, 'Self-check');
      reset role;
      raise exception 'a shopper started a draft';
    exception when raise_exception then
      reset role;
      if sqlerrm not like 'Only the marketplace%' then raise; end if;
    end;
    reset role;
    perform set_config('request.jwt.claims', null, true);

    raise exception using errcode = 'ZZ999', message = 'rolling the requirements check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);
end $$;

commit;
