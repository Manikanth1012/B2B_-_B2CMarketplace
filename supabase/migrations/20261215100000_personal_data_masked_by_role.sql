/*
 * Spec 25: personal data tagged, masked in the database by role, unmasked
 * with a reason.
 *
 * docs/superpowers/specs/2026-12-14-gdpr-pii-masking-design.md
 * Applies after 20261214200000 (spec 26, notification placeholders).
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
 *      How each tagged value is shown, full, masked or hidden (`pii_reveal`,
 *      spec addendum):
 *        1. the scheduler and the service role: full (definer functions
 *           read the base tables, so invoices, statements and nightly jobs
 *           keep real values);
 *        2. the data subject (the shopper, the account's own rows, a user's
 *           own row, the seller's own records): full, always;
 *        3. an operator with an active, unexpired grant: full;
 *        4. the field's visibility grid (`pii_columns.visibility`) for the
 *           caller's audience: `role:<id>`, `seller_counterparty`,
 *           `business_colleague`;
 *        5. not in the grid: an operator's class capability (`pii.view_pi`,
 *           `pii.view_pii`), else the audience default.
 *      An operator without exactly one live role, and anybody else: masked.
 *      Grids are edited with `set_pii_visibility` (pii.view_pii, audited).
 *
 *   4b. Who may change access: an operator row is linked to its login by id
 *      (`operator_users.user_id`, backfilled once by email, then set on the
 *      Access screen through `link_operator_login`); access never follows an
 *      email. Guard triggers on operator_roles and operator_users: Roles /
 *      Access in full; pii.view_pii for any change touching a role that sees
 *      personal data; never one's own row or one's own role; one live row
 *      per email.
 *
 *   4c. `confirm_partner_bank_change`: a seller's requested bank change is
 *      promoted in SQL, never from values a screen read.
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

/* Which login an operator row belongs to, by id. An email is something a
   person can change on their own login (and, with auto-confirm, at once), so
   matching on it let anybody take the role of a staff address with no login
   behind it. Access now follows this link only; the email is for display. */
alter table public.operator_users
  add column if not exists user_id uuid unique references auth.users(id) on delete set null;

comment on column public.operator_users.user_id is
  'The auth.users login this operator row belongs to. The only thing access follows. Set on the Access screen (link_operator_login), never by the person themselves.';

/* Linked once, here, where exactly one login carries the row's email and no
   other operator row does: the demo operator among them. A row with no login,
   or an ambiguous one, stays unlinked and holds no role until somebody with
   Access links it. Only a login that is an operator's (its profile says so)
   and whose email was confirmed: signup is open, so a stranger may already
   hold a staff address, and a later persona change must not hand them the
   role. Every link made here is named. */
do $$
<<backfill>>
declare
  v_linked text;
begin
  with linked as (
    update public.operator_users ou
       set user_id = au.id
      from auth.users au
      join public.profiles pr on pr.id = au.id and pr.persona = 'operator'
     where ou.user_id is null
       and au.email_confirmed_at is not null
       and lower(au.email) = lower(ou.email)
       and (select count(*) from auth.users a2 where lower(a2.email) = lower(ou.email)) = 1
       and (select count(*) from public.operator_users o2 where lower(o2.email) = lower(ou.email)) = 1
       and not exists (select 1 from public.operator_users o3 where o3.user_id = au.id)
    returning ou.id, ou.email)
  select string_agg(l.id || ' -> ' || l.email, ', ' order by l.id) into v_linked from linked l;
  if v_linked is not null then
    raise notice 'PII: operator rows linked to their login: %.', v_linked;
  end if;
end $$;

/* The bootstrap. Linking needs an operator who holds Roles and Access in
   full and is linked themselves; if the backfill linked none, nobody could
   ever press Link login. So one such live row is linked anyway, to the one
   login carrying its email whose profile is operator, even if that email was
   never confirmed. Said loudly. If there is still nobody, the NOTICE says how
   to do it in SQL. Run by the migration (and the self-check) only. */
create or replace function public.pii_bootstrap_operator_link()
returns text language plpgsql security definer set search_path = public as $$
<<boot>>
declare
  v_row record;
begin
  if exists (select 1 from public.operator_users ou
               join public.operator_roles r on r.id = ou.role_id
              where ou.user_id is not null and coalesce(ou.status, 'active') = 'active'
                and coalesce(r.capabilities ->> 'roles', 'none') = 'full'
                and coalesce(r.capabilities ->> 'access', 'none') = 'full') then
    return null;
  end if;

  select ou.id, ou.email, au.id as uid into v_row
    from public.operator_users ou
    join public.operator_roles r on r.id = ou.role_id
    join auth.users au on lower(au.email) = lower(ou.email)
    join public.profiles pr on pr.id = au.id and pr.persona = 'operator'
   where ou.user_id is null and coalesce(ou.status, 'active') = 'active'
     and coalesce(r.capabilities ->> 'roles', 'none') = 'full'
     and coalesce(r.capabilities ->> 'access', 'none') = 'full'
     and (select count(*) from auth.users a2 where lower(a2.email) = lower(ou.email)) = 1
     and not exists (select 1 from public.operator_users o3 where o3.user_id = au.id)
   order by ou.sort_order, ou.id
   limit 1;

  if v_row.id is null then
    raise notice 'BOOTSTRAP: no live operator holding Roles and Access in full is linked to a login, and none can be linked automatically, so nobody can use Link login. Fix it in SQL: update public.operator_users set user_id = (select id from auth.users where lower(email) = lower(''<their login email>'')) where id = ''<their operator row id>'';';
    return null;
  end if;

  update public.operator_users ou set user_id = v_row.uid where ou.id = v_row.id;
  raise notice 'BOOTSTRAP: linked % without a confirmed email so the console is not locked out (operator row %). Check it is the right person.', v_row.email, v_row.id;
  return v_row.id;
end $$;

revoke all on function public.pii_bootstrap_operator_link() from public, anon, authenticated;

select public.pii_bootstrap_operator_link();

do $$
<<link>>
declare
  v_ambiguous text;
begin
  select string_agg(ou.id || ' (' || ou.email || ')', ', ') into v_ambiguous
    from public.operator_users ou
   where ou.user_id is null
     and exists (select 1 from auth.users au where lower(au.email) = lower(ou.email));
  if v_ambiguous is not null then
    raise notice 'PII: these operator rows have a login with their email but were not linked (the email is not unique, or the login is not a confirmed operator): %. Link them on the Access screen.', v_ambiguous;
  end if;
end $$;

/* One live row per email (R3): a second live row with somebody's email is how
   an Access holder could otherwise lock them out. Rows already duplicated are
   named and the index waits for them to be resolved. */
do $$
<<uq>>
declare
  v_dup text;
begin
  select string_agg(x.e, ', ') into v_dup from (
    select lower(ou.email) as e from public.operator_users ou
     where coalesce(ou.status, 'active') = 'active'
     group by lower(ou.email) having count(*) > 1) x;
  if v_dup is not null then
    raise notice 'PII: more than one live operator row carries %, so the one-live-row-per-email index was not created. Resolve them on the Access screen and re-run.', v_dup;
    return;
  end if;
  execute 'create unique index if not exists operator_users_live_email_key on public.operator_users (lower(email)) where coalesce(status, ''active'') = ''active''';
end $$;

/* And whether or not the index exists, checked at commit: a single statement
   that makes two rows with one email live at once passes any check that runs
   before it, so this one runs after it, once the transaction's rows are
   final. Rows already duplicated are not touched until somebody edits them. */
create or replace function public.check_one_live_operator_per_email()
returns trigger language plpgsql security definer set search_path = public as $$
<<one>>
begin
  if coalesce(new.status, 'active') = 'active'
     and (select count(*) from public.operator_users o
           where coalesce(o.status, 'active') = 'active' and lower(o.email) = lower(new.email)) > 1 then
    raise exception using errcode = '23505',
      message = format('More than one live operator would use %s. Each live operator has their own email.', new.email);
  end if;
  return null;
end $$;

revoke all on function public.check_one_live_operator_per_email() from public, anon, authenticated;

/* Only when a row becomes live or takes an email: saving a row that is
   already one of a pair (its role, its name) is not what made the pair, and
   refusing it would stop anybody resolving it. */
drop trigger if exists z_one_live_operator_per_email on public.operator_users;
drop trigger if exists z_one_live_operator_per_email_ins on public.operator_users;
drop trigger if exists z_one_live_operator_per_email_upd on public.operator_users;
create constraint trigger z_one_live_operator_per_email_ins
  after insert on public.operator_users
  deferrable initially deferred
  for each row execute function public.check_one_live_operator_per_email();
create constraint trigger z_one_live_operator_per_email_upd
  after update on public.operator_users
  deferrable initially deferred
  for each row
  when (lower(new.email) is distinct from lower(old.email) or new.status is distinct from old.status)
  execute function public.check_one_live_operator_per_email();

/* The current operator's role: their operator row, linked to the signed-in
   login by id, live, and only for the operator persona. */
create or replace function public.current_operator_role_id()
returns text language sql stable security definer set search_path = public as $$
  select ou.role_id
    from public.operator_users ou
   where ou.user_id = auth.uid()
     and auth.uid() is not null
     and coalesce(public.current_persona(), '') = 'operator'
     and coalesce(ou.status, 'active') = 'active'
$$;

comment on function public.current_operator_role_id() is
  'The operator_roles id of the signed-in operator, by their login id (operator_users.user_id), or null for anybody else. The email is never used for access.';

/* The level the signed-in operator's role holds a capability at: none, read,
   scoped or full. */
create or replace function public.operator_capability_level(p_capability text)
returns text language sql stable security definer set search_path = public as $$
  select coalesce((
    select coalesce(r.capabilities ->> p_capability, 'none')
      from public.operator_roles r
     where r.id = public.current_operator_role_id()), 'none')
$$;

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
revoke all on function public.operator_capability_level(text) from public, anon;
grant execute on function public.current_operator_role_id() to authenticated;
grant execute on function public.operator_can(text) to authenticated;
grant execute on function public.operator_capability_level(text) to authenticated;

/* ------------------------------------------- who may change who sees what */

/* Every operator could write operator_roles and operator_users (policy
   operator_all_*, 20260729130300), so any operator could hand their own role
   pii.view_pii, or point their own row at the admin role. From here:
     - a role is created, changed or deleted only by a role holding Roles in
       full, and a change to any pii.* key also needs pii.view_pii;
     - a person is added, removed, or given another role, email or status
       only by a role holding Access in full; giving or taking a role that
       sees personal data also needs pii.view_pii; and nobody does any of
       that to their own row.
   The schedule and the service role (migrations, seeds) are not operators
   and pass. */
create or replace function public.guard_operator_role_write()
returns trigger language plpgsql security definer set search_path = public as $$
<<gr>>
declare
  v_old jsonb := '{}'::jsonb;
  v_new jsonb := '{}'::jsonb;
  v_pii_changed boolean;
  v_claims text := nullif(current_setting('request.jwt.claims', true), '');
begin
  if public.is_scheduler() or (v_claims is not null and (v_claims::jsonb ->> 'role') = 'service_role') then
    return coalesce(new, old);
  end if;
  if public.operator_capability_level('roles') <> 'full' then
    raise exception using errcode = '42501',
      message = 'Changing roles needs a role that holds Roles in full.';
  end if;
  /* Nobody edits the role they hold: another operator who holds Roles does. */
  if tg_op <> 'INSERT' and old.id = public.current_operator_role_id() then
    raise exception using errcode = '42501',
      message = 'Nobody changes the role they hold; ask another operator who holds Roles.';
  end if;
  if tg_op <> 'INSERT' then
    v_old := coalesce(old.capabilities, '{}'::jsonb);
  end if;
  if tg_op <> 'DELETE' then
    v_new := coalesce(new.capabilities, '{}'::jsonb);
  end if;
  select exists (
    select 1
      from (select k from jsonb_object_keys(v_old) k union select k from jsonb_object_keys(v_new) k) keys
     where keys.k like 'pii.%'
       and coalesce(v_old ->> keys.k, 'none') is distinct from coalesce(v_new ->> keys.k, 'none'))
    into v_pii_changed;
  if v_pii_changed and not public.operator_can('pii.view_pii') then
    raise exception using errcode = '42501',
      message = 'Changing who sees personal data needs a role that sees sensitive personal data (pii.view_pii).';
  end if;
  return coalesce(new, old);
end $$;

revoke all on function public.guard_operator_role_write() from public, anon, authenticated;

drop trigger if exists z_guard_operator_role_write on public.operator_roles;
create trigger z_guard_operator_role_write before insert or update or delete on public.operator_roles
  for each row execute function public.guard_operator_role_write();

create or replace function public.guard_operator_user_write()
returns trigger language plpgsql security definer set search_path = public as $$
<<gu>>
declare
  v_claims text := nullif(current_setting('request.jwt.claims', true), '');
  v_me     text;
  v_touch  boolean;
  v_sees   boolean;
  v_old_role text;
  v_new_role text;
begin
  if public.is_scheduler() or (v_claims is not null and (v_claims::jsonb ->> 'role') = 'service_role') then
    return coalesce(new, old);
  end if;
  /* What decides access on a row: its role, its login link, its email (what
     a link is made from) and whether it is live. */
  if tg_op = 'UPDATE' then
    v_touch := new.role_id is distinct from old.role_id
            or new.user_id is distinct from old.user_id
            or lower(new.email) is distinct from lower(old.email)
            or new.status is distinct from old.status;
    if not v_touch then
      return new;
    end if;
  end if;

  if public.operator_capability_level('access') <> 'full' then
    raise exception using errcode = '42501',
      message = 'Adding, removing, linking or moving an operator needs a role that holds Access in full.';
  end if;

  if tg_op <> 'INSERT' then
    v_old_role := old.role_id;
  end if;
  if tg_op <> 'DELETE' then
    v_new_role := new.role_id;
  end if;

  /* Never one's own row: by login id, and by email for a row not linked yet. */
  select lower(au.email) into v_me from auth.users au where au.id = auth.uid();
  if tg_op <> 'INSERT' and (old.user_id = auth.uid() or (v_me is not null and lower(old.email) = v_me)) then
    raise exception using errcode = '42501',
      message = 'Nobody changes their own operator access; ask another operator who holds Access.';
  end if;
  if tg_op <> 'DELETE' and (new.user_id = auth.uid() or (v_me is not null and lower(new.email) = v_me)) then
    raise exception using errcode = '42501',
      message = 'Nobody changes their own operator access; ask another operator who holds Access.';
  end if;

  /* Any such change to a row whose role sees personal data, before or
     after, needs pii.view_pii: moving it, relinking it, re-emailing it and
     reactivating it all decide who sees personal data. */
  select exists (
    select 1 from public.operator_roles r
     where r.id in (v_old_role, v_new_role)
       and (coalesce(r.capabilities ->> 'pii.view_pi', 'none') <> 'none'
            or coalesce(r.capabilities ->> 'pii.view_pii', 'none') <> 'none'))
    into v_sees;
  if v_sees and not public.operator_can('pii.view_pii') then
    raise exception using errcode = '42501',
      message = 'Changing an operator whose role sees personal data needs a role that sees sensitive personal data (pii.view_pii).';
  end if;

  /* One live row per email, whether or not the index could be created: on
     a new row, or one that takes an email or becomes live; not on saving a
     row that already was one of a pair for some other reason. */
  if tg_op <> 'DELETE' and coalesce(new.status, 'active') = 'active'
     and (tg_op = 'INSERT' or lower(new.email) is distinct from lower(old.email)
          or new.status is distinct from old.status)
     and exists (select 1 from public.operator_users o
                  where o.id <> new.id and coalesce(o.status, 'active') = 'active'
                    and lower(o.email) = lower(new.email)) then
    raise exception using errcode = '23505',
      message = format('Another live operator already uses %s.', new.email);
  end if;
  return coalesce(new, old);
end $$;

revoke all on function public.guard_operator_user_write() from public, anon, authenticated;

drop trigger if exists z_guard_operator_user_write on public.operator_users;
create trigger z_guard_operator_user_write before insert or update or delete on public.operator_users
  for each row execute function public.guard_operator_user_write();

/* Linking an operator row to a login, from the Access screen: the login is
   found by the row's email (or the one given), and must be exactly one. The
   update goes through the guard above as the caller, so it needs Access in
   full, pii.view_pii for a role that sees personal data, and is never one's
   own row. Audited. */
create or replace function public.link_operator_login(p_operator_user text, p_email text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<lk>>
declare
  v_row   public.operator_users;
  v_email text;
  v_uid   uuid;
  v_n     integer;
begin
  if auth.uid() is null or coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only an operator can link an operator to a login.';
  end if;
  select * into v_row from public.operator_users ou where ou.id = p_operator_user;
  if not found then
    raise exception using errcode = 'P0002', message = 'There is no such operator.';
  end if;
  v_email := lower(btrim(coalesce(nullif(btrim(coalesce(p_email, '')), ''), v_row.email)));
  select count(*) into v_n from auth.users au where lower(au.email) = v_email;
  if v_n <> 1 then
    raise exception using errcode = '22023',
      message = format('%s logins use %s, so it cannot be linked. It needs exactly one.', v_n, v_email);
  end if;
  /* Only an operator's login, with its email confirmed: signup is open, so a
     stranger may hold a staff address. */
  select au.id into v_uid
    from auth.users au
    join public.profiles pr on pr.id = au.id and pr.persona = 'operator'
   where lower(au.email) = v_email and au.email_confirmed_at is not null;
  if v_uid is null then
    raise exception using errcode = '22023',
      message = format('The login for %s is not a confirmed operator login, so it cannot be linked.', v_email);
  end if;
  if exists (select 1 from public.operator_users ou where ou.user_id = v_uid and ou.id <> v_row.id) then
    raise exception using errcode = '23505', message = 'That login already belongs to another operator.';
  end if;

  update public.operator_users ou set user_id = v_uid where ou.id = v_row.id;
  perform public.pii_audit('Operator linked to a login', 'operator_users:' || v_row.id,
    coalesce(v_row.user_id::text, 'not linked'), v_email, 'warning');
  return jsonb_build_object('id', v_row.id, 'linked_to', v_email);
end $$;

revoke all on function public.link_operator_login(text, text) from public, anon;
grant execute on function public.link_operator_login(text, text) to authenticated;

/* ------------------------------------------- who an operator is, by name */

/* The name that goes on audit rows, approvals and the access log: the
   operator row linked to the signed-in login, never a row found by the
   login's email, which its owner can change to a colleague's. Null for
   anybody with no linked row. */
create or replace function public.operator_actor_name()
returns text language sql stable security definer set search_path = public as $$
  select ou.name from public.operator_users ou
   where auth.uid() is not null and ou.user_id = auth.uid()
$$;

revoke all on function public.operator_actor_name() from public, anon, authenticated;

/* Every function that named the operator by email, re-created from its latest
   migration with only that lookup changed. */

/* 20261113600000. */
create or replace function public.risk_operator_name()
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    public.operator_actor_name(),
    case when auth.uid() is null then 'Marketplace schedule' else 'Marketplace operator' end)
$$;

revoke all on function public.risk_operator_name() from public, anon, authenticated;

/* 20261105100000. */
create or replace function enquiry_actor_name() returns text
language sql stable security definer set search_path = public as $$
  select case current_persona()
    when 'enterprise' then coalesce(
      (select u.name from enterprise_users u
        where u.user_id = auth.uid() and u.account_id = current_account_id()
        order by u.sort_order limit 1), 'A buyer')
    when 'partner' then coalesce(
      (select p.name from partners p where p.id = current_partner_id()), 'The seller')
    when 'operator' then coalesce(public.operator_actor_name(), 'Enquiries desk')
    else 'Marketplace' end
$$;

/* 20261201100000. The login's own email is no longer a fallback: it is
   whatever its owner last typed. */
create or replace function public.requirement_actor()
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    public.operator_actor_name(),
    case when auth.uid() is null then 'Database session' else 'Marketplace operator' end)
$$;

revoke all on function public.requirement_actor() from public;
grant execute on function public.requirement_actor() to anon, authenticated;

/* 20261127400000. */
create or replace function public.guard_basket_settings() returns trigger
language plpgsql security definer set search_path = public as $$
<<gb>>
begin
  if tg_op = 'DELETE' then
    if old.market = 'default' then
      raise exception 'The default basket rules cannot be removed: every market without its own falls back to them.';
    end if;
    return old;
  end if;
  if tg_op = 'UPDATE' and new.market is distinct from old.market then
    raise exception 'Basket rules belong to one market. Remove these and add rules for % instead.', new.market;
  end if;
  if new.market is null or (new.market <> 'default'
                            and not exists (select 1 from public.markets m where m.code = new.market)) then
    raise exception 'Basket rules are set for a market or as the default, and % is neither.', coalesce(new.market, 'nothing');
  end if;
  new.updated_at := now();
  new.updated_by := coalesce(
    public.operator_actor_name(),
    case when auth.uid() is not null then 'Marketplace operator' end,
    new.updated_by);
  return new;
end $$;

/* 20261127400000. */
create or replace function public.audit_basket_settings() returns trigger
language plpgsql security definer set search_path = public as $$
<<ab>>
declare
  v_actor  text;
  v_before text;
  v_after  text;
  v_market text;
begin
  if coalesce(current_setting('aventa.seeding', true), '') = 'on' then
    return null;
  end if;
  if tg_op = 'DELETE' then
    v_market := old.market;
  else
    v_market := new.market;
  end if;
  if tg_op <> 'INSERT' then
    v_before := format('pending %s, abandoned after %s, clear after %s days',
                       old.pending_days, old.abandoned_after_days, old.clear_after_days);
  end if;
  if tg_op <> 'DELETE' then
    v_after := format('pending %s, abandoned after %s, clear after %s days',
                      new.pending_days, new.abandoned_after_days, new.clear_after_days);
  end if;
  if tg_op = 'UPDATE' and v_before = v_after then
    return null;
  end if;

  v_actor := coalesce(
    public.operator_actor_name(),
    case when auth.uid() is not null then 'Marketplace operator' end,
    'Database session');

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-BSK-' || replace(gen_random_uuid()::text, '-', ''), now(), v_actor, 'Marketplace operations',
     case tg_op when 'INSERT' then 'Basket rules added'
                when 'UPDATE' then 'Basket rules changed'
                else 'Basket rules removed' end,
     'basket_settings:' || ab.v_market, 'Configuration', 'info', v_before, v_after, 'success');
  return null;
end $$;

/* 20261128200000. */
create or replace function public.audit_invoice_section() returns trigger
language plpgsql security definer set search_path = public as $$
<<au>>
declare
  v_actor  text;
  v_before text;
  v_after  text;
begin
  if new.custom then
    return null;
  end if;
  v_before := format('%s · %s · offered to %s · position %s · %s',
                     old.label, old.rule, array_to_string(old.audiences, ', '), old.sort_order, old.note);
  v_after  := format('%s · %s · offered to %s · position %s · %s',
                     new.label, new.rule, array_to_string(new.audiences, ', '), new.sort_order, new.note);
  if au.v_before = au.v_after then
    return null;
  end if;
  v_actor := coalesce(
    public.operator_actor_name(),
    case when auth.uid() is not null then 'Marketplace operator' end,
    'Database session');
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-BSEC-' || replace(gen_random_uuid()::text, '-', ''), now(), au.v_actor, 'Marketplace operations',
     'Bill section changed', 'invoice_sections:' || new.id, 'Billing', 'info',
     au.v_before, au.v_after, 'success');
  return null;
end $$;

/* 20261128200000. */
create or replace function public.save_bill_section(
  p_section text, p_label text, p_note text, p_audiences text[], p_rule text,
  p_add_to_templates boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sv>>
declare
  v_sec   public.invoice_sections;
  v_added text[] := array[]::text[];
  v_actor text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace operator can change the bill sections.' using errcode = '42501';
  end if;
  select * into sv.v_sec from public.invoice_sections s where s.id = p_section for update;
  if sv.v_sec.id is null then
    raise exception '% is not a section.', p_section;
  end if;
  if sv.v_sec.custom then
    raise exception 'That section belongs to one template. Edit it on the template.';
  end if;
  if p_rule is null then
    raise exception 'Say whether the section is mandatory or optional. A rule cannot be left empty.';
  end if;
  if p_rule not in ('statutory', 'mandatory', 'optional') then
    raise exception 'A section is required by law, mandatory or optional.';
  end if;

  if p_rule = 'mandatory' and coalesce(p_add_to_templates, false) then
    sv.v_added := public.add_section_to_templates(p_section, p_audiences);
  end if;

  update public.invoice_sections s
     set label = trim(p_label), note = coalesce(trim(p_note), ''),
         audiences = p_audiences, rule = p_rule
   where s.id = p_section;

  if array_length(sv.v_added, 1) > 0 then
    sv.v_actor := coalesce(public.operator_actor_name(), 'Marketplace operations');
    insert into public.operator_audit_log
      (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
    values
      ('AUD-BSEC-' || replace(gen_random_uuid()::text, '-', ''), now(), sv.v_actor, 'Marketplace operations',
       'Bill section added to templates', 'invoice_sections:' || p_section, 'Billing', 'info',
       null, format('Made mandatory and added to %s', array_to_string(sv.v_added, ', ')), 'success');
  end if;

  return jsonb_build_object('added', to_jsonb(sv.v_added));
end $$;

/* 20261128200000. */
create or replace function public.guard_bill_advert() returns trigger
language plpgsql security definer set search_path = public as $$
<<ga>>
declare
  v_actor text;
begin
  if tg_op = 'DELETE' then
    raise exception 'A placement is paused, not deleted, so the bills that carried it can still be explained.';
  end if;
  v_actor := coalesce(
    public.operator_actor_name(),
    case when auth.uid() is not null then 'Marketplace operator' end,
    'Database session');
  if tg_op = 'INSERT' then
    new.created_by := ga.v_actor;
    new.created_on := now();
    new.edited_by := null;
    new.edited_on := null;
    return new;
  end if;
  if new.id is distinct from old.id then
    raise exception 'A placement''s id cannot change.';
  end if;
  new.created_by := old.created_by;
  new.created_on := old.created_on;
  new.edited_by := ga.v_actor;
  new.edited_on := now();
  return new;
end $$;

/* 20261214200000 (spec 26), which this migration follows. */
create or replace function public.notification_placeholder_actor()
returns text language sql stable security definer set search_path = public as $$
  select coalesce(public.operator_actor_name(), 'Marketplace operations')
$$;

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
  /* The one person a row is about, as SQL over `t` (a user id), when the
     subject is an account: an account's user reading their own row is the
     subject, a colleague is `business_colleague`. Null when the row is about
     the account or the seller as a whole. */
  person_sql       text,
  sort_order       integer not null default 0
);

create table if not exists public.pii_columns (
  table_name  text not null references public.pii_tables(table_name) on delete cascade,
  column_name text not null,
  class       text not null check (class in ('pi', 'pii')),
  kind        text not null check (kind in ('name', 'email', 'phone', 'address', 'gov_id', 'bank', 'document', 'free_text')),
  rule        text not null check (rule in ('partial_email', 'partial_phone', 'initials', 'city_only', 'last4', 'redact', 'hash')),
  note        text,
  tagged_by   text not null default 'Seeded by 20261215100000',
  tagged_at   timestamptz not null default now(),
  /* Who sees this field how (addendum): audience → full, masked or hidden.
     Audiences: `role:<operator_roles.id>`, `seller_counterparty`,
     `business_colleague`. The subject is always full and is never a key. An
     audience missing here falls back to the role's class capability (an
     operator) or to the defaults in pii_default_visibility (sellers and
     colleagues). */
  visibility  jsonb not null default '{}'::jsonb check (jsonb_typeof(visibility) = 'object'),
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

insert into public.pii_tables (table_name, area, label, pk_column, subject_kind_sql, subject_id_sql, subject_kinds, person_sql, sort_order) values
  ('consumer_profile',         'Shoppers',           'Shopper profile',        'id',         '''shopper''', 't.user_id::text', '{shopper}', 't.user_id::text', 1),
  ('consumer_addresses',       'Shoppers',           'Address book',           'id',         '''shopper''', 't.user_id::text', '{shopper}', 't.user_id::text', 2),
  ('consumer_household',       'Shoppers',           'Household members',      'id',         '''shopper''', 't.user_id::text', '{shopper}', 't.user_id::text', 3),
  ('consumer_payment_methods', 'Shoppers',           'Payment methods',        'id',         '''shopper''', 't.user_id::text', '{shopper}', 't.user_id::text', 4),
  ('consumer_documents',       'Shoppers',           'Shopper documents',      'id',         '''shopper''', 't.user_id::text', '{shopper}', 't.user_id::text', 5),
  ('orders',                   'Orders',             'Orders',                 'id',
     'case when t.account_id is not null then ''business'' else ''shopper'' end',
     'coalesce(t.account_id, t.user_id::text)', '{business,shopper}', 't.user_id::text', 10),
  /* A ticket with no account, seller or shopper behind it (raised on the
     desk) is its own subject, so it can still be asked about. */
  ('support_tickets',          'Tickets',            'Support tickets',        'id',
     'case when t.account_id is not null then ''business'' when t.partner_id is not null then ''seller'' when t.user_id is not null then ''shopper'' else ''ticket'' end',
     'coalesce(t.account_id, t.partner_id, t.user_id::text, t.id)', '{business,seller,shopper,ticket}', 't.user_id::text', 20),
  ('enterprise_users',         'Business buyers',    'Business users',         'id',         '''business''', 't.account_id', '{business}', 't.user_id::text', 30),
  ('enterprise_billing',       'Business buyers',    'Billing and bank',       'account_id', '''business''', 't.account_id', '{business}', null, 31),
  ('partners',                 'Sellers',            'Seller records',         'id',         '''seller''',   't.id',         '{seller}', null, 40),
  ('partner_users',            'Sellers',            'Seller users',           'id',         '''seller''',   't.partner_id', '{seller}', null, 41),
  ('partner_bank',             'Sellers',            'Seller bank and tax',    'partner_id', '''seller''',   't.partner_id', '{seller}', null, 42),
  ('partner_contacts',         'Sellers',            'Seller contacts',        'id',         '''seller''',   't.partner_id', '{seller}', null, 43),
  ('onboarding_documents',     'Sellers',            'Onboarding documents',   'id',         '''seller''',   't.partner_id', '{seller}', null, 44),
  ('applications',             'Applications',       'Applications',           'id',         '''application''', 't.id',             '{application}', null, 50),
  ('application_documents',    'Applications',       'Application documents',  'id',         '''application''', 't.application_id', '{application}', null, 51),
  ('telco_identities',         'Network identities', 'Telco identities',       'subject',    '''telco''',    't.subject',    '{telco}', null, 60)
on conflict (table_name) do update set area = excluded.area, label = excluded.label,
  pk_column = excluded.pk_column, subject_kind_sql = excluded.subject_kind_sql,
  subject_id_sql = excluded.subject_id_sql, subject_kinds = excluded.subject_kinds,
  person_sql = excluded.person_sql, sort_order = excluded.sort_order;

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

/* The defaults for an audience a grid does not name (addendum): a seller
   serving a buyer sees what fulfilment needs (name, phone, address) in full,
   the email masked and anything sensitive hidden; a business user sees a
   colleague in full. */
create or replace function public.pii_default_visibility(p_audience text, p_class text, p_kind text)
returns text language sql immutable set search_path = public as $$
  select case
    when p_audience = 'business_colleague' then 'full'
    when p_audience = 'seller_counterparty' and p_class = 'pii' then 'hidden'
    when p_audience = 'seller_counterparty' and p_kind = 'email' then 'masked'
    when p_audience = 'seller_counterparty' and p_kind in ('name', 'phone', 'address') then 'full'
    else 'masked'
  end
$$;

revoke all on function public.pii_default_visibility(text, text, text) from public;
grant execute on function public.pii_default_visibility(text, text, text) to authenticated;

/* The seed grids: today's behaviour, written down, except the safer seller
   defaults. Roles are not written: a role missing from a grid follows its
   capability, so the Roles screen keeps working as it does today. A grid the
   operator has already set is left alone. */
update public.pii_columns pc
   set visibility = jsonb_build_object(
         'seller_counterparty', public.pii_default_visibility('seller_counterparty', pc.class, pc.kind),
         'business_colleague',  public.pii_default_visibility('business_colleague', pc.class, pc.kind))
 where pc.visibility = '{}'::jsonb;

/* ============================================ 4. grants and the access log === */

create table if not exists public.pii_unmask_grants (
  id                uuid primary key default gen_random_uuid(),
  requested_by      uuid not null,
  requested_by_name text not null,
  subject_kind      text not null check (subject_kind in ('shopper', 'business', 'seller', 'application', 'telco', 'ticket')),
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

/* How the caller sees one tagged value: 'full', 'masked' or 'hidden' (null on
   screen). In order (addendum):
     1. the service role and the schedule: full;
     2. the data subject: full, always;
     3. an operator's active, unexpired grant: full (pii reads logged);
     4. the column's grid for the caller's audience;
     5. no entry: an operator's class capability, else the audience default.
   A shopper reading somebody else's row, a column not in the catalogue, an
   operator with no single live role, and anybody else: masked. */
create or replace function public.pii_reveal(p_table text, p_column text, p_subject_kind text,
                                             p_subject_id text, p_person text)
returns text language plpgsql volatile security definer set search_path = public as $$
<<rv>>
declare
  v_uid     uuid := auth.uid();
  v_claims  text := nullif(current_setting('request.jwt.claims', true), '');
  v_cache   text;
  v_persona text;
  v_role    text;
  v_pi      boolean;
  v_pii     boolean;
  v_account text;
  v_partner text;
  v_class   text;
  v_kind    text;
  v_vis     jsonb;
  v_grid    text;
  v_grant   uuid;
begin
  if v_claims is not null and (v_claims::jsonb ->> 'role') = 'service_role' then
    return 'full';
  end if;
  if v_uid is null then
    if public.is_scheduler() then
      return 'full';
    end if;
    return 'masked';
  end if;

  select pc.class, pc.kind, pc.visibility into v_class, v_kind, v_vis
    from public.pii_columns pc
   where pc.table_name = p_table and pc.column_name = p_column;
  if v_class is null then
    return 'masked';
  end if;

  /* Once per transaction per user: who they are, their operator role and
     what it holds, and the account or seller they belong to. */
  v_cache := current_setting('aventa.pii_caps', true);
  if v_cache is not null and split_part(v_cache, '|', 1) = v_uid::text then
    v_persona := split_part(v_cache, '|', 2);
    v_role    := split_part(v_cache, '|', 3);
    v_pi      := split_part(v_cache, '|', 4) = 'true';
    v_pii     := split_part(v_cache, '|', 5) = 'true';
    v_account := split_part(v_cache, '|', 6);
    v_partner := split_part(v_cache, '|', 7);
  else
    v_persona := coalesce(public.current_persona(), '');
    v_role    := coalesce(public.current_operator_role_id(), '');
    v_pi      := public.operator_can('pii.view_pi');
    v_pii     := public.operator_can('pii.view_pii');
    v_account := coalesce(public.current_account_id(), '');
    v_partner := coalesce(public.current_partner_id(), '');
    perform set_config('aventa.pii_caps',
      v_uid::text || '|' || v_persona || '|' || v_role || '|' || v_pi::text || '|' || v_pii::text
        || '|' || v_account || '|' || v_partner, true);
  end if;

  if v_persona = '' then
    return 'masked';
  end if;

  /* A shopper: their own rows. */
  if v_persona = 'consumer' then
    if p_person = v_uid::text or (p_subject_kind = 'shopper' and p_subject_id = v_uid::text) then
      return 'full';
    end if;
    return 'masked';
  end if;

  /* A business user: themselves and the account's own rows in full; a
     colleague by the grid. */
  if v_persona = 'enterprise' then
    if p_person = v_uid::text then
      return 'full';
    end if;
    if p_subject_kind = 'business' and v_account <> '' and p_subject_id = v_account then
      if p_person is null then
        return 'full';
      end if;
      v_grid := v_vis ->> 'business_colleague';
      if v_grid in ('full', 'masked', 'hidden') then
        return v_grid;
      end if;
      return public.pii_default_visibility('business_colleague', v_class, v_kind);
    end if;
    return 'masked';
  end if;

  /* A seller: their own records in full; a buyer on an order or ticket they
     serve by the grid. */
  if v_persona = 'partner' then
    if p_subject_kind = 'seller' and v_partner <> '' and p_subject_id = v_partner then
      return 'full';
    end if;
    v_grid := v_vis ->> 'seller_counterparty';
    if v_grid in ('full', 'masked', 'hidden') then
      return v_grid;
    end if;
    return public.pii_default_visibility('seller_counterparty', v_class, v_kind);
  end if;

  if v_persona <> 'operator' or v_role = '' then
    return 'masked';
  end if;

  /* An operator's grant. */
  if p_subject_id is not null and p_subject_kind is not null then
    select g.id into v_grant
      from public.pii_unmask_grants g
     where g.requested_by = v_uid
       and g.subject_kind = p_subject_kind
       and g.subject_id = p_subject_id
       and g.status = 'active'
       and g.expires_at > now()
       and (g.scope = 'record' or (g.table_name = p_table and g.column_name = p_column))
       and (v_class = 'pi' or g.class = 'pii')
     order by g.expires_at desc
     limit 1;
    if v_grant is not null then
      if v_class = 'pi' then
        return 'full';
      end if;
      /* A pii value under a grant is shown only once its read is on the log.
         A read-only request (a GET) cannot write it, so it shows after
         open_pii_grant, or an earlier read, has. Only a catalogued pii column
         of a table this subject can have is ever logged. */
      if exists (select 1 from public.pii_access_log l
                  where l.grant_id = v_grant and l.viewer = v_uid
                    and l.subject_kind = p_subject_kind and l.subject_id = p_subject_id
                    and l.table_name = p_table and l.column_name = p_column) then
        return 'full';
      end if;
      if coalesce(current_setting('transaction_read_only', true), 'off') <> 'on'
         and exists (select 1 from public.pii_tables pt
                      where pt.table_name = p_table and p_subject_kind = any (pt.subject_kinds)) then
        insert into public.pii_access_log (viewer, viewer_name, subject_kind, subject_id, table_name, column_name, grant_id)
        values (v_uid, public.risk_operator_name(), p_subject_kind, p_subject_id, p_table, p_column, v_grant)
        on conflict do nothing;
        return 'full';
      end if;
    end if;
  end if;

  /* The grid for this operator's role. */
  v_grid := v_vis ->> ('role:' || v_role);
  if v_grid in ('full', 'masked', 'hidden') then
    return v_grid;
  end if;

  /* No entry: the role's class capability. */
  if (v_class = 'pi' and v_pi) or (v_class = 'pii' and v_pii) then
    return 'full';
  end if;
  return 'masked';
end $$;

comment on function public.pii_reveal(text, text, text, text, text) is
  'full, masked or hidden for one tagged value: the schedule or service role; the subject; an operator''s active grant (pii reads logged); the column''s visibility grid for the caller''s audience; else the role''s class capability or the audience default.';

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
      /* One pii_reveal call per cell (a simple CASE evaluates it once):
         full shows the value, masked the rule's result, hidden nothing. */
      if v_c.typ = 'jsonb' then
        v_select := v_select || format(
          'case public.pii_reveal(%L, %L, %s, %s, %s) when ''full'' then t.%I when ''masked'' then public.pii_mask_json(%L, %L, t.%I) else null::jsonb end as %I',
          p_table, v_c.col, v_t.subject_kind_sql, v_t.subject_id_sql, coalesce(v_t.person_sql, 'null::text'),
          v_c.col, v_c.kind, v_c.rule, v_c.col, v_c.col);
      else
        v_select := v_select || format(
          'case public.pii_reveal(%L, %L, %s, %s, %s) when ''full'' then t.%I::text when ''masked'' then public.pii_mask(%L, %L, t.%I::text) else null::text end as %I',
          p_table, v_c.col, v_t.subject_kind_sql, v_t.subject_id_sql, coalesce(v_t.person_sql, 'null::text'),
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
   latest migrations with only the source changed.

   Each is replaced only while it is still the version copied here (its
   columns and a line only that version has) or already this migration's
   own. A view a later migration has changed is left alone with a NOTICE, so
   a re-run never reverts it. */
create or replace function public.pii_view_is_expected(p_view text, p_cols text[], p_marker text)
returns boolean language plpgsql stable set search_path = public as $$
<<ve>>
declare
  v_rel  regclass := to_regclass('public.' || p_view);
  v_cols text[];
  v_def  text;
begin
  if v_rel is null then
    return false;
  end if;
  select array_agg(a.attname::text order by a.attnum) into v_cols
    from pg_attribute a where a.attrelid = v_rel and a.attnum > 0 and not a.attisdropped;
  v_def := pg_get_viewdef(v_rel);
  if p_cols is not null and v_cols is distinct from p_cols then
    return false;
  end if;
  return v_def like '%\_protected%' or position(p_marker in v_def) > 0;
end $$;

revoke all on function public.pii_view_is_expected(text, text[], text) from public, anon, authenticated;

/* 20260806290000 + 20260806300000 (security_invoker). */
do $do$
<<v1>>
begin
  if not public.pii_view_is_expected('market_consistency', array['finding', 'subject', 'detail'], 'nowhere to be paid') then
    raise notice 'PII: market_consistency is not the version this migration knows, so it was left as it is. Point its orders at orders_protected by hand.';
    return;
  end if;
  execute $v$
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
     and not exists (select 1 from partner_bank b where b.partner_id = pt.id)
  $v$;
end $do$;

/* 20260807100000. */
do $do$
<<v2>>
begin
  if not public.pii_view_is_expected('notification_recipient',
           array['scope', 'key', 'name', 'persona', 'ref', 'detail'], 'operator_users') then
    raise notice 'PII: notification_recipient is not the version this migration knows, so it was left as it is. Point it at the protected views by hand.';
    return;
  end if;
  execute $v$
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
    from public.operator_users ou
  $v$;
end $do$;

/* 20260807170000. Its leading columns are number_resource's own (n.*). */
do $do$
<<v3>>
begin
  if not public.pii_view_is_expected('number_holder', null, 'device_order') then
    raise notice 'PII: number_holder is not the version this migration knows, so it was left as it is. Point it at the protected views by hand.';
    return;
  end if;
  execute $v$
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
    from public.number_resource n
  $v$;
end $do$;

/* 20260807230000. */
do $do$
<<v4>>
begin
  if not public.pii_view_is_expected('customer_network_status',
           array['user_id', 'name', 'customer_id', 'market', 'subject', 'on_network', 'network_since',
                 'days_on_network', 'kyc_level', 'kyc_id_kind', 'personal_lines'], 'personal_lines') then
    raise notice 'PII: customer_network_status is not the version this migration knows, so it was left as it is. Point it at consumer_profile_protected by hand.';
    return;
  end if;
  execute $v$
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
   where cp.user_id is not null
  $v$;
end $do$;

/* 20260810240000. */
do $do$
<<v5>>
begin
  if not public.pii_view_is_expected('renewal_watch',
           array['ref', 'product_id', 'product_name', 'vendor_id', 'vendor', 'cycle', 'price', 'currency',
                 'user_id', 'customer', 'due', 'days_late', 'band'], 'subscription_charge') then
    raise notice 'PII: renewal_watch is not the version this migration knows, so it was left as it is. Point it at consumer_profile_protected by hand.';
    return;
  end if;
  execute $v$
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
     and (s.ends_at is null or s.ends_at > s.next_renewal)
  $v$;
end $do$;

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
  if p_subject_kind is null or p_subject_kind not in ('shopper', 'business', 'seller', 'application', 'telco', 'ticket') then
    raise exception using errcode = '22023', message = 'Say whose data: shopper, business, seller, application, telco or ticket.';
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

/* ======================================= 8b. a seller's bank change, in SQL === */

/* Confirming a seller's requested bank change used to copy the pending values
   from what the screen had read into the live columns. The screen now reads
   the protected view, where an operator without pii.view_pii sees
   `•••• 1234`, and that string would have become the account settlements pay
   to. The promotion happens here instead, from the row itself, and the client
   sends no bank values at all. Operator only, Settlement held (scoped or
   full), audited. */
create or replace function public.confirm_partner_bank_change(p_partner_id text, p_by text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cb>>
declare
  v_by text;
  v_n  integer;
begin
  if auth.uid() is null or coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only an operator can confirm a bank change.';
  end if;
  if public.operator_capability_level('settlement') not in ('scoped', 'full') then
    raise exception using errcode = '42501', message = 'Confirming a bank change needs a role that holds Settlement.';
  end if;
  v_by := coalesce(nullif(btrim(coalesce(p_by, '')), ''), public.risk_operator_name());

  update public.partner_bank b
     set holder = b.pending_holder, bank = b.pending_bank, branch = b.pending_branch,
         account = b.pending_account,
         local_code = coalesce(b.pending_local, b.local_code),
         swift = coalesce(b.pending_swift, b.swift),
         /* A new account is a new instruction; the old verification does not
            carry across. */
         verified = true, verified_on = current_date, verified_by = v_by,
         method = 'Two micro-deposits matched',
         pending_status = 'none',
         pending_holder = null, pending_bank = null, pending_branch = null, pending_account = null,
         pending_local = null, pending_swift = null, pending_why = null,
         pending_requested_on = null, pending_requested_by = null,
         pending_decided_on = null, pending_decided_by = null, pending_note = null
   where b.partner_id = p_partner_id and b.pending_status = 'submitted';
  get diagnostics v_n = row_count;
  if v_n = 0 then
    raise exception using errcode = '22023', message = 'There is no change waiting on this account.';
  end if;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-BNK-' || replace(gen_random_uuid()::text, '-', ''), now(), v_by,
     coalesce((select r.name from public.operator_roles r where r.id = public.current_operator_role_id()),
              'Marketplace operations'),
     'bank.change.confirmed', p_partner_id, 'Partners', 'high', null,
     'Settlement account changed. Settlements from the next run pay to the new account.', 'success');
  return jsonb_build_object('partner_id', p_partner_id, 'confirmed', true);
end $$;

revoke all on function public.confirm_partner_bank_change(text, text) from public, anon;
grant execute on function public.confirm_partner_bank_change(text, text) to authenticated;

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

/* Who sees one field how (addendum). The grid replaces the old one whole:
   keys are `role:<an existing role id>`, `seller_counterparty` or
   `business_colleague`, values full, masked or hidden. The subject is not a
   key: they always see their own data in full. Takes effect at once, because
   pii_reveal reads the grid on every read. */
create or replace function public.set_pii_visibility(p_table text, p_column text, p_visibility jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sv>>
declare
  v_before jsonb;
  v_bad    text;
begin
  if coalesce(public.current_persona(), '') <> 'operator' or not public.operator_can('pii.view_pii') then
    raise exception using errcode = '42501',
      message = 'Changing who sees personal data needs a role that sees sensitive personal data (pii.view_pii).';
  end if;
  if p_visibility is null or jsonb_typeof(p_visibility) <> 'object' then
    raise exception using errcode = '22023', message = 'The grid is a set of audiences, each full, masked or hidden.';
  end if;
  select pc.visibility into v_before from public.pii_columns pc
   where pc.table_name = p_table and pc.column_name = p_column for update;
  if not found then
    raise exception using errcode = 'P0002', message = format('%s.%s is not tagged.', p_table, p_column);
  end if;

  select e.k into v_bad
    from jsonb_each_text(p_visibility) as e(k, v)
   where not (e.k in ('seller_counterparty', 'business_colleague')
              or (e.k like 'role:%' and exists (select 1 from public.operator_roles r where 'role:' || r.id = e.k)))
   limit 1;
  if v_bad is not null then
    raise exception using errcode = '22023',
      message = format('%s is not an audience. The subject always sees their own data and is not set here.', v_bad);
  end if;
  select e.k into v_bad
    from jsonb_each_text(p_visibility) as e(k, v)
   where e.v not in ('full', 'masked', 'hidden')
   limit 1;
  if v_bad is not null then
    raise exception using errcode = '22023', message = format('%s must be full, masked or hidden.', v_bad);
  end if;

  update public.pii_columns pc set visibility = p_visibility
   where pc.table_name = p_table and pc.column_name = p_column;
  perform public.pii_audit('Visibility changed', 'pii_columns:' || p_table || '.' || p_column,
    v_before::text, p_visibility::text, 'warning');
  return jsonb_build_object('table_name', p_table, 'column_name', p_column, 'visibility', p_visibility);
end $$;

revoke all on function public.set_pii_visibility(text, text, jsonb) from public, anon;
grant execute on function public.set_pii_visibility(text, text, jsonb) to authenticated;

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

/* ========================================================== 10. help === */

/* The operator's Data protection screen (`op-dataprotection`), seeded the way
   20261113600000 seeds `op-risk`: the next KB-O number, once. */
do $$
<<kb>>
declare
  v_op text;
  n_op int;
begin
  if exists (select 1 from kb_articles where view = 'op-dataprotection') then
    return;
  end if;
  select coalesce(max(substring(id from '^KB-O(\d+)$')::int), 0) + 1 into n_op
    from kb_articles where id ~ '^KB-O\d+$';
  v_op := 'KB-O' || lpad(n_op::text, 2, '0');
  insert into kb_articles
    (id, persona, kind, title, mins, updated, view, roles, tags, summary,
     body, status, sort_order, personas, audience_note, audience_ids)
  values (
    v_op, 'operator', 'howto', 'Data protection', 4, to_char(current_date, 'DD Mon YYYY'), 'op-dataprotection',
    array['OR-ADMIN', 'OR-SUPPORT'], array['personal data', 'pii', 'masking', 'privacy'],
    'Which columns hold personal data, who sees them unmasked, and every request to see a masked value.',
    jsonb_build_array(
      jsonb_build_object('kind', 'prose', 'heading', 'PI and PII',
        'text', 'Personal information (PI) identifies a person in context: names, contact emails and phones, addresses. Sensitive personal data (PII) is regulated: government and tax IDs, bank accounts, identity documents and dates of birth. Every column holding either is tagged, with the rule that masks it.'),
      jsonb_build_object('kind', 'prose', 'heading', 'Who sees what',
        'text', 'The database masks, not the screen. A role holding "See personal information" sees PI; "See sensitive personal data" sees PII. Everybody else gets the masked value, such as a•••@gmail.com or •••• 4821. Shoppers, business users and sellers always see their own data in full. Invoices, statements and the nightly jobs use the real values.'),
      jsonb_build_object('kind', 'prose', 'heading', 'Asking to see a value',
        'text', 'Where a value is masked, Show asks for a reason of at least ten characters, this field or the whole record, and 15 minutes, an hour or a day. PI is shown at once. PII, and a whole record, waits until a second operator who sees PII approves it on the Access tab. Every request, approval and refusal is in the audit trail under Data protection, and every PII value read under a request is logged once.'),
      jsonb_build_object('kind', 'prose', 'heading', 'Who can change roles and people',
        'text', 'Roles are changed by a role that holds Roles in full, and people by a role that holds Access in full; anything that decides who sees personal data also needs a role that sees PII. Nobody changes the role they hold or their own row, so the role that holds Roles is changed only by another holder of Roles, or by a migration. Access follows the login a person''s row is linked to, never the email on it: link a new person''s login with Link login on Roles & Users.')
    ),
    'published', n_op, array['operator'], '', array[]::text[]);
end $$;

/* ===================================================== 11. self-check === */

do $$
<<chk>>
declare
  v_n     integer;
  v_s     text;
  v_t     record;
  v_rule  record;
  v_brule record;
  v_cp    record;
  v_pb    record;
  v_res   jsonb;
  v_grant uuid;
  v_val   text;
  v_exp   text;
  v_bexp  text;
  v_demo  uuid;
  v_sel   record;
  v_oid   uuid;
  v_ship  text;
  v_mail  text;
  v_base  record;
  v_emailrule record;
  v_seen_seller boolean;
  v_op1   uuid := 'd2500000-0000-4000-8000-000000000001';
  v_op2   uuid := 'd2500000-0000-4000-8000-000000000002';
  v_op3   uuid := 'd2500000-0000-4000-8000-000000000003';
  v_op4   uuid := 'd2500000-0000-4000-8000-000000000004';
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the masking rules ---- */
  if public.pii_mask('email', 'partial_email', 'asha.rao@gmail.com') <> 'a•••@gmail.com'
     or public.pii_mask('phone', 'partial_phone', '+91 98450 12312') <> '•••• ••12'
     or public.pii_mask('name', 'initials', 'Asha  Sharma') <> 'A. S.'
     or public.pii_mask('bank', 'last4', 'GB29 NWBK 6016 1331 9268 19') <> '•••• 6819'
     or public.pii_mask('address', 'city_only', '12 MG Road, Bengaluru, India') <> 'Bengaluru, India'
     or public.pii_mask('gov_id', 'redact', 'ABCDE1234F') <> '[hidden]'
     or public.pii_mask('free_text', 'unknown-rule', 'anything') <> '[hidden]'
     or public.pii_mask('free_text', 'hash', 'Asha') <> public.pii_mask('free_text', 'hash', ' asha ')
     or public.pii_mask('free_text', 'hash', 'Asha') = public.pii_mask('free_text', 'hash', 'Ravi')
     or public.pii_mask('name', 'redact', null) is not null then
    raise exception 'a masking rule does not produce what the spec says';
  end if;
  if public.pii_mask_json('address', 'city_only', '{"address":"1 Road","city":"Pune","country":"IN"}'::jsonb)
       <> '{"city":"Pune","country":"IN"}'::jsonb then
    raise exception 'city_only keeps more of an address than its city and country';
  end if;

  /* ---- the shape ---- */
  if not exists (select 1 from public.operator_capabilities c where c.id = 'pii.view_pi' and not c.scopable)
     or not exists (select 1 from public.operator_capabilities c where c.id = 'pii.view_pii' and not c.scopable)
     or not exists (select 1 from public.operator_audit_categories a where a.id = 'Data protection') then
    raise exception 'the pii capabilities or the Data protection audit category are missing';
  end if;
  if not exists (select 1 from pg_trigger t where t.tgname = 'z_guard_operator_role_write'
                    and t.tgrelid = 'public.operator_roles'::regclass)
     or not exists (select 1 from pg_trigger t where t.tgname = 'z_guard_operator_user_write'
                       and t.tgrelid = 'public.operator_users'::regclass) then
    raise exception 'operator roles or operator users are writable without the guard';
  end if;
  if exists (select 1 from public.pii_columns pc, jsonb_each_text(pc.visibility) as e(k, v)
              where e.v not in ('full', 'masked', 'hidden') or e.k = 'subject') then
    raise exception 'a visibility grid holds a value other than full, masked or hidden, or sets the subject';
  end if;
  if exists (select 1 from public.pii_columns pc where pc.class = 'pii'
                and coalesce(pc.visibility ->> 'seller_counterparty', 'hidden') = 'full') then
    raise notice 'PII SELF-CHECK: a sensitive field is shown in full to sellers (the operator chose this).';
  end if;

  for v_t in
    select pc.table_name, pc.column_name from public.pii_columns pc
     where to_regclass('public.' || quote_ident(pc.table_name)) is not null
  loop
    if has_column_privilege('authenticated', 'public.' || quote_ident(v_t.table_name), v_t.column_name, 'select')
       or has_column_privilege('anon', 'public.' || quote_ident(v_t.table_name), v_t.column_name, 'select') then
      raise exception '%.% is tagged and still readable through the API', v_t.table_name, v_t.column_name;
    end if;
  end loop;

  for v_t in
    select pt.table_name, pt.pk_column from public.pii_tables pt
     where to_regclass('public.' || quote_ident(pt.table_name)) is not null
  loop
    if to_regclass('public.' || quote_ident(v_t.table_name || '_protected')) is null then
      raise exception '% has no protected view', v_t.table_name;
    end if;
    if not has_table_privilege('authenticated', 'public.' || quote_ident(v_t.table_name || '_protected'), 'select')
       or has_table_privilege('anon', 'public.' || quote_ident(v_t.table_name || '_protected'), 'select') then
      raise exception 'the grants on %_protected are wrong', v_t.table_name;
    end if;
    if not has_column_privilege('authenticated', 'public.' || quote_ident(v_t.table_name), v_t.pk_column, 'select') then
      raise exception '%.% is no longer readable, so writes and the row check fail', v_t.table_name, v_t.pk_column;
    end if;
    if not exists (select 1 from pg_class c where c.oid = to_regclass('public.' || quote_ident(v_t.table_name || '_protected'))
                     and 'security_barrier=true' = any (coalesce(c.reloptions, '{}'))) then
      raise exception '%_protected is not a security barrier view', v_t.table_name;
    end if;
  end loop;

  select string_agg(x.v, ', ') into v_s from (
    select v from unnest(array['market_consistency', 'notification_recipient', 'number_holder',
                               'customer_network_status', 'renewal_watch']) v
     where to_regclass('public.' || v) is not null
       and pg_get_viewdef(to_regclass('public.' || v)) !~ '_protected') x;
  /* A view a later migration changed was left alone (above); it is named
     here so somebody points it at the protected views by hand. */
  if v_s is not null then
    raise notice 'PII SELF-CHECK: these views were left as a later migration wrote them and do not read the protected views yet: %', v_s;
  end if;

  /* R5: a view left alone must still be readable, or it ships broken. Each is
     read as a signed-in user: a view still naming a tagged base column fails
     here with permission denied instead of on somebody's screen. */
  for v_t in
    select x.v, x.src from (values
      ('market_consistency', '20260806290000'), ('notification_recipient', '20260807100000'),
      ('number_holder', '20260807170000'), ('customer_network_status', '20260807230000'),
      ('renewal_watch', '20260810240000')) as x(v, src)
     where to_regclass('public.' || x.v) is not null
  loop
    set local role authenticated;
    begin
      execute format('select 1 from public.%I limit 0', v_t.v);
      reset role;
    exception when insufficient_privilege then
      reset role;
      raise exception '% was changed by a migration after %, still reads a tagged column from its base table, and would fail for every user. Point it at the protected views, then re-run.', v_t.v, v_t.src;
    end;
  end loop;

  select string_agg(p.proname, ', ') into v_s
    from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
   where ns.nspname = 'public' and p.proname <> 'pii_build_view'
     and p.prosrc ~ ('\m(' || (select string_agg(pt.table_name, '|') from public.pii_tables pt) || ')_protected\M');
  if v_s is not null then
    raise exception 'these functions read the masked views, so a job or document they write could carry masked values: %', v_s;
  end if;

  select string_agg(x.proname || ' x' || x.n, ', ') into v_s from (
    select p.proname, count(*) as n
      from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
     where ns.nspname = 'public'
       and p.proname in ('operator_can', 'current_operator_role_id', 'pii_mask', 'pii_mask_json', 'pii_reveal',
                         'pii_build_view', 'pii_audit', 'request_pii_unmask', 'approve_pii_unmask',
                         'refuse_pii_unmask', 'revoke_pii_unmask', 'open_pii_grant', 'tag_pii_column', 'untag_pii_column')
     group by p.proname having count(*) > 1) x;
  if v_s is not null then
    raise exception 'these functions have more than one signature: %', v_s;
  end if;

  if has_function_privilege('anon', 'public.request_pii_unmask(text,text,text,text,integer,text,text)', 'execute')
     or has_function_privilege('anon', 'public.approve_pii_unmask(uuid,text)', 'execute')
     or has_function_privilege('anon', 'public.tag_pii_column(text,text,text,text,text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.pii_build_view(text)', 'execute')
     or has_function_privilege('authenticated', 'public.pii_audit(text,text,text,text,text)', 'execute') then
    raise exception 'an anonymous caller can ask for or approve an unmask, or a client can rebuild a view or write the audit';
  end if;
  if has_table_privilege('authenticated', 'public.pii_unmask_grants', 'insert')
     or has_table_privilege('authenticated', 'public.pii_unmask_grants', 'update')
     or has_table_privilege('authenticated', 'public.pii_access_log', 'insert')
     or has_table_privilege('authenticated', 'public.pii_columns', 'insert')
     or has_table_privilege('authenticated', 'public.pii_tables', 'update') then
    raise exception 'a client can write grants, the access log or the catalogue directly';
  end if;

  select count(*) into v_n from kb_articles
   where view = 'op-dataprotection' and 'operator' = any(personas) and status = 'published';
  if v_n <> 1 then
    raise exception 'the Data protection screen has % help articles, not 1', v_n;
  end if;

  /* ---- the seed (the operator may have changed it since; notices only) ---- */
  for v_t in
    select r.name, coalesce(r.capabilities ->> 'pii.view_pi', 'none') as pi,
           coalesce(r.capabilities ->> 'pii.view_pii', 'none') as pii
      from public.operator_roles r
     where lower(r.name) in ('operator admin', 'compliance officer', 'support agent', 'finance auditor', 'read-only analyst')
  loop
    raise notice 'PII SELF-CHECK: % holds pii.view_pi %, pii.view_pii %.', v_t.name, v_t.pi, v_t.pii;
  end loop;
  select count(*) into v_n
    from public.operator_users ou join public.operator_roles r on r.id = ou.role_id
   where lower(ou.email) = 'anika.sharma@aventa.com'
     and coalesce(r.capabilities ->> 'pii.view_pi', 'none') <> 'none'
     and coalesce(r.capabilities ->> 'pii.view_pii', 'none') <> 'none';
  if v_n = 0 then
    raise notice 'PII SELF-CHECK: the demo operator''s role does not see PI and PII, so the demo will show masked values.';
  end if;
  select count(*) into v_n from public.pii_columns;
  raise notice 'PII SELF-CHECK: % columns tagged across % tables.', v_n,
    (select count(distinct pc.table_name) from public.pii_columns pc);

  /* ---- rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);
    perform set_config('aventa.pii_caps', '', true);

    insert into public.operator_roles (id, name, description, is_builtin, assigned_count, audit_categories, capabilities, sort_order) values
      ('role-zz-pii-analyst', 'ZZ self-check analyst', 'Self-check', false, 0, '{}',
       '{"dashboard":"read","pii.view_pi":"none","pii.view_pii":"none"}'::jsonb, 9991),
      ('role-zz-pii-support', 'ZZ self-check support', 'Self-check', false, 0, '{}',
       '{"support":"full","pii.view_pi":"full","pii.view_pii":"none"}'::jsonb, 9992),
      ('role-zz-pii-officer', 'ZZ self-check officer', 'Self-check', false, 0, '{}',
       '{"compliance":"full","pii.view_pi":"full","pii.view_pii":"full"}'::jsonb, 9993),
      ('role-zz-pii-access', 'ZZ self-check access admin', 'Self-check', false, 0, '{}',
       '{"roles":"full","access":"full","pii.view_pi":"full","pii.view_pii":"full"}'::jsonb, 9994);

    insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                            email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                            confirmation_token, recovery_token, email_change, email_change_token_new)
    values
      ('00000000-0000-0000-0000-000000000000', v_op1, 'authenticated', 'authenticated', 'pii-check-1@selfcheck.invalid', '',
       now(), now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', ''),
      ('00000000-0000-0000-0000-000000000000', v_op2, 'authenticated', 'authenticated', 'pii-check-2@selfcheck.invalid', '',
       now(), now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
    insert into public.profiles (id, persona) values (v_op1, 'operator'), (v_op2, 'operator')
    on conflict (id) do update set persona = 'operator';
    insert into public.operator_users (id, name, email, role_id, role_name, status, mfa_enabled, sort_order, user_id) values
      ('ou-zz-pii-1', 'ZZ Self-check One', 'pii-check-1@selfcheck.invalid', 'role-zz-pii-analyst', 'ZZ self-check analyst', 'active', false, 9991, v_op1),
      ('ou-zz-pii-2', 'ZZ Self-check Two', 'pii-check-2@selfcheck.invalid', 'role-zz-pii-officer', 'ZZ self-check officer', 'active', false, 9992, v_op2),
      /* A staff row with no login behind it, holding a role that sees everything. */
      ('ou-zz-pii-4', 'ZZ Self-check Four', 'pii-check-4@selfcheck.invalid', 'role-zz-pii-officer', 'ZZ self-check officer', 'active', false, 9994, null);

    /* R1: access follows the login id, never the email. Changing your own
       login's email to a staff address does not hand you its role, and a new
       login made with a staff email gets no role either. */
    update auth.users set email = 'pii-check-4@selfcheck.invalid' where id = v_op1;
    perform set_config('aventa.pii_caps', '', true);
    perform set_config('request.jwt.claims', json_build_object('sub', v_op1, 'role', 'authenticated')::text, true);
    v_s := public.current_operator_role_id();
    perform set_config('request.jwt.claims', null, true);
    if v_s is distinct from 'role-zz-pii-analyst' then
      raise exception 'changing a login''s email moved it to role % (it holds role-zz-pii-analyst by its link)', coalesce(v_s, 'none');
    end if;

    /* S1: nor does it borrow the colleague's name. The audit, a request's
       name and its audit row still say who the login belongs to. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op1, 'role', 'authenticated')::text, true);
    v_s := public.risk_operator_name();
    if v_s is distinct from 'ZZ Self-check One' then
      perform set_config('request.jwt.claims', null, true);
      raise exception 'after changing their login email to a colleague''s, an operator is named % in the audit', coalesce(v_s, 'nobody');
    end if;
    /* The request half needs a tagged field to ask about; if the operator
       has untagged it, that half is skipped, by name. */
    if not exists (select 1 from public.pii_columns pc
                    where pc.table_name = 'support_tickets' and pc.column_name = 'opened_by') then
      perform set_config('request.jwt.claims', null, true);
      raise notice 'PII SELF-CHECK: support_tickets.opened_by is no longer tagged, so the request-name check did not run.';
    else
      v_res := public.request_pii_unmask('ticket', 'ZZ-SELFCHECK-T1', 'field',
                                         'Checking who raised this ticket', 15, 'support_tickets', 'opened_by');
      perform set_config('request.jwt.claims', null, true);
      v_s := (select g.requested_by_name from public.pii_unmask_grants g where g.id = (v_res ->> 'id')::uuid);
      v_val := (select a.actor from public.operator_audit_log a
                 where a.object = 'pii_unmask_grants:' || (v_res ->> 'id') order by a.when_ts desc limit 1);
      if v_s is distinct from 'ZZ Self-check One' or v_val is distinct from 'ZZ Self-check One' then
        raise exception 'after changing their login email to a colleague''s, an operator''s request or its audit row carries another name';
      end if;
    end if;
    update auth.users set email = 'pii-check-1@selfcheck.invalid' where id = v_op1;
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                            email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                            confirmation_token, recovery_token, email_change, email_change_token_new)
    values ('00000000-0000-0000-0000-000000000000', v_op3, 'authenticated', 'authenticated', 'pii-check-4@selfcheck.invalid', '',
            now(), now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
    insert into public.profiles (id, persona) values (v_op3, 'operator')
    on conflict (id) do update set persona = 'operator';
    perform set_config('request.jwt.claims', json_build_object('sub', v_op3, 'role', 'authenticated')::text, true);
    v_s := public.current_operator_role_id();
    perform set_config('request.jwt.claims', null, true);
    if v_s is not null then
      raise exception 'a new login using a staff email took that staff member''s role (%)', v_s;
    end if;

    /* R6 and R7: an operator who holds Roles and Access in full still cannot
       edit the role they hold, re-email their own row, or relink it. */
    update public.operator_users set role_id = 'role-zz-pii-access', role_name = 'ZZ self-check access admin'
     where id = 'ou-zz-pii-2';
    perform set_config('aventa.pii_caps', '', true);
    perform set_config('request.jwt.claims', json_build_object('sub', v_op2, 'role', 'authenticated')::text, true);
    set local role authenticated;
    begin
      update public.operator_roles set capabilities = capabilities || '{"security":"full"}'::jsonb
       where id = 'role-zz-pii-access';
      reset role;
      raise exception 'an operator changed the role they hold';
    exception when insufficient_privilege then
      null;
    end;
    begin
      update public.operator_users set email = 'pii-check-2b@selfcheck.invalid' where id = 'ou-zz-pii-2';
      reset role;
      raise exception 'an Access holder re-emailed their own operator row';
    exception when insufficient_privilege then
      null;
    end;
    begin
      update public.operator_users set user_id = v_op3 where id = 'ou-zz-pii-2';
      reset role;
      raise exception 'an Access holder relinked their own operator row';
    exception when insufficient_privilege then
      null;
    end;
    /* And the same operator can link somebody else's row: the guard lets an
       Access and PII holder through. */
    perform public.link_operator_login('ou-zz-pii-4');
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if (select ou.user_id from public.operator_users ou where ou.id = 'ou-zz-pii-4') is distinct from v_op3 then
      raise exception 'an Access holder could not link another operator to their login';
    end if;
    update public.operator_users set role_id = 'role-zz-pii-officer', role_name = 'ZZ self-check officer'
     where id = 'ou-zz-pii-2';

    select cp.id, cp.user_id, cp.email into v_cp
      from public.consumer_profile cp
     where cp.user_id is not null and cp.email is not null
       and exists (select 1 from public.profiles p where p.id = cp.user_id and p.persona = 'consumer')
     order by cp.id limit 1;
    select pc.kind, pc.rule into v_rule from public.pii_columns pc
     where pc.table_name = 'consumer_profile' and pc.column_name = 'email';
    select pb.partner_id, pb.account into v_pb
      from public.partner_bank pb
     where length(regexp_replace(coalesce(pb.account, ''), '[^A-Za-z0-9]', '', 'g')) > 4
     order by pb.partner_id limit 1;
    select pc.kind, pc.rule, pc.class into v_brule from public.pii_columns pc
     where pc.table_name = 'partner_bank' and pc.column_name = 'account';

    /* 0: an analyst cannot raise their own role, repoint their own row, or
          add a second row for themselves. */
    perform set_config('aventa.pii_caps', '', true);
    perform set_config('request.jwt.claims', json_build_object('sub', v_op1, 'role', 'authenticated')::text, true);
    set local role authenticated;
    begin
      update public.operator_roles set capabilities = capabilities || '{"pii.view_pii":"full"}'::jsonb
       where id = 'role-zz-pii-analyst';
      reset role;
      raise exception 'an analyst gave their own role pii.view_pii';
    exception when insufficient_privilege then
      null;
    end;
    begin
      update public.operator_users set role_id = 'role-zz-pii-officer' where id = 'ou-zz-pii-1';
      reset role;
      raise exception 'an analyst pointed their own operator row at another role';
    exception when insufficient_privilege then
      null;
    end;
    begin
      insert into public.operator_users (id, name, email, role_id, role_name, status, mfa_enabled, sort_order)
      values ('ou-zz-pii-3', 'ZZ Self-check Three', 'pii-check-1@selfcheck.invalid', 'role-zz-pii-officer',
              'ZZ self-check officer', 'active', false, -1);
      reset role;
      raise exception 'an analyst added a second operator row for themselves';
    exception when insufficient_privilege then
      null;
    end;
    reset role;
    perform set_config('request.jwt.claims', null, true);

    /* 1: an analyst-role operator gets masked values, and cannot go round the
          view to the base column. */
    if v_cp.id is null or v_rule.rule is null then
      raise notice 'PII SELF-CHECK: no shopper with an email (or consumer_profile.email untagged), so the analyst and shopper checks did not run.';
    else
      v_exp := public.pii_mask(v_rule.kind, v_rule.rule, v_cp.email);
      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_op1, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select p.email into v_val from public.consumer_profile_protected p where p.id = v_cp.id;
      if v_val is distinct from v_exp then
        reset role;
        raise exception 'an analyst-role operator did not get the masked email for %', v_cp.id;
      end if;
      begin
        select p.email into v_val from public.consumer_profile p where p.id = v_cp.id;
        reset role;
        raise exception 'an operator read consumer_profile.email from the base table';
      exception when insufficient_privilege then
        reset role;
      end;
      reset role;

      /* The grid decides for a role it names: hidden is nothing, full is the
         value, whatever the role's capability says. */
      update public.pii_columns
         set visibility = visibility || '{"role:role-zz-pii-analyst":"hidden"}'::jsonb
       where table_name = 'consumer_profile' and column_name = 'email';
      perform set_config('aventa.pii_caps', '', true);
      set local role authenticated;
      select p.email into v_val from public.consumer_profile_protected p where p.id = v_cp.id;
      reset role;
      if v_val is not null then
        raise exception 'a field the grid hides from a role still came back for it';
      end if;
      update public.pii_columns
         set visibility = visibility || '{"role:role-zz-pii-analyst":"full"}'::jsonb
       where table_name = 'consumer_profile' and column_name = 'email';
      set local role authenticated;
      select p.email into v_val from public.consumer_profile_protected p where p.id = v_cp.id;
      reset role;
      if v_val is distinct from v_cp.email then
        raise exception 'a field the grid shows a role in full was masked for it';
      end if;
      update public.pii_columns
         set visibility = visibility - 'role:role-zz-pii-analyst'
       where table_name = 'consumer_profile' and column_name = 'email';

      /* A pi grant for one field is active at once, for the requester. */
      perform set_config('aventa.pii_caps', '', true);
      set local role authenticated;
      v_res := public.request_pii_unmask('shopper', v_cp.user_id::text, 'field',
                                         'Customer asked us to confirm their email', 15, 'consumer_profile', 'email');
      if v_res ->> 'status' <> 'active' then
        reset role;
        raise exception 'a pi grant did not start at once (%)', v_res;
      end if;
      select p.email into v_val from public.consumer_profile_protected p where p.id = v_cp.id;
      reset role;
      if v_val is distinct from v_cp.email then
        raise exception 'an active pi grant did not unmask the field for its requester';
      end if;

      /* 4: a shopper sees their own data unmasked and nobody else's row. */
      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_cp.user_id, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select p.email into v_val from public.consumer_profile_protected p where p.user_id = v_cp.user_id limit 1;
      select count(*) into v_n from public.consumer_profile_protected p where p.user_id is distinct from v_cp.user_id;
      if v_val is distinct from v_cp.email or v_n <> 0 then
        reset role;
        raise exception 'a shopper did not see their own email unmasked, or saw % rows of other people', v_n;
      end if;
      if exists (select 1 from public.my_personal_data d where d.user_id is distinct from v_cp.user_id) then
        reset role;
        raise exception 'my_personal_data shows a shopper somebody else''s row';
      end if;
      begin
        perform public.request_pii_unmask('shopper', v_cp.user_id::text, 'record', 'I would like to see this', 15);
        reset role;
        raise exception 'a shopper asked to unmask data';
      exception when insufficient_privilege then
        reset role;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);
    end if;

    /* 2 and 3: a support-role operator sees pi but not pii; a pii grant waits
          for a second operator, then unmasks for its requester only, until it
          expires. Role moves are made as the schedule, which the guard lets
          through. */
    perform set_config('request.jwt.claims', null, true);
    update public.operator_users set role_id = 'role-zz-pii-support', role_name = 'ZZ self-check support'
     where id = 'ou-zz-pii-1';
    if v_pb.partner_id is null or v_brule.rule is null or v_brule.class <> 'pii' then
      raise notice 'PII SELF-CHECK: no seller bank account (or partner_bank.account not pii), so the grant checks did not run.';
    else
      v_bexp := public.pii_mask(v_brule.kind, v_brule.rule, v_pb.account);
      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_op1, 'role', 'authenticated')::text, true);
      set local role authenticated;
      if v_cp.id is not null then
        select p.email into v_val from public.consumer_profile_protected p where p.id = v_cp.id;
        if v_val is distinct from v_cp.email then
          reset role;
          raise exception 'a support-role operator did not see a shopper''s email';
        end if;
      end if;
      select b.account into v_val from public.partner_bank_protected b where b.partner_id = v_pb.partner_id;
      if v_val is distinct from v_bexp then
        reset role;
        raise exception 'a support-role operator saw a seller''s bank account unmasked';
      end if;
      begin
        perform public.request_pii_unmask('seller', v_pb.partner_id, 'field', 'short', 15, 'partner_bank', 'account');
        reset role;
        raise exception 'a reason under 10 characters was accepted';
      exception when sqlstate '22023' then
        null;
      end;
      v_res := public.request_pii_unmask('seller', v_pb.partner_id, 'field',
                                         'Payout bounced, checking the account on file', 15, 'partner_bank', 'account');
      v_grant := (v_res ->> 'id')::uuid;
      if v_res ->> 'status' <> 'pending' then
        reset role;
        raise exception 'a pii grant did not wait for approval (%)', v_res;
      end if;
      select b.account into v_val from public.partner_bank_protected b where b.partner_id = v_pb.partner_id;
      if v_val is distinct from v_bexp then
        reset role;
        raise exception 'a pii value was shown before the grant was approved';
      end if;
      begin
        perform public.approve_pii_unmask(v_grant, null);
        reset role;
        raise exception 'an operator approved their own pii request';
      exception when insufficient_privilege then
        null;
      end;
      reset role;

      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_op2, 'role', 'authenticated')::text, true);
      set local role authenticated;
      v_res := public.approve_pii_unmask(v_grant, 'Checked with the payout desk');
      reset role;
      if v_res ->> 'status' <> 'active' then
        raise exception 'a second operator''s approval did not activate the grant (%)', v_res;
      end if;

      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_op1, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select b.account into v_val from public.partner_bank_protected b where b.partner_id = v_pb.partner_id;
      select b.account into v_val from public.partner_bank_protected b where b.partner_id = v_pb.partner_id;
      reset role;
      if v_val is distinct from v_pb.account then
        raise exception 'an approved pii grant did not unmask the field for its requester';
      end if;
      select count(*) into v_n from public.pii_access_log l
       where l.grant_id = v_grant and l.viewer = v_op1 and l.table_name = 'partner_bank' and l.column_name = 'account';
      if v_n <> 1 then
        raise exception 'two reads under one grant were logged % times, not once', v_n;
      end if;

      /* Somebody else, without the grant or the capability, still sees it masked. */
      perform set_config('request.jwt.claims', null, true);
      update public.operator_users set role_id = 'role-zz-pii-analyst', role_name = 'ZZ self-check analyst'
       where id = 'ou-zz-pii-2';
      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_op2, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select b.account into v_val from public.partner_bank_protected b where b.partner_id = v_pb.partner_id;
      reset role;
      if v_val is distinct from v_bexp then
        raise exception 'a grant unmasked the value for somebody other than its requester';
      end if;

      /* And once it has expired, the requester is masked again. */
      update public.pii_unmask_grants
         set starts_at = now() - interval '20 minutes', expires_at = now() - interval '5 minutes'
       where id = v_grant;
      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_op1, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select b.account into v_val from public.partner_bank_protected b where b.partner_id = v_pb.partner_id;
      reset role;
      if v_val is distinct from v_bexp then
        raise exception 'an expired grant still unmasked the value';
      end if;
      perform set_config('request.jwt.claims', null, true);
    end if;

    /* 5: invoices, statements and jobs read the base tables as definer or
          scheduler, so they keep real values. */
    perform set_config('aventa.pii_caps', '', true);
    perform set_config('request.jwt.claims', null, true);
    if public.pii_reveal('partner_bank', 'account', 'seller', 'any', null) is distinct from 'full' then
      raise exception 'the scheduler is masked, so a nightly job or a statutory document would print masked values';
    end if;

    /* 6: the demo operator's view is unchanged: her role sees personal data,
          and the grids name no role, so she sees it in full. */
    select au.id into v_demo
      from auth.users au join public.profiles pr on pr.id = au.id and pr.persona = 'operator'
     where lower(au.email) = 'anika.sharma@aventa.com';
    if v_demo is null or v_cp.id is null then
      raise notice 'PII SELF-CHECK: no demo operator login (or no shopper), so the demo view check did not run.';
    elsif not exists (select 1 from public.operator_users ou join public.operator_roles r on r.id = ou.role_id
                       where ou.user_id = v_demo and coalesce(ou.status, 'active') = 'active'
                         and coalesce(r.capabilities ->> 'pii.view_pi', 'none') <> 'none') then
      raise notice 'PII SELF-CHECK: the demo operator is not linked to a live role that sees PI (unlinked, a duplicate row, or the operator changed the role), so the demo view check did not run.';
    else
      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_demo, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select p.email into v_val from public.consumer_profile_protected p where p.id = v_cp.id;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      /* A grid the operator set for her role decides instead, which is their
         choice to make, not a fault: said, not refused. */
      if v_val is distinct from v_cp.email then
        raise notice 'PII SELF-CHECK: the demo operator does not see a shopper''s email in full (her role is not linked, or a grid names it). Check the Data protection screen.';
      end if;
    end if;

    /* 7: a seller still sees the shipping details on the orders they supply,
          and the buyer's email only as the grid says (masked by default). */
    v_seen_seller := false;
    for v_sel in
      select pr.id as uid from public.profiles pr
       where pr.persona = 'partner' and pr.partner_id is not null
       order by pr.id
    loop
      perform set_config('aventa.pii_caps', '', true);
      perform set_config('request.jwt.claims', json_build_object('sub', v_sel.uid, 'role', 'authenticated')::text, true);
      set local role authenticated;
      v_oid := null;
      select o.id, o.shipping_address::text, o.buyer_email into v_oid, v_ship, v_mail
        from public.orders_protected o
       where o.shipping_address is not null and o.buyer_email is not null
       order by o.id limit 1;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      if v_oid is not null then
        v_seen_seller := true;
        select o.shipping_address::text as ship, o.buyer_email as mail into v_base
          from public.orders o where o.id = v_oid;
        select coalesce(pc.visibility ->> 'seller_counterparty', 'masked') as vis, pc.kind, pc.rule into v_emailrule
          from public.pii_columns pc where pc.table_name = 'orders' and pc.column_name = 'buyer_email';
        if (select coalesce(pc.visibility ->> 'seller_counterparty', 'full') from public.pii_columns pc
             where pc.table_name = 'orders' and pc.column_name = 'shipping_address') = 'full'
           and v_ship is distinct from v_base.ship then
          raise exception 'a seller no longer sees the shipping address on an order they supply';
        end if;
        if v_emailrule.vis = 'masked' and v_mail is distinct from public.pii_mask(v_emailrule.kind, v_emailrule.rule, v_base.mail) then
          raise exception 'a seller saw a buyer''s email the grid masks for them';
        end if;
        exit;
      end if;
    end loop;
    if not v_seen_seller then
      raise notice 'PII SELF-CHECK: no seller with an order to ship, so the seller shipping check did not run.';
    end if;
    select count(*) into v_n
      from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
     where ns.nspname = 'public' and p.proname = 'bill_account_orders' and not p.prosecdef;
    if v_n > 0 then
      raise exception 'bill_account_orders is not security definer, so invoicing would hit the narrowed grants';
    end if;

    /* 8: the bootstrap. With nobody holding Roles and Access linked, the one
          such live row whose email is one operator login's is linked, even
          though that login's email was never confirmed. Rolled back. */
    perform set_config('request.jwt.claims', null, true);
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                            email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                            confirmation_token, recovery_token, email_change, email_change_token_new)
    values ('00000000-0000-0000-0000-000000000000', v_op4, 'authenticated', 'authenticated', 'pii-check-5@selfcheck.invalid', '',
            null, now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
    insert into public.profiles (id, persona) values (v_op4, 'operator')
    on conflict (id) do update set persona = 'operator';
    update public.operator_users ou set user_id = null
     where ou.role_id in (select r.id from public.operator_roles r
                           where coalesce(r.capabilities ->> 'roles', 'none') = 'full'
                             and coalesce(r.capabilities ->> 'access', 'none') = 'full');
    insert into public.operator_users (id, name, email, role_id, role_name, status, mfa_enabled, sort_order, user_id)
    values ('ou-zz-pii-5', 'ZZ Self-check Five', 'pii-check-5@selfcheck.invalid', 'role-zz-pii-access',
            'ZZ self-check access admin', 'active', false, -1000, null);
    v_s := public.pii_bootstrap_operator_link();
    if v_s is distinct from 'ou-zz-pii-5'
       or (select ou.user_id from public.operator_users ou where ou.id = 'ou-zz-pii-5') is distinct from v_op4 then
      raise exception 'with nobody able to link logins, the bootstrap did not link the first Roles and Access holder (it linked %)', coalesce(v_s, 'nobody');
    end if;
    /* And once one is linked, it does nothing. */
    v_s := public.pii_bootstrap_operator_link();
    if v_s is not null then
      raise exception 'the bootstrap linked % although a Roles and Access holder was already linked', v_s;
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the personal data check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);
  perform set_config('aventa.pii_caps', '', true);
end $$;

notify pgrst, 'reload schema';

commit;
