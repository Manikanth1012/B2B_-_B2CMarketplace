/*
 * The audit log is written by the server (spec 38 part 6, security
 * hardening).
 *
 * Spec: docs/superpowers/specs/2026-12-29-security-hardening-design.md,
 * section 8 and "Part 6" under "Migration". Finding SEC-14 of
 * docs/security/2026-12-29-security-assessment.md (S-10, C-07 audit part,
 * S-21).
 *
 * 20261231200000, not the spec's 20261229600000: it must sort after
 * 20261231100000 (part 4, owner column grants, built in parallel). It needs
 * nothing from part 4; it needs part 1 (has_capability, require_capability,
 * the default privileges that give no one EXECUTE on a new function).
 *
 *   1. Client inserts stop. staff_insert_operator_audit_log,
 *      owner_insert_consumer_audit_log and any other write policy on the two
 *      logs are dropped. INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES and
 *      TRIGGER are revoked from public, anon and authenticated (TRUNCATE is
 *      not governed by row level security, and the API roles held it by
 *      Supabase's default grants). SELECT stays.
 *   2. Columns. operator_audit_log gains seq (its place in the chain) and
 *      actor_id (the login that wrote it). consumer_audit_log, which had no
 *      chain at all, gains seq, when_ts, actor, role, actor_id, hash and
 *      prev_hash. user_id on the consumer log stays whose account the row is
 *      about; actor_id is who wrote it.
 *   3. audit_stamp, BEFORE INSERT on both logs (named zzz_ so it runs after
 *      any other BEFORE trigger and hashes the final row):
 *        - actor and role from the server: the signed-in login's persona
 *          (server_actor, server_actor_role). With no JWT (pg_cron, the SQL
 *          editor, a service-role Edge Function) a writer's own name is kept,
 *          else system:<session user>. A signed-out JWT is "Signed-out
 *          visitor". actor_id = auth.uid();
 *        - time: when_ts = now() (and the consumer's when_date, in their
 *          own time zone). A direct database session (is_scheduler) may
 *          backdate, as a migration's demo data does;
 *        - the chain: under pg_advisory_xact_lock and the row lock on
 *          audit_chain_head, seq = last + 1, prev_hash = the last hash,
 *          hash = sha256(prev_hash || '|' || the row's fields as a JSON
 *          array), timestamps in UTC so no session setting changes a hash.
 *          An insert whose id is already in the log chains nothing (it is
 *          about to conflict).
 *      Whatever a client sent for actor, role, time, seq or hash is
 *      overwritten. The server's writers (26 definer functions, among them
 *      part 3's wallet and invoice functions, financing, protection,
 *      reseller, TMF, notifications, pii_audit and part 4's change_my_market,
 *      the one server writer of consumer_audit_log) keep working: each
 *      gives id, action, category (and label); the stamp fills the rest. audit_append_only refuses any UPDATE (the foreign key
 *      clearing a deleted account's user_id is the one change allowed).
 *   4. log_event(category, action, target, outcome, detail): the one door
 *      for client events. Operators write the categories in
 *      operator_audit_categories; sellers Partners, Onboarding and
 *      Commercial; customers Preferences, Security and Privacy in their own
 *      log. Nobody names the actor. Sixty a minute per login.
 *   5. verify_audit_chain(table, from): audit at read. It recomputes every
 *      link from the anchor and returns the first broken one.
 *   6. The existing rows are chained once, in time and id order (operator) and
 *      id order (consumer), overwriting the 12 client-supplied hashes; the
 *      chain starts there (audit_chain_head.chained_at).
 *   7. Functions that took the actor from their caller now derive it
 *      (server_actor): run_settlements, approve_note,
 *      confirm_partner_bank_change, release_credit_hold,
 *      renew_subscriptions, test_channel (latest copies, one line each).
 *      run_settlements_core is no longer executable by authenticated: only
 *      run_settlements and the scheduler call it.
 *   7b. Credit notes (fix round 1, I1): guard_note_approval stamps
 *      settlement_note.raised_by and raised_on for a signed-in caller, pins
 *      them, and refuses any change to the approval fields (or a move into
 *      pending or issued from draft or pending) unless approve_note makes it
 *      under aventa.approve_note. With approve_note naming the approver, the
 *      four-eyes rule in guard_settlement_note now compares names nobody chose.
 *   8. The categories the server's own writers already use (Commercial,
 *      Finance, Notifications) are added to operator_audit_categories.
 *
 * Grants: every function here is revoked from public and anon, then granted
 * to authenticated, or marked "internal: no client role".
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ===================================================== 0. preflight === */

do $$
<<pre>>
begin
  if to_regprocedure('public.has_capability(text,text)') is null
     or to_regprocedure('public.require_capability(text,text)') is null
     or to_regclass('public.anon_callable') is null then
    raise exception 'Spec 38 part 6: apply 20261229100000 (spec 38 part 1, signed out runs nothing it should not) first.';
  end if;
  if to_regprocedure('public.requirement_actor()') is null
     or to_regprocedure('public.operator_actor_name()') is null
     or to_regprocedure('public.current_operator_role_id()') is null
     or to_regprocedure('public.risk_operator_name()') is null then
    raise exception 'Spec 38 part 6: apply 20261215100000 (spec 25: requirement_actor, operator_actor_name, current_operator_role_id) first.';
  end if;
  if to_regprocedure('public.current_persona()') is null
     or to_regprocedure('public.current_partner_id()') is null
     or to_regprocedure('public.current_account_id()') is null
     or to_regprocedure('public.is_scheduler()') is null then
    raise exception 'Spec 38 part 6: a persona helper (current_persona, current_partner_id, current_account_id, is_scheduler) is missing. Apply the earlier migrations first.';
  end if;
  if to_regprocedure('public.notify_iana(text)') is null then
    raise exception 'Spec 38 part 6: apply 20261224100000 (spec 37, notifications: notify_iana) first.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where p.proname = 'digest' and n.nspname in ('extensions', 'public')
                    and pg_get_function_identity_arguments(p.oid) = 'text, text') then
    raise exception 'Spec 38 part 6: pgcrypto''s digest(text, text) is missing from the extensions and public schemas.';
  end if;
  if to_regclass('public.operator_audit_log') is null
     or to_regclass('public.consumer_audit_log') is null
     or to_regclass('public.operator_audit_categories') is null then
    raise exception 'Spec 38 part 6: the audit tables are missing.';
  end if;
  if to_regprocedure('public.run_settlements(date,text,text,text)') is null
     or to_regprocedure('public.run_settlements_core(date,text,text,text)') is null
     or to_regprocedure('public.approve_note(text,text)') is null
     or to_regprocedure('public.confirm_partner_bank_change(text,text)') is null
     or to_regprocedure('public.release_credit_hold(text,text,text)') is null
     or to_regprocedure('public.renew_subscriptions(date,text)') is null
     or to_regprocedure('public.test_channel(text,text)') is null then
    raise exception 'Spec 38 part 6: a function it replaces is missing. Apply the earlier migrations first.';
  end if;
end pre $$;

/* Nobody writes either log while it is chained and its trigger arrives. */
lock table public.operator_audit_log, public.consumer_audit_log in share row exclusive mode;

/* ======================================================== 1. columns === */

alter table public.operator_audit_log add column if not exists seq      bigint;
alter table public.operator_audit_log add column if not exists actor_id uuid;
/* Fix round 1 (M5): whether the row records something the server did
   ('server') or something a signed-in client said happened, through
   log_event ('client'). Hashed, so it cannot be changed afterwards. */
alter table public.operator_audit_log add column if not exists source text not null default 'server'
  constraint operator_audit_log_source_check check (source in ('server', 'client'));

alter table public.consumer_audit_log add column if not exists seq       bigint;
alter table public.consumer_audit_log add column if not exists when_ts   timestamptz;
alter table public.consumer_audit_log add column if not exists actor     text;
alter table public.consumer_audit_log add column if not exists role      text;
alter table public.consumer_audit_log add column if not exists actor_id  uuid;
alter table public.consumer_audit_log add column if not exists hash      text;
alter table public.consumer_audit_log add column if not exists prev_hash text;
alter table public.consumer_audit_log add column if not exists source    text not null default 'server'
  constraint consumer_audit_log_source_check check (source in ('server', 'client'));

comment on column public.operator_audit_log.seq is
  'Spec 38 part 6: the row''s place in the hash chain, set by audit_stamp. Never null once chained.';
comment on column public.operator_audit_log.actor_id is
  'Spec 38 part 6: the login that wrote the row (auth.uid()), null for the database itself.';
comment on column public.consumer_audit_log.user_id is
  'Whose account the row is about. Who wrote it is actor and actor_id (spec 38 part 6).';
comment on column public.consumer_audit_log.actor_id is
  'Spec 38 part 6: the login that wrote the row (auth.uid()), null for the database itself.';

create unique index if not exists operator_audit_log_seq_key on public.operator_audit_log (seq) where seq is not null;
create unique index if not exists consumer_audit_log_seq_key on public.consumer_audit_log (seq) where seq is not null;
create index if not exists operator_audit_log_actor_when_idx on public.operator_audit_log (actor_id, when_ts);
create index if not exists consumer_audit_log_actor_when_idx on public.consumer_audit_log (actor_id, when_ts);

/* The last link of each chain, and where checking it starts. Written only by
   audit_stamp and this migration. anchor_seq is the first row verification
   checks: a retention job that removes old rows moves it on. */
create table if not exists public.audit_chain_head (
  tbl          text primary key,
  seq          bigint not null default 0,
  hash         text,
  anchor_seq   bigint not null default 1,
  chained_at   timestamptz not null default now(),
  chained_rows bigint not null default 0,
  constraint audit_chain_head_tbl_check check (tbl in ('operator_audit_log', 'consumer_audit_log'))
);

comment on table public.audit_chain_head is
  'Spec 38 part 6: the last seq and hash of each audit log''s chain, locked by audit_stamp for every insert. chained_at is when the existing rows were first chained; verification starts at anchor_seq.';

alter table public.audit_chain_head enable row level security;
revoke all on table public.audit_chain_head from public, anon, authenticated;
revoke insert, update, delete, truncate, references, trigger on public.audit_chain_head from service_role;

/* ================================================= 2. the categories === */

/* The server's own writers already file rows under these three (financing,
   protection, usage, reseller and tax under Finance; notification
   placeholders under Notifications; wallet returns and invoices marked paid
   under Commercial). A category in use is a category that exists
   (20260806160000), and log_event checks against this table. */
insert into public.operator_audit_categories (id, label, covers, sort_order) values
  ('Commercial',    'Commercial',    'Refund decisions, rewards rules, the chart of accounts and money returned or marked paid.', 19),
  ('Finance',       'Finance',       'Financing, buyer protection, usage billing, tax authorities and settlement holds.', 20),
  ('Notifications', 'Notifications', 'Notification placeholders and what customers are sent.', 21)
on conflict (id) do nothing;

/* ========================================== 3. no client writes either log === */

drop policy if exists "staff_insert_operator_audit_log" on public.operator_audit_log;
drop policy if exists "owner_insert_consumer_audit_log" on public.consumer_audit_log;

/* And any other write policy on either log, whoever added it. */
do $$
<<pol>>
declare
  r record;
begin
  for r in
    select p.policyname, p.tablename
      from pg_policies p
     where p.schemaname = 'public'
       and p.tablename in ('operator_audit_log', 'consumer_audit_log')
       and p.cmd in ('INSERT', 'UPDATE', 'DELETE', 'ALL')
  loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
    raise notice 'Spec 38 part 6: dropped the write policy % on %.', r.policyname, r.tablename;
  end loop;
end pol $$;

revoke insert, update, delete, truncate, references, trigger on public.operator_audit_log from public, anon, authenticated;
revoke insert, update, delete, truncate, references, trigger on public.consumer_audit_log from public, anon, authenticated;
/* Fix round 1 (M2, M3): nothing at run time truncates a log (no job, no Edge
   Function), so the service role loses TRUNCATE too, and a trigger below
   refuses it for every role. anon reads neither log (RLS gave it no row);
   its table grant goes as well. */
revoke truncate on public.operator_audit_log, public.consumer_audit_log from service_role;
revoke select on public.operator_audit_log, public.consumer_audit_log from anon;

/* ================================================ 4. who is writing === */

/* The name that goes on a row, from the server. A signed-in login is named
   by its persona: an operator by their linked operator row, a seller by the
   seller's name, a business by the account's company, a customer as the
   account holder (their name is spec 25 pi and is not read here). With no
   JWT at all (pg_cron, the SQL editor, a service-role Edge Function) the
   writer's own name stands, else system:<session user>. A signed-out JWT is
   never anybody. p_given is ignored whenever somebody is signed in. */
create or replace function public.server_actor(p_given text default null)
returns text language plpgsql stable security definer set search_path = public as $$
<<sa>>
declare
  v_uid  uuid := auth.uid();
  v_role text := coalesce(nullif(current_setting('request.jwt.claim.role', true), ''),
                          nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role');
  v_name text;
begin
  if v_uid is not null then
    case coalesce(public.current_persona(), '')
      when 'operator' then
        v_name := coalesce(public.operator_actor_name(), 'Marketplace operator');
      when 'partner' then
        v_name := coalesce((select p.name from public.partners p where p.id = public.current_partner_id()), 'A seller');
      when 'enterprise' then
        v_name := coalesce((select a.company from public.enterprise_accounts a where a.id = public.current_account_id()),
                           'A business buyer');
      when 'consumer' then
        v_name := 'Account holder';
      else
        v_name := 'Signed-in user';
    end case;
    return v_name;
  end if;
  if coalesce(v_role, '') in ('anon', 'authenticated') then
    return 'Signed-out visitor';
  end if;
  return coalesce(nullif(btrim(coalesce(p_given, '')), ''),
                  case when public.is_scheduler() then 'Marketplace schedule' else 'system:' || session_user end);
end sa $$;

comment on function public.server_actor(text) is
  'Spec 38 part 6: who is writing, from the session: the signed-in login by persona, else (no JWT) the name the database writer gave, else system:<session user>. Never a name a client chose.';

revoke all on function public.server_actor(text) from public, anon, authenticated; -- internal: no client role

/* The role on a row, the same way: an operator's role name, the seller or
   account the login belongs to, a customer, or (no JWT) the writer's own. */
create or replace function public.server_actor_role(p_given text default null)
returns text language plpgsql stable security definer set search_path = public as $$
<<sr>>
declare
  v_uid  uuid := auth.uid();
  v_role text := coalesce(nullif(current_setting('request.jwt.claim.role', true), ''),
                          nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role');
  v_name text;
begin
  if v_uid is not null then
    case coalesce(public.current_persona(), '')
      when 'operator' then
        v_name := coalesce((select r.name from public.operator_roles r where r.id = public.current_operator_role_id()),
                           'Marketplace operations');
      when 'partner' then
        v_name := 'Seller ' || coalesce(public.current_partner_id(), '(no seller)');
      when 'enterprise' then
        v_name := 'Business buyer ' || coalesce(public.current_account_id(), '(no account)');
      when 'consumer' then
        v_name := 'Customer';
      else
        v_name := 'Signed in';
    end case;
    return v_name;
  end if;
  if coalesce(v_role, '') in ('anon', 'authenticated') then
    return 'Signed out';
  end if;
  return coalesce(nullif(btrim(coalesce(p_given, '')), ''), 'System');
end sr $$;

comment on function public.server_actor_role(text) is
  'Spec 38 part 6: the role on an audit row, from the session (server_actor''s rule).';

revoke all on function public.server_actor_role(text) from public, anon, authenticated; -- internal: no client role

/* ======================================================= 5. the hash === */

/* sha256 of the previous hash and the row's own fields, as a JSON array in a
   fixed order. Timestamps are written in UTC with microseconds, so no
   session's TimeZone changes a hash. user_id on the consumer log is left
   out: its foreign key clears it when an account is deleted, and that must
   not read as tampering. */
create or replace function public.operator_audit_hash(r public.operator_audit_log)
returns text language sql stable set search_path = public, extensions as $$
  select encode(digest(coalesce(r.prev_hash, '') || '|' || jsonb_build_array(
           r.id, r.seq::text,
           to_char(r.when_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
           r.actor, r.actor_id::text, r.role, r.action, r.object, r.category, r.severity,
           r.before_val, r.after_val, r.outcome, r.session_id, r.source)::text, 'sha256'), 'hex')
$$;

revoke all on function public.operator_audit_hash(public.operator_audit_log) from public, anon, authenticated; -- internal: no client role

create or replace function public.consumer_audit_hash(r public.consumer_audit_log)
returns text language sql stable set search_path = public, extensions as $$
  select encode(digest(coalesce(r.prev_hash, '') || '|' || jsonb_build_array(
           r.id, r.seq::text,
           to_char(r.when_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
           r.when_date, r.actor, r.actor_id::text, r.role, r.action, r.label, r.category,
           r.severity, r.detail, r.source)::text, 'sha256'), 'hex')
$$;

revoke all on function public.consumer_audit_hash(public.consumer_audit_log) from public, anon, authenticated; -- internal: no client role

/* ============================================ 6. the one-time chaining === */

/* Every row already in each log, once: operator rows by time then id (their
   ids are not in time order), consumer rows by id (they carry only a text
   date). The hashes clients had written (12 operator rows) are replaced.
   Skipped when the chain already has a head, so a re-run chains nothing
   twice. */
do $$
<<chain>>
declare
  r     public.operator_audit_log;
  c     public.consumer_audit_log;
  v_seq bigint;
  v_prev text;
begin
  perform set_config('aventa.audit_chain', 'on', true);

  if not exists (select 1 from public.audit_chain_head h where h.tbl = 'operator_audit_log') then
    v_seq := 0;
    v_prev := null;
    for r in select * from public.operator_audit_log a order by a.when_ts nulls first, a.id loop
      v_seq := v_seq + 1;
      r.seq := v_seq;
      r.prev_hash := v_prev;
      r.hash := public.operator_audit_hash(r);
      update public.operator_audit_log a set seq = r.seq, prev_hash = r.prev_hash, hash = r.hash where a.id = r.id;
      v_prev := r.hash;
    end loop;
    insert into public.audit_chain_head (tbl, seq, hash, anchor_seq, chained_at, chained_rows)
    values ('operator_audit_log', v_seq, v_prev, 1, now(), v_seq);
    raise notice 'Spec 38 part 6: chained % operator audit rows.', v_seq;
  end if;

  if not exists (select 1 from public.audit_chain_head h where h.tbl = 'consumer_audit_log') then
    v_seq := 0;
    v_prev := null;
    for c in select * from public.consumer_audit_log a order by a.id loop
      v_seq := v_seq + 1;
      c.seq := v_seq;
      c.prev_hash := v_prev;
      c.hash := public.consumer_audit_hash(c);
      update public.consumer_audit_log a set seq = c.seq, prev_hash = c.prev_hash, hash = c.hash where a.id = c.id;
      v_prev := c.hash;
    end loop;
    insert into public.audit_chain_head (tbl, seq, hash, anchor_seq, chained_at, chained_rows)
    values ('consumer_audit_log', v_seq, v_prev, 1, now(), v_seq);
    raise notice 'Spec 38 part 6: chained % consumer audit rows.', v_seq;
  end if;

  perform set_config('aventa.audit_chain', '', true);
end chain $$;

/* ======================================================= 7. the stamp === */

create or replace function public.audit_stamp()
returns trigger language plpgsql security definer set search_path = public as $$
<<st>>
declare
  v_uid  uuid := auth.uid();
  v_db   boolean := public.is_scheduler();
  v_head public.audit_chain_head%rowtype;
  v_op   public.operator_audit_log;
  v_co   public.consumer_audit_log;
  v_tz   text;
begin
  /* One writer at a time per log: the lock, then the head's row lock. */
  perform pg_advisory_xact_lock(hashtext('audit_chain:' || tg_table_name));
  select * into v_head from public.audit_chain_head h where h.tbl = tg_table_name for update;
  if v_head.tbl is null then
    raise exception using errcode = '55000',
      message = format('The audit chain for %s has no head. Apply 20261231200000 again.', tg_table_name);
  end if;

  if tg_table_name = 'operator_audit_log' then
    /* The same id is already in the log: this insert is about to conflict,
       and a link to a row that never lands would break the chain. */
    if exists (select 1 from public.operator_audit_log a where a.id = new.id) then
      return new;
    end if;
    new.actor := public.server_actor(new.actor);
    new.role := public.server_actor_role(new.role);
    new.actor_id := v_uid;
    if not (v_db and new.when_ts is not null) then
      new.when_ts := now();
    end if;
    new.seq := v_head.seq + 1;
    new.prev_hash := v_head.hash;
    new.hash := null;
    v_op := new;
    new.hash := public.operator_audit_hash(v_op);
  else
    if exists (select 1 from public.consumer_audit_log a where a.id = new.id) then
      return new;
    end if;
    /* A customer writes only their own log. */
    if v_uid is not null and coalesce(public.current_persona(), '') = 'consumer' then
      new.user_id := v_uid;
    end if;
    new.actor := public.server_actor(new.actor);
    new.role := public.server_actor_role(new.role);
    new.actor_id := v_uid;
    if not (v_db and new.when_ts is not null) then
      new.when_ts := now();
    end if;
    if not (v_db and nullif(btrim(coalesce(new.when_date, '')), '') is not null) then
      v_tz := (select public.notify_iana(cp.time_zone) from public.consumer_profile cp
                where cp.user_id = new.user_id order by cp.id limit 1);
      new.when_date := to_char(new.when_ts at time zone coalesce(v_tz, 'UTC'), 'DD Mon YYYY HH24:MI');
    end if;
    new.seq := v_head.seq + 1;
    new.prev_hash := v_head.hash;
    new.hash := null;
    v_co := new;
    new.hash := public.consumer_audit_hash(v_co);
  end if;

  update public.audit_chain_head h set seq = new.seq, hash = new.hash where h.tbl = tg_table_name;
  return new;
end st $$;

comment on function public.audit_stamp() is
  'Spec 38 part 6: BEFORE INSERT on both audit logs. Stamps actor, role, actor_id and time from the server and links the row into the hash chain under an advisory lock. Client values for any of them are overwritten.';

revoke all on function public.audit_stamp() from public, anon, authenticated; -- internal: no client role

/* Append-only for every role but the table owner's migrations. The one
   change allowed is the foreign key clearing a deleted account's user_id on
   the consumer log (set to null, nothing else touched: fix round 1, M1, so
   no privileged writer can move a row to another account), which the hash
   leaves out. A migration that must rewrite
   rows sets aventa.audit_chain to on for its transaction. Deleting is left to
   retention (spec 38 part 8): verify_audit_chain reports a missing row. */
create or replace function public.audit_append_only()
returns trigger language plpgsql set search_path = public as $$
<<ao>>
begin
  if coalesce(current_setting('aventa.audit_chain', true), '') = 'on' then
    return new;
  end if;
  if tg_table_name = 'consumer_audit_log'
     and (to_jsonb(old) ->> 'user_id') is not null and (to_jsonb(new) ->> 'user_id') is null
     and (to_jsonb(new) - 'user_id') = (to_jsonb(old) - 'user_id') then
    return new;
  end if;
  raise exception using errcode = '42501',
    message = 'The audit log is append-only: a row is never changed once it is written.';
end ao $$;

revoke all on function public.audit_append_only() from public, anon, authenticated; -- internal: no client role

/* Fix round 1 (M2): a log is never truncated, by any role, except by a
   migration that sets aventa.audit_chain to on (and then resets the head). */
create or replace function public.audit_no_truncate()
returns trigger language plpgsql set search_path = public as $$
<<nt>>
begin
  if coalesce(current_setting('aventa.audit_chain', true), '') = 'on' then
    return null;
  end if;
  raise exception using errcode = '42501', message = 'The audit log is never truncated.';
end nt $$;

revoke all on function public.audit_no_truncate() from public, anon, authenticated; -- internal: no client role

drop trigger if exists zzz_audit_stamp on public.operator_audit_log;
create trigger zzz_audit_stamp before insert on public.operator_audit_log
  for each row execute function public.audit_stamp();
drop trigger if exists zzz_audit_stamp on public.consumer_audit_log;
create trigger zzz_audit_stamp before insert on public.consumer_audit_log
  for each row execute function public.audit_stamp();

drop trigger if exists audit_append_only on public.operator_audit_log;
create trigger audit_append_only before update on public.operator_audit_log
  for each row execute function public.audit_append_only();
drop trigger if exists audit_append_only on public.consumer_audit_log;
create trigger audit_append_only before update on public.consumer_audit_log
  for each row execute function public.audit_append_only();

drop trigger if exists audit_no_truncate on public.operator_audit_log;
create trigger audit_no_truncate before truncate on public.operator_audit_log
  for each statement execute function public.audit_no_truncate();
drop trigger if exists audit_no_truncate on public.consumer_audit_log;
create trigger audit_no_truncate before truncate on public.consumer_audit_log
  for each statement execute function public.audit_no_truncate();

/* ====================================================== 8. log_event === */

/* The one door for a client's audit entry. Who wrote it, when and its link
   are the server's (audit_stamp); the caller says only what happened. detail
   carries before, after and severity (the operator log), or label, detail
   and severity (a customer's own log). A persona writes only its own
   categories: an operator those in operator_audit_categories, a seller
   Partners, Onboarding and Commercial, a customer Preferences, Security and
   Privacy. Sixty a minute per login, so nobody can hold the chain's lock. */
create or replace function public.log_event(p_category text, p_action text, p_target text,
                                            p_outcome text default 'success', p_detail jsonb default '{}'::jsonb)
returns text language plpgsql security definer set search_path = public as $$
<<le>>
declare
  v_uid     uuid := auth.uid();
  v_persona text := coalesce(public.current_persona(), '');
  v_cat     text := btrim(coalesce(p_category, ''));
  v_action  text := btrim(coalesce(p_action, ''));
  v_target  text := nullif(btrim(coalesce(p_target, '')), '');
  v_outcome text := coalesce(nullif(btrim(coalesce(p_outcome, '')), ''), 'success');
  v_detail  jsonb := coalesce(p_detail, '{}'::jsonb);
  v_sev     text;
  v_label   text;
  v_recent  integer;
  v_id      text;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to write to the audit log.';
  end if;
  if jsonb_typeof(v_detail) is distinct from 'object' then
    raise exception using errcode = '22023', message = 'An audit entry''s detail is an object.';
  end if;
  if v_action = '' or length(v_action) > 120 then
    raise exception using errcode = '22023', message = 'An audit entry needs an action of at most 120 characters.';
  end if;
  if length(coalesce(v_target, '')) > 300 or length(v_outcome) > 200
     or length(coalesce(v_detail ->> 'before', '')) > 2000 or length(coalesce(v_detail ->> 'after', '')) > 2000
     or length(coalesce(v_detail ->> 'label', '')) > 200 or length(coalesce(v_detail ->> 'detail', '')) > 2000 then
    raise exception using errcode = '22001', message = 'That audit entry is too long.';
  end if;
  v_sev := coalesce(nullif(btrim(coalesce(v_detail ->> 'severity', '')), ''), 'info');
  if v_sev not in ('info', 'notice', 'warn', 'warning', 'high') then
    raise exception using errcode = '22023', message = format('%s is not an audit severity.', v_sev);
  end if;

  if v_persona = 'consumer' then
    if v_cat not in ('Preferences', 'Security', 'Privacy') then
      raise exception using errcode = '42501', message = format('A customer does not write %s entries.', v_cat);
    end if;
    v_recent := (select count(*)::integer from public.consumer_audit_log a
                  where a.actor_id = v_uid and a.when_ts > now() - interval '1 minute');
    if v_recent >= 60 then
      raise exception using errcode = '54000', message = 'Too many audit entries in a minute. Try again shortly.';
    end if;
    v_label := coalesce(nullif(btrim(coalesce(v_detail ->> 'label', '')), ''), v_action);
    v_id := 'AUD-CU-' || replace(gen_random_uuid()::text, '-', '');
    insert into public.consumer_audit_log (id, when_date, action, label, category, severity, detail, user_id, source)
    values (v_id, '', v_action, v_label, v_cat, v_sev, v_detail ->> 'detail', v_uid, 'client');
  elsif v_persona in ('operator', 'partner') then
    if v_persona = 'operator'
       and not exists (select 1 from public.operator_audit_categories c where c.id = v_cat) then
      raise exception using errcode = '42501', message = format('There is no audit category %s.', v_cat);
    end if;
    if v_persona = 'partner' and v_cat not in ('Partners', 'Onboarding', 'Commercial') then
      raise exception using errcode = '42501', message = format('A seller does not write %s entries.', v_cat);
    end if;
    v_recent := (select count(*)::integer from public.operator_audit_log a
                  where a.actor_id = v_uid and a.when_ts > now() - interval '1 minute');
    if v_recent >= 60 then
      raise exception using errcode = '54000', message = 'Too many audit entries in a minute. Try again shortly.';
    end if;
    v_id := 'AUD-' || replace(gen_random_uuid()::text, '-', '');
    insert into public.operator_audit_log
      (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome, source)
    values
      (v_id, now(), '', '', v_action, v_target, v_cat, v_sev, v_detail ->> 'before', v_detail ->> 'after', v_outcome, 'client');
  else
    raise exception using errcode = '42501', message = 'This sign-in does not write to the audit log.';
  end if;
  return v_id;
end le $$;

comment on function public.log_event(text, text, text, text, jsonb) is
  'Spec 38 part 6: a client''s audit entry. The server stamps who, when and the chain; the category must be the caller''s persona''s own.';

revoke all on function public.log_event(text, text, text, text, jsonb) from public, anon;
grant execute on function public.log_event(text, text, text, text, jsonb) to authenticated;

/* ============================================= 9. verify_audit_chain === */

/* Recomputes every link from the anchor (or from the first row at or after
   p_from, whose own link is checked against the row before it) to the head,
   and returns the first that does not hold: a row whose contents no longer
   match its hash, whose link does not match the row before it, a missing row
   (a gap in seq), a row written around the trigger (no seq), or an end that
   is not the head's. Only ids, positions and times leave it. */
create or replace function public.verify_audit_chain(p_table text, p_from timestamptz default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<vc>>
declare
  v_head      public.audit_chain_head%rowtype;
  r           record;
  v_n         bigint := 0;
  v_first     boolean := true;
  v_prev_seq  bigint;
  v_prev_hash text;
  v_last_at   timestamptz;
  v_first_seq bigint;
  v_break     jsonb;
  v_loose     text;
  v_from_seq  bigint;
begin
  perform public.require_capability('audit', 'read');
  if p_table is null or p_table not in ('operator_audit_log', 'consumer_audit_log') then
    raise exception using errcode = '22023', message = 'Verify operator_audit_log or consumer_audit_log.';
  end if;

  select * into v_head from public.audit_chain_head h where h.tbl = p_table;
  if v_head.tbl is null then
    return jsonb_build_object('table', p_table, 'intact', false, 'checked', 0,
      'broken', jsonb_build_object('reason', 'The chain has not been started.'));
  end if;

  v_loose := case p_table
    when 'operator_audit_log' then (select a.id from public.operator_audit_log a where a.seq is null order by a.id limit 1)
    else (select a.id from public.consumer_audit_log a where a.seq is null order by a.id limit 1) end;
  if v_loose is not null then
    v_break := jsonb_build_object('id', v_loose, 'seq', null, 'when_ts', null,
      'reason', 'It carries no link: it was written around the server.');
  end if;

  /* Fix round 1 (M4): the chain is ordered by seq, and a migration may
     backdate a row, so `from` picks the first link written at or after it
     and every link from there on is checked. */
  v_from_seq := v_head.anchor_seq;
  if p_from is not null then
    v_from_seq := greatest(v_head.anchor_seq, coalesce(case p_table
      when 'operator_audit_log' then (select min(a.seq) from public.operator_audit_log a where a.when_ts >= p_from)
      else (select min(a.seq) from public.consumer_audit_log a where a.when_ts >= p_from) end, v_head.seq + 1));
  end if;

  if v_break is null then
    for r in
      select a.id, a.seq, a.when_ts, a.prev_hash, a.hash, public.operator_audit_hash(a) as calc
        from public.operator_audit_log a
       where p_table = 'operator_audit_log' and a.seq >= v_from_seq
      union all
      select c.id, c.seq, c.when_ts, c.prev_hash, c.hash, public.consumer_audit_hash(c)
        from public.consumer_audit_log c
       where p_table = 'consumer_audit_log' and c.seq >= v_from_seq
       order by 2
    loop
      if v_first then
        v_first := false;
        v_first_seq := r.seq;
        if r.seq = v_head.anchor_seq then
          /* The anchor: the chain starts here, so its own link is not checked. */
          v_prev_seq := r.seq - 1;
          v_prev_hash := r.prev_hash;
        else
          v_prev_seq := r.seq - 1;
          v_prev_hash := case p_table
            when 'operator_audit_log' then (select a.hash from public.operator_audit_log a where a.seq = r.seq - 1)
            else (select a.hash from public.consumer_audit_log a where a.seq = r.seq - 1) end;
          if v_prev_hash is null then
            v_break := jsonb_build_object('id', r.id, 'seq', r.seq, 'when_ts', r.when_ts,
              'reason', 'The row before it is missing.');
            exit;
          end if;
        end if;
      end if;
      v_n := v_n + 1;
      if r.seq <> v_prev_seq + 1 then
        v_break := jsonb_build_object('id', r.id, 'seq', r.seq, 'when_ts', r.when_ts,
          'reason', format('A row is missing before it: the chain goes from %s to %s.', v_prev_seq, r.seq));
        exit;
      end if;
      if r.prev_hash is distinct from v_prev_hash then
        v_break := jsonb_build_object('id', r.id, 'seq', r.seq, 'when_ts', r.when_ts,
          'reason', 'Its link does not match the row before it.');
        exit;
      end if;
      if r.hash is distinct from r.calc then
        v_break := jsonb_build_object('id', r.id, 'seq', r.seq, 'when_ts', r.when_ts,
          'reason', 'Its contents no longer match its hash.');
        exit;
      end if;
      v_prev_seq := r.seq;
      v_prev_hash := r.hash;
      v_last_at := r.when_ts;
    end loop;
  end if;

  if v_break is null and v_n > 0 and (v_prev_seq <> v_head.seq or v_prev_hash is distinct from v_head.hash) then
    v_break := jsonb_build_object('id', null, 'seq', v_prev_seq, 'when_ts', v_last_at,
      'reason', format('The chain ends at %s, but its head is %s: rows are missing at the end.', v_prev_seq, v_head.seq));
  end if;
  if v_break is null and v_n = 0 and p_from is null and v_head.seq >= v_head.anchor_seq then
    v_break := jsonb_build_object('id', null, 'seq', v_head.anchor_seq, 'when_ts', null,
      'reason', 'The chained rows are missing.');
  end if;

  return jsonb_build_object(
    'table', p_table, 'intact', v_break is null, 'checked', v_n,
    'since', v_head.chained_at, 'first_seq', v_first_seq, 'last_seq', v_prev_seq,
    'last_at', v_last_at, 'broken', v_break);
end vc $$;

comment on function public.verify_audit_chain(text, timestamptz) is
  'Spec 38 part 6: audit at read. Recomputes the hash chain of one audit log and returns the first broken link, or intact since the chain started.';

revoke all on function public.verify_audit_chain(text, timestamptz) from public, anon;
grant execute on function public.verify_audit_chain(text, timestamptz) to authenticated;

/* ================================ 10. the actor comes from the server === */

/* Only run_settlements (definer) and the scheduler call the core. A client
   calling it directly would name the run itself. */
revoke execute on function public.run_settlements_core(date, text, text, text) from public, anon, authenticated;

/* Latest copy: 20261217200000_settlement_run_never_stops_for_one_seller.sql. Changed (spec 38 part 6): p_actor is ignored for a signed-in caller: the run is named after the operator who started it (server_actor); the scheduler keeps its own name. */
create or replace function public.run_settlements(
  p_as_of date default current_date,
  p_actor text default 'Settlement scheduler',
  p_kind  text default 'scheduled',
  p_only  text default null
) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
<<rs>>
declare
  res jsonb;
begin
  p_actor := public.server_actor(p_actor);
  res := public.run_settlements_core(p_as_of, p_actor, p_kind, p_only);
  return res;
end rs $$;

revoke all on function public.run_settlements(date, text, text, text) from public, anon;
grant execute on function public.run_settlements(date, text, text, text) to authenticated;

/* Latest copy: 20260808150000_the_only_way_to_pay_a_seller_differently_was_to_misstate_the_sale.sql. Changed (spec 38 part 6): p_actor is ignored: the approver is the signed-in operator (server_actor), so the four-eyes rule in guard_settlement_note compares real names, not names the browser chose; and (fix round 1, I1) each approval update runs under aventa.approve_note = the note's id, cleared after, which guard_note_approval requires of any client change to who approved a note. */
create or replace function public.approve_note(p_id text, p_actor text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare n public.settlement_note; pol public.note_policy;
begin
  if current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace approves a note against a seller.';
  end if;
  p_actor := public.server_actor(p_actor);
  select * into n from public.settlement_note where id = p_id;
  if n.id is null then return jsonb_build_object('ok', false, 'why', 'No such note.'); end if;
  select * into pol from public.note_policy where id = 'standard';

  if n.state in ('applied', 'void') then
    return jsonb_build_object('ok', false, 'why', format('%s is already %s.', p_id, n.state));
  end if;
  if n.state = 'disputed' then
    return jsonb_build_object('ok', false, 'why',
      'The seller has challenged this note. It does not settle while the dispute is open.');
  end if;

  if n.approved_by is null then
    perform set_config('aventa.approve_note', p_id, true);
    update public.settlement_note set
      approved_by = p_actor, approved_on = current_date,
      state = case when amount >= pol.second_approval_above then 'pending' else 'issued' end
     where id = p_id;
  elsif n.second_approved_by is null and n.amount >= pol.second_approval_above then
    perform set_config('aventa.approve_note', p_id, true);
    update public.settlement_note set
      second_approved_by = p_actor, second_approved_on = current_date, state = 'issued'
     where id = p_id;
  else
    return jsonb_build_object('ok', false, 'why', format('%s is already approved.', p_id));
  end if;
  perform set_config('aventa.approve_note', '', true);

  select * into n from public.settlement_note where id = p_id;
  return jsonb_build_object('ok', true, 'state', n.state,
    'why', case when n.state = 'pending'
                then format('Approved by %s. Above %s %s, so it waits for a second approver.',
                            p_actor, pol.second_approval_above, pol.currency)
                else format('Issued. It applies at %s.', lower(pol.settle_on)) end);
end $$;

revoke all on function public.approve_note(text, text) from public, anon;
grant execute on function public.approve_note(text, text) to authenticated;

/* Latest copy: 20261215100000_personal_data_masked_by_role.sql. Changed (spec 38 part 6): p_by is ignored: verified_by and the audit row name the signed-in operator (server_actor). */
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
  v_by := public.server_actor(p_by);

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

/* Latest copy: 20260808530000_a_hold_that_did_not_stop_the_order.sql. Changed (spec 38 part 6): p_who is ignored: the release note names the signed-in operator (server_actor). */
create or replace function public.release_credit_hold(p_req text, p_who text, p_why text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare req record; v_ref text;
begin
  if current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace releases a credit hold.';
  end if;
  p_who := public.server_actor(p_who);
  if coalesce(trim(p_why), '') = '' then
    return jsonb_build_object('ok', false, 'why',
      'Say what the release is against. A hold lifted for no recorded reason is a limit that does not exist.');
  end if;

  update public.enterprise_requisitions
     set credit_hold = false,
         credit_note = coalesce(credit_note, '')
                       || format(' Released by %s on %s: %s', p_who, current_date, p_why)
   where id = p_req and credit_hold
   returning * into req;

  if req.id is null then
    return jsonb_build_object('ok', false, 'why', 'No such requisition, or it is not held.');
  end if;

  /* The order the hold was stopping. Only for an approval that already happened
     — releasing a hold is not an approval and must not become one. */
  if req.state = 'approved' then
    v_ref := public.place_requisition_order(p_req);
    return jsonb_build_object('ok', true, 'order_ref', v_ref,
      'why', format('%s released and %s has gone to the seller.', p_req, v_ref));
  end if;

  return jsonb_build_object('ok', true,
    'why', format('%s released. It still needs approving before anything is ordered.', p_req));
end $$;

revoke all on function public.release_credit_hold(text, text, text) from public, anon;
grant execute on function public.release_credit_hold(text, text, text) to authenticated;

/* Latest copy: 20261113100000_a_bundle_is_bought_whole.sql. Changed (spec 38 part 6): p_actor is ignored for a signed-in caller: ran_by is the operator (server_actor); the scheduler keeps its name. */
create or replace function public.renew_subscriptions(
  p_as_of date default current_date, p_actor text default 'Renewal scheduler')
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s        public.subscriptions;
  months   integer;
  p_start  date;
  p_end    date;
  vendor   text;
  vname    text;
  charged  integer := 0;
  already  integer := 0;
  rolled   integer := 0;
  repriced integer := 0;
  skips    jsonb := '[]'::jsonb;
  waits    jsonb := '[]'::jsonb;
  new_id   text;
  v_amount numeric;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the marketplace runs renewals.';
  end if;
  p_actor := public.server_actor(p_actor);

  if p_as_of > current_date then
    raise exception
      'A renewal run cannot be dated %. A period that has not started has not been used, and charging for it is charging for nothing.',
      p_as_of;
  end if;

  for s in
    select * from public.subscriptions
     where status = 'active' and next_renewal is not null and next_renewal <= p_as_of
     order by next_renewal, ref
  loop
    months := public.cycle_length(s.cycle);

    /* A subscription that ends before its next renewal does not renew. It ends,
       and saying so is better than charging somebody for a cycle they had
       already cancelled out of. Before the ownership question, because a lapsed
       subscription is nobody's to renew. */
    if s.ends_at is not null and s.ends_at <= s.next_renewal then
      skips := skips || jsonb_build_object(
        'ref', s.ref, 'product', s.product_name, 'reason',
        format('Ends on %s, before the renewal on %s. Nothing renewed and nothing charged.',
               s.ends_at, s.next_renewal));
      continue;
    end if;

    if not s.auto_renew then
      skips := skips || jsonb_build_object(
        'ref', s.ref, 'product', s.product_name, 'reason',
        format('Auto-renew is off. It lapses on %s rather than renewing, and the customer has to take it again.',
               s.next_renewal));
      continue;
    end if;

    /* Not ours to renew. */
    vendor := public.renewal_vendor(s.product_id);
    if vendor is not null then
      select name into vname from public.partners where id = vendor;
      waits := waits || jsonb_build_object(
        'ref', s.ref, 'product', s.product_name,
        'vendor_id', vendor, 'vendor', coalesce(vname, vendor),
        'due', s.next_renewal, 'days_late', (p_as_of - s.next_renewal),
        'reason', format(
          '%s renews this one and has not reported the cycle due on %s. The marketplace does not roll a date it does not own — chase the vendor.',
          coalesce(vname, vendor), s.next_renewal));
      continue;
    end if;

    /* The cycle that starts on the renewal date. */
    p_start := s.next_renewal;
    p_end   := (p_start + make_interval(months => months) - interval '1 day')::date;
    new_id  := format('SC-%s-%s', s.ref, to_char(p_start, 'YYYYMM'));

    /* A bundle part keeps the bundle price for its 12 months, then the
       published price. Everything else: its own price, as before. */
    v_amount := public.subscription_renewal_price(s, p_start);

    insert into public.subscription_charge
      (id, subscription_id, ref, user_id, product_id, product_name, seller,
       period_start, period_end, period_label, amount, currency, source)
    values
      (new_id, s.id, s.ref, s.user_id, s.product_id, s.product_name, s.seller,
       p_start, p_end, to_char(p_start, 'Mon YYYY'), v_amount, s.currency, 'marketplace')
    on conflict (subscription_id, period_start) do nothing;

    if found then charged := charged + 1; else already := already + 1; end if;

    /* Forward by whole cycles from the agreed date, so somebody billed on the
       9th stays on the 9th. "Today plus a month" would walk the billing day
       every time a run was late. */
    while p_start < p_as_of or p_start = s.next_renewal loop
      p_start := (p_start + make_interval(months => months))::date;
      exit when p_start > p_as_of;
    end loop;

    if v_amount is distinct from s.price then
      repriced := repriced + 1;
    end if;
    update public.subscriptions set next_renewal = p_start, price = v_amount where id = s.id;
    rolled := rolled + 1;
  end loop;

  return jsonb_build_object(
    'ran_on', p_as_of, 'ran_by', p_actor,
    'charged', charged, 'already', already, 'rolled', rolled, 'repriced', repriced,
    'skipped', skips, 'awaiting', waits);
end $$;

revoke all on function public.renew_subscriptions(date, text) from public, anon;
grant execute on function public.renew_subscriptions(date, text) to authenticated;

/* Latest copy: 20261229100000_signed_out_runs_nothing_it_should_not.sql. Changed (spec 38 part 6): p_by is ignored for a signed-in caller: ran_by is the operator (server_actor); the scheduler keeps its name. */
create or replace function public.test_channel(p_channel text, p_by text default 'Marketplace comms desk')
returns jsonb
language plpgsql security definer
set search_path = public, extensions as $$
declare
  ch public.operator_channels;
  ci public.channel_integration;
  problems text[] := '{}';
  passed   jsonb := '[]'::jsonb;
  address  text;
  ok       boolean;
  detail   text;
  tid      text;
begin
  if not public.is_scheduler() then
    perform public.require_capability('integrations', 'full');
  end if;
  p_by := public.server_actor(p_by);
  select * into ch from public.operator_channels where id = p_channel;
  if ch.id is null then
    return jsonb_build_object('ok', false, 'detail', 'No such channel');
  end if;
  select * into ci from public.channel_integration where channel_id = p_channel;

  if ch.mode = 'sandbox' then
    detail := 'Sandbox: simulated, nothing leaves the platform';
    tid := 'CT-' || to_char(now(), 'YYYYMMDDHH24MISS') || '-' || upper(substr(md5(p_channel || random()::text), 1, 4));
    insert into public.channel_test (id, channel_id, ran_by, ok, ms, detail, checks)
    values (tid, p_channel, p_by, true, null, detail, jsonb_build_array('Sandbox gateway: answered inside the database'));
    perform set_config('aventa.notify_verify', 'on', true);
    update public.channel_integration
       set status = 'verified', last_test_at = now(), last_test_ms = null, last_test_note = detail
     where channel_id = p_channel;
    perform set_config('aventa.notify_verify', 'off', true);
    perform public.notify_audit('Gateway tested', p_channel, null, detail);
    return jsonb_build_object('ok', true, 'ms', null, 'detail', detail, 'sandbox', true,
                              'checks', jsonb_build_array('Sandbox gateway: answered inside the database'));
  end if;

  if ci.channel_id is null then
    problems := problems || array['nothing is configured for this channel'];
  else
    if ci.endpoint is null or length(trim(ci.endpoint)) = 0 then
      problems := problems || array['no endpoint to connect to'];
    else
      address := ci.endpoint || case
        when ci.port is null then ''
        when ci.endpoint like 'http%' then ''   -- a URL already carries its port
        else ':' || ci.port end;
      passed := passed || jsonb_build_array('Reached ' || address);
    end if;

    if ci.auth_mode <> 'none' and not public.notify_secret_present('notify_' || p_channel || '_api') then
      problems := problems || array['auth is ' || ci.auth_mode || ' and no credential is set in Vault (notify_' || p_channel || '_api)'];
    elsif ci.auth_mode <> 'none' then
      passed := passed || jsonb_build_array('Credential set in Vault for ' || ci.auth_mode
                || coalesce(' as ' || ci.auth_user, ''));
    end if;

    if ch.has_receipt and (ci.dlr_url is null or length(trim(ci.dlr_url)) = 0) then
      problems := problems || array['this channel claims delivery receipts and has no callback URL'];
    elsif ch.has_receipt then
      passed := passed || jsonb_build_array('Delivery receipts will arrive at ' || ci.dlr_url);
    end if;

    if ci.sender_registry is not null and not ci.sender_ok then
      problems := problems || array['sender ' || coalesce(ch.sender, '?') || ' is not registered with '
                               || ci.sender_registry];
    elsif ci.sender_registry is not null then
      passed := passed || jsonb_build_array('Sender ' || coalesce(ch.sender,'?')
                || ' registered with ' || ci.sender_registry
                || coalesce(' (' || ci.sender_ref || ')', ''));
    end if;

    if ci.failover_id is not null then
      passed := passed || jsonb_build_array('Falls over to '
        || (select name from public.operator_channels where id = ci.failover_id)
        || ' after ' || ci.retry_attempts || ' ' || ci.retry_backoff || ' retries');
    end if;
  end if;

  if not exists (select 1 from public.channel_rate r
                  where r.channel_id = p_channel and r.effective_to is null) then
    problems := problems || array['no rate on file, so every message would be costed at nothing'];
  else
    passed := passed || jsonb_build_array('Priced in '
      || (select string_agg(distinct r.currency, ' and ') from public.channel_rate r
           where r.channel_id = p_channel and r.effective_to is null));
  end if;

  if ch.adapter is null then
    problems := problems || array['no adapter is named, so the dispatcher cannot call this provider'];
  elsif ch.adapter in ('route_mobile', 'meta_whatsapp') and not public.notify_endpoint_ok(ch.adapter, ci.endpoint) then
    /* Twilio, SendGrid, SES and FCM call fixed hosts whatever is saved; the
       others call the saved endpoint, so it must be the provider's own. */
    problems := problems || array['the endpoint is not an https address on ' || ch.adapter || '''s own host'];
  end if;

  ok := array_length(problems, 1) is null;

  if not ok then
    detail := 'Cannot send: ' || array_to_string(problems, '; ');
    tid := 'CT-' || to_char(now(), 'YYYYMMDDHH24MISS') || '-' || upper(substr(md5(p_channel || random()::text), 1, 4));
    insert into public.channel_test (id, channel_id, ran_by, ok, ms, detail, checks)
    values (tid, p_channel, p_by, false, null, detail, to_jsonb(problems));
    update public.channel_integration
       set status = 'failing', last_test_at = now(), last_test_ms = null, last_test_note = detail
     where channel_id = p_channel;
    perform public.notify_audit('Gateway tested', p_channel, null, detail);
    return jsonb_build_object('ok', false, 'ms', null, 'detail', detail, 'checks', to_jsonb(problems));
  end if;

  /* Complete. Only the provider can prove the key: a ping (an account or
     balance call that sends nothing) goes out with the next dispatch. */
  insert into public.notify_gateway_state (channel_id, ping_requested_at, updated_at)
  values (p_channel, now(), now())
  on conflict (channel_id) do update set ping_requested_at = now(), updated_at = now();
  detail := 'Checks passed. A provider ping is queued; the gateway is verified when the provider answers.';
  update public.channel_integration
     set last_test_at = now(), last_test_ms = null, last_test_note = detail
   where channel_id = p_channel;
  perform public.notify_audit('Gateway tested', p_channel, null, detail);
  return jsonb_build_object('ok', true, 'ms', null, 'pending', true, 'detail', detail, 'checks', passed);
end $$;

revoke all on function public.test_channel(text, text) from public, anon;
grant execute on function public.test_channel(text, text) to authenticated;

/* =========== 10b. a credit note is approved only through approve_note === */

/* Fix round 1 (I1). guard_settlement_note compares the names in raised_by,
   approved_by and second_approved_by, and a signed-in client could write all
   three: patch a note straight to issued under two invented approvers, or
   raise it under somebody else's name and approve it itself. For a signed-in
   caller this trigger stamps who raised a note and when (the server's name,
   today), pins both on every update, starts every note as an unapproved
   draft, and refuses any change to the approval fields, or a move into
   pending or issued from draft or pending, unless approve_note is making it
   (aventa.approve_note = that note's id). A dispute resolved back to issued
   (release_source_on_resolution, the desk's resolve) and a statement re-run
   putting an applied note back to issued (apply_settlement_adjustments) are
   not approvals and pass. Jobs, migrations and the service role (no login)
   are the database itself and pass. Named to run before
   z_guard_settlement_note, so its name checks read the stamped raiser. */
create or replace function public.guard_note_approval()
returns trigger language plpgsql security definer set search_path = public as $$
<<na>>
begin
  if auth.uid() is null then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.raised_by := public.server_actor(new.raised_by);
    new.raised_on := current_date;
    if new.state is distinct from 'draft' or new.approved_by is not null or new.approved_on is not null
       or new.second_approved_by is not null or new.second_approved_on is not null then
      raise exception using errcode = '42501',
        message = 'A note starts as a draft with no approval. It is approved through approve_note.';
    end if;
    return new;
  end if;
  new.raised_by := old.raised_by;
  new.raised_on := old.raised_on;
  /* Fix round 2 (I3): what was approved does not change afterwards. Once a
     note has left draft or carries a first approval, its content is fixed
     for a signed-in caller; the state, dispute, void and statement fields
     still move. approve_note changes none of these. */
  if (old.state <> 'draft' or old.approved_by is not null)
     and (new.amount is distinct from old.amount or new.tax is distinct from old.tax
          or new.tax_rate is distinct from old.tax_rate or new.kind is distinct from old.kind
          or new.reason_id is distinct from old.reason_id or new.partner_id is distinct from old.partner_id
          or new.currency is distinct from old.currency or new.ref is distinct from old.ref
          or new.evidence is distinct from old.evidence or new.detail is distinct from old.detail
          or new.period is distinct from old.period) then
    raise exception using errcode = '42501',
      message = 'A note that has left draft or been approved is not edited. Void it and raise a new one.';
  end if;
  /* Fix round 2 (N1): a dispute is opened on a note that was issued, not on
     a draft or a note waiting for its second signature, so a dispute can
     never be the way round approval. */
  if new.state = 'disputed' and old.state in ('draft', 'pending') then
    raise exception using errcode = '42501',
      message = 'A dispute is raised on an issued note, not on a draft or one waiting for approval.';
  end if;
  if coalesce(current_setting('aventa.approve_note', true), '') = new.id then
    return new;
  end if;
  if new.approved_by is distinct from old.approved_by or new.approved_on is distinct from old.approved_on
     or new.second_approved_by is distinct from old.second_approved_by
     or new.second_approved_on is distinct from old.second_approved_on
     or (new.state is distinct from old.state and new.state in ('pending', 'issued')
         and (old.state not in ('disputed', 'applied') or old.approved_by is null)) then
    raise exception using errcode = '42501',
      message = 'A note is approved only through approve_note, which names the approver from the sign-in.';
  end if;
  return new;
end na $$;

comment on function public.guard_note_approval() is
  'Spec 38 part 6, fix round 1: for a signed-in caller, settlement_note.raised_by and raised_on come from the server and never change, and the approval fields change only inside approve_note.';

revoke all on function public.guard_note_approval() from public, anon, authenticated; -- internal: no client role

drop trigger if exists z_guard_note_approval on public.settlement_note;
create trigger z_guard_note_approval before insert or update on public.settlement_note
  for each row execute function public.guard_note_approval();

/* ==================================================== 11. self-check === */

/* Static checks always raise on a defect. The behaviour checks run inside a
   block rolled back with ZZ999, as the demo's own logins (an operator linked
   to an operator row, a customer, a seller); a login the live data lacks is
   a NOTICE and a skip. */
do $$
<<chk>>
declare
  v_bad     text[] := '{}';
  v_skipped integer := 0;
  v_op      uuid;
  v_co      uuid;
  v_pt      uuid;
  v_ptid    text;
  v_name    text;
  v_id      text;
  v_id2     text;
  v_res     jsonb;
  v_row     public.operator_audit_log;
  v_row2    public.operator_audit_log;
  v_crow    public.consumer_audit_log;
  v_seq     bigint;
  v_fn      text;
  v_verify  boolean := true;
  v_reason  text;
  v_kind    text;
  v_partner text;
  v_cur     text;
  v_txt     text;
begin
  /* --------------------------------------------------- static checks -- */
  if exists (select 1 from pg_policies p
              where p.schemaname = 'public' and p.tablename in ('operator_audit_log', 'consumer_audit_log')
                and p.cmd in ('INSERT', 'UPDATE', 'DELETE', 'ALL')) then
    v_bad := v_bad || 'a write policy is still on an audit log'::text;
  end if;
  if has_table_privilege('authenticated', 'public.operator_audit_log', 'insert')
     or has_table_privilege('authenticated', 'public.consumer_audit_log', 'insert')
     or has_table_privilege('anon', 'public.operator_audit_log', 'insert')
     or has_table_privilege('anon', 'public.consumer_audit_log', 'insert')
     or has_table_privilege('authenticated', 'public.operator_audit_log', 'update')
     or has_table_privilege('authenticated', 'public.consumer_audit_log', 'update')
     or has_table_privilege('authenticated', 'public.operator_audit_log', 'delete')
     or has_table_privilege('authenticated', 'public.consumer_audit_log', 'delete')
     or has_table_privilege('authenticated', 'public.operator_audit_log', 'truncate')
     or has_table_privilege('authenticated', 'public.consumer_audit_log', 'truncate')
     or has_table_privilege('anon', 'public.operator_audit_log', 'truncate')
     or has_table_privilege('anon', 'public.consumer_audit_log', 'truncate') then
    v_bad := v_bad || 'a client role can still write or truncate an audit log'::text;
  end if;
  if not has_table_privilege('authenticated', 'public.operator_audit_log', 'select')
     or not has_table_privilege('authenticated', 'public.consumer_audit_log', 'select') then
    v_bad := v_bad || 'the audit logs lost their SELECT grant'::text;
  end if;
  if has_table_privilege('service_role', 'public.operator_audit_log', 'truncate')
     or has_table_privilege('service_role', 'public.consumer_audit_log', 'truncate')
     or has_table_privilege('anon', 'public.operator_audit_log', 'select')
     or has_table_privilege('anon', 'public.consumer_audit_log', 'select')
     or has_table_privilege('service_role', 'public.audit_chain_head', 'update') then
    v_bad := v_bad || 'the service role can truncate a log or move a chain head, or anon can read a log'::text;
  end if;
  if (select count(*) from pg_trigger t
       where t.tgrelid in ('public.operator_audit_log'::regclass, 'public.consumer_audit_log'::regclass)
         and t.tgname = 'audit_no_truncate' and not t.tgisinternal and t.tgenabled <> 'D') <> 2 then
    v_bad := v_bad || 'audit_no_truncate is not on both logs'::text;
  end if;
  if has_table_privilege('authenticated', 'public.audit_chain_head', 'select')
     or has_table_privilege('anon', 'public.audit_chain_head', 'select') then
    v_bad := v_bad || 'a client role can read audit_chain_head'::text;
  end if;
  if has_function_privilege('anon', 'public.log_event(text,text,text,text,jsonb)', 'execute')
     or has_function_privilege('anon', 'public.verify_audit_chain(text,timestamptz)', 'execute') then
    v_bad := v_bad || 'anon can execute log_event or verify_audit_chain'::text;
  end if;
  if not has_function_privilege('authenticated', 'public.log_event(text,text,text,text,jsonb)', 'execute')
     or not has_function_privilege('authenticated', 'public.verify_audit_chain(text,timestamptz)', 'execute') then
    v_bad := v_bad || 'authenticated cannot execute log_event or verify_audit_chain'::text;
  end if;
  if has_function_privilege('authenticated', 'public.server_actor(text)', 'execute')
     or has_function_privilege('authenticated', 'public.server_actor_role(text)', 'execute')
     or has_function_privilege('authenticated', 'public.audit_stamp()', 'execute')
     or has_function_privilege('authenticated', 'public.audit_append_only()', 'execute')
     or has_function_privilege('authenticated', 'public.operator_audit_hash(public.operator_audit_log)', 'execute')
     or has_function_privilege('authenticated', 'public.consumer_audit_hash(public.consumer_audit_log)', 'execute') then
    v_bad := v_bad || 'an internal audit function is executable by authenticated'::text;
  end if;
  if has_function_privilege('authenticated', 'public.run_settlements_core(date,text,text,text)', 'execute')
     or has_function_privilege('anon', 'public.run_settlements_core(date,text,text,text)', 'execute') then
    v_bad := v_bad || 'a client can still run the settlement core and name the run'::text;
  end if;
  if (select count(*) from pg_trigger t
       where t.tgrelid in ('public.operator_audit_log'::regclass, 'public.consumer_audit_log'::regclass)
         and t.tgname in ('zzz_audit_stamp', 'audit_append_only') and not t.tgisinternal and t.tgenabled <> 'D') <> 4 then
    v_bad := v_bad || 'audit_stamp or audit_append_only is not on both logs'::text;
  end if;
  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = 'public.settlement_note'::regclass and t.tgname = 'z_guard_note_approval'
                    and not t.tgisinternal and t.tgenabled <> 'D') then
    v_bad := v_bad || 'guard_note_approval is not on settlement_note'::text;
  end if;
  if exists (select 1 from public.operator_audit_log a where a.seq is null)
     or exists (select 1 from public.consumer_audit_log a where a.seq is null) then
    v_bad := v_bad || 'an audit row was left out of the chain'::text;
  end if;
  if (select h.seq from public.audit_chain_head h where h.tbl = 'operator_audit_log')
       is distinct from (select coalesce(max(a.seq), 0) from public.operator_audit_log a)
     or (select h.seq from public.audit_chain_head h where h.tbl = 'consumer_audit_log')
       is distinct from (select coalesce(max(a.seq), 0) from public.consumer_audit_log a) then
    v_bad := v_bad || 'a chain head is not the last row'::text;
  end if;
  foreach v_fn in array array['public.run_settlements(date,text,text,text)', 'public.approve_note(text,text)',
                              'public.confirm_partner_bank_change(text,text)', 'public.release_credit_hold(text,text,text)',
                              'public.renew_subscriptions(date,text)', 'public.test_channel(text,text)'] loop
    if position('.server_actor(p_' in pg_get_functiondef(to_regprocedure(v_fn))) = 0 then
      v_bad := v_bad || (v_fn || ' still takes its actor from the caller');
    end if;
  end loop;

  /* ------------------------------------------------- behaviour checks -- */
  begin
    select pr.id into v_op
      from public.profiles pr
      join public.operator_users ou on ou.user_id = pr.id
     where pr.persona = 'operator' and coalesce(ou.status, 'active') = 'active'
     order by pr.id limit 1;
    select pr.id into v_co from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
    select pr.id, pr.partner_id into v_pt, v_ptid
      from public.profiles pr where pr.persona = 'partner' and pr.partner_id is not null order by pr.id limit 1;

    /* Signed out: no entry, no insert, no verification. */
    perform set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
    begin
      set local role anon;
      v_id := public.log_event('Security', 'zz999.anon', null, 'success', '{}'::jsonb);
      reset role;
      v_bad := v_bad || 'anon wrote an audit entry through log_event'::text;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then reset role;
    end;
    begin
      set local role anon;
      insert into public.operator_audit_log (id, actor, role, action, category)
      values ('AUD-ZZ999-P6-ANON', 'Forged', 'Forged', 'zz999.anon', 'Audit');
      reset role;
      v_bad := v_bad || 'anon inserted an audit row'::text;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then reset role;
    end;
    begin
      set local role anon;
      v_res := public.verify_audit_chain('operator_audit_log', null);
      reset role;
      v_bad := v_bad || 'anon verified the audit chain'::text;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when others then reset role;
    end;
    if public.server_actor('Forged by a visitor') <> 'Signed-out visitor' then
      v_bad := v_bad || 'a signed-out session kept the name it gave'::text;
    end if;

    /* The database itself (service role, no JWT) keeps its writer's name. */
    perform set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
    if public.server_actor('ZZ999 writer') is distinct from 'ZZ999 writer' then
      v_bad := v_bad || 'the service role lost its writer''s name'::text;
    end if;
    perform set_config('request.jwt.claims', '', true);
    if public.server_actor('ZZ999 writer') is distinct from 'ZZ999 writer' then
      v_bad := v_bad || 'a database session lost its writer''s name'::text;
    end if;
    /* An existing definer writer, with nobody signed in (a nightly job). */
    perform public.pii_audit('zz999.p6.nightly', 'zz999:p6', null, null, 'info');
    select * into v_row from public.operator_audit_log a where a.action = 'zz999.p6.nightly' order by a.seq desc limit 1;
    if v_row.id is null or v_row.seq is null or v_row.actor_id is not null or v_row.source is distinct from 'server'
       or v_row.hash is distinct from public.operator_audit_hash(v_row) then
      v_bad := v_bad || 'a server writer with nobody signed in did not chain'::text;
    end if;

    if v_op is null then
      v_skipped := v_skipped + 1;
      raise notice 'SPEC 38 PART 6 SELF-CHECK: no operator login linked to an operator row; the operator cases are skipped.';
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_op, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      v_name := public.server_actor(null);
      if v_name is distinct from coalesce(public.operator_actor_name(), 'Marketplace operator') then
        v_bad := v_bad || 'server_actor does not name the signed-in operator'::text;
      end if;
      if public.server_actor('Forged Name') is distinct from v_name then
        v_bad := v_bad || 'server_actor kept a name the caller gave'::text;
      end if;

      /* A client INSERT is refused. */
      begin
        set local role authenticated;
        insert into public.operator_audit_log (id, actor, role, action, category)
        values ('AUD-ZZ999-P6-CLIENT', 'Forged', 'Forged', 'zz999.client', 'Audit');
        reset role;
        v_bad := v_bad || 'a signed-in operator inserted an audit row directly'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;

      /* A forged actor, time, link and hash, written by a definer-style
         insert under the operator's claims, are all overwritten. */
      insert into public.operator_audit_log
        (id, when_ts, actor, role, action, object, category, severity, outcome, hash, prev_hash, seq, actor_id)
      values
        ('AUD-ZZ999-P6-F1', '2000-01-01 00:00:00+00', 'Forged Name', 'Forged role', 'zz999.forged', 'zz999',
         'Audit', 'info', 'success', 'forged', 'forged', 1, '00000000-0000-0000-0000-000000000000');
      select * into v_row from public.operator_audit_log a where a.id = 'AUD-ZZ999-P6-F1';
      v_seq := (select h.seq from public.audit_chain_head h where h.tbl = 'operator_audit_log');
      if v_row.actor is distinct from v_name or v_row.role = 'Forged role' then
        v_bad := v_bad || 'a forged actor or role survived'::text;
      end if;
      if v_row.when_ts is distinct from now() then
        v_bad := v_bad || 'a forged time survived'::text;
      end if;
      if v_row.actor_id is distinct from v_op then
        v_bad := v_bad || 'a forged actor_id survived'::text;
      end if;
      if v_row.hash = 'forged' or v_row.prev_hash = 'forged' or v_row.seq is distinct from v_seq
         or v_row.hash is distinct from public.operator_audit_hash(v_row) then
        v_bad := v_bad || 'a forged hash, link or place in the chain survived'::text;
      end if;

      /* log_event stamps the actor from the claims, and two entries chain. */
      begin
        set local role authenticated;
        v_id := public.log_event('Audit', 'zz999.first', 'zz999:p6', 'success',
                                 jsonb_build_object('before', 'a', 'after', 'b', 'severity', 'notice'));
        reset role;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then
          reset role;
          v_bad := v_bad || ('log_event refused an operator: ' || sqlerrm);
          v_id := null;
      end;
      begin
        set local role authenticated;
        v_id2 := public.log_event('Audit', 'zz999.second', 'zz999:p6', 'success', '{}'::jsonb);
        reset role;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then
          reset role;
          v_bad := v_bad || ('log_event refused an operator the second time: ' || sqlerrm);
          v_id2 := null;
      end;
      if v_id is not null and v_id2 is not null then
        select * into v_row from public.operator_audit_log a where a.id = v_id;
        select * into v_row2 from public.operator_audit_log a where a.id = v_id2;
        if v_row.actor is distinct from v_name or v_row.actor_id is distinct from v_op
           or v_row.before_val is distinct from 'a' or v_row.severity is distinct from 'notice'
           or v_row.source is distinct from 'client' then
          v_bad := v_bad || 'log_event did not stamp the operator from the claims'::text;
        end if;
        if v_row2.prev_hash is distinct from v_row.hash or v_row2.seq is distinct from v_row.seq + 1 then
          v_bad := v_bad || 'two entries did not chain'::text;
        end if;
      end if;

      /* Nobody files under a category that does not exist. */
      begin
        set local role authenticated;
        v_res := to_jsonb(public.log_event('ZZ999 no such category', 'zz999.category', null, 'success', '{}'::jsonb));
        reset role;
        v_bad := v_bad || 'an operator filed under a category that does not exist'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;

      /* The chain verifies, then a hand-broken link and a changed row are found. */
      begin
        v_res := public.verify_audit_chain('operator_audit_log', null);
      exception
        when sqlstate '42501' then
          v_verify := false;
          v_skipped := v_skipped + 1;
          raise notice 'SPEC 38 PART 6 SELF-CHECK: the demo operator''s role does not hold audit at read; the verification cases are skipped.';
      end;
      if v_verify and v_id is not null and v_id2 is not null then
        if coalesce((v_res ->> 'intact')::boolean, false) is not true then
          v_bad := v_bad || ('the chain does not verify straight after chaining: ' || coalesce(v_res -> 'broken' ->> 'reason', '?'));
        end if;
        perform set_config('aventa.audit_chain', 'on', true);
        update public.operator_audit_log a set prev_hash = repeat('0', 64) where a.id = v_id2;
        perform set_config('aventa.audit_chain', '', true);
        v_res := public.verify_audit_chain('operator_audit_log', null);
        if coalesce((v_res ->> 'intact')::boolean, true) or (v_res -> 'broken' ->> 'id') is distinct from v_id2 then
          v_bad := v_bad || 'a hand-broken link on a ZZ999 row was not found'::text;
        end if;
        perform set_config('aventa.audit_chain', 'on', true);
        update public.operator_audit_log a set after_val = 'tampered' where a.id = v_id;
        perform set_config('aventa.audit_chain', '', true);
        v_res := public.verify_audit_chain('operator_audit_log', null);
        if coalesce((v_res ->> 'intact')::boolean, true) or (v_res -> 'broken' ->> 'id') is distinct from v_id then
          v_bad := v_bad || 'a changed ZZ999 row was not found'::text;
        end if;
        v_res := public.verify_audit_chain('consumer_audit_log', null);
        if coalesce((v_res ->> 'intact')::boolean, false) is not true then
          v_bad := v_bad || ('the consumer chain does not verify: ' || coalesce(v_res -> 'broken' ->> 'reason', '?'));
        end if;
      end if;

      /* Fix round 1 (I1): a note raised under another name is raised under
         the operator's own, and a direct patch to issued under two invented
         approvers is refused. */
      select r.id, r.kind into v_reason, v_kind from public.note_reason r where r.active order by r.id limit 1;
      v_partner := (select n.partner_id from public.settlement_note n order by n.id limit 1);
      v_cur := (select p.currency from public.note_policy p where p.id = 'standard');
      if v_reason is null or v_partner is null or v_cur is null then
        v_skipped := v_skipped + 1;
        raise notice 'SPEC 38 PART 6 SELF-CHECK: no note reason, seller or note policy; the credit-note cases are skipped.';
      else
        begin
          set local role authenticated;
          insert into public.settlement_note (id, partner_id, kind, reason_id, amount, currency, ref, detail, state, raised_by, raised_on)
          values ('CN-ZZ999-P6', v_partner, v_kind, v_reason, 1, v_cur, 'ZZ999', 'ZZ999 self-check note', 'draft',
                  'Forged raiser', date '2000-01-01');
          reset role;
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
          when others then
            reset role;
            v_skipped := v_skipped + 1;
            raise notice 'SPEC 38 PART 6 SELF-CHECK: live data refused the self-check note (%); the credit-note cases are skipped.', sqlerrm;
        end;
        v_txt := (select n.raised_by from public.settlement_note n where n.id = 'CN-ZZ999-P6');
        if v_txt is not null and v_txt is distinct from v_name then
          v_bad := v_bad || 'a forged raised_by survived on a credit note'::text;
        end if;
        if v_txt is not null then
          begin
            set local role authenticated;
            update public.settlement_note
               set approved_by = 'ZZ999 A', approved_on = current_date, second_approved_by = 'ZZ999 B',
                   second_approved_on = current_date, state = 'issued'
             where id = 'CN-ZZ999-P6';
            reset role;
            v_bad := v_bad || 'a direct patch issued a credit note under invented approvers'::text;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then reset role;
          end;
          begin
            set local role authenticated;
            update public.settlement_note set state = 'issued' where id = 'CN-ZZ999-P6';
            reset role;
            v_bad := v_bad || 'a direct patch moved a draft note to issued'::text;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then reset role;
          end;
          /* Its raiser cannot approve it through approve_note either. */
          begin
            set local role authenticated;
            v_res := public.approve_note('CN-ZZ999-P6', 'Somebody else');
            reset role;
            if coalesce((v_res ->> 'ok')::boolean, false) then
              v_bad := v_bad || 'a note was approved by the operator who raised it'::text;
            end if;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then reset role;
          end;
          if (select n.state from public.settlement_note n where n.id = 'CN-ZZ999-P6') is distinct from 'draft' then
            v_bad := v_bad || 'the self-check note left draft'::text;
          end if;
          /* Fix round 2 (N1): a draft is not disputed, so a dispute cannot issue it. */
          begin
            set local role authenticated;
            update public.settlement_note set state = 'disputed', dispute_note = 'ZZ999' where id = 'CN-ZZ999-P6';
            reset role;
            v_bad := v_bad || 'a draft note was moved to disputed'::text;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then reset role;
          end;
          /* Fix round 2 (I3): a note waiting for its second signature keeps its
             amount. It is put to pending as the database (no login), then
             edited as the operator. */
          perform set_config('request.jwt.claims', '', true);
          update public.settlement_note
             set approved_by = 'ZZ999 approver', approved_on = current_date, state = 'pending'
           where id = 'CN-ZZ999-P6';
          perform set_config('request.jwt.claims',
            json_build_object('sub', v_op, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
          begin
            set local role authenticated;
            update public.settlement_note set amount = 2 where id = 'CN-ZZ999-P6';
            reset role;
            v_bad := v_bad || 'the amount of an approved note was changed'::text;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then reset role;
          end;
          if (select n.amount from public.settlement_note n where n.id = 'CN-ZZ999-P6') is distinct from 1 then
            v_bad := v_bad || 'the self-check note''s amount moved'::text;
          end if;
        end if;
      end if;

      /* Never truncated, by the owner either (M2). */
      begin
        truncate public.operator_audit_log;
        v_bad := v_bad || 'an audit log was truncated'::text;
      exception
        when sqlstate '42501' then
          if sqlerrm is distinct from 'The audit log is never truncated.' then
            v_bad := v_bad || ('a truncate was refused, but not by audit_no_truncate: ' || sqlerrm);
          end if;
      end;

      /* Append-only: an UPDATE is refused, even to the owner without the flag. */
      begin
        update public.operator_audit_log a set actor = 'Rewritten' where a.id = 'AUD-ZZ999-P6-F1';
        v_bad := v_bad || 'an audit row was changed after it was written'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then null;
      end;
    end if;

    if v_co is null then
      v_skipped := v_skipped + 1;
      raise notice 'SPEC 38 PART 6 SELF-CHECK: no customer login; the customer cases are skipped.';
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_co, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      begin
        set local role authenticated;
        insert into public.consumer_audit_log (id, when_date, action, label, user_id)
        values ('AUD-ZZ999-P6-CC', '01 Jan 2000 00:00', 'zz999.client', 'ZZ999', v_co);
        reset role;
        v_bad := v_bad || 'a customer inserted an audit row directly'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;
      begin
        set local role authenticated;
        v_id := public.log_event('Security', 'zz999.consumer', null, 'success',
                                 jsonb_build_object('label', 'ZZ999 check', 'detail', 'self-check', 'severity', 'warning'));
        reset role;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then
          reset role;
          v_bad := v_bad || ('log_event refused a customer: ' || sqlerrm);
          v_id := null;
      end;
      if v_id is not null then
        /* M1: no privileged writer moves a customer's row to another account. */
        if coalesce(v_op, v_pt) is not null then
          begin
            update public.consumer_audit_log a set user_id = coalesce(v_op, v_pt) where a.id = v_id;
            v_bad := v_bad || 'a customer''s audit row was moved to another account'::text;
          exception
            when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
            when others then null;
          end;
        end if;
        select * into v_crow from public.consumer_audit_log a where a.id = v_id;
        if v_crow.user_id is distinct from v_co or v_crow.actor_id is distinct from v_co
           or v_crow.actor is distinct from 'Account holder' or v_crow.label is distinct from 'ZZ999 check'
           or v_crow.source is distinct from 'client'
           or coalesce(v_crow.when_date, '') = '' or v_crow.seq is null
           or v_crow.hash is distinct from public.consumer_audit_hash(v_crow) then
          v_bad := v_bad || 'log_event did not stamp and chain a customer''s entry'::text;
        end if;
      end if;
      /* A customer cannot file another persona's kind of entry, nor verify. */
      begin
        set local role authenticated;
        v_id := public.log_event('Orders', 'zz999.forged', null, 'success', jsonb_build_object('label', 'Order delivered'));
        reset role;
        v_bad := v_bad || 'a customer filed an Orders entry'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;
      begin
        set local role authenticated;
        v_res := public.verify_audit_chain('consumer_audit_log', null);
        reset role;
        v_bad := v_bad || 'a customer verified the audit chain'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;
    end if;

    if v_pt is null then
      v_skipped := v_skipped + 1;
      raise notice 'SPEC 38 PART 6 SELF-CHECK: no seller login; the seller cases are skipped.';
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_pt, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      begin
        set local role authenticated;
        v_id := public.log_event('Security', 'zz999.forged', null, 'success', '{}'::jsonb);
        reset role;
        v_bad := v_bad || 'a seller filed a Security entry'::text;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then reset role;
      end;
      begin
        set local role authenticated;
        v_id := public.log_event('Partners', 'zz999.seller', v_ptid, 'success', '{}'::jsonb);
        reset role;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when others then
          reset role;
          v_bad := v_bad || ('log_event refused a seller''s Partners entry: ' || sqlerrm);
          v_id := null;
      end;
      if v_id is not null then
        select * into v_row from public.operator_audit_log a where a.id = v_id;
        if v_row.role is distinct from ('Seller ' || v_ptid) or v_row.actor_id is distinct from v_pt then
          v_bad := v_bad || 'a seller''s entry did not carry the seller'::text;
        end if;
      end if;
    end if;
    perform set_config('request.jwt.claims', '', true);

    if array_length(v_bad, 1) is not null then
      raise exception 'SPEC 38 PART 6 SELF-CHECK: %', array_to_string(v_bad, '; ');
    end if;

    raise notice 'SPEC 38 PART 6 SELF-CHECK: the behaviour checks passed (% cases skipped on live data).', v_skipped;
    raise exception using errcode = 'ZZ999', message = 'rolling the spec 38 part 6 checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', '', true);

  if array_length(v_bad, 1) is not null then
    raise exception 'SPEC 38 PART 6 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;
  raise notice 'SPEC 38 PART 6 SELF-CHECK: passed.';
end chk $$;

notify pgrst, 'reload schema';

commit;
