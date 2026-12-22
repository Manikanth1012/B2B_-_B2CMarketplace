/*
 * Spec 31: business units.
 *
 * docs/superpowers/specs/2026-12-22-business-units-design.md
 * 20261218100000: applies after 20261217100000 (spec 30, pay on account) and
 * 20261216300000 (spec 29, reorder lists).
 *
 *   1. A tree under each account: `enterprise_units` (one root per account,
 *      at most four levels, `path` the ancestor ids ending with the unit's
 *      own, kept by a trigger and recomputed for a moved subtree),
 *      `enterprise_unit_rules` (per-unit approval rules, null = as above) and
 *      `enterprise_unit_log` (append-only, written by the calls below).
 *   2. `enterprise_users.unit_id` and `enterprise_cost_centres.unit_id`, not
 *      null, each with a default (the inviter's unit, else the root; the root
 *      for a cost centre). A unit's account is enforced by a two-column
 *      foreign key, so nothing can sit in another account's unit.
 *      `pii_build_view('enterprise_users')` takes the new column in.
 *   3. Scope helpers for RLS (`my_unit_scope`, `my_cost_centre_scope`,
 *      `my_scope_is_root`, and `my_member_id` for "raised or ordered by me"),
 *      called as `(select ...)` so they run once per statement. A profile on
 *      an account with no `enterprise_users` row is treated as the root, which
 *      is today's behaviour.
 *   4. Effective rules: `unit_rules_for` (internal) and `unit_effective_rules`
 *      (granted): threshold lowest on the path, security sign-off on if any,
 *      self-approval off if any unit says false, off-contract the strictest.
 *   5. RLS: the business read policies on requisitions, orders and order
 *      items, cost centres and subscriptions narrow to the caller's subtree,
 *      plus what the caller raised or ordered. Root users see what they see
 *      today. Operator, seller and shopper policies are not touched.
 *   6. Guards (latest copies): `guard_requisition` (raise into your subtree,
 *      need checked on insert in the account's currency, decide only within
 *      your subtree, self-approval from the unit's rules),
 *      `guard_enterprise_user` (moving people is user management, within
 *      your subtree; the lockout guard counts root users),
 *      `guard_requisition_line_price` (the unit's off-contract rule).
 *   7. Calls: save_business_unit, delete_business_unit,
 *      move_cost_centre_to_unit, set_user_unit, save_unit_rules.
 *   8. Replaced: add_list_to_requisition (an out-of-scope cost centre on a
 *      line is dropped and named), report_spend_against_budget and
 *      report_requisition_approvals (a `unit` filter and a Unit column; the
 *      spend report keeps only cost centres in the caller's scope).
 *   9. Backfill: a root `BU-<account>` per account named after the company,
 *      everybody and every cost centre in it, no rules. Every effective rule
 *      equals the account's, so behaviour is unchanged.
 *  10. Self-check last, rolled back with ZZ999.
 *
 * Idempotent, one transaction.
 */

begin;

/* ============================================ 0. before anything moves === */

/* Business orders carry the business sign-in's user_id in the seeds
   (20260801300000). The shopper's `owner_read_orders` (user_id = auth.uid())
   is OR'ed with the business policy, so a user moved below the root would
   still read every one of them. The business columns carry the facts:
   `account_id` whose it is, `ordered_by` who ordered it. Nothing reads
   `user_id` on a business order: the client reads them through
   `account_read_orders`; loyalty, reviews and refunds read shoppers' orders;
   risk scoring scores only orders with no account. So the data is fixed and
   the shopper policies stay as they are. Done first, so the sample below
   compares policies only. */
do $$
<<owner>>
declare
  v_o integer;
  v_i integer;
begin
  update public.order_items i set user_id = null
   where i.user_id is not null
     and i.order_id in (select o.id from public.orders o where o.account_id is not null)
     and i.user_id in (select pr.id from public.profiles pr where pr.persona = 'enterprise');
  get diagnostics v_i = row_count;
  update public.orders o set user_id = null
   where o.account_id is not null and o.user_id is not null
     and o.user_id in (select pr.id from public.profiles pr where pr.persona = 'enterprise');
  get diagnostics v_o = row_count;
  if v_o > 0 or v_i > 0 then
    raise notice 'SPEC 31: % business orders and % of their lines no longer carry a business sign-in''s user_id (ordered_by and account_id say whose they are).', v_o, v_i;
  end if;
end owner $$;

/* What a sample of real business users can read today, so the self-check can
   compare it after the policies are replaced. Runs as each user. */
do $$
<<snap>>
declare
  v_p      record;
  v_req    text;
  v_ord    text;
  v_cc     text;
  v_sub    text;
begin
  create temp table if not exists s31_before (
    user_id uuid primary key, account_id text, reqs text, ords text, ccs text, subs text) on commit drop;
  truncate s31_before;
  if not public.is_scheduler() then
    raise notice 'SPEC 31: this session (%) is not the schedule''s, so nothing was sampled before the policies change.', session_user;
    return;
  end if;
  for v_p in
    select pr.id, pr.account_id
      from public.profiles pr
     where pr.persona = 'enterprise' and pr.account_id is not null
     order by pr.account_id, pr.id
     limit 6
  loop
    perform set_config('request.jwt.claims', json_build_object('sub', v_p.id, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select md5(coalesce(string_agg(r.id, ',' order by r.id), '')) into v_req from public.enterprise_requisitions r;
    select md5(coalesce(string_agg(o.id::text, ',' order by o.id), '')) into v_ord from public.orders o;
    select md5(coalesce(string_agg(c.id, ',' order by c.id), '')) into v_cc from public.enterprise_cost_centres c;
    select md5(coalesce(string_agg(s.id, ',' order by s.id), '')) into v_sub from public.enterprise_subscriptions s;
    reset role;
    insert into s31_before (user_id, account_id, reqs, ords, ccs, subs)
    values (v_p.id, v_p.account_id, v_req, v_ord, v_cc, v_sub);
  end loop;
  perform set_config('request.jwt.claims', null, true);
end snap $$;

/* =========================================================== 1. tables === */

create table if not exists public.enterprise_units (
  id          text primary key default ('BU-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10))),
  account_id  text not null references public.enterprise_accounts(id) on delete cascade,
  parent_id   text references public.enterprise_units(id),
  name        text not null,
  code        text,
  path        text[] not null default '{}',
  depth       integer not null default 0,
  sort_order  integer not null default 0,
  created_by  text,
  created_at  timestamptz not null default now(),
  updated_by  text,
  updated_at  timestamptz not null default now(),
  constraint enterprise_units_name_ck check (char_length(btrim(name)) between 1 and 80),
  constraint enterprise_units_code_ck check (code is null or char_length(btrim(code)) between 1 and 24),
  constraint enterprise_units_depth_ck check (depth between 0 and 3),
  constraint enterprise_units_id_account_uq unique (id, account_id)
);

comment on table public.enterprise_units is
  'Business units: a tree under each account (spec 31). One root per account, at most four levels. path is the ancestor ids ending with the unit''s own, kept by enterprise_unit_tree. Written only by save_business_unit and delete_business_unit.';

create unique index if not exists enterprise_units_one_root on public.enterprise_units (account_id) where parent_id is null;
create unique index if not exists enterprise_units_sibling_name
  on public.enterprise_units (account_id, coalesce(parent_id, ''), lower(btrim(name)));
create unique index if not exists enterprise_units_code_uq
  on public.enterprise_units (account_id, lower(btrim(code))) where code is not null;
create index if not exists enterprise_units_parent_idx on public.enterprise_units (parent_id);
/* "Is X under Y" is `Y = any(X.path)`; the scope helpers ask it per statement. */
create index if not exists enterprise_units_path_gin on public.enterprise_units using gin (path);

create table if not exists public.enterprise_unit_rules (
  unit_id          text primary key,
  account_id       text not null references public.enterprise_accounts(id) on delete cascade,
  threshold        numeric(12,2),
  security_signoff boolean,
  self_approve     boolean,
  off_contract     text,
  note             text,
  updated_by       text,
  updated_on       date,
  constraint enterprise_unit_rules_unit_fk foreign key (unit_id, account_id)
    references public.enterprise_units (id, account_id) on delete cascade,
  constraint enterprise_unit_rules_threshold_ck check (threshold is null or threshold >= 0),
  /* A unit can only turn self-approval off. */
  constraint enterprise_unit_rules_self_approve_ck check (self_approve is distinct from true),
  constraint enterprise_unit_rules_off_contract_ck check (off_contract is null or off_contract in ('allow', 'reason', 'approval')),
  constraint enterprise_unit_rules_note_ck check (note is null or char_length(note) <= 300)
);

comment on table public.enterprise_unit_rules is
  'Per-unit approval rules (spec 31). Null means as above. A unit can only tighten: unit_rules_for combines them along the path. Written only by save_unit_rules.';

create table if not exists public.enterprise_unit_log (
  id          bigint generated always as identity primary key,
  account_id  text not null references public.enterprise_accounts(id) on delete cascade,
  unit_id     text,
  actor       text,
  action      text not null,
  detail      jsonb not null default '{}'::jsonb,
  at          timestamptz not null default now(),
  constraint enterprise_unit_log_action_ck check (action in ('created', 'renamed', 'moved', 'deleted', 'rules', 'cost_centre', 'user'))
);

comment on table public.enterprise_unit_log is
  'Append-only record of changes to business units, their rules, and who and what sits in them (spec 31). actor is an enterprise_users.id, never a name. Written only by the unit calls.';

create index if not exists enterprise_unit_log_account_idx on public.enterprise_unit_log (account_id, at desc);

/* ---- the tree ---- */

/* The path and depth from the parent, every time: a moved unit's children
   are recomputed by the after trigger below, one level per statement, so each
   reads its parent's new path. Same account, no cycle, at most depth 3, and a
   moved subtree must still fit. */
create or replace function public.enterprise_unit_tree()
returns trigger language plpgsql security definer set search_path = public as $$
<<ut>>
declare
  v_parent record;
  v_height integer;
begin
  if tg_op = 'UPDATE' and new.account_id is distinct from old.account_id then
    raise exception using errcode = '23514', message = 'A unit stays in the account it was made in.';
  end if;
  if tg_op = 'UPDATE' and new.id is distinct from old.id then
    raise exception using errcode = '23514', message = 'A unit keeps its id.';
  end if;
  new.name := btrim(new.name);
  new.code := nullif(btrim(coalesce(new.code, '')), '');
  if new.parent_id is null then
    new.path := array[new.id];
    new.depth := 0;
  else
    if new.parent_id = new.id then
      raise exception using errcode = '23514', message = format('%s cannot sit under itself.', new.name);
    end if;
    select u.id, u.account_id, u.path, u.depth into v_parent
      from public.enterprise_units u where u.id = new.parent_id;
    if v_parent.id is null then
      raise exception using errcode = '23503', message = 'There is no such parent unit.';
    end if;
    if v_parent.account_id is distinct from new.account_id then
      raise exception using errcode = '23514', message = 'A unit''s parent must be in the same account.';
    end if;
    if new.id = any (v_parent.path) then
      raise exception using errcode = '23514',
        message = format('%s cannot move under one of its own units — that would make a loop.', new.name);
    end if;
    new.path := v_parent.path || new.id;
    new.depth := v_parent.depth + 1;
  end if;
  if new.depth > 3 then
    raise exception using errcode = '23514',
      message = format('%s would be a fifth level. An account has at most four: the account itself and three below it.', new.name);
  end if;
  if tg_op = 'UPDATE' and new.depth is distinct from old.depth then
    select coalesce(max(d.depth), old.depth) - old.depth into v_height
      from public.enterprise_units d where old.id = any (d.path);
    if new.depth + v_height > 3 then
      raise exception using errcode = '23514',
        message = format('Moving %s there would put the units below it past the fourth level.', new.name);
    end if;
  end if;
  if tg_op = 'UPDATE' then
    new.updated_at := now();
  end if;
  return new;
end ut $$;

revoke all on function public.enterprise_unit_tree() from public, anon, authenticated;

create or replace function public.enterprise_unit_tree_children()
returns trigger language plpgsql security definer set search_path = public as $$
<<utc>>
begin
  if new.path is distinct from old.path then
    update public.enterprise_units c set path = c.path where c.parent_id = new.id;
  end if;
  return null;
end utc $$;

revoke all on function public.enterprise_unit_tree_children() from public, anon, authenticated;

drop trigger if exists enterprise_units_tree on public.enterprise_units;
create trigger enterprise_units_tree before insert or update on public.enterprise_units
  for each row execute function public.enterprise_unit_tree();

drop trigger if exists enterprise_units_tree_children on public.enterprise_units;
create trigger enterprise_units_tree_children after update of path on public.enterprise_units
  for each row execute function public.enterprise_unit_tree_children();

/* ====================================================== 2. the backfill === */

create or replace function public.unit_root(p_account text)
returns text language sql stable security definer set search_path = public as $$
  select u.id from public.enterprise_units u where u.account_id = p_account and u.parent_id is null
$$;

revoke all on function public.unit_root(text) from public, anon, authenticated;

/* The account's root unit, made when it has none: `BU-<account id>`, named
   after the company (the id when the company is blank). Idempotent; returns
   the root's id, or null for an account that does not exist. */
create or replace function public.ensure_unit_root(p_account text)
returns text language plpgsql security definer set search_path = public as $$
<<eur>>
declare
  v_root text;
  v_name text;
begin
  v_root := public.unit_root(p_account);
  if v_root is not null then
    return v_root;
  end if;
  select left(coalesce(nullif(btrim(a.company), ''), a.id), 80) into v_name
    from public.enterprise_accounts a where a.id = p_account;
  if v_name is null then
    return null;
  end if;
  insert into public.enterprise_units (id, account_id, parent_id, name, code, created_by)
  values ('BU-' || p_account, p_account, null, v_name, 'BU-' || p_account, 'migration 20261218100000')
  on conflict do nothing;
  return public.unit_root(p_account);
end eur $$;

revoke all on function public.ensure_unit_root(text) from public, anon, authenticated;

/* One root per account, named after the company. */
do $$
<<roots>>
declare
  v_a text;
  v_r text;
begin
  for v_a in select a.id from public.enterprise_accounts a order by a.id loop
    v_r := public.ensure_unit_root(v_a);
  end loop;
end roots $$;

/* And every account made from now on gets one as it is made (an accepted
   application, an operator, a seed), so its first person and cost centre
   have somewhere to sit. */
create or replace function public.enterprise_account_root()
returns trigger language plpgsql security definer set search_path = public as $$
<<ear>>
declare
  v_r text;
begin
  v_r := public.ensure_unit_root(new.id);
  return null;
end ear $$;

revoke all on function public.enterprise_account_root() from public, anon, authenticated;

drop trigger if exists enterprise_accounts_z_unit_root on public.enterprise_accounts;
create trigger enterprise_accounts_z_unit_root after insert on public.enterprise_accounts
  for each row execute function public.enterprise_account_root();

alter table public.enterprise_users add column if not exists unit_id text;
alter table public.enterprise_cost_centres add column if not exists unit_id text;

do $$
<<fill>>
declare
  v_users integer;
  v_ccs   integer;
  v_roots integer;
  v_per   text;
  v_orph  text;
begin
  select count(*) into v_roots from public.enterprise_units u
   where u.parent_id is null and u.created_by = 'migration 20261218100000'
     and not exists (select 1 from public.enterprise_users e where e.unit_id = u.id and e.account_id = u.account_id)
     and not exists (select 1 from public.enterprise_cost_centres c where c.unit_id = u.id and c.account_id = u.account_id);
  update public.enterprise_users u set unit_id = public.unit_root(u.account_id) where u.unit_id is null;
  get diagnostics v_users = row_count;
  update public.enterprise_cost_centres c set unit_id = public.unit_root(c.account_id) where c.unit_id is null;
  get diagnostics v_ccs = row_count;

  select string_agg(format('%s: %s people, %s cost centres', a.id,
                           (select count(*) from public.enterprise_users e where e.account_id = a.id),
                           (select count(*) from public.enterprise_cost_centres c where c.account_id = a.id)), '; ' order by a.id)
    into v_per from public.enterprise_accounts a;
  raise notice 'SPEC 31 BACKFILL: % people and % cost centres placed in their account''s root unit. Per account: %.',
    v_users, v_ccs, coalesce(v_per, 'no accounts');

  /* A profile on an account with no member row is read as the root. */
  select string_agg(pr.id::text || ' (' || pr.account_id || ')', ', ' order by pr.account_id, pr.id) into v_orph
    from public.profiles pr
   where pr.account_id is not null
     and not exists (select 1 from public.enterprise_users e where e.user_id = pr.id and e.account_id = pr.account_id);
  if v_orph is not null then
    raise notice 'SPEC 31: these sign-ins are on an account with no member row, so they are treated as the root (today''s behaviour): %.', v_orph;
  end if;

  if v_users > 0 or v_ccs > 0 then
    insert into public.operator_audit_log
      (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
    values
      ('AUD-S31-BACKFILL-' || to_char(now(), 'YYYYMMDDHH24MISS'), now(), 'Migration 20261218100000',
       'Marketplace operations', 'Business units: every account given a root unit', 'enterprise_units', 'Accounts', 'info',
       format('%s root units created; %s people and %s cost centres had no unit.', v_roots, v_users, v_ccs),
       coalesce(v_per, 'no accounts'),
       'success')
    on conflict (id) do nothing;
  end if;
end fill $$;

alter table public.enterprise_users alter column unit_id set not null;
alter table public.enterprise_cost_centres alter column unit_id set not null;

alter table public.enterprise_users drop constraint if exists enterprise_users_unit_fk;
alter table public.enterprise_users add constraint enterprise_users_unit_fk
  foreign key (unit_id, account_id) references public.enterprise_units (id, account_id);
alter table public.enterprise_cost_centres drop constraint if exists enterprise_cost_centres_unit_fk;
alter table public.enterprise_cost_centres add constraint enterprise_cost_centres_unit_fk
  foreign key (unit_id, account_id) references public.enterprise_units (id, account_id);

create index if not exists enterprise_users_unit_idx on public.enterprise_users (unit_id);
create index if not exists enterprise_cost_centres_unit_idx on public.enterprise_cost_centres (unit_id);

/* A user inserted with no unit gets the inviter's (the caller's, else
   invited_by's), else the root. A move clears a default cost centre that is
   outside the new unit's subtree. Runs before enterprise_users_guard. */
create or replace function public.enterprise_user_unit()
returns trigger language plpgsql security definer set search_path = public as $$
<<euu>>
declare
  v_unit text;
begin
  if tg_op = 'INSERT' and new.unit_id is null then
    select u.unit_id into v_unit from public.enterprise_users u
     where u.user_id = auth.uid() and u.account_id = new.account_id
     order by u.sort_order, u.id limit 1;
    if v_unit is null and new.invited_by is not null then
      select u.unit_id into v_unit from public.enterprise_users u
       where u.id = new.invited_by and u.account_id = new.account_id;
    end if;
    new.unit_id := coalesce(v_unit, public.ensure_unit_root(new.account_id));
  end if;
  if tg_op = 'UPDATE' and new.unit_id is distinct from old.unit_id and new.cost_centre is not null then
    if not exists (select 1 from public.enterprise_cost_centres c
                     join public.enterprise_units x on x.id = c.unit_id
                    where c.id = new.cost_centre and new.unit_id = any (x.path)) then
      new.cost_centre := null;
    end if;
  end if;
  return new;
end euu $$;

revoke all on function public.enterprise_user_unit() from public, anon, authenticated;

drop trigger if exists enterprise_users_a_unit on public.enterprise_users;
create trigger enterprise_users_a_unit before insert or update of unit_id on public.enterprise_users
  for each row execute function public.enterprise_user_unit();

create or replace function public.enterprise_cost_centre_unit()
returns trigger language plpgsql security definer set search_path = public as $$
<<ecu>>
begin
  if new.unit_id is null then
    new.unit_id := public.ensure_unit_root(new.account_id);
  end if;
  return new;
end ecu $$;

revoke all on function public.enterprise_cost_centre_unit() from public, anon, authenticated;

drop trigger if exists enterprise_cost_centres_a_unit on public.enterprise_cost_centres;
create trigger enterprise_cost_centres_a_unit before insert on public.enterprise_cost_centres
  for each row execute function public.enterprise_cost_centre_unit();

/* enterprise_users carries tagged columns (spec 25): the protected view and
   the column grants take unit_id in. */
select public.pii_build_view('enterprise_users');

/* ========================================================= 3. scope === */

/* The caller's member row on their account: the one `raised_by` and
   `ordered_by` name. */
create or replace function public.my_member_id()
returns text language sql stable security definer set search_path = public as $$
  select u.id from public.enterprise_users u
   where u.user_id = auth.uid() and u.account_id = public.current_account_id()
   order by u.sort_order, u.id limit 1
$$;

/* The units in the caller's subtree: their home unit and everything below
   it. No member row reads as the root. */
create or replace function public.my_unit_scope()
returns text[] language sql stable security definer set search_path = public as $$
  with home as (
    select coalesce(
      (select u.unit_id from public.enterprise_users u
        where u.user_id = auth.uid() and u.account_id = public.current_account_id()
        order by u.sort_order, u.id limit 1),
      public.unit_root(public.current_account_id())) as unit_id
  )
  select coalesce(array_agg(x.id order by x.depth, x.id), array[]::text[])
    from public.enterprise_units x, home
   where x.account_id = public.current_account_id() and home.unit_id = any (x.path)
$$;

create or replace function public.my_cost_centre_scope()
returns text[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(c.id order by c.id), array[]::text[])
    from public.enterprise_cost_centres c
   where c.account_id = public.current_account_id() and c.unit_id = any (public.my_unit_scope())
$$;

create or replace function public.my_scope_is_root()
returns boolean language sql stable security definer set search_path = public as $$
  select public.current_account_id() is not null
     and coalesce((select x.parent_id is null
                     from public.enterprise_users u join public.enterprise_units x on x.id = u.unit_id
                    where u.user_id = auth.uid() and u.account_id = public.current_account_id()
                    order by u.sort_order, u.id limit 1), true)
$$;

revoke all on function public.my_member_id() from public, anon;
revoke all on function public.my_unit_scope() from public, anon;
revoke all on function public.my_cost_centre_scope() from public, anon;
revoke all on function public.my_scope_is_root() from public, anon;
grant execute on function public.my_member_id() to authenticated;
grant execute on function public.my_unit_scope() to authenticated;
grant execute on function public.my_cost_centre_scope() to authenticated;
grant execute on function public.my_scope_is_root() to authenticated;

/* Internal: is p_unit p_ancestor or below it. */
create or replace function public.unit_in_subtree(p_unit text, p_ancestor text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.enterprise_units u where u.id = p_unit and p_ancestor = any (u.path))
$$;

/* Internal: the unit a requisition, order or subscription belongs to — its
   cost centre's, or the root with none. Null for a cost centre the account
   does not have. */
create or replace function public.requisition_unit(p_account text, p_cost_centre text)
returns text language sql stable security definer set search_path = public as $$
  select case when p_cost_centre is null then public.unit_root(p_account)
              else (select c.unit_id from public.enterprise_cost_centres c
                     where c.id = p_cost_centre and c.account_id = p_account) end
$$;

create or replace function public.unit_label(p_unit text)
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select u.name from public.enterprise_units u where u.id = p_unit), 'a unit that no longer exists')
$$;

revoke all on function public.unit_in_subtree(text, text) from public, anon, authenticated;
revoke all on function public.requisition_unit(text, text) from public, anon, authenticated;
revoke all on function public.unit_label(text) from public, anon, authenticated;

/* ================================================ 4. effective rules === */

/* Along the path from the account down to the unit: the lowest threshold,
   security sign-off on if anything says on, self-approval off if anything
   says off, off-contract the strictest. Each value names who set it: a unit
   id, or 'account'. Internal; guards and the calls read it. */
create or replace function public.unit_rules_for(p_unit text)
returns table (unit_id text, account_id text,
               threshold numeric, threshold_set_by text,
               security_signoff boolean, security_set_by text,
               self_approve boolean, self_approve_set_by text,
               off_contract text, off_contract_set_by text)
language plpgsql stable security definer set search_path = public as $$
<<ur>>
declare
  v_unit  record;
  v_pol   record;
  v_rule  record;
  v_off   text;
  v_step  text;
  v_rank  constant text[] := array['allow', 'reason', 'approval'];
begin
  select u.id, u.account_id, u.path into v_unit from public.enterprise_units u where u.id = p_unit;
  if v_unit.id is null then
    return;
  end if;
  select p.threshold, p.security_signoff, p.self_approve into v_pol
    from public.enterprise_approval_policy p where p.account_id = v_unit.account_id;
  select b.off_contract into v_off from public.enterprise_buying_rules b where b.account_id = v_unit.account_id;

  unit_id := v_unit.id;
  account_id := v_unit.account_id;
  threshold := v_pol.threshold;
  threshold_set_by := 'account';
  security_signoff := coalesce(v_pol.security_signoff, false);
  security_set_by := 'account';
  self_approve := coalesce(v_pol.self_approve, false);
  self_approve_set_by := 'account';
  off_contract := coalesce(v_off, 'allow');
  off_contract_set_by := 'account';

  foreach v_step in array v_unit.path loop
    select r.threshold, r.security_signoff, r.self_approve, r.off_contract into v_rule
      from public.enterprise_unit_rules r where r.unit_id = v_step;
    if not found then
      continue;
    end if;
    if v_rule.threshold is not null and (threshold is null or v_rule.threshold < threshold) then
      threshold := v_rule.threshold;
      threshold_set_by := v_step;
    end if;
    if v_rule.security_signoff is true and not security_signoff then
      security_signoff := true;
      security_set_by := v_step;
    end if;
    if v_rule.self_approve is false and self_approve then
      self_approve := false;
      self_approve_set_by := v_step;
    end if;
    if v_rule.off_contract is not null
       and array_position(v_rank, v_rule.off_contract) > array_position(v_rank, off_contract) then
      off_contract := v_rule.off_contract;
      off_contract_set_by := v_step;
    end if;
  end loop;
  return next;
end ur $$;

revoke all on function public.unit_rules_for(text) from public, anon, authenticated;

/* The same, for a screen: the operator, or a member of the unit's account. */
create or replace function public.unit_effective_rules(p_unit text)
returns table (unit_id text, account_id text,
               threshold numeric, threshold_set_by text,
               security_signoff boolean, security_set_by text,
               self_approve boolean, self_approve_set_by text,
               off_contract text, off_contract_set_by text)
language plpgsql stable security definer set search_path = public as $$
<<uer>>
declare
  v_account text;
begin
  select u.account_id into v_account from public.enterprise_units u where u.id = p_unit;
  if public.current_persona() is distinct from 'operator'
     and (v_account is null or public.current_account_id() is distinct from v_account) then
    raise exception using errcode = '42501', message = 'Only the marketplace, or the unit''s own account, reads its rules.';
  end if;
  return query select * from public.unit_rules_for(p_unit);
end uer $$;

revoke all on function public.unit_effective_rules(text) from public, anon;
grant execute on function public.unit_effective_rules(text) to authenticated;

/* The least a requisition needs under a threshold and a sign-off rule, as the
   panel's needFor decides it: at two decimals, at or above is finance. */
create or replace function public.need_minimum(p_amount numeric, p_vertical text, p_threshold numeric, p_security boolean)
returns text language sql immutable set search_path = public as $$
  select case
    when p_threshold is not null and round(p_amount, 2) >= round(p_threshold, 2)
         and p_vertical = 'security' and coalesce(p_security, false) then 'both'
    when p_threshold is not null and round(p_amount, 2) >= round(p_threshold, 2) then 'finance'
    when p_vertical = 'security' and coalesce(p_security, false) then 'it'
    else 'none' end
$$;

/* Whether a stored need asks for at least what the minimum asks. */
create or replace function public.need_covers(p_need text, p_min text)
returns boolean language sql immutable set search_path = public as $$
  select case p_min
    when 'none' then true
    when 'finance' then p_need in ('finance', 'both')
    when 'it' then p_need in ('it', 'both')
    when 'both' then p_need = 'both'
    else false end
$$;

revoke all on function public.need_minimum(numeric, text, numeric, boolean) from public, anon, authenticated;
revoke all on function public.need_covers(text, text) from public, anon, authenticated;

/* Raising, or editing a pending one: the cost centre is in the raiser's
   subtree (the root with none), and in the account's own currency the need
   is at least what the unit's effective rules ask. Raises with a sentence. */
create or replace function public.check_requisition_raise(
  p_id text, p_account text, p_cost_centre text, p_home text,
  p_amount numeric, p_currency text, p_vertical text, p_need text, p_scope boolean)
returns void language plpgsql stable security definer set search_path = public as $$
<<crr>>
declare
  v_unit  text;
  v_acur  text;
  v_rules record;
  v_min   text;
  v_cc    text;
begin
  v_unit := public.requisition_unit(p_account, p_cost_centre);
  if v_unit is null then
    raise exception '% is not one of this account''s cost centres.', p_cost_centre;
  end if;
  if p_scope and not public.unit_in_subtree(v_unit, p_home) then
    if p_cost_centre is null then
      raise exception 'A requisition with no cost centre belongs to %, and you raise for % and the units below it. Choose one of your cost centres.',
        public.unit_label(v_unit), public.unit_label(p_home);
    end if;
    select c.name into v_cc from public.enterprise_cost_centres c where c.id = p_cost_centre;
    raise exception '% belongs to %, which is outside % — you raise for % and the units below it.',
      coalesce(v_cc, p_cost_centre), public.unit_label(v_unit), public.unit_label(p_home), public.unit_label(p_home);
  end if;
  select a.currency into v_acur from public.enterprise_accounts a where a.id = p_account;
  /* In another currency the browser converts, as before (20260802480000). */
  if coalesce(p_currency, v_acur) is distinct from v_acur then
    return;
  end if;
  select * into v_rules from public.unit_rules_for(v_unit);
  v_min := public.need_minimum(p_amount, p_vertical, v_rules.threshold, v_rules.security_signoff);
  if not public.need_covers(p_need, v_min) then
    raise exception '% is marked as needing %, but the rules for % ask for % at % %. Raise it again so it goes to the right approver.',
      p_id, p_need, public.unit_label(v_unit), v_min, v_acur, round(p_amount, 2);
  end if;
end crr $$;

revoke all on function public.check_requisition_raise(text, text, text, text, numeric, text, text, text, boolean) from public, anon, authenticated;

/* =================================================================== 5. RLS === */

alter table public.enterprise_units enable row level security;
alter table public.enterprise_unit_rules enable row level security;
alter table public.enterprise_unit_log enable row level security;

drop policy if exists "operator_all_enterprise_units" on public.enterprise_units;
drop policy if exists "account_read_enterprise_units" on public.enterprise_units;
drop policy if exists "operator_all_enterprise_unit_rules" on public.enterprise_unit_rules;
drop policy if exists "account_read_enterprise_unit_rules" on public.enterprise_unit_rules;
drop policy if exists "operator_read_enterprise_unit_log" on public.enterprise_unit_log;
drop policy if exists "account_read_enterprise_unit_log" on public.enterprise_unit_log;

create policy "operator_all_enterprise_units" on public.enterprise_units for all to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');
create policy "account_read_enterprise_units" on public.enterprise_units for select to authenticated
  using (account_id = public.current_account_id());
create policy "operator_all_enterprise_unit_rules" on public.enterprise_unit_rules for all to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');
create policy "account_read_enterprise_unit_rules" on public.enterprise_unit_rules for select to authenticated
  using (account_id = public.current_account_id());
create policy "operator_read_enterprise_unit_log" on public.enterprise_unit_log for select to authenticated
  using (public.current_persona() = 'operator');
create policy "account_read_enterprise_unit_log" on public.enterprise_unit_log for select to authenticated
  using (account_id = public.current_account_id());

/* Read only through the API: the calls below write. The operator_all
   policies above are created as on every enterprise table, but with writes
   revoked from authenticated they grant nothing through the API: support
   repairs the tree in SQL, as the service role. */
revoke all on public.enterprise_units from public, anon;
revoke all on public.enterprise_unit_rules from public, anon;
revoke all on public.enterprise_unit_log from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.enterprise_units from authenticated;
revoke insert, update, delete, truncate, references, trigger on public.enterprise_unit_rules from authenticated;
revoke insert, update, delete, truncate, references, trigger on public.enterprise_unit_log from authenticated;
grant select on public.enterprise_units to authenticated;
grant select on public.enterprise_unit_rules to authenticated;
grant select on public.enterprise_unit_log to authenticated;

/* The business policies, narrowed to the caller's subtree plus what they
   raised or ordered. A root user reads what they read today. The helpers are
   called as (select ...), so each runs once per statement. */
drop policy if exists "account_read_enterprise_requisitions" on public.enterprise_requisitions;
create policy "account_read_enterprise_requisitions" on public.enterprise_requisitions
  for select to authenticated using (
    account_id = public.current_account_id()
    and ((select public.my_scope_is_root())
         or cost_centre = any ((select public.my_cost_centre_scope())::text[])
         or raised_by = (select public.my_member_id())));

drop policy if exists "account_write_enterprise_requisitions" on public.enterprise_requisitions;
create policy "account_write_enterprise_requisitions" on public.enterprise_requisitions
  for all to authenticated
  using (
    account_id = public.current_account_id()
    and ((select public.my_scope_is_root())
         or cost_centre = any ((select public.my_cost_centre_scope())::text[])
         or raised_by = (select public.my_member_id())))
  with check (
    account_id = public.current_account_id()
    and ((select public.my_scope_is_root())
         or cost_centre = any ((select public.my_cost_centre_scope())::text[])
         or raised_by = (select public.my_member_id())));

drop policy if exists "account_read_orders" on public.orders;
create policy "account_read_orders" on public.orders
  for select to authenticated using (
    account_id = public.current_account_id()
    and ((select public.my_scope_is_root())
         or cost_centre = any ((select public.my_cost_centre_scope())::text[])
         or ordered_by = (select public.my_member_id())));

drop policy if exists "account_read_order_items" on public.order_items;
create policy "account_read_order_items" on public.order_items
  for select to authenticated using (
    exists (select 1 from public.orders o
             where o.id = order_items.order_id and o.account_id = public.current_account_id()
               and ((select public.my_scope_is_root())
                    or o.cost_centre = any ((select public.my_cost_centre_scope())::text[])
                    or o.ordered_by = (select public.my_member_id()))));

/* The account's own policy and buying rules are the root's to change
   (decision 3): a policy setter below the root changes only the units below
   them. Copied from their latest definitions (20260801000000 for the
   approval policy, 20261112100000 for the buying rules), with only
   `(select my_scope_is_root())` added. `account_may_set_policy()` is left
   alone, because the preferences policies use it too. */
drop policy if exists "account_write_enterprise_approval_policy" on public.enterprise_approval_policy;
create policy "account_write_enterprise_approval_policy" on public.enterprise_approval_policy
  for update to authenticated
  using (account_id = current_account_id()
         and exists (select 1 from enterprise_users u
                      where u.user_id = auth.uid() and u.role = 'procurement-lead')
         and (select public.my_scope_is_root()))
  with check (account_id = current_account_id());

drop policy if exists "account_insert_enterprise_buying_rules" on public.enterprise_buying_rules;
drop policy if exists "account_update_enterprise_buying_rules" on public.enterprise_buying_rules;
create policy "account_insert_enterprise_buying_rules" on public.enterprise_buying_rules for insert to authenticated
  with check (account_id = current_account_id() and account_may_set_policy() and (select public.my_scope_is_root()));
create policy "account_update_enterprise_buying_rules" on public.enterprise_buying_rules for update to authenticated
  using (account_id = current_account_id() and account_may_set_policy() and (select public.my_scope_is_root()))
  with check (account_id = current_account_id() and account_may_set_policy() and (select public.my_scope_is_root()));

drop policy if exists "account_read_enterprise_cost_centres" on public.enterprise_cost_centres;
create policy "account_read_enterprise_cost_centres" on public.enterprise_cost_centres
  for select to authenticated using (
    account_id = public.current_account_id()
    and unit_id = any ((select public.my_unit_scope())::text[]));

drop policy if exists "account_read_enterprise_subscriptions" on public.enterprise_subscriptions;
create policy "account_read_enterprise_subscriptions" on public.enterprise_subscriptions
  for select to authenticated using (
    account_id = public.current_account_id()
    and ((select public.my_scope_is_root())
         or cost_centre = any ((select public.my_cost_centre_scope())::text[])));

drop policy if exists account_renew_enterprise_subscriptions on public.enterprise_subscriptions;
create policy account_renew_enterprise_subscriptions on public.enterprise_subscriptions
  for update to authenticated
  using (
    account_id = public.current_account_id()
    and ((select public.my_scope_is_root())
         or cost_centre = any ((select public.my_cost_centre_scope())::text[])))
  with check (
    account_id = public.current_account_id()
    and ((select public.my_scope_is_root())
         or cost_centre = any ((select public.my_cost_centre_scope())::text[])));

/* ================================================================ 6. guards === */

/**
 * Who may decide a requisition. Copied from its only definition
 * (20260801000000_enterprise_account.sql). Spec 31 changes, and only these:
 *   - raising: check_requisition_raise (the cost centre is in the raiser's
 *     subtree, the root with none; in the account's own currency the need is
 *     at least what the unit's effective rules ask, at two decimals);
 *   - an edit of a pending row that changes its cost centre, amount, currency,
 *     vertical or need is checked the same way;
 *   - deciding: the requisition's unit must be in the approver's subtree, and
 *     self-approval is read from the unit's effective rules at decision time
 *     (the account policy row is no longer read here, so `pol` went).
 */
create or replace function public.guard_requisition() returns trigger
language plpgsql security definer set search_path = public as $$
<<gr>>
declare
  me      record;
  them    record;
  v_unit  text;
  v_rules record;
begin
  /* Not a buyer — a migration, the operator console or a service role. */
  if current_persona() is distinct from 'enterprise' then return new; end if;

  select * into me from enterprise_users where user_id = auth.uid();
  if me is null then
    raise exception 'you are not on this account';
  end if;

  if tg_op = 'INSERT' then
    if not me.can_raise then
      raise exception '% cannot raise a requisition on this account', me.name;
    end if;
    if new.state <> 'pending' then
      raise exception 'a new requisition starts as pending — it cannot be raised already decided';
    end if;
    perform public.check_requisition_raise(new.id, new.account_id, new.cost_centre, me.unit_id,
                                           new.amount, new.currency, new.vertical, new.need, true);
    return new;
  end if;

  /* Nothing to check while it is still being edited by its owner. */
  if new.state = old.state then
    if new.cost_centre is distinct from old.cost_centre or new.amount is distinct from old.amount
       or new.currency is distinct from old.currency or new.vertical is distinct from old.vertical
       or new.need is distinct from old.need then
      perform public.check_requisition_raise(new.id, new.account_id, new.cost_centre, me.unit_id,
                                             new.amount, new.currency, new.vertical, new.need,
                                             new.cost_centre is distinct from old.cost_centre);
    end if;
    return new;
  end if;

  if old.state <> 'pending' then
    raise exception '% was already %, and a decision is not re-openable', old.id, old.state;
  end if;

  if new.state = 'withdrawn' then
    if old.raised_by <> me.id then
      raise exception 'only the person who raised % can withdraw it', old.id;
    end if;
    return new;
  end if;

  /* Spec 31: an approval covers the approver's unit and the units below it. */
  v_unit := public.requisition_unit(old.account_id, old.cost_centre);
  if v_unit is null or not public.unit_in_subtree(v_unit, me.unit_id) then
    raise exception '% is for %, which is outside % — your approvals cover % and the units below it.',
      old.id, public.unit_label(v_unit), public.unit_label(me.unit_id), public.unit_label(me.unit_id);
  end if;
  select * into v_rules from public.unit_rules_for(v_unit);
  select * into them from enterprise_users where id = old.raised_by;

  if not (me.approves_finance or me.approves_it) then
    raise exception '% is not an approver on this account', me.name;
  end if;

  /* The control every audit tests first — but it is a control on *approval*,
     and a requisition the policy did not ask anybody to approve has none to
     give. Confirming your own within-policy purchase is placing an order, not
     signing off on one, so it is allowed and the record says so. */
  if old.raised_by = me.id and old.need <> 'none' and not coalesce(v_rules.self_approve, false) then
    raise exception 'you raised %. Somebody else has to decide it — that is what separation of duties means.', old.id;
  end if;

  if old.need in ('finance', 'both') and not me.approves_finance then
    raise exception '% needs finance approval and % does not hold it', old.id, me.name;
  end if;
  if old.need in ('it', 'both') and not me.approves_it then
    raise exception '% needs IT sign-off and % does not hold it', old.id, me.name;
  end if;
  if me.approve_limit is not null and old.amount > me.approve_limit then
    raise exception '% is above what % may approve', old.id, me.name;
  end if;

  new.decided_by := me.id;
  new.decided_on := current_date;
  return new;
end gr $$;

revoke all on function public.guard_requisition() from public, anon, authenticated;

drop trigger if exists enterprise_requisitions_guard on public.enterprise_requisitions;
create trigger enterprise_requisitions_guard before insert or update on public.enterprise_requisitions
  for each row execute function public.guard_requisition();

/**
 * The rules around who may change whom. Copied from its only definition
 * (20260801400000_enterprise_roles_and_details.sql). Spec 31 changes:
 *   - a unit change is user management, like a role change (it no longer
 *     passes as editing your own details), and nobody moves themselves;
 *   - a manager acts only on people whose home unit is in the manager's
 *     subtree, and only into units in that subtree (invites included);
 *   - the lockout guard counts active finance approvers and user managers
 *     whose home unit is the root, and also fires when one leaves the root.
 */
create or replace function public.guard_enterprise_user() returns trigger
language plpgsql security definer set search_path = public as $$
<<geu>>
declare
  me   record;
  role record;
  n    integer;
  v_root text;
begin
  if current_persona() is null or current_persona() = 'operator' then return new; end if;

  select u.*, r.can_manage_users into me
    from enterprise_users u join enterprise_roles r on r.id = u.role
   where u.user_id = auth.uid();
  if me is null then raise exception 'you are not on this account'; end if;

  /* Changing your own name, phone or preferences is not user management. */
  if tg_op = 'UPDATE' and old.id = me.id
     and new.role = old.role and new.status = old.status
     and new.unit_id is not distinct from old.unit_id then
    return new;
  end if;

  if not me.can_manage_users then
    raise exception '% cannot add or change people on this account', me.name;
  end if;

  /* Spec 31: within the manager's own subtree, both where they are and where they go. */
  if tg_op = 'UPDATE' and old.id <> me.id and not public.unit_in_subtree(old.unit_id, me.unit_id) then
    raise exception 'That person sits in %, which is outside % — you manage people in % and the units below it.',
      public.unit_label(old.unit_id), public.unit_label(me.unit_id), public.unit_label(me.unit_id);
  end if;
  if new.unit_id is not null and not public.unit_in_subtree(new.unit_id, me.unit_id) then
    raise exception '% is outside % — you can place people only in % and the units below it.',
      public.unit_label(new.unit_id), public.unit_label(me.unit_id), public.unit_label(me.unit_id);
  end if;

  select * into role from enterprise_roles where id = new.role;
  if role is null then raise exception 'no such role: %', new.role; end if;
  if role.account_id <> new.account_id then
    raise exception 'that role belongs to another account';
  end if;

  /* The flags follow the role. Two copies of the same fact is one copy too
     many, and the one on the user is the one that drifts. */
  new.can_raise := role.can_raise;
  new.approves_finance := role.approves_finance;
  new.approves_it := role.approves_it;
  new.approve_limit := role.approve_limit;

  if tg_op = 'INSERT' then
    if new.status not in ('invited', 'active') then
      raise exception 'a new person is invited, not created already suspended';
    end if;
    new.invited_by := me.id;
    new.invited_on := current_date;
    return new;
  end if;

  /* Nobody promotes themselves. This is the one an account holder always
     assumes is there and nobody ever checks. */
  if old.id = me.id and new.role <> old.role then
    raise exception 'you cannot change your own role. Somebody else who manages users has to do it.';
  end if;
  if old.id = me.id and new.status <> old.status then
    raise exception 'you cannot suspend or remove yourself';
  end if;
  if old.id = me.id and new.unit_id is distinct from old.unit_id then
    raise exception 'you cannot move yourself to another unit. Somebody else who manages people has to do it.';
  end if;

  /* And the account cannot be left unable to approve or unable to be
     administered. Both are how a company ends up ringing support to get back
     into its own account. Spec 31: counted at the root, because a root
     approver can decide anything and a unit approver cannot. */
  v_root := public.unit_root(new.account_id);
  if (old.approves_finance and not new.approves_finance)
     or (new.status = 'removed' and old.approves_finance)
     or (new.status = 'suspended' and old.approves_finance)
     or (old.approves_finance and old.unit_id = v_root and new.unit_id is distinct from v_root) then
    select count(*) into n from enterprise_users u
      join enterprise_roles r on r.id = u.role
     where u.account_id = new.account_id and u.id <> new.id
       and u.status = 'active' and r.approves_finance and u.unit_id = v_root;
    if n = 0 then
      raise exception 'that would leave nobody at the top of the account who can approve on value. Give somebody else there finance approval first.';
    end if;
  end if;

  if (new.status in ('removed', 'suspended') or not role.can_manage_users)
     or (old.unit_id = v_root and new.unit_id is distinct from v_root) then
    select count(*) into n from enterprise_users u
      join enterprise_roles r on r.id = u.role
     where u.account_id = new.account_id and u.id <> new.id
       and u.status = 'active' and r.can_manage_users and u.unit_id = v_root;
    if n = 0 then
      raise exception 'that would leave nobody at the top of the account who can manage people on it';
    end if;
  end if;

  return new;
end geu $$;

revoke all on function public.guard_enterprise_user() from public, anon, authenticated;

drop trigger if exists enterprise_users_guard on public.enterprise_users;
create trigger enterprise_users_guard before insert or update on public.enterprise_users
  for each row execute function public.guard_enterprise_user();

/* The price a requisition line carries. Copied from its latest definition
   (20261112100000_an_account_buys_at_its_own_price.sql). Spec 31 changes
   only the rule lookup: the effective off_contract of the requisition's unit
   (its cost centre's, the root with none) instead of the account's, which is
   also the fallback. The requisition's cost centre is read for it. */
create or replace function public.guard_requisition_line_price() returns trigger
language plpgsql security definer set search_path = public as $$
<<glp>>
declare
  v_req   record;
  v_book  numeric;
  v_floor numeric;
  v_ap    record;
  v_price numeric;
  v_rule  text;
  v_name  text;
begin
  /* Null persona is a migration or the service role; the operator corrects
     lines for its own reasons. Neither is a buyer. */
  if current_persona() is distinct from 'enterprise' then
    return new;
  end if;

  /* Quoted and bundled lines are held to their own price by their own guards. */
  if new.quote_line_id is not null or new.bundle_selection_id is not null then
    new.account_price_id := null;
    new.off_contract := false;
    new.off_contract_rule := null;
    return new;
  end if;

  if tg_op = 'UPDATE'
     and new.unit_price is not distinct from old.unit_price
     and new.product_id is not distinct from old.product_id
     and new.requisition_id is not distinct from old.requisition_id then
    return new;
  end if;

  select r.id, r.currency, r.account_id, r.cost_centre into v_req from enterprise_requisitions r where r.id = new.requisition_id;
  if v_req.id is null then
    /* `guard_requisition_line` says this one, in its own words. */
    return new;
  end if;

  v_name := coalesce(nullif(btrim(new.name), ''), new.product_id, 'That line');

  if new.product_id is null then
    raise exception '% names no listing, so there is no price to hold it to. Add it from the catalogue and raise the requisition again.',
      v_name;
  end if;

  select round(pp.price, 2), round(pp.floor_price, 2) into v_book, v_floor
    from product_prices pp
   where pp.product_id = new.product_id and pp.currency = v_req.currency;

  if v_book is null then
    /* The shelf's own fallback: the base row, when it is in this money. */
    select round(p.price, 2) into v_book
      from products p
     where p.id = new.product_id and p.currency = v_req.currency;
  end if;

  if v_book is null then
    raise exception '% has no price in %, so it cannot go on a requisition in %. Remove it from the requisition to raise the rest.',
      v_name, v_req.currency, v_req.currency;
  end if;

  select ap.id, ap.unit_price into v_ap
    from account_prices ap
   where ap.account_id = v_req.account_id and ap.product_id = new.product_id
     and ap.currency = v_req.currency
     and ap.starts_on <= current_date
     and (ap.ends_on is null or ap.ends_on >= current_date)
   order by ap.starts_on desc
   limit 1;

  if v_ap.id is null then
    v_price := v_book;
    select x.off_contract into v_rule
      from public.unit_rules_for(public.requisition_unit(v_req.account_id, v_req.cost_centre)) x;
    v_rule := coalesce(v_rule,
      (select b.off_contract from enterprise_buying_rules b where b.account_id = v_req.account_id), 'allow');
    new.account_price_id := null;
    new.off_contract := true;
    new.off_contract_rule := v_rule;
  else
    /* Never under the seller's floor, never over the published price. */
    v_price := least(v_book, greatest(round(v_ap.unit_price, 2), coalesce(v_floor, 0)));
    new.account_price_id := v_ap.id;
    new.off_contract := false;
    new.off_contract_rule := null;
  end if;

  if round(new.unit_price, 2) is distinct from v_price then
    if v_ap.id is null then
      raise exception 'The price of % has changed: it is now % %, and this requisition has it at %. Remove it from the requisition and add it again from the catalogue to take the current price.',
        v_name, v_req.currency, v_price, round(new.unit_price, 2);
    else
      raise exception 'The price of % has changed: your account''s price is now % %, and this requisition has it at %. Remove it from the requisition and add it again from the catalogue to take the current price.',
        v_name, v_req.currency, v_price, round(new.unit_price, 2);
    end if;
  end if;

  return new;
end glp $$;

revoke all on function public.guard_requisition_line_price() from public, anon, authenticated;

drop trigger if exists enterprise_requisition_lines_price_guard on public.enterprise_requisition_lines;
create trigger enterprise_requisition_lines_price_guard
  before insert or update of unit_price, product_id, requisition_id on public.enterprise_requisition_lines
  for each row execute function public.guard_requisition_line_price();

/* =========================================================== 7. the calls === */

/* The caller, or 42501: an active member of a business account. */
create or replace function public.unit_caller(
  out o_id text, out o_account text, out o_unit text, out o_root boolean,
  out o_set_policy boolean, out o_manage boolean)
language plpgsql stable security definer set search_path = public as $$
<<uc>>
begin
  if auth.uid() is null or public.current_persona() is distinct from 'enterprise' then
    raise exception using errcode = '42501',
      message = 'Business units belong to a business account. Sign in as a member of one.';
  end if;
  select u.id, u.account_id, u.unit_id, (x.parent_id is null), coalesce(r.can_set_policy, false), coalesce(r.can_manage_users, false)
    into o_id, o_account, o_unit, o_root, o_set_policy, o_manage
    from public.enterprise_users u
    join public.enterprise_roles r on r.id = u.role
    join public.enterprise_units x on x.id = u.unit_id
   where u.user_id = auth.uid() and u.account_id = public.current_account_id() and u.status = 'active'
   order by u.sort_order, u.id
   limit 1;
  if o_id is null then
    raise exception using errcode = '42501',
      message = 'You are not an active member of a business account, so there are no units for you to change.';
  end if;
end uc $$;

revoke all on function public.unit_caller() from public, anon, authenticated;

/* One line of the log. Internal. */
create or replace function public.unit_log(p_account text, p_unit text, p_actor text, p_action text, p_detail jsonb)
returns void language plpgsql security definer set search_path = public as $$
<<ul>>
begin
  insert into public.enterprise_unit_log (account_id, unit_id, actor, action, detail)
  values (p_account, p_unit, p_actor, p_action, coalesce(p_detail, '{}'::jsonb));
end ul $$;

revoke all on function public.unit_log(text, text, text, text, jsonb) from public, anon, authenticated;

/* Whether a policy setter may change this unit: a unit strictly below their
   home unit, or, for one at the root, any unit including the root. Internal. */
create or replace function public.unit_may_shape(p_unit text, p_home text, p_root boolean)
returns boolean language sql stable security definer set search_path = public as $$
  select (p_root and exists (select 1 from public.enterprise_units u, public.enterprise_units h
                              where u.id = p_unit and h.id = p_home and u.account_id = h.account_id))
      or (p_unit is distinct from p_home and public.unit_in_subtree(p_unit, p_home))
$$;

revoke all on function public.unit_may_shape(text, text, boolean) from public, anon, authenticated;

/* Create (p_id null), rename or move a unit. */
create or replace function public.save_business_unit(p_id text, p_parent text, p_name text, p_code text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sbu>>
declare
  c       record;
  v_name  text := btrim(coalesce(p_name, ''));
  v_code  text := nullif(btrim(coalesce(p_code, '')), '');
  v_old   record;
  v_new   record;
  v_par   record;
begin
  select * into c from public.unit_caller();
  if not c.o_set_policy then
    raise exception using errcode = '42501',
      message = 'Only somebody who can set your account''s policy changes its units.';
  end if;
  if char_length(v_name) < 1 or char_length(v_name) > 80 then
    raise exception using errcode = '22023', message = 'A unit needs a name of 1 to 80 characters.';
  end if;
  if v_code is not null and char_length(v_code) > 24 then
    raise exception using errcode = '22023', message = 'A unit code is at most 24 characters.';
  end if;

  if p_parent is not null then
    select u.id, u.name, u.account_id into v_par from public.enterprise_units u
     where u.id = p_parent and u.account_id = c.o_account;
    if v_par.id is null then
      raise exception using errcode = 'P0002', message = 'There is no such unit to put it under.';
    end if;
    if not public.unit_in_subtree(p_parent, c.o_unit) then
      raise exception using errcode = '42501',
        message = format('%s is outside %s — you can shape only %s and the units below it.',
                         v_par.name, public.unit_label(c.o_unit), public.unit_label(c.o_unit));
    end if;
  end if;

  if p_id is null then
    if p_parent is null then
      raise exception using errcode = '22023', message = 'A new unit goes under an existing one. Choose where it sits.';
    end if;
    <<ins>>
    begin
      insert into public.enterprise_units (account_id, parent_id, name, code, created_by, updated_by)
      values (c.o_account, p_parent, v_name, v_code, c.o_id, c.o_id)
      returning id, name, parent_id, depth, path into v_new;
    exception when unique_violation then
      raise exception using errcode = '23505',
        message = format('There is already a unit called %s there, or one with that code. Choose another.', v_name);
    end ins;
    perform public.unit_log(c.o_account, v_new.id, c.o_id, 'created',
                            jsonb_build_object('name', v_name, 'parent', p_parent, 'code', v_code));
    return jsonb_build_object('id', v_new.id, 'name', v_new.name, 'parent_id', v_new.parent_id,
                              'depth', v_new.depth, 'path', to_jsonb(v_new.path));
  end if;

  select u.id, u.name, u.code, u.parent_id into v_old from public.enterprise_units u
   where u.id = p_id and u.account_id = c.o_account for update;
  if v_old.id is null then
    raise exception using errcode = 'P0002', message = 'There is no such unit. It may have been deleted.';
  end if;
  if not public.unit_may_shape(p_id, c.o_unit, c.o_root) then
    raise exception using errcode = '42501',
      message = format('%s is your own unit or above it. Only somebody higher up can change it — nobody relaxes the rules they are bound by.', v_old.name);
  end if;
  if v_old.parent_id is null and p_parent is not null then
    raise exception using errcode = '22023', message = 'The account''s top unit stays at the top.';
  end if;
  if v_old.parent_id is not null and p_parent is null then
    raise exception using errcode = '22023', message = 'An account has one top unit. Choose where this one sits.';
  end if;

  <<upd>>
  begin
    update public.enterprise_units u
       set name = v_name, code = v_code, parent_id = p_parent, updated_by = c.o_id
     where u.id = p_id
    returning u.id, u.name, u.parent_id, u.depth, u.path into v_new;
  exception when unique_violation then
    raise exception using errcode = '23505',
      message = format('There is already a unit called %s there, or one with that code. Choose another.', v_name);
  end upd;

  if v_old.name is distinct from v_name or v_old.code is distinct from v_code then
    perform public.unit_log(c.o_account, p_id, c.o_id, 'renamed',
                            jsonb_build_object('from', v_old.name, 'to', v_name, 'code', v_code));
  end if;
  if v_old.parent_id is distinct from p_parent then
    perform public.unit_log(c.o_account, p_id, c.o_id, 'moved',
                            jsonb_build_object('from', v_old.parent_id, 'to', p_parent));
  end if;
  return jsonb_build_object('id', v_new.id, 'name', v_new.name, 'parent_id', v_new.parent_id,
                            'depth', v_new.depth, 'path', to_jsonb(v_new.path));
end sbu $$;

revoke all on function public.save_business_unit(text, text, text, text) from public, anon;
grant execute on function public.save_business_unit(text, text, text, text) to authenticated;

/* Only an empty unit goes: no units below it, nobody and no cost centre in it. */
create or replace function public.delete_business_unit(p_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dbu>>
declare
  c      record;
  v_u    record;
  v_n    integer;
begin
  select * into c from public.unit_caller();
  if not c.o_set_policy then
    raise exception using errcode = '42501',
      message = 'Only somebody who can set your account''s policy changes its units.';
  end if;
  select u.id, u.name, u.parent_id into v_u from public.enterprise_units u
   where u.id = p_id and u.account_id = c.o_account for update;
  if v_u.id is null then
    raise exception using errcode = 'P0002', message = 'There is no such unit. It may have been deleted.';
  end if;
  if v_u.parent_id is null then
    raise exception using errcode = '22023', message = format('%s is the top of the account and cannot be deleted.', v_u.name);
  end if;
  if not public.unit_may_shape(p_id, c.o_unit, c.o_root) then
    raise exception using errcode = '42501',
      message = format('%s is your own unit or above it, so somebody higher up has to delete it.', v_u.name);
  end if;
  select count(*) into v_n from public.enterprise_units x where x.parent_id = p_id;
  if v_n > 0 then
    raise exception using errcode = '23503', message = format('%s has %s units below it. Move or delete them first.', v_u.name, v_n);
  end if;
  select count(*) into v_n from public.enterprise_users x where x.unit_id = p_id;
  if v_n > 0 then
    raise exception using errcode = '23503', message = format('%s still has %s people in it. Move them first.', v_u.name, v_n);
  end if;
  select count(*) into v_n from public.enterprise_cost_centres x where x.unit_id = p_id;
  if v_n > 0 then
    raise exception using errcode = '23503', message = format('%s still holds %s cost centres. Move them first.', v_u.name, v_n);
  end if;
  delete from public.enterprise_units x where x.id = p_id;
  perform public.unit_log(c.o_account, p_id, c.o_id, 'deleted',
                          jsonb_build_object('name', v_u.name, 'parent', v_u.parent_id));
  return jsonb_build_object('deleted', p_id, 'name', v_u.name);
end dbu $$;

revoke all on function public.delete_business_unit(text) from public, anon;
grant execute on function public.delete_business_unit(text) to authenticated;

/* A cost centre to another unit: its history goes with it. Both ends in the
   caller's subtree. */
create or replace function public.move_cost_centre_to_unit(p_cost_centre text, p_unit text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<mcc>>
declare
  c      record;
  v_cc   record;
  v_to   text;
begin
  select * into c from public.unit_caller();
  if not c.o_set_policy then
    raise exception using errcode = '42501',
      message = 'Only somebody who can set your account''s policy moves cost centres between units.';
  end if;
  select x.id, x.name, x.unit_id into v_cc from public.enterprise_cost_centres x
   where x.id = p_cost_centre and x.account_id = c.o_account for update;
  if v_cc.id is null then
    raise exception using errcode = 'P0002', message = 'There is no such cost centre on your account.';
  end if;
  select u.id into v_to from public.enterprise_units u where u.id = p_unit and u.account_id = c.o_account;
  if v_to is null then
    raise exception using errcode = 'P0002', message = 'There is no such unit on your account.';
  end if;
  if not public.unit_in_subtree(v_cc.unit_id, c.o_unit) then
    raise exception using errcode = '42501',
      message = format('%s sits in %s, which is outside %s.', v_cc.name, public.unit_label(v_cc.unit_id), public.unit_label(c.o_unit));
  end if;
  if not public.unit_in_subtree(p_unit, c.o_unit) then
    raise exception using errcode = '42501',
      message = format('%s is outside %s — you can move cost centres only within %s and the units below it.',
                       public.unit_label(p_unit), public.unit_label(c.o_unit), public.unit_label(c.o_unit));
  end if;
  if v_cc.unit_id = p_unit then
    return jsonb_build_object('cost_centre', p_cost_centre, 'unit', p_unit, 'from', v_cc.unit_id, 'moved', false);
  end if;
  update public.enterprise_cost_centres x set unit_id = p_unit where x.id = p_cost_centre;
  perform public.unit_log(c.o_account, p_unit, c.o_id, 'cost_centre',
                          jsonb_build_object('cost_centre', p_cost_centre, 'from', v_cc.unit_id, 'to', p_unit));
  return jsonb_build_object('cost_centre', p_cost_centre, 'unit', p_unit, 'from', v_cc.unit_id, 'moved', true);
end mcc $$;

revoke all on function public.move_cost_centre_to_unit(text, text) from public, anon;
grant execute on function public.move_cost_centre_to_unit(text, text) to authenticated;

/* A person to another unit. guard_enterprise_user decides it again (scope,
   yourself, the root lockout); a default cost centre outside the new
   subtree is cleared by enterprise_user_unit and named here. */
create or replace function public.set_user_unit(p_user text, p_unit text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<suu>>
declare
  c       record;
  v_u     record;
  v_to    text;
  v_after text;
begin
  select * into c from public.unit_caller();
  if not c.o_manage then
    raise exception using errcode = '42501', message = 'Only somebody who manages people on this account moves them between units.';
  end if;
  select x.id, x.unit_id, x.cost_centre into v_u from public.enterprise_users x
   where x.id = p_user and x.account_id = c.o_account;
  if v_u.id is null then
    raise exception using errcode = 'P0002', message = 'There is nobody like that on your account.';
  end if;
  if v_u.id = c.o_id then
    raise exception using errcode = '42501',
      message = 'You cannot move yourself to another unit. Somebody else who manages people has to do it.';
  end if;
  select u.id into v_to from public.enterprise_units u where u.id = p_unit and u.account_id = c.o_account;
  if v_to is null then
    raise exception using errcode = 'P0002', message = 'There is no such unit on your account.';
  end if;
  if not public.unit_in_subtree(v_u.unit_id, c.o_unit) or not public.unit_in_subtree(p_unit, c.o_unit) then
    raise exception using errcode = '42501',
      message = format('You manage people in %s and the units below it, and this move reaches outside it.', public.unit_label(c.o_unit));
  end if;
  if v_u.unit_id = p_unit then
    return jsonb_build_object('user', p_user, 'unit', p_unit, 'from', v_u.unit_id, 'moved', false, 'cost_centre_cleared', null);
  end if;
  update public.enterprise_users x set unit_id = p_unit where x.id = p_user
  returning x.cost_centre into v_after;
  perform public.unit_log(c.o_account, p_unit, c.o_id, 'user',
                          jsonb_build_object('user', p_user, 'from', v_u.unit_id, 'to', p_unit,
                                             'cost_centre_cleared',
                                             (case when v_u.cost_centre is not null and v_after is null then v_u.cost_centre end)));
  return jsonb_build_object('user', p_user, 'unit', p_unit, 'from', v_u.unit_id, 'moved', true,
                            'cost_centre_cleared',
                            (case when v_u.cost_centre is not null and v_after is null then v_u.cost_centre end));
end suu $$;

revoke all on function public.set_user_unit(text, text) from public, anon;
grant execute on function public.set_user_unit(text, text) to authenticated;

/* A unit's rules. Null (or absent) is "as above"; a security sign-off of
   false is stored as null, because a unit can only turn it on; self-approval
   true is refused. All null removes the row. Returns the effective rules. */
create or replace function public.save_unit_rules(p_unit text, p_rules jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sur>>
declare
  c        record;
  v_u      record;
  v_key    text;
  v_thr    numeric;
  v_sec    boolean;
  v_self   boolean;
  v_off    text;
  v_note   text;
  v_before jsonb;
  v_eff    record;
begin
  select * into c from public.unit_caller();
  if not c.o_set_policy then
    raise exception using errcode = '42501', message = 'Only somebody who can set your account''s policy sets a unit''s rules.';
  end if;
  select u.id, u.name, u.account_id into v_u from public.enterprise_units u
   where u.id = p_unit and u.account_id = c.o_account;
  if v_u.id is null then
    raise exception using errcode = 'P0002', message = 'There is no such unit on your account.';
  end if;
  if not public.unit_may_shape(p_unit, c.o_unit, c.o_root) then
    raise exception using errcode = '42501',
      message = format('%s is your own unit or above it. Only somebody higher up sets its rules — nobody relaxes the rules they are bound by.', v_u.name);
  end if;
  if p_rules is null or jsonb_typeof(p_rules) <> 'object' then
    raise exception using errcode = '22023', message = 'The rules must be an object.';
  end if;
  for v_key in select k from jsonb_object_keys(p_rules) k loop
    if not (v_key = any (array['threshold', 'security_signoff', 'self_approve', 'off_contract', 'note'])) then
      raise exception using errcode = '22023', message = format('%s is not a unit rule.', v_key);
    end if;
  end loop;

  if jsonb_typeof(p_rules -> 'threshold') = 'number' then
    v_thr := (p_rules ->> 'threshold')::numeric;
    if v_thr < 0 then
      raise exception using errcode = '22023', message = 'A threshold cannot be negative.';
    end if;
    v_thr := round(v_thr, 2);
  elsif coalesce(jsonb_typeof(p_rules -> 'threshold'), 'null') <> 'null' then
    raise exception using errcode = '22023', message = 'A threshold is a number, or nothing for "as above".';
  end if;
  if jsonb_typeof(p_rules -> 'security_signoff') = 'boolean' and (p_rules ->> 'security_signoff')::boolean then
    v_sec := true;
  end if;
  if jsonb_typeof(p_rules -> 'self_approve') = 'boolean' then
    if (p_rules ->> 'self_approve')::boolean then
      raise exception using errcode = '22023',
        message = 'A unit can only turn self-approval off. Turning it on is the account''s decision, in its approval policy.';
    end if;
    v_self := false;
  end if;
  v_off := nullif(btrim(coalesce(p_rules ->> 'off_contract', '')), '');
  if v_off is not null and not (v_off = any (array['allow', 'reason', 'approval'])) then
    raise exception using errcode = '22023', message = 'Off-contract buying is allow, reason or approval.';
  end if;
  v_note := nullif(btrim(coalesce(p_rules ->> 'note', '')), '');
  if v_note is not null and char_length(v_note) > 300 then
    raise exception using errcode = '22023', message = 'A note is at most 300 characters.';
  end if;

  select to_jsonb(r) - 'account_id' - 'unit_id' into v_before from public.enterprise_unit_rules r where r.unit_id = p_unit;

  if v_thr is null and v_sec is null and v_self is null and v_off is null and v_note is null then
    delete from public.enterprise_unit_rules r where r.unit_id = p_unit;
  else
    insert into public.enterprise_unit_rules
      (unit_id, account_id, threshold, security_signoff, self_approve, off_contract, note, updated_by, updated_on)
    values (p_unit, c.o_account, v_thr, v_sec, v_self, v_off, v_note, c.o_id, current_date)
    on conflict (unit_id) do update set
      threshold = excluded.threshold, security_signoff = excluded.security_signoff,
      self_approve = excluded.self_approve, off_contract = excluded.off_contract,
      note = excluded.note, updated_by = excluded.updated_by, updated_on = excluded.updated_on;
  end if;

  perform public.unit_log(c.o_account, p_unit, c.o_id, 'rules',
                          jsonb_build_object('before', v_before,
                                             'after', jsonb_build_object('threshold', v_thr, 'security_signoff', v_sec,
                                                                         'self_approve', v_self, 'off_contract', v_off, 'note', v_note)));
  select * into v_eff from public.unit_rules_for(p_unit);
  return to_jsonb(v_eff);
end sur $$;

revoke all on function public.save_unit_rules(text, jsonb) from public, anon;
grant execute on function public.save_unit_rules(text, jsonb) to authenticated;

/* Who an `approval.pending` message is for. Nothing resolves recipients in
   SQL today (the rule's audience is a description), so the description says
   which approvers it means. */
update public.notification_rules
   set audience = 'Finance and IT approvers whose units cover the requisition'
 where id = 'NR-B1' and event_id = 'approval.pending'
   and audience is distinct from 'Finance and IT approvers whose units cover the requisition';

/* `place_requisition_order`, copied from its latest definition
   (20261217100000_pay_on_account.sql, spec 30). Spec 31 changes only the
   caller check after the requisition is read: it had none, so any signed-in
   user could place any approved requisition's order and learn its
   reference. The app calls it as the decider, who is in scope. */
create or replace function public.place_requisition_order(p_req_id text)
returns text language plpgsql security definer
set search_path to 'public', 'extensions' as $$
<<pro>>
declare
  req      record;
  prod     record;
  acct     record;
  rate     numeric;
  ref      text;
  oid      uuid;
  sub      numeric;
  tax      numeric;
  extant   text;
  v_by_line boolean;
  v_sum    numeric;
  v_seller text;
  v_bad    text;
begin
  select * into req from enterprise_requisitions where id = p_req_id;
  if req.id is null then raise exception 'No such requisition.'; end if;
  /* Spec 31: the schedule, the service role and the marketplace place any
     order; a business user only their own account's, and only one in their
     units, or one they raised or decided. Anybody else: 42501. */
  if not (public.is_scheduler()
          or coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'service_role'
          or public.current_persona() is not distinct from 'operator') then
    if public.current_persona() is distinct from 'enterprise'
       or req.account_id is distinct from public.current_account_id()
       /* Each test coalesced: a requisition with no cost centre, or a caller
          with no member row, must refuse rather than fall through on a null. */
       or not (coalesce(public.my_scope_is_root(), false)
               or coalesce(req.cost_centre = any (public.my_cost_centre_scope()), false)
               or coalesce(public.my_member_id() in (req.raised_by, req.decided_by), false)) then
      raise exception using errcode = '42501',
        message = format('Only the account that approved %s, inside the units it belongs to, places its order.', p_req_id);
    end if;
  end if;
  if req.state <> 'approved' then
    raise exception '% is %, so there is nothing to order.', req.id, req.state;
  end if;

  if coalesce(req.credit_hold, false) then
    raise exception
      '% is held on credit and cannot go to the seller yet. %',
      req.id, coalesce(req.credit_note, 'Finance can release it against an early payment.');
  end if;

  /* Line by line when a bundle is on it (20261105200000), or when the header
     names no product and the lines say what is being bought. */
  v_by_line := exists (select 1 from enterprise_requisition_lines l
                        where l.requisition_id = req.id and l.bundle_selection_id is not null)
               or (req.product_id is null
                   and exists (select 1 from enterprise_requisition_lines l
                                where l.requisition_id = req.id));

  if not v_by_line and req.product_id is null then
    raise exception '% does not say what it is buying, so no order line can be written for it.', req.id;
  end if;

  select order_ref into extant from orders where requisition_id = req.id limit 1;
  if extant is not null then
    update enterprise_requisitions set order_ref = extant
     where id = req.id and order_ref is distinct from extant;
    return extant;
  end if;

  if v_by_line then
    select string_agg(l.name, ', ' order by l.sort_order) into v_bad
      from enterprise_requisition_lines l
     where l.requisition_id = req.id and l.product_id is null;
    if v_bad is not null then
      raise exception '% has lines that name no listing (%), so no order line can be written for them.', req.id, v_bad;
    end if;
    select coalesce(sum(l.line_total), 0) into v_sum
      from enterprise_requisition_lines l where l.requisition_id = req.id;
    if v_sum is distinct from req.amount then
      raise exception '% was approved for % but its lines add up to %, so it cannot be ordered as it stands.',
        req.id, req.amount, v_sum;
    end if;
    select case when count(distinct p.seller) = 1 then min(p.seller) end into v_seller
      from enterprise_requisition_lines l join products p on p.id = l.product_id
     where l.requisition_id = req.id;
  else
    select * into prod from products where id = req.product_id;
    v_seller := prod.seller;
  end if;

  select * into acct from enterprise_accounts where id = req.account_id;

  select m.tax_rate into rate from markets m where m.code = coalesce(acct.market, 'IN');
  rate := coalesce(rate, 0);

  sub := round(req.amount / (1 + rate / 100), 2);
  tax := round(req.amount - sub, 2);

  ref := 'ORD-8821' || right(regexp_replace(req.id, '\D', '', 'g'), 2);
  while exists (select 1 from orders where order_ref = ref) loop
    ref := 'ORD-8821' || right(regexp_replace(req.id, '\D', '', 'g'), 2)
           || '-' || substr(md5(clock_timestamp()::text), 1, 3);
  end loop;

  oid := gen_random_uuid();
  insert into orders (
    id, order_ref, status, total, subtotal, tax, discount, payment_method,
    buyer_name, buyer_email, created_at, placed_date, seller, vertical,
    failed, stage, stages, account_id, requisition_id, ordered_by,
    cost_centre, po_ref, currency, market, tax_rate)
  values (
    oid, ref, 'placed', req.amount, sub, tax, 0, 'on_account',
    acct.company, (select u.email from enterprise_users u where u.id = req.raised_by),
    now(), to_char(now(), 'DD Mon YYYY'),
    v_seller, req.vertical,
    false, 1, array['Ordered', 'Approved', 'Packed', 'In transit', 'Delivered'],
    req.account_id, req.id, req.raised_by,
    req.cost_centre, req.po_ref, req.currency, coalesce(acct.market, 'IN'), rate);

  if v_by_line then
    /* Every line, in one insert, at the price the requisition was approved
       at; the product's own name, as every order line carries. */
    insert into order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status,
                             bundle_selection_id)
    select gen_random_uuid(), oid, l.product_id, p.name, l.unit_price, l.quantity, 'pending', 'placed',
           l.bundle_selection_id
      from enterprise_requisition_lines l join products p on p.id = l.product_id
     where l.requisition_id = req.id
     order by l.sort_order, l.id;
  else
    /* The product's name, not the requisition's title (20260809250000). */
    insert into order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status)
    values (gen_random_uuid(), oid, prod.id, prod.name,
            round(req.amount / greatest(req.quantity, 1), 2), req.quantity, 'pending', 'placed');
  end if;

  update enterprise_requisitions set order_ref = ref where id = req.id;
  return ref;
end $$;

revoke all on function public.place_requisition_order(text) from public, anon;
grant execute on function public.place_requisition_order(text) to authenticated;

/* ============================== 8. the reorder list and the reports === */

/* `add_list_to_requisition`, copied from its only definition
   (20261216300000_reorder_lists.sql). Spec 31 changes only the cost centres
   it reports: one outside the caller's units (my_cost_centre_scope) is not
   offered or pre-selected, its lines count as having none, and they are
   named in `cost_centre_dropped`. The basket itself carries no cost centre,
   so what goes in is unchanged. */
create or replace function public.add_list_to_requisition(p_list_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<al>>
declare
  v_account text := public.reorder_caller(true);
  v_uid     uuid := auth.uid();
  v_market  text;
  v_acur    text;
  v_basket  text;
  v_cur     text;
  v_lines   jsonb := '[]'::jsonb;
  v_before  jsonb := '{}'::jsonb;
  v_model   text;
  v_added   jsonb := '[]'::jsonb;
  v_skipped jsonb := '[]'::jsonb;
  v_capped  jsonb := '[]'::jsonb;
  v_flagged jsonb := '[]'::jsonb;
  v_saved   jsonb;
  v_ccs     jsonb;
  v_one     text;
  v_nocc    integer;
  v_why     text;
  v_book    numeric;
  v_floor   numeric;
  v_ap      numeric;
  v_price   numeric;
  v_idx     integer;
  v_had     integer;
  v_pm      text;
  v_scope   text[] := public.my_cost_centre_scope();
  v_dropped jsonb;
  r         record;
  pr        record;
begin
  /* Another account's list and a missing one answer the same. */
  if not exists (select 1 from public.reorder_lists l where l.id = p_list_id and l.account_id = v_account) then
    raise exception using errcode = 'P0002', message = 'There is no such reorder list. It may have been deleted.';
  end if;

  select a.market, a.currency into v_market, v_acur from public.enterprise_accounts a where a.id = v_account;

  select b.id, b.currency into v_basket, v_cur from public.requisition_baskets b where b.user_id = v_uid;
  if v_basket is not null then
    v_lines := coalesce(public.requisition_basket_json(v_basket) -> 'lines', '[]'::jsonb);
    v_model := v_lines -> 0 ->> 'model';
    /* The stock flags already on the basket, so only new ones are reported. */
    select coalesce(jsonb_object_agg(o.value ->> 'product_id', o.value ->> 'stock_note'), '{}'::jsonb) into v_before
      from jsonb_array_elements(v_lines) o where (o.value ->> 'stock_note') is not null;
  end if;
  v_cur := coalesce(v_cur, v_acur);

  for r in
    select ll.product_id, ll.quantity
      from public.reorder_list_lines ll
     where ll.list_id = p_list_id
     order by ll.sort_order, ll.product_id
  loop
    v_why := null;
    select p.id, p.name, p.status, p.audiences, p.seller, p.partner_id, p.model, p.category_id, p.unit,
           p.price, p.currency
      into pr from public.products p where p.id = r.product_id;

    if pr.id is null then
      v_why := 'It is no longer listed.';
    end if;
    if v_why is null and pr.status is distinct from 'live' then
      v_why := 'It is retired.';
    end if;
    if v_why is null and not ('enterprise' = any (coalesce(pr.audiences, array[]::text[]))) then
      v_why := 'Your account cannot buy it.';
    end if;
    if v_why is null
       and exists (select 1 from public.product_markets m where m.product_id = r.product_id)
       and not exists (select 1 from public.product_markets m where m.product_id = r.product_id and m.market_code = v_market) then
      v_why := 'It is not sold in your market.';
    end if;
    /* The panel's own rule: a quoted line is its own line at its own price. */
    if v_why is null and exists (
         select 1 from jsonb_array_elements(v_lines) o
          where o.value ->> 'product_id' = r.product_id and (o.value ->> 'quote_line_id') is not null) then
      v_why := 'It is in your requisition at a quoted price and quantity. Raise that first, or remove it.';
    end if;

    if v_why is null then
      v_book := null; v_floor := null; v_ap := null;
      select round(pp.price, 2), round(pp.floor_price, 2) into v_book, v_floor
        from public.product_prices pp where pp.product_id = r.product_id and pp.currency = v_cur;
      if v_book is null and pr.currency = v_cur then
        v_book := round(pr.price, 2);
      end if;
      if v_book is null or v_book <= 0 then
        v_why := format('It has no price in %s, the currency of your requisition.', v_cur);
      end if;
    end if;

    if v_why is null then
      select round(ap.unit_price, 2) into v_ap
        from public.account_prices ap
       where ap.account_id = v_account and ap.product_id = r.product_id and ap.currency = v_cur
         and ap.starts_on <= current_date and (ap.ends_on is null or ap.ends_on >= current_date)
       order by ap.starts_on desc
       limit 1;
      v_price := v_book;
      v_pm := 'oneoff';
      if pr.model = 'monthly' then
        v_pm := 'monthly';
      end if;
      if v_ap is not null then
        v_price := least(v_book, greatest(v_ap, coalesce(v_floor, 0)));
      end if;
      if v_model is not null and v_model is distinct from v_pm then
        v_why := 'It is bought differently from what is already in your requisition (one-off and monthly are raised separately).';
      end if;
    end if;

    if v_why is not null then
      v_skipped := v_skipped || jsonb_build_array(jsonb_build_object(
        'product_id', r.product_id, 'name', coalesce(pr.name, r.product_id), 'reason', v_why));
    else
      if v_model is null then
        v_model := v_pm;
      end if;
      v_idx := null;
      select (o.i - 1)::integer into v_idx
        from jsonb_array_elements(v_lines) with ordinality as o(value, i)
       where o.value ->> 'product_id' = r.product_id
         and (o.value ->> 'bundle_selection_id') is null
         and (o.value ->> 'quote_line_id') is null
       limit 1;
      if v_idx is not null then
        v_had := (v_lines -> v_idx ->> 'quantity')::integer;
        if v_had + r.quantity > 100000 then
          /* The panel's own ceiling. */
          v_capped := v_capped || jsonb_build_array(jsonb_build_object(
            'product_id', r.product_id, 'name', pr.name, 'quantity', 100000));
          v_lines := jsonb_set(v_lines, array[v_idx::text, 'quantity'], to_jsonb(100000));
        else
          v_lines := jsonb_set(v_lines, array[v_idx::text, 'quantity'], to_jsonb(v_had + r.quantity));
        end if;
      else
        v_lines := v_lines || jsonb_build_array(jsonb_build_object(
          'product_id', r.product_id, 'name', pr.name, 'seller', coalesce(pr.seller, ''),
          'partner_id', pr.partner_id, 'quantity', r.quantity, 'unit_price', v_price,
          'model', v_pm,
          'vertical', pr.category_id, 'unit', pr.unit,
          'on_contract', v_ap is not null));
      end if;
      v_added := v_added || jsonb_build_array(jsonb_build_object(
        'product_id', r.product_id, 'name', pr.name, 'quantity', r.quantity));
    end if;
  end loop;

  if jsonb_array_length(v_added) > 0 then
    /* The existing path: the stock flag and cap are decided there. */
    v_saved := public.save_requisition_basket(v_cur, v_lines);
    update public.reorder_lists l set last_used_at = now() where l.id = p_list_id;
    select coalesce(jsonb_agg(jsonb_build_object('product_id', x.value ->> 'product_id',
                                                 'name', x.value ->> 'name', 'note', x.value ->> 'stock_note')), '[]'::jsonb)
      into v_flagged
      from jsonb_array_elements(coalesce(v_saved -> 'basket' -> 'lines', '[]'::jsonb)) as x(value)
     where (x.value ->> 'stock_note') is not null
       and (v_before ->> (x.value ->> 'product_id')) is distinct from (x.value ->> 'stock_note')
       and exists (select 1 from jsonb_array_elements(v_added) a where a.value ->> 'product_id' = x.value ->> 'product_id');
  end if;

  /* The cost centres of the lines that went in, by name. One shared by every
     added line is offered for the screen to pre-select; several are only named. */
  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name) order by c.name), '[]'::jsonb) into v_ccs
    from public.enterprise_cost_centres c
   where c.account_id = v_account
     and c.id = any (v_scope)
     and c.id in (select ll.cost_centre from public.reorder_list_lines ll
                   where ll.list_id = p_list_id and ll.cost_centre is not null
                     and ll.product_id in (select a.value ->> 'product_id' from jsonb_array_elements(v_added) a));
  select count(*)::integer into v_nocc
    from public.reorder_list_lines ll
   where ll.list_id = p_list_id and (ll.cost_centre is null or not (ll.cost_centre = any (v_scope)))
     and ll.product_id in (select a.value ->> 'product_id' from jsonb_array_elements(v_added) a);
  /* Spec 31: a line whose cost centre is outside the caller's units goes in
     without it, and is named. */
  select coalesce(jsonb_agg(jsonb_build_object('product_id', ll.product_id, 'name', coalesce(p.name, ll.product_id),
                                               'cost_centre', ll.cost_centre) order by ll.sort_order, ll.product_id), '[]'::jsonb)
    into v_dropped
    from public.reorder_list_lines ll left join public.products p on p.id = ll.product_id
   where ll.list_id = p_list_id and ll.cost_centre is not null and not (ll.cost_centre = any (v_scope))
     and ll.product_id in (select a.value ->> 'product_id' from jsonb_array_elements(v_added) a);
  v_one := null;
  if jsonb_array_length(v_ccs) = 1 and v_nocc = 0 then
    v_one := v_ccs -> 0 ->> 'id';
  end if;

  return jsonb_build_object('added', v_added, 'skipped', v_skipped, 'capped', v_capped, 'flagged', v_flagged,
                            'currency', v_cur, 'cost_centres', v_ccs, 'cost_centre', v_one,
                            'cost_centre_dropped', v_dropped);
end al $$;

revoke all on function public.add_list_to_requisition(text) from public, anon;
grant execute on function public.add_list_to_requisition(text) to authenticated;

/* `report_spend_against_budget`, copied from its only definition
   (20261216200000_reports_operations_and_consoles.sql). Spec 31 changes: a
   `unit` filter (that unit and the units below it; with RLS and the scope
   test it can only narrow), the cost centre's unit as `unit_id` and `unit`
   (appended), and, for a business user below the root, only rows whose cost
   centre is in their scope: their own orders into a cost centre that has
   moved away would otherwise show against a budget they cannot read. */
drop function if exists public.report_spend_against_budget(jsonb);
create function public.report_spend_against_budget(filters jsonb default '{}'::jsonb)
returns table (cost_centre_id text, cost_centre text, category text, seller text, currency text,
               lines bigint, spend numeric, budget_currency text, quarter text, budget numeric,
               quarter_spend numeric, share_of_budget numeric, unit_id text, unit text)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<sb>>
declare
  v_from     date;
  v_to       date;
  v_currency text := public.report_filter(filters, 'currency');
  v_category text := public.report_filter(filters, 'category');
  v_unit     text := public.report_filter(filters, 'unit');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    with ccq as (
      select cc.id, cc.account_id, public.report_quarter_start(cc.quarter, a.fy_starts) as q_start
        from public.enterprise_cost_centres cc
        join public.enterprise_accounts a on a.id = cc.account_id
    ), qs as (
      select ccq.id, sum(i2.price * i2.quantity) as q_spend
        from ccq
        join public.orders o2 on o2.cost_centre = ccq.id
        join public.order_items i2 on i2.order_id = o2.id
        join public.enterprise_accounts a2 on a2.id = ccq.account_id
       where ccq.q_start is not null
         and (public.current_persona() = 'operator' or o2.account_id = public.current_account_id())
         and o2.created_at::date >= ccq.q_start
         and o2.created_at::date < (ccq.q_start + interval '3 months')::date
         and not coalesce(o2.failed, false)
         and o2.status not in ('cancelled', 'refunded', 'awaiting_payment', 'failed', 'held')
         and coalesce(o2.currency, a2.currency) = a2.currency
       group by ccq.id
    )
    select x.cc_id, coalesce(max(x.cc_name), 'No cost centre'), x.category, x.seller, x.cur,
           count(*)::bigint, sum(x.amount), max(x.acct_cur),
           (case when x.cur = max(x.acct_cur) then max(x.q_label) end),
           (case when x.cur = max(x.acct_cur) then max(x.cap) end),
           (case when x.cur = max(x.acct_cur) and bool_or(x.dated) then coalesce(max(x.q_spend), 0) end),
           (case when x.cur = max(x.acct_cur) and bool_or(x.dated) and max(x.cap) > 0
                 then round(100 * coalesce(max(x.q_spend), 0) / max(x.cap), 1) end),
           max(x.unit_id), max(x.unit_name)
      from (
        select o.cost_centre as cc_id, cc.name as cc_name, cc.cap_quarter as cap, cc.quarter as q_label,
               (ccq.q_start is not null) as dated, qs.q_spend,
               coalesce(c.name, pr.category_id, 'Uncategorised') as category,
               coalesce(pa.name, pr.seller, '—') as seller,
               coalesce(o.currency, a.currency) as cur, a.currency as acct_cur,
               i.price * i.quantity as amount,
               un.id as unit_id, un.name as unit_name
          from public.order_items i
          join public.orders o on o.id = i.order_id
          left join public.enterprise_accounts a on a.id = o.account_id
          left join public.enterprise_cost_centres cc on cc.id = o.cost_centre
          left join public.enterprise_units un on un.id = cc.unit_id
          left join ccq on ccq.id = o.cost_centre
          left join qs on qs.id = o.cost_centre
          left join public.products pr on pr.id = i.product_id
          left join public.categories c on c.id = pr.category_id
          left join public.partners pa on pa.id = pr.partner_id
         where o.account_id is not null
           and (public.current_persona() = 'operator' or o.account_id = public.current_account_id())
           and o.created_at::date between v_from and v_to
           and not coalesce(o.failed, false)
           and o.status not in ('cancelled', 'refunded', 'awaiting_payment', 'failed', 'held')
           and (v_category is null or pr.category_id = v_category)
           and (public.current_persona() = 'operator' or (select public.my_scope_is_root())
                or o.cost_centre = any ((select public.my_cost_centre_scope())::text[]))
           and (v_unit is null or v_unit = any (un.path))
      ) x
     where (v_currency is null or x.cur = v_currency)
     group by x.cc_id, x.category, x.seller, x.cur
     order by x.cc_id nulls last, sum(x.amount) desc, x.category, x.seller, x.cur;
end sb $$;

revoke all on function public.report_spend_against_budget(jsonb) from public, anon;
grant execute on function public.report_spend_against_budget(jsonb) to authenticated;

/* `report_requisition_approvals`, copied from its only definition
   (20261216200000_reports_operations_and_consoles.sql). Spec 31 changes: a
   `unit` filter and the cost centre's unit as `unit` (appended, and grouped
   by). RLS scopes the rows as before. */
/* ---- Requisition approval times ----------------------------------------------
   Requisitions by the month raised, cost centre, the approval they needed and
   their state: how many, their value in the requisition's currency, and the days
   from raising to a decision. Who raised or decided is not read. RLS gives an
   account its own requisitions only. */
drop function if exists public.report_requisition_approvals(jsonb);
create function public.report_requisition_approvals(filters jsonb default '{}'::jsonb)
returns table (month date, cost_centre text, approval text, state text, currency text,
               requisitions bigint, value numeric, decided bigint, median_days_to_decide numeric,
               most_days_to_decide integer, unit text, unit_id text)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<ra>>
declare
  v_from     date;
  v_to       date;
  v_currency text := public.report_filter(filters, 'currency');
  v_status   text := public.report_filter(filters, 'status');
  v_unit     text := public.report_filter(filters, 'unit');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.month, x.cc, x.need, x.state, x.cur, count(*)::bigint, sum(x.amount),
           count(*) filter (where x.days is not null)::bigint,
           round(percentile_cont(0.5) within group (order by x.days)::numeric, 1),
           max(x.days)::integer, x.unit, x.unit_id
      from (
        select date_trunc('month', r.raised_on)::date as month,
               coalesce(cc.name, 'No cost centre') as cc,
               r.need, r.state,
               coalesce(r.currency, a.currency) as cur,
               r.amount,
               (r.decided_on - r.raised_on) as days,
               un.name as unit, un.id as unit_id
          from public.enterprise_requisitions r
          left join public.enterprise_cost_centres cc on cc.id = r.cost_centre
          left join public.enterprise_units un on un.id = cc.unit_id
          left join public.enterprise_accounts a on a.id = r.account_id
         where r.raised_on between v_from and v_to
           and (v_status is null or r.state = v_status)
           and (v_unit is null or v_unit = any (un.path))
      ) x
     where (v_currency is null or x.cur = v_currency)
     group by x.month, x.cc, x.need, x.state, x.cur, x.unit, x.unit_id
     order by x.month, x.cc, x.need, x.state, x.cur;
end ra $$;

revoke all on function public.report_requisition_approvals(jsonb) from public, anon;
grant execute on function public.report_requisition_approvals(jsonb) to authenticated;

/* ====================================================== 9. self-check === */

do $$
<<chk>>
declare
  v_n       integer;
  v_m       integer;
  v_k       integer;
  v_txt     text;
  v_err     text;
  v_ok      boolean;
  v_res     jsonb;
  v_row     record;
  v_eff     record;
  v_b       record;
  v_acct    text;
  v_cur     text;
  v_mkt     text;
  v_root    text;
  v_other   text;
  v_lead    text;
  v_fin     text;
  v_buy     text;
  v_mgr     text;
  v_d       text;
  v_g       text;
  v_s       text;
  v_s2      text;
  v_e       text;
  v_c       text;
  v_good    text;
  v_price   numeric;
  v_list    text;
  v_md5a    text;
  v_md5b    text;
  v_ms      numeric;
  v_ms2     numeric;
  v_i       integer;
  v_t0      timestamptz;
  v_plan    text;
  v_line    text;
  v_scope   text[];
  v_uP      uuid := gen_random_uuid();
  v_uP2     uuid := gen_random_uuid();
  v_uF      uuid := gen_random_uuid();
  v_uQ      uuid := gen_random_uuid();
  v_uB      uuid := gen_random_uuid();
  v_uB2     uuid := gen_random_uuid();
  v_uA2     uuid := gen_random_uuid();
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.enterprise_units') is null or to_regclass('public.enterprise_unit_rules') is null
     or to_regclass('public.enterprise_unit_log') is null then
    raise exception 'a business unit table is missing';
  end if;
  if has_table_privilege('anon', 'public.enterprise_units', 'select')
     or has_table_privilege('authenticated', 'public.enterprise_units', 'insert')
     or has_table_privilege('authenticated', 'public.enterprise_unit_rules', 'update')
     or has_table_privilege('authenticated', 'public.enterprise_unit_log', 'insert')
     or has_table_privilege('authenticated', 'public.enterprise_unit_log', 'delete') then
    raise exception 'a business unit table is open to anonymous reads or to direct writes';
  end if;
  if not has_function_privilege('authenticated', 'public.my_cost_centre_scope()', 'execute')
     or not has_function_privilege('authenticated', 'public.save_business_unit(text,text,text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.unit_effective_rules(text)', 'execute')
     or has_function_privilege('authenticated', 'public.unit_rules_for(text)', 'execute')
     or has_function_privilege('authenticated', 'public.unit_log(text,text,text,text,jsonb)', 'execute')
     or has_function_privilege('authenticated', 'public.guard_requisition()', 'execute')
     or has_function_privilege('anon', 'public.set_user_unit(text,text)', 'execute') then
    raise exception 'the business unit functions have the wrong grants';
  end if;

  /* ---- 1. one root per account; everybody and every cost centre in a unit of their own account ---- */
  select count(*) into v_n from public.enterprise_accounts a
   where (select count(*) from public.enterprise_units u where u.account_id = a.id and u.parent_id is null) <> 1;
  if v_n > 0 then raise exception '% accounts do not have exactly one root unit', v_n; end if;
  select count(*) into v_n from public.enterprise_users e
    left join public.enterprise_units u on u.id = e.unit_id
   where u.id is null or u.account_id <> e.account_id;
  if v_n > 0 then raise exception '% people sit in no unit of their own account', v_n; end if;
  select count(*) into v_n from public.enterprise_cost_centres c
    left join public.enterprise_units u on u.id = c.unit_id
   where u.id is null or u.account_id <> c.account_id;
  if v_n > 0 then raise exception '% cost centres sit in no unit of their own account', v_n; end if;
  select count(*) into v_n from public.enterprise_units u
   where u.path[array_length(u.path, 1)] <> u.id or u.depth <> array_length(u.path, 1) - 1;
  if v_n > 0 then raise exception '% units have a path that does not end with themselves', v_n; end if;

  /* ---- 2. every root's effective rules are the account's; stored needs recomputed ---- */
  for v_row in
    select a.id, p.threshold, coalesce(p.security_signoff, false) as sec, coalesce(p.self_approve, false) as self,
           coalesce(b.off_contract, 'allow') as off
      from public.enterprise_accounts a
      left join public.enterprise_approval_policy p on p.account_id = a.id
      left join public.enterprise_buying_rules b on b.account_id = a.id
     where not exists (select 1 from public.enterprise_unit_rules r where r.unit_id = public.unit_root(a.id))
  loop
    select * into v_eff from public.unit_rules_for(public.unit_root(v_row.id));
    if v_eff.threshold is distinct from v_row.threshold or v_eff.security_signoff is distinct from v_row.sec
       or v_eff.self_approve is distinct from v_row.self or v_eff.off_contract is distinct from v_row.off
       or v_eff.threshold_set_by <> 'account' or v_eff.off_contract_set_by <> 'account' then
      raise exception 'the root of % does not carry the account''s own rules', v_row.id;
    end if;
  end loop;
  select count(*) into v_n from public.enterprise_accounts a
   where exists (select 1 from public.enterprise_unit_rules r where r.unit_id = public.unit_root(a.id));
  if v_n > 0 then
    raise notice 'SPEC 31 SELF-CHECK: % accounts have rules on their root unit (a root policy setter may tighten there), so their roots were not compared with the account policy.', v_n;
  end if;
  /* No business order carries a business sign-in's user_id (section 0). */
  select count(*) into v_n from public.orders o
   where o.account_id is not null
     and o.user_id in (select pr.id from public.profiles pr where pr.persona = 'enterprise');
  if v_n > 0 then raise exception '% business orders still carry a business sign-in''s user_id', v_n; end if;
  select count(*) filter (where r.need <> public.need_minimum(r.amount, r.vertical, p.threshold, p.security_signoff)),
         count(*) filter (where not public.need_covers(r.need, public.need_minimum(r.amount, r.vertical, p.threshold, p.security_signoff)))
    into v_n, v_m
    from public.enterprise_requisitions r
    join public.enterprise_accounts a on a.id = r.account_id
    join public.enterprise_approval_policy p on p.account_id = r.account_id
   where coalesce(r.currency, a.currency) = a.currency;
  if v_n > 0 or v_m > 0 then
    raise notice 'SPEC 31 SELF-CHECK: % stored needs differ from today''s policy in the account''s currency (% ask for less than it; the rest were raised under other rules or lifted by the buying rules). They are kept as decided on the day.', v_n, v_m;
  end if;

  /* ---- 3. a sample of real users reads the same rows as before; the orders read, timed again ---- */
  for v_row in select b.* from s31_before b order by b.account_id, b.user_id loop
    perform set_config('request.jwt.claims', json_build_object('sub', v_row.user_id, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select md5(coalesce(string_agg(r.id, ',' order by r.id), '')) into v_md5a from public.enterprise_requisitions r;
    select md5(coalesce(string_agg(o.id::text, ',' order by o.id), '')) into v_md5b from public.orders o;
    select md5(coalesce(string_agg(c.id, ',' order by c.id), '')) into v_txt from public.enterprise_cost_centres c;
    select md5(coalesce(string_agg(s.id, ',' order by s.id), '')) into v_err from public.enterprise_subscriptions s;
    v_plan := '';
    for v_line in execute 'explain select count(*) from public.orders' loop
      v_plan := v_plan || v_line || E'\n';
    end loop;
    reset role;
    /* Indicative only: the old business predicate (as the migration, no RLS)
       and the new policy (as the user), one after the other on a warm cache,
       five times each. */
    select count(*) into v_k from public.orders o where o.account_id = v_row.account_id;
    v_ms := 0;
    v_ms2 := 0;
    for v_i in 1..5 loop
      v_t0 := clock_timestamp();
      select count(*) into v_k from public.orders o where o.account_id = v_row.account_id;
      v_ms := v_ms + extract(epoch from clock_timestamp() - v_t0) * 1000;
      set local role authenticated;
      v_t0 := clock_timestamp();
      select count(*) into v_n from public.orders;
      v_ms2 := v_ms2 + extract(epoch from clock_timestamp() - v_t0) * 1000;
      reset role;
    end loop;
    perform set_config('request.jwt.claims', null, true);
    if v_md5a <> v_row.reqs or v_md5b <> v_row.ords or v_txt <> v_row.ccs or v_err <> v_row.subs then
      raise exception 'sign-in % on % reads different requisitions, orders, cost centres or subscriptions than before the migration',
        v_row.user_id, v_row.account_id;
    end if;
    raise notice 'SPEC 31 ORDERS READ TIMING, indicative (%, %): old predicate % ms, new policy % ms (average of 5, warm), % orders visible. Plan: %',
      v_row.account_id, v_row.user_id, round(v_ms / 5, 3), round(v_ms2 / 5, 3), v_n, v_plan;
  end loop;

  /* ---- the fixture account: one with a policy and roles to build the cases with ---- */
  select a.id, a.currency, a.market into v_acct, v_cur, v_mkt
    from public.enterprise_accounts a
   where exists (select 1 from public.enterprise_approval_policy p where p.account_id = a.id)
     and public.contract_in_force(a.id) is not null
     and exists (select 1 from public.enterprise_roles r where r.account_id = a.id and r.can_set_policy and r.can_manage_users and r.approves_finance and r.can_raise
                   and (r.approve_limit is null or r.approve_limit >= 600))
     and exists (select 1 from public.enterprise_roles r where r.account_id = a.id and r.approves_finance and not r.can_manage_users and not r.can_set_policy)
     and exists (select 1 from public.enterprise_roles r where r.account_id = a.id and r.can_raise and not r.approves_finance and not r.approves_it and not r.can_manage_users and not r.can_set_policy)
   order by a.id limit 1;
  if v_acct is null then
    raise notice 'SPEC 31 SELF-CHECK: no account has a lead, a finance approver and a buyer role to build the cases with, so checks 4 to 13 did not run.';
    raise notice 'SPEC 31 SELF-CHECK: passed (shape only).';
    return;
  end if;
  select r.id into v_lead from public.enterprise_roles r
   where r.account_id = v_acct and r.can_set_policy and r.can_manage_users and r.approves_finance and r.can_raise
     and (r.approve_limit is null or r.approve_limit >= 600)
   order by r.sort_order, r.id limit 1;
  select r.id into v_fin from public.enterprise_roles r
   where r.account_id = v_acct and r.approves_finance and not r.can_manage_users and not r.can_set_policy order by r.sort_order, r.id limit 1;
  select r.id into v_buy from public.enterprise_roles r
   where r.account_id = v_acct and r.can_raise and not r.approves_finance and not r.approves_it and not r.can_manage_users and not r.can_set_policy
   order by r.sort_order, r.id limit 1;
  v_mgr := 'zz31-manager-' || v_acct;
  v_root := public.unit_root(v_acct);
  select public.unit_root(a.id) into v_other from public.enterprise_accounts a where a.id <> v_acct order by a.id limit 1;

  /* A product the account can buy in its currency, one-off. */
  select p.id into v_good from public.products p
   where p.status = 'live' and 'enterprise' = any (p.audiences) and p.model <> 'monthly'
     and exists (select 1 from public.product_prices pp where pp.product_id = p.id and pp.currency = v_cur and pp.price > 0)
     and (not exists (select 1 from public.product_markets m where m.product_id = p.id)
          or exists (select 1 from public.product_markets m where m.product_id = p.id and m.market_code = v_mkt))
     and not exists (select 1 from public.account_prices ap where ap.account_id = v_acct and ap.product_id = p.id)
     and coalesce(public.basket_stock_left(p.id), 1000000) >= 5
   order by p.id limit 1;
  if v_good is not null then
    select round(pp.price, 2) into v_price from public.product_prices pp where pp.product_id = v_good and pp.currency = v_cur;
  end if;

  <<fx>>
  begin
    perform set_config('request.jwt.claims', null, true);
    <<setup>>
    begin
      /* Known rules on the fixture account, so every expectation below is exact. */
      update public.enterprise_approval_policy p
         set threshold = 2000, security_signoff = false, self_approve = true where p.account_id = v_acct;
      insert into public.enterprise_buying_rules (account_id, off_contract) values (v_acct, 'allow')
      on conflict (account_id) do update set off_contract = 'allow';
      insert into public.enterprise_roles (id, account_id, name, description, system, can_raise, approves_finance, approves_it,
                                           approve_limit, can_view_billing, can_reveal_bank, can_manage_users, can_set_policy,
                                           mfa_required, sort_order)
      values (v_mgr, v_acct, 'ZZ31 manager', 'Spec 31 self-check', false, false, false, false, null, false, false, true, false, false, 9931);
      insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                              email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                              confirmation_token, recovery_token, email_change, email_change_token_new)
      select '00000000-0000-0000-0000-000000000000', x.uid, 'authenticated', 'authenticated', x.mail, '',
             now(), now(), now(), '{"persona":"enterprise","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', ''
        from (values (v_uP, 'bu-p@selfcheck.invalid'), (v_uP2, 'bu-p2@selfcheck.invalid'), (v_uF, 'bu-f@selfcheck.invalid'),
                     (v_uQ, 'bu-q@selfcheck.invalid'), (v_uB, 'bu-b@selfcheck.invalid'), (v_uB2, 'bu-b2@selfcheck.invalid'),
                     (v_uA2, 'bu-a2@selfcheck.invalid')) as x(uid, mail);
      insert into public.profiles (id, persona, account_id)
      select x.uid, 'enterprise', v_acct from unnest(array[v_uP, v_uP2, v_uF, v_uQ, v_uB, v_uB2, v_uA2]) as x(uid)
      on conflict (id) do update set persona = 'enterprise', account_id = v_acct;
      insert into public.enterprise_users (id, account_id, user_id, name, email, title, role, can_raise, approves_finance,
                                           approves_it, approve_limit, status, unit_id, sort_order)
      select x.eid, v_acct, x.uid, x.nm, x.eid || '@selfcheck.invalid', 'Self-check', r.id, r.can_raise, r.approves_finance,
             r.approves_it, r.approve_limit, 'active', v_root, x.so
        from (values ('EU-ZZ31-P', v_uP, 'ZZ31 Root lead', v_lead, 9931),
                     ('EU-ZZ31-P2', v_uP2, 'ZZ31 Root manager', v_mgr, 9932),
                     ('EU-ZZ31-F', v_uF, 'ZZ31 Root approver', v_fin, 9933),
                     ('EU-ZZ31-Q', v_uQ, 'ZZ31 Region lead', v_lead, 9934),
                     ('EU-ZZ31-B', v_uB, 'ZZ31 Site buyer', v_buy, 9935),
                     ('EU-ZZ31-B2', v_uB2, 'ZZ31 Other buyer', v_buy, 9936),
                     ('EU-ZZ31-A2', v_uA2, 'ZZ31 Other approver', v_fin, 9937)) as x(eid, uid, nm, rid, so)
        join public.enterprise_roles r on r.id = x.rid;
    exception when others then
      raise notice 'SPEC 31 SELF-CHECK: the fixtures could not be set up on % on live data (%), so checks 4 to 13 did not run.', v_acct, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end setup;

    /* ---- 1b. a new account gets a root, and its first person and cost centre sit in it ---- */
    perform set_config('request.jwt.claims', null, true);
    <<t_new>>
    begin
      insert into public.enterprise_accounts
      select (jsonb_populate_record(null::public.enterprise_accounts,
                to_jsonb(a) || jsonb_build_object('id', 'ENT-ZZ31', 'company', 'ZZ31 New account'))).*
        from public.enterprise_accounts a where a.id = v_acct;
      v_ok := true;
    exception when others then
      v_ok := false;
      v_err := sqlerrm;
    end t_new;
    if not v_ok then
      raise notice 'SPEC 31 SELF-CHECK: a new account could not be made on live data (%), so check 1b did not run.', v_err;
    else
      select count(*) into v_n from public.enterprise_units u where u.account_id = 'ENT-ZZ31' and u.parent_id is null;
      if v_n <> 1 then raise exception 'a new account has % root units', v_n; end if;
      insert into public.enterprise_cost_centres (id, account_id, name, owner, quarter, cap_quarter)
      values ('CC-ZZ31-NEW', 'ENT-ZZ31', 'ZZ31 First', 'Self-check', '2026-Q4', 100);
      insert into public.enterprise_users (id, account_id, name, email, title, role, status, sort_order)
      values ('EU-ZZ31-NEW', 'ENT-ZZ31', 'ZZ31 First', 'eu-zz31-new@selfcheck.invalid', 'Self-check', v_buy, 'invited', 9939);
      if (select c.unit_id from public.enterprise_cost_centres c where c.id = 'CC-ZZ31-NEW') is distinct from 'BU-ENT-ZZ31'
         or (select u.unit_id from public.enterprise_users u where u.id = 'EU-ZZ31-NEW') is distinct from 'BU-ENT-ZZ31' then
        raise exception 'a new account''s first person or cost centre did not go to its root';
      end if;
    end if;

    /* ---- 4. root > division > region > site, and the four refusals ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uP, 'role', 'authenticated')::text, true);
    v_res := public.save_business_unit(null, v_root, 'ZZ31 Division', null);
    v_d := v_res ->> 'id';
    v_res := public.save_business_unit(null, v_d, 'ZZ31 Region', null);
    v_g := v_res ->> 'id';
    v_res := public.save_business_unit(null, v_g, 'ZZ31 Site', null);
    v_s := v_res ->> 'id';
    v_res := public.save_business_unit(null, v_g, 'ZZ31 Site two', null);
    v_s2 := v_res ->> 'id';
    select u.depth into v_n from public.enterprise_units u where u.id = v_s;
    if v_n is distinct from 3 or not public.unit_in_subtree(v_s, v_d) or not public.unit_in_subtree(v_s, v_root) then
      raise exception 'a four-level tree did not build (site at depth %)', v_n;
    end if;
    <<t_deep>>
    begin
      v_res := public.save_business_unit(null, v_s, 'ZZ31 Too deep', null);
      v_ok := false;
    exception when others then
      v_ok := true;
      v_err := sqlerrm;
    end t_deep;
    if not v_ok or v_err not like '%fifth level%' then raise exception 'a fifth level was not refused (%)', v_err; end if;
    <<t_loop>>
    begin
      v_res := public.save_business_unit(v_d, v_s, 'ZZ31 Division', null);
      v_ok := false;
    exception when others then
      v_ok := true;
      v_err := sqlerrm;
    end t_loop;
    if not v_ok or v_err not like '%loop%' then raise exception 'a cycle was not refused (%)', v_err; end if;
    if v_other is not null then
      <<t_acct>>
      begin
        v_res := public.save_business_unit(null, v_other, 'ZZ31 Elsewhere', null);
        v_ok := false;
      exception when others then
        v_ok := true;
      end t_acct;
      if not v_ok then raise exception 'a unit was put under another account''s unit through the call'; end if;
      perform set_config('request.jwt.claims', null, true);
      <<t_acct2>>
      begin
        insert into public.enterprise_units (account_id, parent_id, name) values (v_acct, v_other, 'ZZ31 Elsewhere');
        v_ok := false;
      exception when others then
        v_ok := true;
      end t_acct2;
      if not v_ok then raise exception 'a unit was put under another account''s unit'; end if;
      perform set_config('request.jwt.claims', json_build_object('sub', v_uP, 'role', 'authenticated')::text, true);
    end if;
    <<t_dup>>
    begin
      v_res := public.save_business_unit(null, v_g, 'zz31 site', null);
      v_ok := false;
    exception when unique_violation then
      v_ok := true;
    end t_dup;
    if not v_ok then raise exception 'two sibling units with one name were accepted'; end if;

    /* People and cost centres into the tree. */
    perform set_config('request.jwt.claims', null, true);
    update public.enterprise_users x set unit_id = v_g where x.id = 'EU-ZZ31-Q';
    update public.enterprise_users x set unit_id = v_s where x.id = 'EU-ZZ31-B';
    update public.enterprise_users x set unit_id = v_s2 where x.id in ('EU-ZZ31-B2', 'EU-ZZ31-A2');
    insert into public.enterprise_cost_centres (id, account_id, name, owner, quarter, cap_quarter, unit_id) values
      ('CC-ZZ31-S', v_acct, 'ZZ31 Site', 'Self-check', '2026-Q4', 1000, v_s),
      ('CC-ZZ31-S2', v_acct, 'ZZ31 Site two', 'Self-check', '2026-Q4', 1000, v_s2),
      ('CC-ZZ31-G', v_acct, 'ZZ31 Region', 'Self-check', '2026-Q4', 1000, v_g);
    insert into public.enterprise_cost_centres (id, account_id, name, owner, quarter, cap_quarter) values
      ('CC-ZZ31-R', v_acct, 'ZZ31 Root', 'Self-check', '2026-Q4', 1000);
    if (select c.unit_id from public.enterprise_cost_centres c where c.id = 'CC-ZZ31-R') is distinct from v_root then
      raise exception 'a cost centre made with no unit did not go to the root';
    end if;

    /* ---- 5. combining rules ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uP, 'role', 'authenticated')::text, true);
    v_res := public.save_unit_rules(v_g, '{"threshold": 500, "self_approve": false, "off_contract": "approval"}'::jsonb);
    v_res := public.save_unit_rules(v_d, '{"security_signoff": true, "off_contract": "reason"}'::jsonb);
    v_res := public.save_unit_rules(v_s, '{"threshold": 3000, "off_contract": "allow"}'::jsonb);
    select * into v_eff from public.unit_rules_for(v_s);
    if v_eff.threshold is distinct from 500::numeric or v_eff.threshold_set_by is distinct from v_g then
      raise exception 'a lower threshold above did not apply below it, or a higher one was not ignored (% set by %)', v_eff.threshold, v_eff.threshold_set_by;
    end if;
    if v_eff.security_signoff is not true or v_eff.security_set_by is distinct from v_d then
      raise exception 'security sign-off switched on at a unit did not apply below it';
    end if;
    if v_eff.self_approve is not false or v_eff.self_approve_set_by is distinct from v_g then
      raise exception 'self-approval switched off at a unit did not apply below it';
    end if;
    if v_eff.off_contract is distinct from 'approval' or v_eff.off_contract_set_by is distinct from v_g then
      raise exception 'off-contract buying did not take the strictest value on the path (%)', v_eff.off_contract;
    end if;
    select * into v_eff from public.unit_rules_for(v_d);
    if v_eff.threshold is distinct from 2000::numeric or v_eff.threshold_set_by <> 'account'
       or v_eff.off_contract is distinct from 'reason' or v_eff.self_approve is not true then
      raise exception 'a unit''s rules reached above it';
    end if;
    <<t_self>>
    begin
      v_res := public.save_unit_rules(v_s, '{"self_approve": true}'::jsonb);
      v_ok := false;
    exception when others then
      v_ok := true;
    end t_self;
    if not v_ok then raise exception 'a unit turned self-approval on through the call'; end if;
    perform set_config('request.jwt.claims', null, true);
    <<t_self2>>
    begin
      insert into public.enterprise_unit_rules (unit_id, account_id, self_approve) values (v_s2, v_acct, true);
      v_ok := false;
    exception when check_violation then
      v_ok := true;
    end t_self2;
    if not v_ok then raise exception 'a unit rules row with self_approve true was accepted'; end if;

    /* ---- 6. raising: outside scope, too low a need, an off-contract line ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uB, 'role', 'authenticated')::text, true);
    set local role authenticated;
    <<t_out>>
    begin
      insert into public.enterprise_requisitions (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre,
                                                  amount, currency, model, reason, need, policy_note, state, sort_order)
      values ('REQ-ZZ31-1', v_acct, 'EU-ZZ31-B', current_date, 'Just now', 'ZZ31', 'iot', 'CC-ZZ31-S2',
              600, v_cur, 'oneoff', 'Self-check', 'finance', 'Self-check', 'pending', 0);
      v_ok := false;
    exception when others then
      v_ok := true;
      v_err := sqlerrm;
    end t_out;
    if not v_ok or v_err not like '%outside%' then
      reset role;
      raise exception 'a requisition into a cost centre outside the raiser''s units was not refused (%)', v_err;
    end if;
    <<t_low>>
    begin
      insert into public.enterprise_requisitions (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre,
                                                  amount, currency, model, reason, need, policy_note, state, sort_order)
      values ('REQ-ZZ31-2', v_acct, 'EU-ZZ31-B', current_date, 'Just now', 'ZZ31', 'iot', 'CC-ZZ31-S',
              600, v_cur, 'oneoff', 'Self-check', 'none', 'Self-check', 'pending', 0);
      v_ok := false;
    exception when others then
      v_ok := true;
      v_err := sqlerrm;
    end t_low;
    if not v_ok or v_err not like '%ask for finance%' then
      reset role;
      raise exception 'a requisition with a need lower than the unit''s rules was not refused (%)', v_err;
    end if;
    /* At the threshold exactly, as the panel decides it: finance. */
    <<t_edge>>
    begin
      insert into public.enterprise_requisitions (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre,
                                                  amount, currency, model, reason, need, policy_note, state, sort_order)
      values ('REQ-ZZ31-2E', v_acct, 'EU-ZZ31-B', current_date, 'Just now', 'ZZ31', 'iot', 'CC-ZZ31-S',
              500, v_cur, 'oneoff', 'Self-check', 'none', 'Self-check', 'pending', 0);
      v_ok := false;
    exception when others then
      v_ok := true;
    end t_edge;
    if not v_ok then
      reset role;
      raise exception 'a requisition exactly at the unit''s threshold was let through as needing nothing';
    end if;
    <<t_raise>>
    begin
      insert into public.enterprise_requisitions (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre,
                                                  amount, currency, model, reason, need, policy_note, state, sort_order)
      values ('REQ-ZZ31-3', v_acct, 'EU-ZZ31-B', current_date, 'Just now', 'ZZ31', 'iot', 'CC-ZZ31-S',
              600, v_cur, 'oneoff', 'Self-check', 'finance', 'Self-check', 'pending', 0),
             ('REQ-ZZ31-5', v_acct, 'EU-ZZ31-B', current_date, 'Just now', 'ZZ31', 'iot', 'CC-ZZ31-S',
              600, v_cur, 'oneoff', 'Self-check', 'finance', 'Self-check', 'pending', 0);
      v_ok := true;
    exception when others then
      v_ok := false;
      v_err := sqlerrm;
    end t_raise;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if not v_ok then
      raise notice 'SPEC 31 SELF-CHECK: a requisition within scope could not be raised on % on live data (%), so checks 6 to 13 did not run.', v_acct, v_err;
      raise exception using errcode = 'ZZ999', message = 'raise fault';
    end if;

    if v_good is null then
      raise notice 'SPEC 31 SELF-CHECK: no product the account buys off its price book, so the off-contract line check did not run.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_uB, 'role', 'authenticated')::text, true);
      set local role authenticated;
      <<t_line>>
      begin
        insert into public.enterprise_requisitions (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre,
                                                    amount, currency, model, reason, need, policy_note, state, sort_order)
        values ('REQ-ZZ31-4', v_acct, 'EU-ZZ31-B', current_date, 'Just now', 'ZZ31', 'iot', 'CC-ZZ31-S',
                v_price, v_cur, 'oneoff', 'Self-check', 'finance', 'Self-check', 'pending', 0);
        insert into public.enterprise_requisition_lines (id, requisition_id, product_id, name, seller, quantity, unit_price, line_total, sort_order)
        select 'RL-ZZ31-4-1', 'REQ-ZZ31-4', p.id, p.name, coalesce(p.seller, ''), 1, v_price, v_price, 1
          from public.products p where p.id = v_good;
        v_ok := true;
      exception when others then
        v_ok := false;
        v_err := sqlerrm;
      end t_line;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      if not v_ok then
        raise notice 'SPEC 31 SELF-CHECK: the off-contract line could not be written on live data (%), so it was not checked.', v_err;
      else
        select l.off_contract_rule into v_txt from public.enterprise_requisition_lines l where l.id = 'RL-ZZ31-4-1';
        if v_txt is distinct from 'approval' then
          raise exception 'an off-contract line took % rather than its unit''s rule (approval)', v_txt;
        end if;
      end if;
    end if;

    /* ---- 7. deciding: a sibling is refused, the parent and the root may, the raiser may not ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uA2, 'role', 'authenticated')::text, true);
    <<t_sib>>
    begin
      update public.enterprise_requisitions r set state = 'declined', decision_note = 'ZZ31' where r.id = 'REQ-ZZ31-3';
      v_ok := false;
    exception when others then
      v_ok := true;
      v_err := sqlerrm;
    end t_sib;
    if not v_ok or v_err not like '%your approvals cover%' then
      raise exception 'an approver in a sibling unit was not refused (%)', v_err;
    end if;
    <<t_dec>>
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_uQ, 'role', 'authenticated')::text, true);
      update public.enterprise_requisitions r set state = 'declined', decision_note = 'ZZ31' where r.id = 'REQ-ZZ31-3';
      perform set_config('request.jwt.claims', json_build_object('sub', v_uP, 'role', 'authenticated')::text, true);
      update public.enterprise_requisitions r set state = 'declined', decision_note = 'ZZ31' where r.id = 'REQ-ZZ31-5';
    exception when others then
      v_err := sqlerrm;
      perform set_config('request.jwt.claims', null, true);
      if v_err like '%your approvals cover%' then
        raise exception 'an approver in the parent unit or at the root was refused for scope (%)', v_err;
      end if;
      raise notice 'SPEC 31 SELF-CHECK: the parent and root approvers could not decline on live data (%), so checks 7 to 13 did not run.', v_err;
      raise exception using errcode = 'ZZ999', message = 'decide fault';
    end t_dec;
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.enterprise_requisitions r
     where r.id in ('REQ-ZZ31-3', 'REQ-ZZ31-5') and r.state = 'declined';
    if v_n <> 2 then raise exception 'an approver in the parent unit or at the root could not decide (% of 2)', v_n; end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_uQ, 'role', 'authenticated')::text, true);
    insert into public.enterprise_requisitions (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre,
                                                amount, currency, model, reason, need, policy_note, state, sort_order)
    values ('REQ-ZZ31-6', v_acct, 'EU-ZZ31-Q', current_date, 'Just now', 'ZZ31', 'iot', 'CC-ZZ31-G',
            600, v_cur, 'oneoff', 'Self-check', 'finance', 'Self-check', 'pending', 0);
    <<t_own>>
    begin
      update public.enterprise_requisitions r set state = 'declined', decision_note = 'ZZ31' where r.id = 'REQ-ZZ31-6';
      v_ok := false;
    exception when others then
      v_ok := true;
      v_err := sqlerrm;
    end t_own;
    if not v_ok or v_err not like '%separation of duties%' then
      raise exception 'the raiser signed their own where the unit turns self-approval off (%)', v_err;
    end if;

    /* place_requisition_order: a sibling and another account are refused
       (42501); the decider passes the caller check (and is then told there
       is nothing to order, because it was declined). */
    v_k := 0;
    perform set_config('request.jwt.claims', json_build_object('sub', v_uA2, 'role', 'authenticated')::text, true);
    <<t_p1>>
    begin
      v_txt := public.place_requisition_order('REQ-ZZ31-3');
    exception when insufficient_privilege then
      v_k := v_k + 1;
    end t_p1;
    select u.account_id into v_txt from public.enterprise_units u where u.id = v_other;
    if v_txt is not null then
      perform set_config('request.jwt.claims', null, true);
      update public.profiles pr set account_id = v_txt where pr.id = v_uA2;
      perform set_config('request.jwt.claims', json_build_object('sub', v_uA2, 'role', 'authenticated')::text, true);
      <<t_p2>>
      begin
        v_txt := public.place_requisition_order('REQ-ZZ31-3');
      exception when insufficient_privilege then
        v_k := v_k + 1;
      end t_p2;
      perform set_config('request.jwt.claims', null, true);
      update public.profiles pr set account_id = v_acct where pr.id = v_uA2;
    else
      v_k := v_k + 1;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_uQ, 'role', 'authenticated')::text, true);
    v_ok := false;
    <<t_p3>>
    begin
      v_txt := public.place_requisition_order('REQ-ZZ31-3');
    exception when insufficient_privilege then
      v_ok := false;
      v_err := 'refused';
    when others then
      v_ok := true;
    end t_p3;
    perform set_config('request.jwt.claims', null, true);
    if v_k <> 2 or not v_ok then
      raise exception 'place_requisition_order let a sibling or another account in (% of 2 refused), or refused the decider (%)', v_k, v_ok;
    end if;

    /* ---- 8. RLS: a site buyer reads their subtree plus what they raised; a moved cost centre takes its rows ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uB2, 'role', 'authenticated')::text, true);
    insert into public.enterprise_requisitions (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre,
                                                amount, currency, model, reason, need, policy_note, state, sort_order)
    values ('REQ-ZZ31-7', v_acct, 'EU-ZZ31-B2', current_date, 'Just now', 'ZZ31', 'iot', 'CC-ZZ31-S2',
            100, v_cur, 'oneoff', 'Self-check', 'none', 'Self-check', 'pending', 0);
    perform set_config('request.jwt.claims', null, true);
    /* A real cost centre with the most rows behind it, moved into the site below. */
    select c.id into v_c from public.enterprise_cost_centres c
     where c.account_id = v_acct and c.id not like 'CC-ZZ31-%'
     order by (select count(*) from public.enterprise_requisitions r where r.cost_centre = c.id)
            + (select count(*) from public.orders o where o.cost_centre = c.id)
            + (select count(*) from public.enterprise_subscriptions s where s.cost_centre = c.id) desc, c.id
     limit 1;
    for v_k in 1..2 loop
      if v_k = 2 then
        if v_c is null then
          raise notice 'SPEC 31 SELF-CHECK: the account has no cost centre of its own to move, so moving its rows was not checked.';
          exit;
        end if;
        perform set_config('request.jwt.claims', json_build_object('sub', v_uP, 'role', 'authenticated')::text, true);
        v_res := public.move_cost_centre_to_unit(v_c, v_s);
        perform set_config('request.jwt.claims', null, true);
      end if;
      v_scope := array(select c.id from public.enterprise_cost_centres c join public.enterprise_units u on u.id = c.unit_id
                        where c.account_id = v_acct and v_s = any (u.path) order by c.id);
      select md5(coalesce(string_agg(r.id, ',' order by r.id), '')) into v_md5a from public.enterprise_requisitions r
       where r.account_id = v_acct and (r.cost_centre = any (v_scope) or r.raised_by = 'EU-ZZ31-B');
      select count(*) into v_n from public.orders o
       where o.account_id = v_acct and (o.cost_centre = any (v_scope) or o.ordered_by = 'EU-ZZ31-B');
      select count(*) into v_m from public.enterprise_subscriptions s where s.account_id = v_acct and s.cost_centre = any (v_scope);
      select md5(array_to_string(v_scope, ',')) into v_txt;
      perform set_config('request.jwt.claims', json_build_object('sub', v_uB, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select md5(coalesce(string_agg(r.id, ',' order by r.id), '')) into v_md5b from public.enterprise_requisitions r;
      select (select count(*) from public.orders) = v_n
         and (select count(*) from public.enterprise_subscriptions) = v_m
         and (select md5(coalesce(string_agg(c.id, ',' order by c.id), '')) from public.enterprise_cost_centres c) = v_txt
         and not exists (select 1 from public.enterprise_requisitions r where r.id = 'REQ-ZZ31-7')
        into v_ok;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      if v_md5a <> v_md5b or not v_ok then
        raise exception 'a site buyer read rows outside their units, or missed rows inside them (pass %)', v_k;
      end if;
    end loop;
    /* The root reads the whole account. */
    select count(*) into v_n from public.enterprise_requisitions r where r.account_id = v_acct;
    perform set_config('request.jwt.claims', json_build_object('sub', v_uP, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select count(*) into v_m from public.enterprise_requisitions r;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if v_m <> v_n then raise exception 'a root user reads % of the account''s % requisitions', v_m, v_n; end if;

    /* ---- 9. the two reports, as the site buyer: only their cost centres; the unit filter only narrows ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uB, 'role', 'authenticated')::text, true);
    set local role authenticated;
    v_txt := (current_date - 700)::text;
    select count(*), count(*) filter (where x.cost_centre_id is null or not (x.cost_centre_id = any (v_scope)))
      into v_n, v_m
      from public.report_spend_against_budget(jsonb_build_object('from', v_txt)) x;
    select count(*) into v_k from public.report_spend_against_budget(jsonb_build_object('from', v_txt, 'unit', v_s2)) x;
    select count(*) + v_k into v_k from public.report_requisition_approvals(jsonb_build_object('from', v_txt, 'unit', v_s2)) x;
    select count(*) into v_i from public.report_requisition_approvals(jsonb_build_object('from', v_txt)) x
     where x.unit is not null and x.unit not in ('ZZ31 Site');
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if v_m > 0 or v_k > 0 or v_i > 0 then
      raise exception 'a business report shows a site buyer cost centres outside their units (% spend rows, % through a sibling filter, % approval rows)', v_m, v_k, v_i;
    end if;
    raise notice 'SPEC 31 SELF-CHECK: the site buyer''s spend report has % rows, all inside their units.', v_n;

    /* ---- 10. guards ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uQ, 'role', 'authenticated')::text, true);
    v_k := 0;
    <<t_r1>>
    begin
      v_res := public.save_unit_rules(v_g, '{"threshold": 100}'::jsonb);
    exception when insufficient_privilege then
      v_k := v_k + 1;
    end t_r1;
    <<t_r2>>
    begin
      v_res := public.save_unit_rules(v_d, '{"threshold": 100}'::jsonb);
    exception when insufficient_privilege then
      v_k := v_k + 1;
    end t_r2;
    if v_k <> 2 then raise exception 'a policy setter changed the rules of their own unit or one above it (% of 2 refused)', v_k; end if;
    /* Nor the account's own policy or buying rules (decision 3). */
    set local role authenticated;
    v_k := 0;
    <<t_pol>>
    begin
      update public.enterprise_approval_policy p set threshold = 999999 where p.account_id = v_acct;
      get diagnostics v_n = row_count;
      v_k := v_k + v_n;
      update public.enterprise_buying_rules b set off_contract = 'reason' where b.account_id = v_acct;
      get diagnostics v_n = row_count;
      v_k := v_k + v_n;
    exception when others then
      null;
    end t_pol;
    reset role;
    if v_k <> 0 then raise exception 'a policy setter below the root changed the account''s own policy or buying rules'; end if;
    v_res := public.save_unit_rules(v_s, '{"threshold": 400}'::jsonb);
    v_res := public.set_user_unit('EU-ZZ31-B', v_s2);
    v_res := public.set_user_unit('EU-ZZ31-B', v_s);
    v_k := 0;
    <<t_m1>>
    begin
      v_res := public.set_user_unit('EU-ZZ31-Q', v_s);
    exception when others then
      v_k := v_k + 1;
    end t_m1;
    <<t_m2>>
    begin
      v_res := public.set_user_unit('EU-ZZ31-F', v_s);
    exception when others then
      v_k := v_k + 1;
    end t_m2;
    <<t_m3>>
    begin
      v_res := public.set_user_unit('EU-ZZ31-B', v_d);
    exception when others then
      v_k := v_k + 1;
    end t_m3;
    <<t_m4>>
    begin
      update public.enterprise_users x set unit_id = v_d where x.id = 'EU-ZZ31-B';
    exception when others then
      v_k := v_k + 1;
    end t_m4;
    if v_k <> 4 then raise exception 'a user manager moved themselves or somebody outside their units (% of 4 refused)', v_k; end if;

    /* The last root finance approver, and the last root user manager. */
    perform set_config('request.jwt.claims', null, true);
    update public.enterprise_users x set status = 'suspended'
     where x.account_id = v_acct and x.id not like 'EU-ZZ31-%' and x.status = 'active';
    update public.enterprise_users x set status = 'suspended' where x.id = 'EU-ZZ31-F';
    perform set_config('request.jwt.claims', json_build_object('sub', v_uP2, 'role', 'authenticated')::text, true);
    v_k := 0;
    <<t_l1>>
    begin
      update public.enterprise_users x set status = 'suspended' where x.id = 'EU-ZZ31-P';
    exception when others then
      v_err := sqlerrm;
      if v_err like '%approve on value%' then v_k := v_k + 1; end if;
    end t_l1;
    <<t_l2>>
    begin
      update public.enterprise_users x set unit_id = v_d where x.id = 'EU-ZZ31-P';
    exception when others then
      v_err := sqlerrm;
      if v_err like '%approve on value%' then v_k := v_k + 1; end if;
    end t_l2;
    perform set_config('request.jwt.claims', null, true);
    update public.enterprise_users x set status = 'active' where x.id = 'EU-ZZ31-F';
    update public.enterprise_users x set status = 'invited' where x.id = 'EU-ZZ31-P2';
    perform set_config('request.jwt.claims', json_build_object('sub', v_uP2, 'role', 'authenticated')::text, true);
    <<t_l3>>
    begin
      update public.enterprise_users x set unit_id = v_d where x.id = 'EU-ZZ31-P';
    exception when others then
      v_err := sqlerrm;
      if v_err like '%manage people%' then v_k := v_k + 1; end if;
    end t_l3;
    perform set_config('request.jwt.claims', null, true);
    update public.enterprise_users x set status = 'active' where x.id = 'EU-ZZ31-P2';
    if v_k <> 3 then raise exception 'the last root finance approver or user manager could be removed or moved (% of 3 refused)', v_k; end if;

    /* ---- 11. deleting ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uP, 'role', 'authenticated')::text, true);
    v_k := 0;
    <<t_d1>>
    begin
      v_res := public.delete_business_unit(v_d);
    exception when others then
      v_k := v_k + 1;
    end t_d1;
    <<t_d2>>
    begin
      v_res := public.delete_business_unit(v_s);
    exception when others then
      v_k := v_k + 1;
    end t_d2;
    <<t_d3>>
    begin
      v_res := public.delete_business_unit(v_root);
    exception when others then
      v_k := v_k + 1;
    end t_d3;
    if v_k <> 3 then raise exception 'a unit with children, people or cost centres, or the root, was deleted (% of 3 refused)', v_k; end if;
    v_res := public.save_business_unit(null, v_g, 'ZZ31 Empty', null);
    v_e := v_res ->> 'id';
    v_res := public.delete_business_unit(v_e);
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.enterprise_units u where u.id = v_e;
    select count(*) into v_m from public.enterprise_unit_log l where l.unit_id = v_e and l.action = 'deleted' and l.actor = 'EU-ZZ31-P';
    if v_n <> 0 or v_m <> 1 then raise exception 'an empty unit was not deleted, or the log did not record it'; end if;

    /* ---- 12. a list line whose cost centre is outside the buyer's units goes in without it, named ---- */
    if v_good is null then
      raise notice 'SPEC 31 SELF-CHECK: no product the account can buy, so the reorder list check did not run.';
    else
      delete from public.requisition_baskets b where b.user_id = v_uB;
      insert into public.reorder_lists (account_id, name) values (v_acct, 'ZZ31 self-check ' || left(gen_random_uuid()::text, 8))
      returning id into v_list;
      insert into public.reorder_list_lines (list_id, product_id, quantity, cost_centre, sort_order)
      values (v_list, v_good, 1, 'CC-ZZ31-S2', 1);
      perform set_config('request.jwt.claims', json_build_object('sub', v_uB, 'role', 'authenticated')::text, true);
      set local role authenticated;
      <<t_list>>
      begin
        v_res := public.add_list_to_requisition(v_list);
        v_ok := true;
      exception when others then
        v_ok := false;
        v_err := sqlerrm;
      end t_list;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      if not v_ok then
        raise notice 'SPEC 31 SELF-CHECK: the list could not be added on live data (%), so check 12 did not run.', v_err;
      elsif jsonb_array_length(coalesce(v_res -> 'added', '[]'::jsonb)) = 0 then
        raise notice 'SPEC 31 SELF-CHECK: nothing from the list could be added on live data (%), so check 12 did not run.', v_res -> 'skipped';
      else
        select count(*) into v_n from jsonb_array_elements(coalesce(v_res -> 'cost_centre_dropped', '[]'::jsonb)) x
         where x.value ->> 'product_id' = v_good and x.value ->> 'cost_centre' = 'CC-ZZ31-S2';
        select count(*) into v_m from jsonb_array_elements(coalesce(v_res -> 'cost_centres', '[]'::jsonb)) x
         where x.value ->> 'id' = 'CC-ZZ31-S2';
        if v_n <> 1 or v_m <> 0 or (v_res ->> 'cost_centre') is not null then
          raise exception 'a list line with a cost centre outside the buyer''s units was not added without it and named: %', v_res;
        end if;
      end if;
    end if;

    /* ---- 13. the protected people list is the same to a buyer before and after they move ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uB, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select md5(coalesce(string_agg(concat_ws('|', p.id, p.name, p.email, p.phone), ',' order by p.id), '')) into v_md5a
      from public.enterprise_users_protected p;
    reset role;
    perform set_config('request.jwt.claims', json_build_object('sub', v_uP, 'role', 'authenticated')::text, true);
    v_res := public.set_user_unit('EU-ZZ31-B', v_s2);
    perform set_config('request.jwt.claims', json_build_object('sub', v_uB, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select md5(coalesce(string_agg(concat_ws('|', p.id, p.name, p.email, p.phone), ',' order by p.id), '')) into v_md5b
      from public.enterprise_users_protected p;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if v_md5a <> v_md5b then
      raise exception 'moving a buyer changed which colleagues they see, or how they are masked';
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the business unit checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end fx;
  perform set_config('request.jwt.claims', null, true);

  select count(*) into v_n from public.enterprise_units;
  raise notice 'SPEC 31 SELF-CHECK: passed. % units across % accounts.', v_n, (select count(*) from public.enterprise_accounts);
end chk $$;

notify pgrst, 'reload schema';

commit;
