/*
 * Signed out runs nothing it should not (spec 38 part 1, security hardening).
 *
 * Spec: docs/superpowers/specs/2026-12-29-security-hardening-design.md,
 * section 2 and "Part 1" under "Migration". Finding SEC-03 of
 * docs/security/2026-12-29-security-assessment.md.
 *
 * 20261229100000: applies after 20261225100000 (spec 35, channel sales),
 * 20261224100000 (spec 37 phase 1, notifications: the latest test_channel and
 * set_channel_secret) and 20261222100000 (spec 34, TMF: its definer functions
 * are swept like every other).
 *
 *   1. `has_capability(capability, level)` and `require_capability(...)`: true
 *      for a signed-in operator whose role holds the capability at the level
 *      or above (none < read < scoped < full); the second raises 42501 with
 *      "Your role does not allow this (needs <capability> at <level>)".
 *   2. `anon_callable`: the allow-list, a table (RLS on, no client grants).
 *      Every SECURITY DEFINER function in public that anon must still run,
 *      each with its reason:
 *        - read by a policy that applies to anon or to every role, or by a
 *          view anon can select (PostgreSQL checks EXECUTE as the querying
 *          user there, so revoking one breaks the signed-out storefront);
 *        - called by the signed-out app: registration, applying to sell with
 *          a reference and access code, the Telco sign-in;
 *        - `sso_begin` and `sso_signin`, until spec 38 part 7.
 *      Written out below, and then completed at apply time from pg_policy,
 *      pg_rewrite and pg_depend (column defaults, checks and invoker triggers
 *      on tables anon may write; invoker functions followed to the definer
 *      functions they call). A row found that way says so in its reason and
 *      in a NOTICE.
 *      Before that pass, anon loses its (default) grant on order_part and
 *      account_credit_position, which no signed-out page reads.
 *   3. Guarded copies of the definer functions that had no caller check:
 *      set_channel_secret, test_channel, com_send, com_poll, push_to_com,
 *      com_state, com_context, com_payload (the customer's name, e-mail and MSISDN masked), assign_number,
 *      release_number, receive_units, despatch_units, publish_due_listings,
 *      expire_stale_payments (narrowed). Each names its source.
 *   4. The sweep: every definer function in public that is not on the
 *      allow-list loses EXECUTE from PUBLIC and anon. A role that could run
 *      it before (authenticated, service_role, the Auth and Storage admins)
 *      is granted it explicitly first, so revoking PUBLIC takes nothing from
 *      them. Invoker functions are left alone: they run under the caller's
 *      RLS.
 *   5. Internal only: claim_number, hold_number, open_dispute,
 *      raise_partner_charges, roll_renewals and sweep_test_shoppers are
 *      revoked from authenticated too. No client calls them (src/ and the
 *      integration tests were grepped; the register test's sweep now uses the
 *      service key); their definer callers run as the owner.
 *   6. Default privileges: a function created by postgres from now on is
 *      executable only by the roles its own migration grants.
 *
 * Not changed: email_is_registered stays anon (SEC-23, with the Auth
 * settings); sso_* is part 7; RLS policies; invoker functions; pg_cron jobs,
 * run_nightly and the Edge Functions (they run as postgres, as the
 * service role or as the signed-in user, never as anon).
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999). The
 * self-check raises only on a defect of this migration's own objects and
 * NOTICEs where live data does not allow a case.
 */

begin;

/* ===================================================== 0. preflight === */

do $$
<<pre>>
begin
  if to_regprocedure('public.operator_capability_level(text)') is null
     or to_regprocedure('public.operator_can(text)') is null
     or to_regprocedure('public.pii_mask(text,text,text)') is null then
    raise exception 'Spec 38 part 1: apply 20261215100000 (spec 25, personal data masked by role) first.';
  end if;
  if to_regprocedure('public.is_scheduler()') is null then
    raise exception 'Spec 38 part 1: apply 20261112600000 (is_scheduler) first.';
  end if;
  if to_regprocedure('public.financing_expire_application(text)') is null then
    raise exception 'Spec 38 part 1: apply 20261220200000 (device financing) first.';
  end if;
  if to_regprocedure('public.tmf_may_manage_application(text)') is null then
    raise exception 'Spec 38 part 1: apply 20261222100000 (spec 34, TMF Open APIs) first.';
  end if;
  if to_regprocedure('public.notify_is_operator()') is null then
    raise exception 'Spec 38 part 1: apply 20261224100000 (spec 37, notifications are delivered) first.';
  end if;
  if to_regclass('public.partner_roles') is null then
    raise exception 'Spec 38 part 1: apply 20261225100000 (spec 35, channel and reseller sales) first.';
  end if;
  if to_regclass('public.order_part') is null or to_regclass('public.account_credit_position') is null then
    raise exception 'Spec 38 part 1: apply 20261217100000 (pay on account, account_credit_position) first.';
  end if;
  if to_regrole('anon') is null or to_regrole('authenticated') is null then
    raise exception 'Spec 38 part 1: the anon and authenticated roles are missing. This migration is for a Supabase project.';
  end if;
  if not pg_has_role(current_user, 'postgres', 'MEMBER') then
    raise exception 'Spec 38 part 1: run it as postgres (the SQL editor does), so the default privileges it changes are postgres''s.';
  end if;
end pre $$;

/* ============================== 1. has_capability, require_capability === */

/* True for a signed-in operator whose role holds the capability at p_level or
   above: none < read < scoped < full. False for everybody else, and for a
   level that is not one of the four. */
create or replace function public.has_capability(p_capability text, p_level text default 'full')
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.current_persona(), '') = 'operator'
     and coalesce(
           (case public.operator_capability_level(p_capability)
              when 'full' then 3 when 'scoped' then 2 when 'read' then 1 else 0 end)
           >= (case coalesce(p_level, 'full')
                 when 'full' then 3 when 'scoped' then 2 when 'read' then 1 when 'none' then 0 end),
           false)
$$;

comment on function public.has_capability(text, text) is
  'Spec 38: true when the signed-in operator''s role holds the capability at p_level or above (none < read < scoped < full).';

create or replace function public.require_capability(p_capability text, p_level text default 'full')
returns void language plpgsql stable security definer set search_path = public as $$
<<rq>>
begin
  if not public.has_capability(p_capability, p_level) then
    raise exception using errcode = '42501',
      message = format('Your role does not allow this (needs %s at %s)', p_capability, coalesce(p_level, 'full'));
  end if;
end rq $$;

comment on function public.require_capability(text, text) is
  'Spec 38: raises 42501 unless has_capability(p_capability, p_level).';

revoke all on function public.has_capability(text, text) from public, anon;
revoke all on function public.require_capability(text, text) from public, anon;
grant execute on function public.has_capability(text, text) to authenticated;
grant execute on function public.require_capability(text, text) to authenticated;

/* ===================================================== 2. the allow-list === */

/* `fn` is the signature as text (public.name(argtypes)), compared through
   to_regprocedure: a regprocedure column would stop pg_upgrade, which refuses
   reg* types other than regclass, regrole and regtype in user tables. */
create table if not exists public.anon_callable (
  fn       text primary key,
  why      text not null,
  added_at timestamptz not null default now(),
  constraint anon_callable_fn_check check (fn ~ '^public\..+\(.*\)$'),
  constraint anon_callable_why_check check (length(btrim(why)) > 0)
);

comment on table public.anon_callable is
  'Spec 38: the SECURITY DEFINER functions in public that anon may still execute, each with its reason. Everything else is revoked from PUBLIC and anon. To keep one, add a row here and re-run the sweep, never a grant by hand.';

alter table public.anon_callable enable row level security;
revoke all on table public.anon_callable from public, anon, authenticated;

/* Relations no signed-out page reads, taken from anon before anything is
   worked out from them. Grepped in src/: order_part is read by the shopper's
   orders, the seller's fulfilment and the operator (OrdersView, fulfilmentRepo),
   account_credit_position by the business console and the credit desk
   (enterpriseRepo, creditRepo); all signed in. Both were readable by anon only
   through Supabase's default table grant, and both already failed for anon
   (their policy and view call functions revoked from anon earlier), so this
   loses nothing and keeps contract_in_force, order_is_held and the credit
   helpers off the allow-list. */
revoke all on table public.order_part, public.account_credit_position from anon;

/* Written out. All the definer overloads of each name. */
do $$
<<listed>>
declare
  v_missing text[];
begin
  create temp table if not exists s38_listed (name text primary key, why text not null) on commit drop;
  truncate s38_listed;
  insert into s38_listed (name, why) values
    /* read by policies that apply to every role (no TO clause) or to anon */
    ('current_persona',             'Policy: read by policies that apply to every role, so anon evaluates it on every public table it reads.'),
    ('current_partner_id',          'Policy: read by the seller policies, which apply to every role.'),
    ('current_account_id',          'Policy: read by the business-account policies, which apply to every role.'),
    ('current_audience_ids',        'Policy: kb_articles_read and kb_faqs_read, the help centre the public pages show.'),
    ('requirement_version_state',   'Policy: read_requirement_steps and read_requirement_documents, which an applicant reads signed out.'),
    ('application_upload_open',     'Policy: application_docs_anon_write and application_docs_anon_delete on storage.objects (an applicant''s uploads).'),
    /* called by the signed-out app */
    ('email_is_registered',         'Signed out: registration (RegisterShopper). Stays anon until SEC-23 (Auth settings).'),
    ('start_application',           'Signed out: applying to sell or to buy (ApplyToSell) starts an application.'),
    ('resume_application',          'Signed out: an applicant resumes with their reference and access code.'),
    ('answers_for_application',     'Signed out: an applicant''s saved answers, by reference and access code.'),
    ('save_application_answer',     'Signed out: an applicant saves an answer.'),
    ('submit_application',          'Signed out: an applicant submits.'),
    ('resolve_requirement_version', 'Signed out: the requirement set an applicant is asked for, by audience and market.'),
    ('legacy_requirement_version',  'Signed out: the default requirement set, when no market has its own.'),
    ('application_requirement_documents', 'Signed out: the documents an applicant is asked for.'),
    ('documents_for_application',   'Signed out: the documents an applicant has uploaded.'),
    ('record_application_document', 'Signed out: an applicant records an upload.'),
    ('remove_application_document', 'Signed out: an applicant removes an upload.'),
    /* until part 7 */
    ('sso_begin',                   'Signed out: Telco sign-in (ContinueWithAventaId). Until spec 38 part 7.'),
    ('sso_signin',                  'Signed out: Telco sign-in (ContinueWithAventaId). Until spec 38 part 7.');

  insert into public.anon_callable (fn, why)
  select format('public.%I(%s)', p.proname, oidvectortypes(p.proargtypes)), l.why
    from s38_listed l
    join pg_proc p on p.proname = l.name and p.pronamespace = 'public'::regnamespace and p.prosecdef
  on conflict (fn) do update set why = excluded.why;

  select array_agg(l.name order by l.name) into v_missing
    from s38_listed l
   where not exists (select 1 from pg_proc p
                      where p.proname = l.name and p.pronamespace = 'public'::regnamespace and p.prosecdef);
  if v_missing is not null then
    raise notice 'SPEC 38 PART 1: no definer function named % on this database, so no row for it.', array_to_string(v_missing, ', ');
  end if;
end listed $$;

/* Completed at apply time: what a policy, a view, a default, a check or an
   invoker trigger makes anon execute, followed through invoker functions to
   the definer functions they call. */
do $$
<<found>>
declare
  v_anon  oid := to_regrole('anon')::oid;
  v_new   integer;
  v_round integer := 0;
  v_added text[];
begin
  create temp table if not exists s38_reached (fid oid primary key, why text not null) on commit drop;
  truncate s38_reached;

  /* Policies for anon, or for every role (polroles holds 0 for PUBLIC), on a
     relation anon holds a privilege on (anything else fails for anon first). */
  insert into s38_reached (fid, why)
  select distinct on (d.refobjid) d.refobjid, format('policy %s on %s', pol.polname, pol.polrelid::regclass)
    from pg_policy pol
    join pg_depend d on d.classid = 'pg_policy'::regclass and d.objid = pol.oid
                    and d.refclassid = 'pg_proc'::regclass
   where pol.polroles && array[0::oid, v_anon]
     and has_table_privilege('anon', pol.polrelid, 'SELECT,INSERT,UPDATE,DELETE')
   order by d.refobjid, pol.polrelid::regclass::text, pol.polname
  on conflict (fid) do nothing;

  /* Views anon can select, and the views they read. */
  with recursive v(vid) as (
    select c.oid from pg_class c
     where c.relkind = 'v' and has_table_privilege('anon', c.oid, 'select')
    union
    select d.refobjid
      from v
      join pg_rewrite r on r.ev_class = v.vid
      join pg_depend d on d.classid = 'pg_rewrite'::regclass and d.objid = r.oid
                      and d.refclassid = 'pg_class'::regclass and d.refobjid <> v.vid
      join pg_class c2 on c2.oid = d.refobjid and c2.relkind = 'v'
  )
  insert into s38_reached (fid, why)
  select distinct on (d.refobjid) d.refobjid, format('view %s', v.vid::regclass)
    from v
    join pg_rewrite r on r.ev_class = v.vid
    join pg_depend d on d.classid = 'pg_rewrite'::regclass and d.objid = r.oid
                    and d.refclassid = 'pg_proc'::regclass
   order by d.refobjid, v.vid::regclass::text
  on conflict (fid) do nothing;

  /* Tables anon may write under a policy: their defaults and checks, which
     run as anon, and their invoker trigger functions, which are followed. */
  create temp table if not exists s38_writable (rel oid primary key) on commit drop;
  truncate s38_writable;
  insert into s38_writable (rel)
  select distinct pol.polrelid
    from pg_policy pol
   where pol.polroles && array[0::oid, v_anon]
     and pol.polcmd in ('a', 'w', 'd', '*')
     and has_table_privilege('anon', pol.polrelid, 'INSERT,UPDATE,DELETE');

  insert into s38_reached (fid, why)
  select distinct on (d.refobjid) d.refobjid, format('default on %s', ad.adrelid::regclass)
    from pg_attrdef ad
    join s38_writable w on w.rel = ad.adrelid
    join pg_depend d on d.classid = 'pg_attrdef'::regclass and d.objid = ad.oid
                    and d.refclassid = 'pg_proc'::regclass
   order by d.refobjid
  on conflict (fid) do nothing;

  insert into s38_reached (fid, why)
  select distinct on (d.refobjid) d.refobjid, format('check %s on %s', con.conname, con.conrelid::regclass)
    from pg_constraint con
    join s38_writable w on w.rel = con.conrelid
    join pg_depend d on d.classid = 'pg_constraint'::regclass and d.objid = con.oid
                    and d.refclassid = 'pg_proc'::regclass
   where con.contype = 'c'
   order by d.refobjid
  on conflict (fid) do nothing;

  /* A trigger needs no EXECUTE, so only an invoker trigger function is
     followed, and it is never a row itself (only definer functions are). */
  insert into s38_reached (fid, why)
  select distinct on (t.tgfoid) t.tgfoid, format('trigger %s on %s', t.tgname, t.tgrelid::regclass)
    from pg_trigger t
    join s38_writable w on w.rel = t.tgrelid
    join pg_proc p on p.oid = t.tgfoid and not p.prosecdef
   where not t.tgisinternal
   order by t.tgfoid
  on conflict (fid) do nothing;

  /* Invoker functions run as anon, so whatever public function they call
     must be executable by anon too. Followed until nothing new turns up, by
     name in the body with its comments taken out (a name inside a string
     literal still counts, which only keeps more).
     Not followed (none is known to matter): domain CHECK constraints, trigger
     WHEN clauses and rules. */
  loop
    v_round := v_round + 1;
    insert into s38_reached (fid, why)
    select distinct on (p2.oid) p2.oid, format('%s, through %s', s.why, p1.oid::regprocedure)
      from s38_reached s
      join pg_proc p1 on p1.oid = s.fid and not p1.prosecdef
                     and p1.pronamespace not in ('pg_catalog'::regnamespace, 'information_schema'::regnamespace)
                     and p1.prolang in (select l.oid from pg_language l where l.lanname in ('sql', 'plpgsql'))
      join pg_proc p2 on p2.pronamespace = 'public'::regnamespace and p2.oid <> p1.oid
     where regexp_replace(regexp_replace(p1.prosrc, '/\*.*?\*/', ' ', 'g'), '--[^' || chr(10) || ']*', ' ', 'g')
             ~* ('\m' || p2.proname || '\s*\(')
     order by p2.oid, s.why
    on conflict (fid) do nothing;
    get diagnostics v_new = row_count;
    exit when v_new = 0 or v_round >= 25;
  end loop;

  with ins as (
    insert into public.anon_callable (fn, why)
    select format('public.%I(%s)', p.proname, oidvectortypes(p.proargtypes)),
           'Found at apply time: ' || s.why || '.'
      from s38_reached s
      join pg_proc p on p.oid = s.fid
     where p.pronamespace = 'public'::regnamespace and p.prosecdef
    on conflict (fn) do nothing
    returning fn
  )
  select array_agg(ins.fn order by ins.fn) into v_added from ins;

  if v_added is not null then
    raise notice 'SPEC 38 PART 1: kept for anon because a policy, view, default, check or trigger needs them (see anon_callable.why): %',
      array_to_string(v_added, ', ');
  end if;
end found $$;

/* ============================================ 3. the guarded functions === */

/* Latest copy: 20261224100000_notifications_are_delivered.sql. Changed: an operator with integrations at full only; it still saves nothing. */
create or replace function public.set_channel_secret(p_channel text, p_secret text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform public.require_capability('integrations', 'full');
  return jsonb_build_object('ok', false,
    'why', 'Secrets are not saved here. Put them in Vault (select vault.create_secret(''<secret>'', ''notify_'
           || coalesce(p_channel, '<channel id>') || '_api'')), then give the last four characters as the hint.');
end $$;

revoke all on function public.set_channel_secret(text, text) from public, anon;
grant execute on function public.set_channel_secret(text, text) to authenticated;

/* Latest copy: 20261224100000_notifications_are_delivered.sql. Changed: the operator check becomes integrations at full (the scheduler keeps its path). */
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

/* Latest copy: 20261113600000_orders_and_accounts_are_scored_for_risk.sql. Changed: the caller check first, and the flag around com_payload. */
create or replace function public.com_send(p_id text, p_now timestamptz default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  c    public.com_order;
  sys  public.com_system;
  gaps text[];
  body jsonb;
  wait int;
begin
  if not public.is_scheduler() then
    perform public.require_capability('integrations', 'full');
  end if;
  select * into c from public.com_order where id = p_id;
  if c.id is null then return jsonb_build_object('ok', false, 'why', 'No such push.'); end if;
  if c.state in ('completed', 'cancelled') then
    return jsonb_build_object('ok', true, 'state', c.state, 'already', true);
  end if;
  if exists (select 1 from public.orders o where o.order_ref = c.order_ref and o.status in ('held', 'cancelled')) then
    return jsonb_build_object('ok', false, 'state', c.state, 'why',
      'The order is held or cancelled by the marketplace, so nothing is sent to the order manager for it.');
  end if;

  select * into sys from public.com_system where id = c.system_id;

  /* A required characteristic that resolved to nothing will resolve to nothing
     on the next attempt too. Retrying it spends the budget and buries the
     reason under four identical timeouts. */
  gaps := public.com_missing(c.order_item_id);
  if array_length(gaps, 1) > 0 then
    update public.com_order set
      state = 'rejected', attempts = attempts + 1, last_attempt_at = p_now,
      next_attempt_at = null,
      failure_code = 'TMF-400',
      failure_reason = format('%s rejected the order: %s could not be supplied. This is not retried — the field will be empty next time too.',
                              sys.name, array_to_string(gaps, '; '))
     where id = p_id;
    insert into public.com_event (id, com_order, kind, state, detail)
    values (format('%s-R%s', p_id, c.attempts + 1), p_id, 'rejected', 'rejected',
            array_to_string(gaps, '; '));
    return jsonb_build_object('ok', false, 'state', 'rejected', 'missing', gaps);
  end if;

  /* The order manager is sent the real name, e-mail and number;
     com_context masks them for a reader without pii.view_pi. */
  perform set_config('aventa.com_send', 'on', true);
  body := public.com_payload(c.order_item_id);
  perform set_config('aventa.com_send', 'off', true);

  /* Transport. This is the failure retries exist for. */
  if sys.status = 'down' then
    wait := sys.backoff_seconds * power(2, least(c.attempts, 6))::int;
    if c.attempts + 1 >= sys.max_attempts then
      update public.com_order set
        state = 'failed', attempts = attempts + 1, last_attempt_at = p_now, next_attempt_at = null,
        payload = body, failure_code = 'TRANSPORT',
        failure_reason = format('%s did not answer on any of %s attempts. The order is not provisioned and needs a human.',
                                sys.name, sys.max_attempts)
       where id = p_id;
      insert into public.com_event (id, com_order, kind, state, detail)
      values (format('%s-F%s', p_id, c.attempts + 1), p_id, 'failed', 'failed',
              format('Given up after %s attempts.', sys.max_attempts));
      return jsonb_build_object('ok', false, 'state', 'failed');
    end if;
    update public.com_order set
      attempts = attempts + 1, last_attempt_at = p_now,
      next_attempt_at = p_now + make_interval(secs => wait),
      payload = body, failure_code = 'TRANSPORT',
      failure_reason = format('%s is not answering. Retrying in %s seconds.', sys.name, wait)
     where id = p_id;
    insert into public.com_event (id, com_order, kind, state, detail)
    values (format('%s-T%s', p_id, c.attempts + 1), p_id, 'retry', 'queued',
            format('No answer. Attempt %s of %s; next in %ss.', c.attempts + 1, sys.max_attempts, wait));
    return jsonb_build_object('ok', false, 'state', 'queued', 'retry_in', wait);
  end if;

  /* Accepted. Note what this is not: the service is not on yet. */
  update public.com_order set
    state = 'acknowledged', attempts = attempts + 1, last_attempt_at = p_now,
    next_attempt_at = null, sent_at = coalesce(sent_at, p_now), acknowledged_at = p_now,
    payload = body,
    com_order_id = 'PO-' || upper(substr(md5(p_id), 1, 10)),
    failure_code = null, failure_reason = null
   where id = p_id;

  insert into public.com_event (id, com_order, kind, state, detail, payload)
  values (format('%s-A%s', p_id, c.attempts + 1), p_id, 'acknowledged', 'acknowledged',
          format('%s accepted the order.', sys.name), body)
  on conflict (id) do nothing;

  return jsonb_build_object('ok', true, 'state', 'acknowledged',
                            'com_order_id', 'PO-' || upper(substr(md5(p_id), 1, 10)));
end $$;

revoke all on function public.com_send(text, timestamptz) from public, anon;
grant execute on function public.com_send(text, timestamptz) to authenticated;

/* Latest copy: 20260807510000_the_worst_row_on_the_screen_had_no_button.sql. Changed: the caller check first. */
create or replace function public.com_poll(p_id text, p_now timestamptz default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  c   public.com_order;
  sys public.com_system;
  n   int;
  found text;
begin
  if not public.is_scheduler() then
    perform public.require_capability('integrations', 'full');
  end if;
  select * into c from public.com_order where id = p_id;
  if c.id is null then return jsonb_build_object('ok', false, 'why', 'No such push.'); end if;

  /* Nothing to ask about. The order manager has never seen this one, so there
     is no reference to query and asking would be asking about nothing. */
  if c.state in ('queued', 'rejected') then
    return jsonb_build_object('ok', false, 'why',
      format('%s has never been accepted by the order manager, so there is nothing to ask it about. %s',
             c.order_ref,
             case c.state when 'rejected' then 'It was refused: ' || coalesce(c.failure_reason, 'no reason given.')
                          else 'Send it first.' end));
  end if;

  select * into sys from public.com_system where id = c.system_id;
  if sys.status = 'down' then
    return jsonb_build_object('ok', false, 'why',
      format('%s is down. %s', sys.name, coalesce(sys.status_note, 'Nothing can be asked of it.')));
  end if;

  /* What the far end says. A degraded platform is behind, not broken: the
     acknowledgement it owed exists, it just never arrived. Asking finds it,
     which is the whole point of the operation. */
  found := case
    when c.state = 'sent' then 'acknowledged'
    when c.state = 'acknowledged' then 'in-progress'
    else c.state
  end;

  select count(*) into n from public.com_event where com_order = p_id;

  if found = c.state then
    insert into public.com_event (id, com_order, kind, state, detail, occurred_at)
    values (format('%s-P%s', p_id, n + 1), p_id, 'state-change', c.state,
            format('Asked %s. Still %s.', sys.name, c.state), p_now);
    return jsonb_build_object('ok', true, 'state', c.state, 'changed', false,
      'why', format('%s still reports it as %s.', sys.name, c.state));
  end if;

  update public.com_order set
    state = found,
    acknowledged_at = case when found = 'acknowledged' or found = 'in-progress'
                           then coalesce(acknowledged_at, p_now) else acknowledged_at end,
    com_order_id = coalesce(com_order_id, 'PO-' || upper(substr(md5(p_id), 1, 10))),
    note = case when c.state = 'sent'
                then format('Acknowledgement recovered by asking, %s after it was sent. The platform had it all along.',
                            case when c.sent_at is null then 'some time'
                                 else (extract(epoch from p_now - c.sent_at) / 60)::int || ' minutes' end)
                else note end
   where id = p_id;

  insert into public.com_event (id, com_order, kind, state, detail, occurred_at)
  values (format('%s-P%s', p_id, n + 1), p_id, 'state-change', found,
          format('Asked %s directly. It reports the order as %s.', sys.name, found), p_now);

  return jsonb_build_object('ok', true, 'state', found, 'changed', true,
    'why', format('%s reports it as %s.', sys.name, found));
end $$;

revoke all on function public.com_poll(text, timestamptz) from public, anon;
grant execute on function public.com_poll(text, timestamptz) to authenticated;

/* Latest copy: 20260807480000_the_marketplace_sold_the_network_and_never_told_it.sql. Changed: the caller check first. */
create or replace function public.push_to_com(p_order_ref text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  o    public.orders;
  it   record;
  sys  public.com_system;
  made int := 0; skipped jsonb := '[]'::jsonb; row_id text; n int;
begin
  if not public.is_scheduler() then
    perform public.require_capability('integrations', 'full');
  end if;
  select * into o from public.orders where order_ref = p_order_ref;
  if o.id is null then
    return jsonb_build_object('ok', false, 'why', format('No order %s.', p_order_ref));
  end if;

  select * into sys from public.com_system
   where market = o.market and environment = 'production';
  if sys.id is null then
    return jsonb_build_object('ok', false, 'why',
      format('No order management system is configured for %s. The order cannot be provisioned and nobody has been told that.', o.market));
  end if;

  for it in
    select i.*, p.fulfilment_route, p.name as pname
      from public.order_items i
      left join public.products p on p.id = i.product_id
     where i.order_id = o.id
     order by i.id
  loop
    if coalesce(it.fulfilment_route, 'seller') <> 'telco-com' then
      skipped := skipped || jsonb_build_object(
        'product_id', it.product_id, 'reason',
        format('%s is fulfilled by the %s, not the network.', coalesce(it.pname, it.product_id),
               coalesce(it.fulfilment_route, 'seller')));
      continue;
    end if;

    select count(*) into n from public.com_order where order_item_id = it.id;
    if n > 0 then
      skipped := skipped || jsonb_build_object(
        'product_id', it.product_id, 'reason', 'Already with the order manager.');
      continue;
    end if;

    row_id := format('COM-%s-%s', replace(p_order_ref, 'ORD-', ''), right(it.id::text, 4));

    insert into public.com_order
      (id, order_ref, order_item_id, system_id, market, product_id, product_name,
       fulfil, quantity, state, correlation_id, next_attempt_at)
    values (row_id, p_order_ref, it.id, sys.id, o.market, it.product_id,
            coalesce(it.pname, it.product_name), it.fulfil, coalesce(it.quantity, 1),
            'queued', row_id || '-' || to_char(now(), 'YYYYMMDDHH24MISS'), now());

    insert into public.com_event (id, com_order, kind, state, detail)
    values (row_id || '-Q', row_id, 'submitted', 'queued',
            format('Queued for %s.', sys.name));

    made := made + 1;
  end loop;

  return jsonb_build_object('ok', true, 'queued', made, 'skipped', skipped);
end $$;

revoke all on function public.push_to_com(text) from public, anon;
grant execute on function public.push_to_com(text) to authenticated;

/* Latest copy: 20260807500000_the_marketplace_could_read_every_order_and_move_none.sql. Changed: the caller check first. */
create or replace function public.com_state(
  p_id text, p_state text, p_detail text default null, p_now timestamptz default now()
) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare c public.com_order; o public.orders; n int; outstanding int;
begin
  if not public.is_scheduler() then
    perform public.require_capability('integrations', 'full');
  end if;
  select * into c from public.com_order where id = p_id;
  if c.id is null then return jsonb_build_object('ok', false, 'why', 'No such push.'); end if;
  if p_state not in ('in-progress', 'completed', 'failed', 'cancelled') then
    return jsonb_build_object('ok', false, 'why',
      format('%s is not a state the order manager reports.', p_state));
  end if;
  if c.state in ('queued', 'rejected') then
    return jsonb_build_object('ok', false, 'why',
      'Nothing has been accepted for this line, so there is no state to report against it.');
  end if;

  update public.com_order set
    state = p_state,
    completed_at = case when p_state = 'completed' then p_now else completed_at end,
    failure_reason = case when p_state = 'failed' then coalesce(p_detail, failure_reason) else null end,
    failure_code = case when p_state = 'failed' then coalesce(failure_code, 'COM-FAIL') else null end
   where id = p_id;

  select count(*) into n from public.com_event where com_order = p_id;
  insert into public.com_event (id, com_order, kind, state, detail, occurred_at)
  values (format('%s-S%s', p_id, n + 1), p_id,
          case p_state when 'completed' then 'completed'
                       when 'failed' then 'failed' else 'state-change' end,
          p_state, p_detail, p_now);

  /* The buyer's own ladder. Only when every line on the order is done — a
     two-line order half provisioned is not a delivered order, and moving it
     would tell somebody their second SIM works. */
  select * into o from public.orders where order_ref = c.order_ref;
  if o.id is not null and p_state = 'completed' then
    select count(*) into outstanding from public.com_order
     where order_ref = c.order_ref and state not in ('completed', 'cancelled');
    if outstanding = 0 and o.stage < array_length(o.stages, 1) - 1 then
      update public.orders set
        stage = array_length(stages, 1) - 1,
        status = case when vertical in ('iot', 'security') then 'active' else 'delivered' end
       where id = o.id;
    end if;
  end if;

  return jsonb_build_object('ok', true, 'state', p_state,
                            'order_moved', p_state = 'completed' and coalesce(outstanding, 1) = 0);
end $$;

revoke all on function public.com_state(text, text, text, timestamptz) from public, anon;
grant execute on function public.com_state(text, text, text, timestamptz) to authenticated;

/* Latest copy: 20260807480000_the_marketplace_sold_the_network_and_never_told_it.sql. Changed: the caller check first; the name, e-mail and MSISDN masked unless the reader may see personal information. */
create or replace function public.com_context(p_item uuid)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare
  it  public.order_items;
  o   public.orders;
  p   public.products;
  cp  public.consumer_profile;
  ln  int;
  v_pi boolean;
begin
  if not public.is_scheduler() then
    perform public.require_capability('integrations', 'read');
  end if;
  /* Spec 25: the customer's name, e-mail and number are personal information
     (class pi), unmasked only for a reader holding pii.view_pi, for the
     scheduler, and for com_send building what the order manager is sent. */
  v_pi := public.is_scheduler()
          or public.operator_can('pii.view_pi')
          or coalesce(current_setting('aventa.com_send', true), '') = 'on';
  select * into it from public.order_items where id = p_item;
  if it.id is null then return null; end if;
  select * into o from public.orders where id = it.order_id;
  select * into p from public.products where id = it.product_id;
  select * into cp from public.consumer_profile where user_id = o.user_id;

  select count(*) into ln from public.order_items x
   where x.order_id = it.order_id and x.id <= it.id;

  return jsonb_strip_nulls(jsonb_build_object(
    'line_ref',      o.order_ref || '-' || ln,
    'line_no',       ln::text,
    'order_ref',     o.order_ref,
    /* An enterprise order is B2B whoever placed it. The distinction selects a
       fulfilment path inside COM, so it follows the account and not the
       storefront the buyer happened to use. */
    'category',      case when o.account_id is not null then 'B2B' else 'B2C' end,
    'market',        o.market,
    'currency',      o.currency,
    'requested_start', coalesce(o.created_at, now()),
    'customer_ref',  coalesce(o.account_id, cp.customer_id),
    'customer_name', case when v_pi then coalesce(o.buyer_name, cp.name)
                          else public.pii_mask('name', 'initials', coalesce(o.buyer_name, cp.name)) end,
    'customer_email', case when v_pi then coalesce(o.buyer_email, cp.email)
                           else public.pii_mask('email', 'partial_email', coalesce(o.buyer_email, cp.email)) end,
    'quantity',      it.quantity,
    'price',         it.price,
    'product_id',    it.product_id,
    'product_name',  coalesce(p.name, it.product_name),
    /* The rate-card item, which is what COM sells. A marketplace SKU means
       nothing to it. */
    'offering_id',   coalesce(
                       (select c.telco_id from public.product_telco_components c
                         where c.product_id = it.product_id order by c.telco_id limit 1),
                       it.product_id),
    'offering_name', coalesce(
                       (select t.name from public.product_telco_components c
                          join public.telco_catalogue t on t.id = c.telco_id
                         where c.product_id = it.product_id order by c.telco_id limit 1),
                       coalesce(p.name, it.product_name)),
    'msisdn',        case when v_pi then cp.msisdn
                          else public.pii_mask('phone', 'partial_phone', cp.msisdn) end,
    /* Not ours to supply. COM allocates the ICCID from its own pool and returns
       it; the EID belongs to a device the marketplace has never seen. Both are
       here as keys so the mapping can name them, and both resolve to nothing
       until something upstream knows better. */
    'iccid',         null,
    'eid',           null,
    'profile_type',  case when o.account_id is not null or p.category_id in ('iot', 'partner')
                          then 'M2M' else 'Consumer' end,
    /* Retail traffic and machine traffic are rated and routed differently and
       must not share an access point. */
    'apn',           case when p.category_id = 'iot' or p.category_id = 'partner'
                          then 'iot.aventa' else 'internet.aventa' end
  ));
end $$;

revoke all on function public.com_context(uuid) from public, anon;
grant execute on function public.com_context(uuid) to authenticated;

/* Latest copy: 20260807480000_the_marketplace_sold_the_network_and_never_told_it.sql. Changed: the caller check first (the personal data arrives masked from com_context). */
create or replace function public.com_payload(p_item uuid)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare
  ctx  jsonb;
  it   public.order_items;
  m    record;
  raw  text;
  val  jsonb;
  doc  jsonb := '{}'::jsonb;
begin
  if not public.is_scheduler() then
    perform public.require_capability('integrations', 'read');
  end if;
  select * into it from public.order_items where id = p_item;
  ctx := public.com_context(p_item);
  if ctx is null then return null; end if;

  for m in
    select * from public.com_mapping
     where applies_to in ('all', it.fulfil)
     order by sort_order
  loop
    if m.source like 'const:%' then
      raw := substring(m.source from 7);
    else
      raw := ctx ->> substring(m.source from 5);
    end if;

    if raw is null or raw = '' then continue; end if;

    val := case m.transform
             when 'number'   then to_jsonb(raw::numeric)
             when 'upper'    then to_jsonb(upper(raw))
             when 'iso-8601' then to_jsonb(to_char(raw::timestamptz at time zone 'UTC',
                                                    'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
             when 'e164'     then to_jsonb(case when raw like '+%' then raw else '+' || regexp_replace(raw, '[^0-9]', '', 'g') end)
             else to_jsonb(raw)
           end;

    doc := public.jsonb_put(doc, m.target, val);
  end loop;

  return doc;
end $$;

revoke all on function public.com_payload(uuid) from public, anon;
grant execute on function public.com_payload(uuid) to authenticated;

/* Latest copy: 20260807290000_a_marketplace_is_not_the_only_channel_the_telco_sells_through.sql. Changed: the caller check first. */
create or replace function public.assign_number(
  p_kind text, p_market text, p_purpose text,
  p_user uuid default null, p_account text default null, p_serial text default null,
  p_holder text default null, p_order text default null, p_plan text default null
) returns jsonb language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare
  rng public.number_range;
  val text;
  id  text;
  dob date;
  yrs integer;
  who text;
  rule public.channel_rule;
begin
  /* The operator allocates anything. Anybody else only a retail number for
     themselves, stamped with no account or their own. */
  if not public.has_capability('inventory', 'full') then
    if p_user is null or p_user is distinct from auth.uid()
       or p_purpose is distinct from 'retail'
       or (p_account is not null and p_account is distinct from public.current_account_id()) then
      perform public.require_capability('inventory', 'full');
    end if;
  end if;
  /* Before anything else: is allocating this kind of number something this
     channel does at all? Read from `channel_rule` rather than written here, so
     the operator screen showing the policy and the function enforcing it cannot
     say different things. */
  if p_purpose = 'retail' then
    select * into rule from public.channel_rule where what = 'retail-line-onboarding';
    if rule.decision = 'not sold here' then
      return jsonb_build_object('ok', false, 'rule', rule.id,
        'why', format('%s is not done in the marketplace. %s Customers are onboarded through %s.',
                      rule.label, rule.reason, rule.sold_through));
    end if;
  end if;

  if p_user is not null and p_purpose = 'retail' then
    /* On the network at all? A marketplace account is not a subscription, and
       a number in the BSS against somebody it has never KYC'd is a regulatory
       problem in every market this sells in. */
    if not exists (select 1 from public.identity_links il where il.user_id = p_user) then
      select cp.name into who from public.consumer_profile cp where cp.user_id = p_user;
      return jsonb_build_object('ok', false,
        'why', format('%s is a marketplace customer and is not on the network — there is no telco identity linked to the account. A number and a SIM come with a network subscription, and that starts with an identity check the marketplace does not do.',
                      coalesce(who, 'That customer')));
    end if;

    select cp.dob into dob from public.consumer_profile cp where cp.user_id = p_user;
    yrs := public.age_years(dob);
    if yrs is not null and yrs < 18 then
      return jsonb_build_object('ok', false,
        'why', format('That customer is %s. A mobile number cannot be issued to somebody under 18 in their own name — it goes to a parent or guardian, on their account.', yrs));
    end if;
  end if;

  select * into rng from public.number_range
   where kind = p_kind and market = p_market and purpose = p_purpose
     and status in ('active', 'expiring')
     and (expires_on is null or expires_on > current_date)
   order by (status = 'active') desc, sort_order
   limit 1;

  if rng.id is null then
    return jsonb_build_object('ok', false,
      'why', format('No usable %s block reserved for %s in %s. Reserve one from the owning system first.',
                    p_kind, p_purpose, p_market));
  end if;

  val := public.next_in_range(rng.id);
  if val is null then
    return jsonb_build_object('ok', false,
      'why', format('%s is exhausted — all %s reserved numbers are allocated.', rng.id, rng.reserved));
  end if;

  id := upper(p_kind) || '-' || val;
  insert into public.number_resource
    (id, kind, value, range_id, market, purpose, state,
     user_id, account_id, stock_serial, holder_name, order_ref, plan,
     bss_ref, assigned_on, activated_on)
  values (id, p_kind, val, rng.id, p_market, p_purpose, 'assigned',
     p_user, p_account, p_serial, p_holder, p_order, p_plan,
     'TMF652-' || upper(substr(md5(id || now()::text), 1, 10)),
     current_date, current_date);

  return jsonb_build_object('ok', true, 'id', id, 'value', val, 'range', rng.id,
    'expires_on', rng.expires_on);
end $$;

revoke all on function public.assign_number(text, text, text, uuid, text, text, text, text, text) from public, anon;
grant execute on function public.assign_number(text, text, text, uuid, text, text, text, text, text) to authenticated;

/* Latest copy: 20260807170000_a_marketplace_that_sold_connectivity_and_held_no_numbers.sql. Changed: the caller check, right after the row is read. */
create or replace function public.release_number(p_id text, p_why text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions as $$
declare
  n public.number_resource;
begin
  select * into n from public.number_resource where id = p_id;
  /* Checked before anything is said about the number, so a refused caller
     learns nothing about whether it exists. */
  if not ((n.user_id is not null and n.user_id = auth.uid())
          or (n.account_id is not null and n.account_id = public.current_account_id())
          or (n.user_id is not null and exists (select 1 from public.enterprise_users eu
                                                 where eu.user_id = n.user_id
                                                   and eu.account_id = public.current_account_id()))) then
    perform public.require_capability('inventory', 'full');
  end if;
  if n.id is null then return jsonb_build_object('ok', false, 'why', 'No such number'); end if;
  if n.state = 'released' then
    return jsonb_build_object('ok', false, 'why', 'That number has already been released');
  end if;

  update public.number_resource
     set state = 'quarantine', released_on = current_date,
         reusable_from = current_date + 90, note = p_why,
         user_id = null, account_id = null, stock_serial = null, holder_name = null
   where id = p_id;

  return jsonb_build_object('ok', true,
    'note', format('Released and quarantined until %s. Reissuing it before then would send the last holder''s calls to somebody else.',
                   (current_date + 90)::text));
end $$;

revoke all on function public.release_number(text, text) from public, anon;
grant execute on function public.release_number(text, text) to authenticated;

/* Latest copy: 20260807150000_give_every_one_of_them_a_serial_and_an_order_to_have_left_on.sql. Changed: the caller check first. */
create or replace function public.receive_units(
  p_product text, p_warehouse text, p_qty integer,
  p_grn text default null, p_batch text default null, p_on date default null
) returns jsonb
language plpgsql security definer
set search_path = public, extensions as $$
declare
  seq bigint;
  made int := 0;
  supplier text;
begin
  /* The operator, or the seller whose product it is. */
  if not exists (select 1 from public.products pr
                  where pr.id = p_product and pr.partner_id is not null
                    and pr.partner_id = public.current_partner_id()) then
    perform public.require_capability('inventory', 'full');
  end if;
  if p_qty is null or p_qty < 1 then
    return jsonb_build_object('ok', false, 'why', 'Receiving nothing is not a receipt');
  end if;
  if not exists (select 1 from public.products where id = p_product and serialised) then
    return jsonb_build_object('ok', false,
      'why', 'That product is not serialised, so there is nothing to give a serial to');
  end if;

  select pt.id into supplier
    from public.products p join public.partners pt on pt.name = p.seller
   where p.id = p_product;

  /* The sequence is the last seven characters, always. */
  select coalesce(max(right(serial, 7)::bigint), 0) into seq
    from public.stock_unit where product_id = p_product;

  insert into public.stock_unit
    (serial, product_id, warehouse_id, state, received_on, grn_ref, supplier_id, batch_ref)
  select public.mint_serial(p_product, seq + g), p_product, p_warehouse, 'in_stock',
         coalesce(p_on, current_date), p_grn, supplier, p_batch
    from generate_series(1, p_qty) g
  on conflict (serial) do nothing;

  get diagnostics made = row_count;
  return jsonb_build_object('ok', true, 'received', made,
    'from', public.mint_serial(p_product, seq + 1),
    'to', public.mint_serial(p_product, seq + p_qty));
end $$;

revoke all on function public.receive_units(text, text, integer, text, text, date) from public, anon;
grant execute on function public.receive_units(text, text, integer, text, text, date) to authenticated;

/* Latest copy: 20260807140000_four_thousand_units_on_hand_and_not_one_of_them_identifiable.sql. Changed: the caller check first. */
create or replace function public.despatch_units(p_order_item uuid, p_qty integer default null)
returns jsonb
language plpgsql security definer
set search_path = public, extensions as $$
declare
  oi record;
  want integer;
  picked text[];
begin
  /* The operator, or the seller whose product the line is. */
  if not exists (select 1 from public.order_items i
                   join public.products pr on pr.id = i.product_id
                  where i.id = p_order_item and pr.partner_id is not null
                    and pr.partner_id = public.current_partner_id()) then
    perform public.require_capability('inventory', 'full');
  end if;
  select oi.*, o.order_ref, o.buyer_name, o.id as oid
    into oi
    from public.order_items oi join public.orders o on o.id = oi.order_id
   where oi.id = p_order_item;
  if oi.id is null then
    return jsonb_build_object('ok', false, 'why', 'No such order line');
  end if;

  want := coalesce(p_qty, oi.quantity);

  with pick as (
    select serial from public.stock_unit
     where product_id = oi.product_id
       and state in ('in_stock','reserved')
       and (state = 'in_stock' or order_item_id = p_order_item)
     order by received_on, serial
     limit want
     for update skip locked
  )
  update public.stock_unit u
     set state = 'despatched', order_id = oi.oid, order_item_id = p_order_item,
         order_ref = oi.order_ref, customer = oi.buyer_name,
         despatched_on = current_date, hold_reason = null
    from pick where u.serial = pick.serial
  returning u.serial into picked;

  select array_agg(serial order by serial) into picked
    from public.stock_unit
   where order_item_id = p_order_item and state = 'despatched'
     and despatched_on = current_date;

  if coalesce(array_length(picked, 1), 0) < want then
    /* Reported rather than silently short-picked. A despatch that quietly
       sends four of six is discovered by the customer. */
    return jsonb_build_object('ok', false,
      'why', format('Only %s units were available and %s were wanted',
                    coalesce(array_length(picked, 1), 0), want),
      'serials', to_jsonb(coalesce(picked, '{}')));
  end if;
  return jsonb_build_object('ok', true, 'serials', to_jsonb(picked));
end $$;

revoke all on function public.despatch_units(uuid, integer) from public, anon;
grant execute on function public.despatch_units(uuid, integer) to authenticated;

/* Latest copy: 20260805030000_a_seller_runs_the_life_of_their_own_listing.sql. Changed: the caller check first; a seller publishes only their own. */
create or replace function publish_due_listings() returns integer
language plpgsql security definer set search_path = public as $$
declare
  moved integer;
  v_partner text;
begin
  /* The scheduler and an operator with listings at full publish everything
     that is due. A seller publishes only their own: their listing screen
     calls this when it loads. Nobody else may. */
  if not (public.is_scheduler() or public.has_capability('listings', 'full')) then
    v_partner := public.current_partner_id();
    if v_partner is null or coalesce(public.current_persona(), '') <> 'partner' then
      perform public.require_capability('listings', 'full');
    end if;
  end if;
  update products
     set status = 'live'
   where status = 'scheduled'
     and go_live_on is not null
     and go_live_on <= current_date
     and (v_partner is null or partner_id = v_partner);
  get diagnostics moved = row_count;
  return moved;
end $$;

revoke all on function public.publish_due_listings() from public, anon;
grant execute on function public.publish_due_listings() to authenticated;

/* Latest copy: 20261220200000_device_financing.sql. Changed: who expires what (the first statements, and one condition in each of the two queries). */
create or replace function expire_stale_payments() returns integer
language plpgsql security definer set search_path = public as $$
<<esp>>
declare
  gone_refs text[];
  moved     integer;
  v_fa      record;
  v_x       text;
  v_all     boolean;
  v_uid     uuid;
  v_acct    text;
begin
  /* The scheduler and an operator with billing at full expire everybody's.
     Anyone else signed in expires only their own: their attempts, or those
     on their wallet or their account's. */
  v_all  := public.is_scheduler() or public.has_capability('billing', 'full');
  v_uid  := auth.uid();
  v_acct := public.current_account_id();

  for v_fa in
    select fa.id from public.financing_applications fa
     where fa.state in ('submitted', 'pending', 'referred', 'approved') and fa.hold_until <= now()
       and (v_all or exists (select 1 from public.payment_attempts pa
                              where pa.id = fa.attempt_id
                                and (pa.user_id = v_uid or pa.wallet_id in (select w.id from public.wallets w
                                    where w.user_id = v_uid or (v_acct is not null and w.account_id = v_acct)))))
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
       and (v_all or payment_attempts.user_id = v_uid
            or payment_attempts.wallet_id in (select w.id from public.wallets w
                                    where w.user_id = v_uid or (v_acct is not null and w.account_id = v_acct)))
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

revoke all on function public.expire_stale_payments() from public, anon;
grant execute on function public.expire_stale_payments() to authenticated;

/* ================================================= 4. before the sweep === */

/* What anon reads, as anon: one row from every relation it may select, each
   in its own block. Returns each refusal, kind 'function' when a function
   inside a policy or view was refused. Run before the sweep, to know what
   already failed, and by the self-check, to find what the sweep broke. */
create or replace function pg_temp.s38_anon_denials()
returns table (rel text, kind text, msg text)
language plpgsql as $$
<<probe>>
declare
  v_rels text[];
  v_rel  text;
begin
  select array_agg(c.oid::regclass::text order by c.oid::regclass::text) into v_rels
    from pg_class c
   where c.relkind in ('r', 'v', 'm', 'p', 'f')
     and (c.relnamespace = 'public'::regnamespace or c.oid = to_regclass('storage.objects'))
     and has_table_privilege('anon', c.oid, 'SELECT');
  perform set_config('request.jwt.claims', '{"role":"anon"}', true);
  set local role anon;
  foreach v_rel in array coalesce(v_rels, '{}'::text[]) loop
    begin
      execute format('select 1 from %s limit 1', v_rel);
    exception
      when insufficient_privilege then
        rel  := v_rel;
        kind := case when sqlerrm like 'permission denied for function%' then 'function' else 'other' end;
        msg  := sqlerrm;
        return next;
      when others then
        rel  := v_rel;
        kind := 'other';
        msg  := sqlerrm;
        return next;
    end;
  end loop;
  reset role;
  perform set_config('request.jwt.claims', null, true);
  return;
end probe $$;

/* Snapshots before the sweep: who could execute each definer function, and
   what anon already could not read. The self-check compares against them,
   so it raises only on what this part changed. */
do $$
<<snap>>
declare
  v_svc boolean := to_regrole('service_role') is not null;
  v_txt text;
begin
  create temp table if not exists s38_exec_before (
    fid         oid primary key,
    for_anon    boolean,
    for_auth    boolean,
    for_service boolean
  ) on commit drop;
  truncate s38_exec_before;
  insert into s38_exec_before (fid, for_anon, for_auth, for_service)
  select p.oid,
         has_function_privilege('anon', p.oid, 'execute'),
         has_function_privilege('authenticated', p.oid, 'execute'),
         case when v_svc then has_function_privilege('service_role', p.oid, 'execute') end
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.prosecdef;

  create temp table if not exists s38_denied_before (rel text, kind text, msg text) on commit drop;
  truncate s38_denied_before;
  insert into s38_denied_before (rel, kind, msg)
  select d.rel, d.kind, d.msg from pg_temp.s38_anon_denials() d;

  select string_agg(b.rel || ' (' || b.msg || ')', '; ' order by b.rel) into v_txt from s38_denied_before b;
  if v_txt is not null then
    raise notice 'SPEC 38 PART 1: before the sweep anon already could not read (not this part): %', v_txt;
  end if;
end snap $$;

/* ========================================================== 5. the sweep === */

/* Every definer function in public that is not on the allow-list stops being
   executable through PUBLIC or by anon. A role that could run it before is
   granted it explicitly first: revoking PUBLIC must take nothing from
   authenticated, the service role (the Edge Functions) or the Auth and
   Storage admins. Trigger functions are swept too: a trigger fires without
   an EXECUTE check, so it changes nothing for them. pg_cron and run_nightly
   run as postgres, the owner, and definer functions call each other as the
   owner, so neither notices. Extension members and functions owned by a role
   this session cannot act for are left, and named. */
do $$
<<sweep>>
declare
  r        record;
  v_role   text;
  v_roles  text[] := '{}';
  v_n      integer := 0;
  v_left   text[];
begin
  foreach v_role in array array['authenticated', 'service_role', 'supabase_auth_admin', 'supabase_storage_admin'] loop
    if to_regrole(v_role) is not null then
      v_roles := v_roles || v_role;
    end if;
  end loop;

  for r in
    select p.oid, p.oid::regprocedure as sig
      from pg_proc p
     where p.pronamespace = 'public'::regnamespace
       and p.prosecdef
       and pg_has_role(p.proowner, 'USAGE')
       and not exists (select 1 from pg_depend d
                        where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
       and not exists (select 1 from public.anon_callable a where to_regprocedure(a.fn) = p.oid)
     order by p.oid::regprocedure::text
  loop
    foreach v_role in array v_roles loop
      if has_function_privilege(v_role, r.oid, 'execute') then
        execute format('grant execute on routine %s to %I', r.sig, v_role);
      end if;
    end loop;
    execute format('revoke execute on routine %s from public, anon', r.sig);
    v_n := v_n + 1;
  end loop;

  select array_agg(p.oid::regprocedure::text order by p.oid::regprocedure::text) into v_left
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.prosecdef
     and (not pg_has_role(p.proowner, 'USAGE')
          or exists (select 1 from pg_depend d
                      where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e'));
  if v_left is not null then
    raise notice 'SPEC 38 PART 1: not swept (an extension''s, or owned by a role this session cannot act for): %',
      array_to_string(v_left, ', ');
  end if;
  raise notice 'SPEC 38 PART 1: % definer functions swept; % on the allow-list.',
    v_n, (select count(*) from public.anon_callable);
end sweep $$;

/* ================================================ 6. internal only === */

/* No client calls these: src/ and the integration tests were grepped for
   .rpc('<name>'. Their definer callers (dispute_from_*, the settlement run's
   apply_settlement_adjustments) run as the owner. The service role keeps
   them (the register integration test sweeps with the service key). */
do $$
<<internal>>
declare
  r        record;
  v_names  text[] := array['claim_number', 'hold_number', 'open_dispute', 'raise_partner_charges',
                           'roll_renewals', 'sweep_test_shoppers'];
  v_absent text[];
begin
  for r in
    select p.oid::regprocedure as sig
      from pg_proc p
     where p.pronamespace = 'public'::regnamespace and p.proname = any (v_names)
     order by 1
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
    if to_regrole('service_role') is not null then
      execute format('grant execute on function %s to service_role', r.sig);
    end if;
  end loop;
  select array_agg(n order by n) into v_absent
    from unnest(v_names) n
   where not exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = n);
  if v_absent is not null then
    raise notice 'SPEC 38 PART 1: no function named % on this database, so nothing to revoke.', array_to_string(v_absent, ', ');
  end if;
end internal $$;

/* ============================================ 7. default privileges === */

/* From here on a function postgres creates is executable only by the roles
   its own migration grants. The schema form removes Supabase's own grants to
   anon and authenticated; the global form removes PostgreSQL's built-in
   PUBLIC grant, which a schema-level entry cannot revoke. The service role
   keeps its default grant. */
alter default privileges for role postgres in schema public
  revoke execute on functions from public, anon, authenticated;
alter default privileges for role postgres
  revoke execute on functions from public;

/* ======================================================= 8. self-check === */

do $$
<<chk>>
declare
  v_never   text[] := array['set_channel_secret', 'test_channel', 'com_send', 'com_poll', 'push_to_com', 'com_state',
                            'com_context', 'com_payload', 'assign_number', 'release_number', 'claim_number', 'hold_number',
                            'receive_units', 'despatch_units', 'open_dispute', 'raise_partner_charges', 'roll_renewals',
                            'publish_due_listings', 'expire_stale_payments', 'sweep_test_shoppers',
                            'has_capability', 'require_capability',
                            'contract_in_force', 'account_exposure', 'account_credit_limit', 'account_exposure_unconverted',
                            'order_is_held', 'order_fraud_cancelled'];
  v_copies  text[] := array['public.set_channel_secret(text,text)', 'public.test_channel(text,text)',
                            'public.com_send(text,timestamptz)', 'public.com_poll(text,timestamptz)',
                            'public.push_to_com(text)', 'public.com_state(text,text,text,timestamptz)',
                            'public.com_context(uuid)', 'public.com_payload(uuid)',
                            'public.assign_number(text,text,text,uuid,text,text,text,text,text)',
                            'public.release_number(text,text)',
                            'public.receive_units(text,text,integer,text,text,date)',
                            'public.despatch_units(uuid,integer)', 'public.publish_due_listings()',
                            'public.expire_stale_payments()',
                            'public.has_capability(text,text)', 'public.require_capability(text,text)'];
  v_internal text[] := array['claim_number', 'hold_number', 'open_dispute', 'raise_partner_charges',
                             'roll_renewals', 'sweep_test_shoppers'];
  v_calls   text[] := array[
    'select public.set_channel_secret(''ZZ999'', ''zz'')',
    'select public.test_channel(''ZZ999'')',
    'select public.com_send(''ZZ999'')',
    'select public.com_poll(''ZZ999'')',
    'select public.push_to_com(''ORD-ZZ999'')',
    'select public.com_state(''ZZ999'', ''completed'')',
    'select public.com_context(''00000000-0000-0000-0000-000000000000''::uuid)',
    'select public.com_payload(''00000000-0000-0000-0000-000000000000''::uuid)',
    'select public.assign_number(''msisdn'', ''IN'', ''retail'')',
    'select public.release_number(''ZZ999'', ''Spec 38 self-check'')',
    'select public.claim_number(''msisdn'', ''IN'', ''retail'', ''9000000999'')',
    'select public.hold_number(''msisdn'', ''IN'', ''retail'', ''ZZ999'', ''Spec 38 self-check'')',
    'select public.receive_units(''ZZ999'', ''ZZ999'', 1)',
    'select public.despatch_units(''00000000-0000-0000-0000-000000000000''::uuid)',
    'select public.open_dispute(''billing'', ''ZZ999'', ''ZZ999'', ''zz'', ''zz'', 1, ''INR'')',
    'select public.raise_partner_charges(''ZZ999'', current_date, current_date)',
    'select public.roll_renewals()',
    'select public.publish_due_listings()',
    'select public.sweep_test_shoppers()',
    'select public.require_capability(''integrations'', ''read'')'];
  /* Asked of a live shopper and a live business user: the wrong persona. */
  v_persona_calls text[] := array[
    'select public.set_channel_secret(''ZZ999'', ''zz'')',
    'select public.com_send(''ZZ999'')',
    'select public.com_context(''00000000-0000-0000-0000-000000000000''::uuid)',
    'select public.receive_units(''ZZ999'', ''ZZ999'', 1)',
    'select public.publish_due_listings()',
    'select public.release_number(''ZZ999'', ''Spec 38 self-check'')'];
  v_call    text;
  v_who     uuid;
  v_acct    text;
  v_other_acct text;
  v_partner text;
  v_prod    text;
  v_open    text[];
  v_bad     text[] := '{}';
  v_broken  text[];
  v_other   text[];
  v_txt     text;
  v_uid     uuid := gen_random_uuid();
  v_op      uuid;
  v_res     jsonb;
  v_ok      boolean;
  v_n       integer;
  v_before  integer;
  v_after   integer;
  v_skipped integer := 0;
begin
  /* ---- 1. nothing outside the allow-list is executable by anon ---- */
  select array_agg(p.oid::regprocedure::text order by p.oid::regprocedure::text) into v_open
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.prosecdef
     and has_function_privilege('anon', p.oid, 'execute')
     and pg_has_role(p.proowner, 'USAGE')
     and not exists (select 1 from pg_depend d
                      where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
     and not exists (select 1 from public.anon_callable a where to_regprocedure(a.fn) = p.oid);
  if v_open is not null then
    raise exception 'SPEC 38 PART 1 SELF-CHECK: anon can still execute definer functions that are not on the allow-list: %',
      array_to_string(v_open, ', ');
  end if;

  /* ---- 2. the allow-list holds none of the functions this part closes, and
          the account helpers SEC-03 named are closed to anon ---- */
  select string_agg(a.fn, ', ' order by a.fn) into v_txt
    from public.anon_callable a
    join pg_proc p on p.oid = to_regprocedure(a.fn)
   where p.proname = any (v_never);
  if v_txt is not null then
    raise exception 'SPEC 38 PART 1 SELF-CHECK: the allow-list keeps a function this part closes: %', v_txt;
  end if;
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = any (v_never)
     and has_function_privilege('anon', p.oid, 'execute');
  if v_txt is not null then
    raise exception 'SPEC 38 PART 1 SELF-CHECK: anon can still execute %', v_txt;
  end if;
  if has_table_privilege('anon', 'public.order_part', 'SELECT,INSERT,UPDATE,DELETE')
     or has_table_privilege('anon', 'public.account_credit_position', 'SELECT,INSERT,UPDATE,DELETE') then
    raise exception 'SPEC 38 PART 1 SELF-CHECK: anon still holds a privilege on order_part or account_credit_position';
  end if;

  /* Rows that name nothing, or that anon could not run before this part
     (live data: a policy or view that already failed for anon). */
  select string_agg(a.fn, ', ' order by a.fn) into v_txt
    from public.anon_callable a where to_regprocedure(a.fn) is null;
  if v_txt is not null then
    raise notice 'SPEC 38 PART 1 SELF-CHECK: allow-list rows that name no function on this database: %', v_txt;
  end if;
  select string_agg(a.fn, ', ' order by a.fn) into v_txt
    from public.anon_callable a
   where to_regprocedure(a.fn) is not null
     and not has_function_privilege('anon', to_regprocedure(a.fn), 'execute');
  if v_txt is not null then
    raise notice 'SPEC 38 PART 1 SELF-CHECK: on the allow-list but anon could not execute them before this part either: %', v_txt;
  end if;

  /* ---- 3. the grants this part sets, and nobody else lost a grant ---- */
  select string_agg(s, ', ' order by s) into v_txt
    from unnest(v_copies) s
   where to_regprocedure(s) is null
      or not has_function_privilege('authenticated', to_regprocedure(s), 'execute')
      or has_function_privilege('anon', to_regprocedure(s), 'execute');
  if v_txt is not null then
    raise exception 'SPEC 38 PART 1 SELF-CHECK: a guarded function is missing, not executable by authenticated, or executable by anon: %', v_txt;
  end if;
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = any (v_internal)
     and (has_function_privilege('authenticated', p.oid, 'execute')
          or has_function_privilege('anon', p.oid, 'execute'));
  if v_txt is not null then
    raise exception 'SPEC 38 PART 1 SELF-CHECK: an internal-only function is still executable by a client: %', v_txt;
  end if;
  /* What authenticated and the service role could run before the sweep, they
     still can (the internal-only functions aside), specs 34, 35 and 37's
     functions among them. */
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_txt
    from s38_exec_before b
    join pg_proc p on p.oid = b.fid
   where not (p.proname = any (v_internal))
     and ((b.for_auth and not has_function_privilege('authenticated', p.oid, 'execute'))
          or (b.for_service and not has_function_privilege('service_role', p.oid, 'execute')));
  if v_txt is not null then
    raise exception 'SPEC 38 PART 1 SELF-CHECK: the sweep took a grant from authenticated or the service role: %', v_txt;
  end if;
  if has_table_privilege('anon', 'public.anon_callable', 'SELECT,INSERT,UPDATE,DELETE')
     or has_table_privilege('authenticated', 'public.anon_callable', 'SELECT,INSERT,UPDATE,DELETE') then
    raise exception 'SPEC 38 PART 1 SELF-CHECK: a client role holds a privilege on anon_callable';
  end if;

  begin
    /* ---- 4. a function created from now on is executable by nobody it was not granted to ---- */
    create function public.zz999_spec38_default_acl_probe() returns integer
      language sql security definer set search_path = public as 'select 1';
    if has_function_privilege('anon', 'public.zz999_spec38_default_acl_probe()', 'execute')
       or has_function_privilege('authenticated', 'public.zz999_spec38_default_acl_probe()', 'execute') then
      raise exception 'SPEC 38 PART 1 SELF-CHECK: a new function is still executable by anon or authenticated by default';
    end if;
    drop function public.zz999_spec38_default_acl_probe();

    /* ---- 5. the signed-out app still reads what it read: every relation anon
            may select, selected as anon, one row; a function refusal that was not
            there before the sweep (same relation, same message) is this
            part's fault ---- */
    select coalesce(array_agg(d.rel || ' (' || d.msg || ')' order by d.rel)
                      filter (where d.kind = 'function'
                                and not exists (select 1 from s38_denied_before b
                                                 where b.rel = d.rel and b.msg = d.msg)), '{}'),
           coalesce(array_agg(d.rel || ' (' || d.msg || ')' order by d.rel)
                      filter (where d.kind <> 'function'
                                 or exists (select 1 from s38_denied_before b
                                             where b.rel = d.rel and b.msg = d.msg)), '{}')
      into v_broken, v_other
      from pg_temp.s38_anon_denials() d;
    if array_length(v_broken, 1) > 0 then
      raise exception 'SPEC 38 PART 1 SELF-CHECK: the sweep broke what anon reads (add the function to anon_callable): %',
        array_to_string(v_broken, '; ');
    end if;
    if array_length(v_other, 1) > 0 then
      raise notice 'SPEC 38 PART 1 SELF-CHECK: anon already could not read these before this part (live data): %',
        array_to_string(v_other, '; ');
    end if;
    raise notice 'SPEC 38 PART 1 SELF-CHECK: anon reads % relations; the sweep refused none of them a function.',
      (select count(*) from pg_class c
        where c.relkind in ('r', 'v', 'm', 'p', 'f')
          and (c.relnamespace = 'public'::regnamespace or c.oid = to_regclass('storage.objects'))
          and has_table_privilege('anon', c.oid, 'SELECT'));

    /* ---- 6. the guards fire for a signed-in user with no persona ---- */
    v_calls := v_calls || array[
      /* a number on a range that is not retail */
      format('select public.assign_number(''msisdn'', ''IN'', ''iot'', %L::uuid)', v_uid),
      /* a retail number stamped with somebody else's account */
      format('select public.assign_number(''msisdn'', ''IN'', ''retail'', %L::uuid, ''ENT-ZZ999'')', v_uid),
      /* a retail number for somebody else */
      format('select public.assign_number(''msisdn'', ''IN'', ''retail'', %L::uuid)', gen_random_uuid())];
    perform set_config('request.jwt.claims',
      json_build_object('sub', v_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    set local role authenticated;
    foreach v_call in array v_calls loop
      begin
        execute v_call;
        v_bad := v_bad || (v_call || ': it ran');
      exception
        when sqlstate '42501' then
          null;
        when others then
          v_bad := v_bad || (v_call || ': ' || sqlerrm);
      end;
    end loop;

    /* A shopper may ask for a retail number for themselves: the guard lets it
       through (the fresh user has no telco identity, so nothing is issued). */
    begin
      v_res := public.assign_number('msisdn', 'IN', 'retail', v_uid);
    exception
      when sqlstate '42501' then
        v_bad := v_bad || ('assign_number for oneself: ' || sqlerrm);
      when others then
        raise notice 'SPEC 38 PART 1 SELF-CHECK: assign_number for oneself stopped on live data (%), so only the refusals were checked.', sqlerrm;
        v_skipped := v_skipped + 1;
    end;
    v_ok := public.has_capability('integrations', 'read');
    reset role;
    if v_ok then
      v_bad := v_bad || 'has_capability was true for a user with no persona'::text;
    end if;

    /* ---- 6b. the wrong persona: a live shopper, and a live business user who
            names another business's account ---- */
    select pr.id into v_who from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
    if v_who is null then
      raise notice 'SPEC 38 PART 1 SELF-CHECK: no live shopper, so the shopper cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      set local role authenticated;
      foreach v_call in array v_persona_calls || array[
          format('select public.assign_number(''msisdn'', ''IN'', ''iot'', %L::uuid)', v_who)] loop
        begin
          execute v_call;
          v_bad := v_bad || ('shopper: ' || v_call || ': it ran');
        exception
          when sqlstate '42501' then
            null;
          when others then
            v_bad := v_bad || ('shopper: ' || v_call || ': ' || sqlerrm);
        end;
      end loop;
      reset role;
    end if;

    select pr.id, pr.account_id into v_who, v_acct
      from public.profiles pr
     where pr.persona = 'enterprise' and pr.account_id is not null
     order by pr.id limit 1;
    select ea.id into v_other_acct from public.enterprise_accounts ea
     where ea.id is distinct from v_acct order by ea.id limit 1;
    if v_who is null or v_other_acct is null then
      raise notice 'SPEC 38 PART 1 SELF-CHECK: no live business user with another account beside theirs, so the tenant case for numbers was skipped.';
      v_skipped := v_skipped + 1;
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      set local role authenticated;
      foreach v_call in array v_persona_calls || array[
          format('select public.assign_number(''msisdn'', ''IN'', ''retail'', %L::uuid, %L)', v_who, v_other_acct)] loop
        begin
          execute v_call;
          v_bad := v_bad || ('business user: ' || v_call || ': it ran');
        exception
          when sqlstate '42501' then
            null;
          when others then
            v_bad := v_bad || ('business user: ' || v_call || ': ' || sqlerrm);
        end;
      end loop;
      reset role;
    end if;

    /* ---- 6c. another tenant: a live seller receiving stock for another
            seller's product ---- */
    select pr.id, pr.partner_id into v_who, v_partner
      from public.profiles pr
     where pr.persona = 'partner' and pr.partner_id is not null
     order by pr.id limit 1;
    select p.id into v_prod from public.products p
     where p.partner_id is not null and p.partner_id is distinct from v_partner
     order by p.id limit 1;
    if v_who is null or v_prod is null then
      raise notice 'SPEC 38 PART 1 SELF-CHECK: no live seller with another seller''s product beside theirs, so the tenant case for stock was skipped.';
      v_skipped := v_skipped + 1;
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_who, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      set local role authenticated;
      begin
        v_res := public.receive_units(v_prod, 'ZZ999', 1);
        v_bad := v_bad || ('seller received stock for ' || v_prod || ', another seller''s product');
      exception
        when sqlstate '42501' then
          null;
        when others then
          v_bad := v_bad || ('seller receiving another seller''s stock: ' || sqlerrm);
      end;
      begin
        v_res := public.com_context('00000000-0000-0000-0000-000000000000'::uuid);
        v_bad := v_bad || 'a seller read com_context'::text;
      exception
        when sqlstate '42501' then
          null;
      end;
      reset role;
    end if;

    if array_length(v_bad, 1) > 0 then
      raise exception 'SPEC 38 PART 1 SELF-CHECK: a guard did not refuse with 42501: %', array_to_string(v_bad, '; ');
    end if;

    /* ---- 7. the scheduler keeps its path ---- */
    perform set_config('request.jwt.claims', null, true);
    if public.is_scheduler() then
      v_res := public.com_state('ZZ999-NONE', 'completed');
      if coalesce((v_res ->> 'ok')::boolean, true) then
        raise exception 'SPEC 38 PART 1 SELF-CHECK: com_state answered % for a push that does not exist', v_res;
      end if;
    else
      raise notice 'SPEC 38 PART 1 SELF-CHECK: this session is not the scheduler, so its path was not checked.';
      v_skipped := v_skipped + 1;
    end if;

    /* ---- 8. an operator whose role holds integrations in full passes ---- */
    select ou.user_id into v_op
      from public.operator_users ou
      join public.operator_roles ro on ro.id = ou.role_id
      join public.profiles pr on pr.id = ou.user_id
     where ou.user_id is not null
       and coalesce(ou.status, 'active') = 'active'
       and pr.persona = 'operator'
       and ro.capabilities ->> 'integrations' = 'full'
     order by ou.id
     limit 1;
    if v_op is null then
      raise notice 'SPEC 38 PART 1 SELF-CHECK: no live operator holds integrations in full, so the passing case was skipped.';
      v_skipped := v_skipped + 1;
    else
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_op, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      v_ok := public.has_capability('integrations', 'full');
      if not v_ok then
        raise exception 'SPEC 38 PART 1 SELF-CHECK: an operator whose role holds integrations in full failed has_capability';
      end if;
      v_ok := public.has_capability('integrations', 'everything');
      if v_ok then
        raise exception 'SPEC 38 PART 1 SELF-CHECK: has_capability passed a level that does not exist';
      end if;
      v_ok := public.has_capability('integrations', 'read');
      if not v_ok then
        raise exception 'SPEC 38 PART 1 SELF-CHECK: full did not rank above read';
      end if;
      perform public.require_capability('integrations', 'full');
    end if;

    /* ---- 9. expire_stale_payments, by somebody with nothing of their own, expires nothing ---- */
    perform set_config('request.jwt.claims', null, true);
    select count(*)::integer into v_before
      from public.payment_attempts pa
     where pa.state = 'initiated' and pa.started_at < now() - interval '15 minutes';
    if v_before = 0 then
      raise notice 'SPEC 38 PART 1 SELF-CHECK: no stale payment on live data, so the narrowing was checked only for not refusing.';
      v_skipped := v_skipped + 1;
    end if;
    perform set_config('request.jwt.claims',
      json_build_object('sub', v_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    set local role authenticated;
    v_n := public.expire_stale_payments();
    reset role;
    perform set_config('request.jwt.claims', null, true);
    select count(*)::integer into v_after
      from public.payment_attempts pa
     where pa.state = 'initiated' and pa.started_at < now() - interval '15 minutes';
    if v_n <> 0 or v_after <> v_before then
      raise exception 'SPEC 38 PART 1 SELF-CHECK: a user with no payments expired % of everybody''s (% stale before, % after)',
        v_n, v_before, v_after;
    end if;

    raise notice 'SPEC 38 PART 1 SELF-CHECK: the behaviour checks passed (% cases skipped on live data).', v_skipped;
    raise exception using errcode = 'ZZ999', message = 'rolling the spec 38 part 1 checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  raise notice 'SPEC 38 PART 1 SELF-CHECK: passed. % functions on the allow-list; anon executes no other definer function.',
    (select count(*) from public.anon_callable);
end chk $$;

drop function if exists pg_temp.s38_anon_denials();

notify pgrst, 'reload schema';

commit;
