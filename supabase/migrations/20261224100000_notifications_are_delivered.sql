/*
 * Notifications are delivered.
 *
 * Spec 37, phase 1 (docs/superpowers/specs/2026-12-24-omnichannel-notifications-design.md).
 * Applies after 20261221100000 (escrow, the latest migration on main when
 * this was rebased; it replaces nothing this file copies, and its protection
 * reminders write the same legacy detail, so they are routed too). Phases 2
 * (new kinds) and 3 (inbound to tickets) are not here.
 *
 * Until now nothing was delivered. `enquiry_send` and `run_reminders` wrote
 * every external message as `suppressed` with "No gateway is connected for
 * <kind>", and no server-side sender existed. This file makes the five
 * existing kinds (in-app, email, push, SMS, WhatsApp) real:
 *
 *   1. The log is the queue. `notification_log` gains the delivery columns
 *      (class, not_before, expires_at, attempts, leases, the provider's ids,
 *      states and cost, the address hash and hint, sandbox). The state check
 *      is widened with `sending` and `read`.
 *
 *   2. Routing is one BEFORE INSERT trigger, `notification_route`, which runs
 *      before `z_price_notification` (its name sorts first). It takes every
 *      external row written `queued`, or `suppressed` with the exact legacy
 *      detail "No gateway is connected for <kind>" (a transitional bridge, so
 *      the two senders are not copied), and decides: class, consent (marketing
 *      opt-in, preferences, opt-outs), the gateway, the address, quiet hours,
 *      the time to live, the address hash and hint. A fault in routing never
 *      fails the sender's insert: the row is kept as `suppressed` with the
 *      reason.
 *
 *   3. Gateways: `operator_channels.mode` (sandbox or live), `adapter` and
 *      `webhook_token_hint`. One sandbox gateway per kind, answered inside the
 *      database by `notify_sandbox_run` under the one-minute `notify-tick`
 *      cron job, so the demo shows delivery, retries and receipts with no keys.
 *      Keys live in Vault only; `secret_hash` is no longer written; a live
 *      gateway is verified only by a passing provider ping.
 *
 *   4. Dispatch and receipts for the Edge Functions `notify-dispatch` and
 *      `notify-webhook`: `notify_due` (claims under a lease with skip
 *      locked), `notify_outbound_payload` (built at send time through the
 *      `_protected` views), `notify_mark_sent` (retries at 1, 5, 30 and 120
 *      minutes, failover after the gateway's retry_attempts, at most 5
 *      attempts), `notify_ingest_receipt` (idempotent, refuses stale moves),
 *      `notify_mark_ping` and the circuit.
 *
 *   5. Costs: SMS segments follow the encoding (GSM-7 160/153, UCS-2 70/67);
 *      the billed figure is kept beside the estimate, never converted.
 *
 *   6. Personal data (spec 25): `notification_log.recipient` is tagged (pi,
 *      free_text, redact) and `notification_log_protected` is built.
 *
 * Replaced, each copied from its latest definition with only the stated
 * changes:
 *   `channel_configured` (20260807110000): a live gateway's credential is
 *     "set in Vault" (`notify_secret_present`), a sandbox gateway needs none;
 *     now stable, not immutable, because it reads Vault.
 *   `test_channel` (20260807120000): operator only and audited; the
 *     credential check reads Vault; a sandbox gateway passes at once; a live
 *     one that passes the completeness checks queues a provider ping and is
 *     verified only by its answer.
 *   `set_channel_secret` (20260807110000): refuses; secrets go in Vault.
 *   `z_price_notification` (20260807110000): SMS segments by encoding, and an
 *     update that changes nothing priced keeps its estimate.
 *
 * Not changed: `enquiry_send`, `run_reminders`, `run_nightly` (checked by
 * md5 in the self-check), `notification_fill`, `guard_preference`,
 * `guard_channel_failover`, `channel_cost`, `rate_for`, in-app delivery.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================================ 0. preflight === */

do $$
<<pre>>
begin
  if to_regclass('public.notification_placeholders') is null then
    raise exception 'Apply 20261214200000 (notification placeholders, spec 26) first.';
  end if;
  if to_regprocedure('public.pii_build_view(text)') is null or to_regclass('public.consumer_profile_protected') is null then
    raise exception 'Apply 20261215100000 (personal data masked by role, spec 25) first.';
  end if;
  if to_regclass('public.ticket_sla') is null then
    raise exception 'Apply 20261205300000 (ticket SLA, spec 24) first.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'vault' and p.proname = 'create_secret') then
    raise exception 'Vault is not installed here: apply this where vault.create_secret exists (Supabase Vault).';
  end if;
  if to_regnamespace('cron') is null then
    raise exception 'pg_cron is not installed here: apply 20261112600000 (renewals and settlement every night) first.';
  end if;
  /* The class update below re-fires guard_rule_persona on every rule: one
     whose event no longer names its persona would abort the apply there. */
  if exists (select 1 from public.notification_rules r
              where not exists (select 1 from public.notification_events e
                                 where e.id = r.event_id and r.persona = any (e.personas))) then
    raise exception 'These notification rules are aimed at a persona their event no longer applies to: %. Fix or delete them first.',
      (select string_agg(r.id, ', ' order by r.id) from public.notification_rules r
        where not exists (select 1 from public.notification_events e
                           where e.id = r.event_id and r.persona = any (e.personas)));
  end if;
  /* The spec orders this after the TMF APIs (spec 34) and reseller sales
     (spec 35). Neither was merged when this was built and phase 1 uses
     nothing of theirs, so their absence is said, not refused. */
  if to_regclass('public.tmf_settings') is null then
    raise notice 'SPEC 37: tmf_settings (spec 34) is not here; nothing in this file needs it.';
  end if;
  if to_regclass('public.reseller_links') is null then
    raise notice 'SPEC 37: reseller_links (spec 35) is not here; nothing in this file needs it.';
  end if;
end pre $$;

/* The two senders and the night must be the same at the end of this
   transaction (self-check 12). */
do $$
<<snap>>
begin
  create temp table if not exists s37_before (what text primary key, digest text) on commit drop;
  truncate s37_before;
  insert into s37_before (what, digest)
  select p.oid::regprocedure::text, md5(pg_get_functiondef(p.oid))
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('enquiry_send', 'run_reminders', 'run_nightly');
end snap $$;

/* ============================================= 1. settings and markets === */

/* One row: the global mode. Sandbox until every kind in use has a verified
   live gateway (save_notify_mode refuses otherwise). */
create table if not exists public.notify_settings (
  id         boolean primary key default true check (id),
  mode       text not null default 'sandbox' check (mode in ('sandbox', 'live')),
  updated_by text not null default 'Seeded by 20261224100000',
  updated_at timestamptz not null default now()
);

insert into public.notify_settings (id, mode) values (true, 'sandbox') on conflict (id) do nothing;

comment on table public.notify_settings is
  'The delivery mode: sandbox (simulated gateways inside the database) or live. Changed only by save_notify_mode.';

/* The market's own clock, for quiet hours when the recipient has none. */
alter table public.markets add column if not exists time_zone text;

update public.markets m
   set time_zone = v.tz
  from (values ('IN', 'Asia/Kolkata'), ('AE', 'Asia/Dubai'), ('KE', 'Africa/Nairobi')) as v(code, tz)
 where m.code = v.code and m.time_zone is null;

/* ================================================= 2. new columns === */

/* The class of a rule: transactional, service or marketing. */
alter table public.notification_rules add column if not exists class text;

update public.notification_rules r
   set class = case
     when r.mandatory or r.event_id in ('payment.failed', 'order.failed', 'invoice.due', 'sub.renewing', 'sub.pricechange')
       then 'transactional'
     when r.event_id in ('digest.weekly', 'basket.abandoned') then 'marketing'
     else 'service' end
 where r.class is null;

alter table public.notification_rules alter column class set default 'service';
alter table public.notification_rules alter column class set not null;
alter table public.notification_rules drop constraint if exists notification_rules_class_check;
alter table public.notification_rules add constraint notification_rules_class_check
  check (class in ('transactional', 'service', 'marketing'));

/* A mandatory message is never marketing: it is moved, never silenced, and
   marketing needs a consent the recipient can withdraw. */
create or replace function public.guard_rule_class() returns trigger
language plpgsql set search_path = public as $$
<<grc>>
begin
  if new.mandatory and new.class = 'marketing' then
    raise exception '% is mandatory, so it cannot be marketing. Marketing needs the recipient''s consent, and a mandatory message cannot be switched off.', new.name;
  end if;
  return new;
end grc $$;

revoke all on function public.guard_rule_class() from public, anon, authenticated;

drop trigger if exists notification_rules_class_guard on public.notification_rules;
create trigger notification_rules_class_guard before insert or update on public.notification_rules
  for each row execute function public.guard_rule_class();

/* The log is the queue. */
alter table public.notification_log
  add column if not exists class                  text,
  add column if not exists not_before             timestamptz,
  add column if not exists expires_at             timestamptz,
  add column if not exists attempts               integer not null default 0,
  add column if not exists next_attempt_at        timestamptz,
  add column if not exists lease_until            timestamptz,
  add column if not exists dispatched_at          timestamptz,
  add column if not exists delivered_at           timestamptz,
  add column if not exists read_at                timestamptz,
  add column if not exists failed_at              timestamptz,
  add column if not exists provider_message_id    text,
  add column if not exists provider_status        text,
  add column if not exists last_http_status       integer,
  add column if not exists last_error             text,
  add column if not exists provider_cost          numeric(12,6),
  add column if not exists provider_cost_currency text,
  add column if not exists address_hash           text,
  add column if not exists address_hint           text,
  add column if not exists sandbox                boolean not null default false,
  add column if not exists fallback_of            text references public.notification_log(id) on delete set null,
  add column if not exists ticket_id              text references public.support_tickets(id) on delete set null,
  add column if not exists requeued_at            timestamptz;

alter table public.notification_log drop constraint if exists notification_log_state_check;
alter table public.notification_log add constraint notification_log_state_check
  check (state in ('queued', 'sending', 'sent', 'delivered', 'read', 'failed', 'suppressed'));
alter table public.notification_log drop constraint if exists notification_log_class_check;
alter table public.notification_log add constraint notification_log_class_check
  check (class is null or class in ('transactional', 'service', 'marketing'));
alter table public.notification_log drop constraint if exists notification_log_attempts_check;
alter table public.notification_log add constraint notification_log_attempts_check check (attempts >= 0);
/* The billed figure is in the provider's own money, never converted: a code,
   not a reference to our currency list (a provider may bill in one we do not
   sell in). */
alter table public.notification_log drop constraint if exists notification_log_provider_cost_currency_check;
alter table public.notification_log add constraint notification_log_provider_cost_currency_check
  check (provider_cost_currency is null or provider_cost_currency ~ '^[A-Z]{3}$');

create index if not exists notification_log_live_due_idx
  on public.notification_log (state, next_attempt_at)
  where not sandbox and state in ('queued', 'sending');
create index if not exists notification_log_sandbox_due_idx
  on public.notification_log (state, next_attempt_at)
  where sandbox and (state in ('queued', 'sending', 'sent') or (state = 'delivered' and kind_id = 'whatsapp' and read_at is null));
create index if not exists notification_log_provider_id_idx
  on public.notification_log (channel_id, provider_message_id)
  where provider_message_id is not null;
create index if not exists notification_log_expiry_idx
  on public.notification_log (expires_at)
  where state in ('queued', 'sending');

/* Gateways: sandbox or live, the Edge Function adapter, the webhook token's hint. */
alter table public.operator_channels
  add column if not exists mode               text not null default 'live',
  add column if not exists adapter            text,
  add column if not exists webhook_token_hint text;

alter table public.operator_channels drop constraint if exists operator_channels_mode_check;
alter table public.operator_channels add constraint operator_channels_mode_check
  check (mode in ('sandbox', 'live'));
alter table public.operator_channels drop constraint if exists operator_channels_adapter_check;
alter table public.operator_channels add constraint operator_channels_adapter_check
  check (adapter is null or adapter in ('route_mobile', 'twilio', 'ses', 'sendgrid', 'fcm', 'meta_whatsapp', 'sandbox'));
/* The sandbox adapter is the sandbox mode, and nothing else is. */
alter table public.operator_channels drop constraint if exists operator_channels_sandbox_check;
alter table public.operator_channels add constraint operator_channels_sandbox_check
  check ((mode = 'sandbox') = (coalesce(adapter, '') = 'sandbox'));
alter table public.operator_channels drop constraint if exists operator_channels_webhook_hint_check;
alter table public.operator_channels add constraint operator_channels_webhook_hint_check
  check (webhook_token_hint is null or char_length(webhook_token_hint) <= 8);

/* A hint is the last characters of a secret, never the secret. Not valid
   for rows already there; enforced on every write from now on. */
alter table public.channel_integration drop constraint if exists channel_integration_hint_is_short;
alter table public.channel_integration add constraint channel_integration_hint_is_short
  check (secret_hint is null or char_length(secret_hint) <= 8) not valid;

/* WhatsApp business-initiated messages need an approved template. */
alter table public.notification_templates
  add column if not exists wa_template text,
  add column if not exists wa_language text,
  add column if not exists wa_params   text[];
alter table public.notification_step_templates
  add column if not exists wa_template text,
  add column if not exists wa_language text,
  add column if not exists wa_params   text[];

/* Marketing needs a consent the platform can show: dated, saved by the
   recipient after this migration. The seeded preferences are not consent. */
alter table public.notification_preferences add column if not exists consented_at timestamptz;

/* ================================================= 3. new tables === */

/* Every attempt, so the delivery log can show why a message took three tries
   and moved from one gateway to another. */
create table if not exists public.notification_attempts (
  id          bigint generated always as identity primary key,
  log_id      text not null references public.notification_log(id) on delete cascade,
  attempt_no  integer not null check (attempt_no > 0),
  channel_id  text references public.operator_channels(id) on delete set null,
  at          timestamptz not null default now(),
  ms          integer check (ms is null or ms >= 0),
  http_status integer,
  provider_code text,
  error       text,
  permanent   boolean not null default false,
  ok          boolean not null,
  sandbox     boolean not null default false,
  unique (log_id, attempt_no)
);

create index if not exists notification_attempts_channel_idx on public.notification_attempts (channel_id, at desc);

/* What providers told us. One row per (gateway, event): a repeat is a
   duplicate and changes nothing. */
create table if not exists public.notification_receipts (
  id                  bigint generated always as identity primary key,
  channel_id          text not null references public.operator_channels(id) on delete cascade,
  event_id            text not null,
  provider_message_id text,
  provider_status     text,
  mapped_status       text,
  log_id              text references public.notification_log(id) on delete set null,
  outcome             text not null default 'unmatched'
                      check (outcome in ('applied', 'duplicate', 'stale', 'unmatched', 'unmapped')),
  duplicates          integer not null default 0 check (duplicates >= 0),
  at                  timestamptz,
  cost                numeric(12,6),
  cost_currency       text check (cost_currency is null or cost_currency ~ '^[A-Z]{3}$'),
  error               text,
  received_at         timestamptz not null default now(),
  unique (channel_id, event_id)
);

create index if not exists notification_receipts_recent_idx on public.notification_receipts (channel_id, received_at desc);
create index if not exists notification_receipts_log_idx on public.notification_receipts (log_id);

/* Each adapter's words, mapped to ours. A word with no row is `unmapped`. */
create table if not exists public.notify_status_map (
  adapter         text not null check (adapter in ('route_mobile', 'twilio', 'ses', 'sendgrid', 'fcm', 'meta_whatsapp', 'sandbox')),
  provider_status text not null,
  status          text not null check (status in ('sent', 'delivered', 'read', 'failed')),
  note            text,
  primary key (adapter, provider_status)
);

/* Opt-outs, by the address's salted hash, never the address. */
create table if not exists public.notification_optouts (
  id           bigint generated always as identity primary key,
  address_hash text not null,
  address_hint text,
  kind_id      text not null references public.notification_kinds(id) on delete cascade,
  scope        text not null check (scope in ('marketing', 'all_non_mandatory')),
  source       text not null check (source in ('stop_keyword', 'provider', 'operator', 'recipient')),
  inbound_id   text,
  created_at   timestamptz not null default now(),
  created_by   text not null default 'Recipient',
  unique (address_hash, kind_id, scope)
);

/* STOP, START and HELP words per market and language ('*' is every market).
   Phase 3 receives them; the table is here. */
create table if not exists public.notify_keywords (
  market     text not null check (market = '*' or market ~ '^[A-Z]{2}$'),
  word       text not null check (word = upper(btrim(word)) and char_length(word) between 1 and 40),
  language   text not null,
  action     text not null check (action in ('stop', 'start', 'help')),
  updated_by text not null default 'Seeded by 20261224100000',
  updated_at timestamptz not null default now(),
  primary key (market, word)
);

/* Quiet hours per market: start, end and the classes held. */
create table if not exists public.notify_quiet_hours (
  market     text primary key references public.markets(code) on delete cascade,
  starts     time not null,
  ends       time not null,
  classes    text[] not null check (classes <@ array['service', 'marketing']::text[]),
  updated_by text not null default 'Seeded by 20261224100000',
  updated_at timestamptz not null default now(),
  check (starts <> ends)
);

/* What the dispatcher and the webhook keep per gateway, beside the operator's
   integration record (so a guard on that record never stops a send): the
   circuit, a queued provider ping, the last receipt, refused webhooks. */
create table if not exists public.notify_gateway_state (
  channel_id          text primary key references public.operator_channels(id) on delete cascade,
  circuit_opened_at   timestamptz,
  ping_requested_at   timestamptz,
  ping_sent_at        timestamptz,
  last_receipt_at     timestamptz,
  webhook_rejected    integer not null default 0 check (webhook_rejected >= 0),
  webhook_rejected_at timestamptz,
  updated_at          timestamptz not null default now()
);

/* ------------------------------------------------------------ RLS, grants -- */

alter table public.notify_settings        enable row level security;
alter table public.notification_attempts  enable row level security;
alter table public.notification_receipts  enable row level security;
alter table public.notify_status_map      enable row level security;
alter table public.notification_optouts   enable row level security;
alter table public.notify_keywords        enable row level security;
alter table public.notify_quiet_hours     enable row level security;
alter table public.notify_gateway_state   enable row level security;

drop policy if exists notify_settings_read on public.notify_settings;
create policy notify_settings_read on public.notify_settings for select to authenticated using (true);
drop policy if exists notification_attempts_operator on public.notification_attempts;
create policy notification_attempts_operator on public.notification_attempts for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists notification_receipts_operator on public.notification_receipts;
create policy notification_receipts_operator on public.notification_receipts for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists notify_status_map_operator on public.notify_status_map;
create policy notify_status_map_operator on public.notify_status_map for select to authenticated
  using (public.current_persona() = 'operator');
drop policy if exists notification_optouts_operator on public.notification_optouts;
create policy notification_optouts_operator on public.notification_optouts for select to authenticated
  using (public.current_persona() = 'operator');
/* The words and the quiet hours are stated to every recipient on their
   preferences page. */
drop policy if exists notify_keywords_read on public.notify_keywords;
create policy notify_keywords_read on public.notify_keywords for select to authenticated using (true);
drop policy if exists notify_quiet_hours_read on public.notify_quiet_hours;
create policy notify_quiet_hours_read on public.notify_quiet_hours for select to authenticated using (true);
drop policy if exists notify_gateway_state_operator on public.notify_gateway_state;
create policy notify_gateway_state_operator on public.notify_gateway_state for select to authenticated
  using (public.current_persona() = 'operator');

revoke all on public.notify_settings, public.notification_attempts, public.notification_receipts,
              public.notify_status_map, public.notification_optouts, public.notify_keywords,
              public.notify_quiet_hours, public.notify_gateway_state
  from public, anon, authenticated;
grant select on public.notify_settings, public.notification_attempts, public.notification_receipts,
                public.notify_status_map, public.notification_optouts, public.notify_keywords,
                public.notify_quiet_hours, public.notify_gateway_state
  to authenticated;

/* ======================================== 4. who may, secrets, addresses === */

create or replace function public.notify_is_operator()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.current_persona(), '') = 'operator'
$$;

/* The service role (the Edge Functions) or the schedule (pg_cron, the SQL
   editor). Never true through the API for a signed-in user. */
create or replace function public.notify_is_service()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'service_role'
      or public.is_scheduler()
$$;

revoke all on function public.notify_is_operator() from public, anon, authenticated;
revoke all on function public.notify_is_service() from public, anon, authenticated;
/* notify-dispatch asks it through the caller's own client: it says only
   whether the caller is an operator. */
grant execute on function public.notify_is_operator() to authenticated;

/* Every operator action, in the audit log under Messaging. */
insert into public.operator_audit_categories (id, label, covers, sort_order) values
  ('Messaging', 'Messaging',
   'The delivery mode, gateway integrations, connection tests, test sends, quiet hours, keywords and re-queued messages.', 17)
on conflict (id) do update set label = excluded.label, covers = excluded.covers;

create or replace function public.notify_audit(p_action text, p_object text, p_before text, p_after text,
                                               p_severity text default 'info')
returns void language sql security definer set search_path = public as $$
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-MSG-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     'Marketplace operations', p_action, p_object, 'Messaging', p_severity, p_before, p_after, 'success');
$$;

revoke all on function public.notify_audit(text, text, text, text, text) from public, anon, authenticated;

/* The Vault names this feature reads: notify_<channel id>_api, _webhook and
   _verify (Meta's verify token), notify_address_salt, notify_reply_token. */
create or replace function public.notify_secret_name_ok(p_name text)
returns boolean language sql immutable set search_path = public as $$
  select coalesce(p_name ~ '^notify_[a-z0-9][a-z0-9-]{1,60}_(api|webhook|verify)$'
                  or p_name in ('notify_address_salt', 'notify_push_topic_salt', 'notify_reply_token'), false)
$$;

revoke all on function public.notify_secret_name_ok(text) from public, anon;
grant execute on function public.notify_secret_name_ok(text) to authenticated;

/* A secret, for the Edge Functions only. */
create or replace function public.notify_secret(p_name text)
returns text language plpgsql stable security definer set search_path = public as $$
<<nsec>>
declare
  v_s text;
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the notification functions read a gateway secret.';
  end if;
  if not public.notify_secret_name_ok(p_name) then
    raise exception using errcode = '22023', message = 'That is not a notification secret name.';
  end if;
  if to_regclass('vault.decrypted_secrets') is null then
    return null;
  end if;
  execute 'select decrypted_secret from vault.decrypted_secrets where name = $1 limit 1' into v_s using p_name;
  return v_s;
end nsec $$;

revoke all on function public.notify_secret(text) from public, anon, authenticated;
grant execute on function public.notify_secret(text) to service_role;

/* Whether a secret is set, and nothing else: no value, no length. */
create or replace function public.notify_secret_present(p_name text)
returns boolean language plpgsql stable security definer set search_path = public as $$
<<nsp>>
declare
  v_b boolean;
begin
  if not public.notify_secret_name_ok(p_name) or to_regclass('vault.secrets') is null then
    return false;
  end if;
  execute 'select exists (select 1 from vault.secrets where name = $1)' into v_b using p_name;
  return coalesce(v_b, false);
end nsp $$;

/* Only definer functions ask (channel_configured, test_channel, notify_key_status). */
revoke all on function public.notify_secret_present(text) from public, anon, authenticated;

/* The salt of the address hash, created once in Vault so the demo needs no
   key. Read only inside definer functions. */
do $$
<<salt>>
begin
  if to_regclass('vault.secrets') is not null
     and not exists (select 1 from vault.secrets s where s.name = 'notify_address_salt') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'notify_address_salt',
                                'Salt for notification address hashes (spec 37). Never shown; rotating it forgets every opt-out.');
  end if;
  /* The push topic: an HMAC of the user id, so a topic cannot be guessed
     from a user id (FCM topics are open to any client of the app). */
  if to_regclass('vault.secrets') is not null
     and not exists (select 1 from vault.secrets s where s.name = 'notify_push_topic_salt') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'notify_push_topic_salt',
                                'Key for push topic names (spec 37). Never shown; rotating it moves every app to a new topic at its next sign-in.');
  end if;
end salt $$;

/* A missing salt raises: an unsalted hash of a phone number is reversible,
   and a salt created later would forget every opt-out. The router catches
   it and keeps the row as not routed. Callers read it once per call. */
create or replace function public.notify_salt(p_name text default 'notify_address_salt')
returns text language plpgsql stable security definer set search_path = public as $$
<<ns>>
declare
  v_s text;
begin
  if p_name not in ('notify_address_salt', 'notify_push_topic_salt') then
    raise exception using errcode = '22023', message = 'That is not a notification salt.';
  end if;
  if to_regclass('vault.decrypted_secrets') is not null then
    execute 'select decrypted_secret from vault.decrypted_secrets where name = $1 limit 1' into v_s using p_name;
  end if;
  if coalesce(v_s, '') = '' then
    raise exception 'The Vault secret % is missing, so addresses cannot be hashed. Create it (32+ random characters) and try again.', p_name;
  end if;
  return v_s;
end ns $$;

revoke all on function public.notify_salt(text) from public, anon, authenticated;

/* Phone numbers and emails out of provider text before it is stored: those
   columns are not masked by role. */
create or replace function public.notify_scrub(p_text text)
returns text language sql immutable set search_path = public as $$
  select regexp_replace(
           regexp_replace(p_text, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[email]', 'g'),
           '\+?[0-9](?:[ ().-]?[0-9]){6,}', '[number]', 'g')
$$;

revoke all on function public.notify_scrub(text) from public, anon;
grant execute on function public.notify_scrub(text) to authenticated;

/* An endpoint an adapter may call: https, and the provider's own host, as
   an exact host or a dot-suffix of its registered domain. A key is sent
   only there, so a changed endpoint cannot carry it elsewhere. */
create or replace function public.notify_endpoint_ok(p_adapter text, p_endpoint text)
returns boolean language plpgsql immutable set search_path = public as $$
<<eo>>
declare
  v_host text := lower(substring(coalesce(p_endpoint, '') from '^https://([^/:?#@]+)(?::[0-9]+)?(?:[/?#]|$)'));
begin
  if v_host is null or p_adapter is null then
    return false;
  end if;
  return case p_adapter
    when 'twilio'        then v_host = 'api.twilio.com'
    when 'meta_whatsapp' then v_host = 'graph.facebook.com'
    when 'sendgrid'      then v_host = 'api.sendgrid.com'
    when 'fcm'           then v_host = 'fcm.googleapis.com'
    when 'ses'           then v_host ~ '^email\.[a-z0-9-]+\.amazonaws\.com$'
    when 'route_mobile'  then v_host in ('rmlconnect.net', 'routemobile.com')
                               or v_host like '%.rmlconnect.net' or v_host like '%.routemobile.com'
    else false end;
end eo $$;

revoke all on function public.notify_endpoint_ok(text, text) from public, anon;
grant execute on function public.notify_endpoint_ok(text, text) to authenticated;

/* An address in one form, so a hash matches however it was typed: a phone
   as + and its digits, an email in lower case. */
create or replace function public.notify_norm_address(p_needs text, p_address text)
returns text language sql immutable set search_path = public as $$
  select case
    when p_address is null or btrim(p_address) = '' then null
    when p_needs = 'phone' then '+' || regexp_replace(regexp_replace(p_address, '[^0-9]', '', 'g'), '^00', '')
    when p_needs = 'email' then lower(btrim(p_address))
    else btrim(p_address) end
$$;

revoke all on function public.notify_norm_address(text, text) from public, anon;
grant execute on function public.notify_norm_address(text, text) to authenticated;

/* Salted SHA-256: matches without revealing. The salt is passed in, so a
   caller hashing several addresses reads it once. */
create or replace function public.notify_address_hash_with(p_salt text, p_needs text, p_address text)
returns text language sql immutable set search_path = public, extensions as $$
  select case when public.notify_norm_address(p_needs, p_address) is null then null
    else encode(extensions.digest(p_salt || '|' || public.notify_norm_address(p_needs, p_address), 'sha256'), 'hex') end
$$;

create or replace function public.notify_address_hash(p_needs text, p_address text)
returns text language sql stable security definer set search_path = public, extensions as $$
  select public.notify_address_hash_with(public.notify_salt('notify_address_salt'), p_needs, p_address)
$$;

revoke all on function public.notify_address_hash_with(text, text, text) from public, anon, authenticated;
revoke all on function public.notify_address_hash(text, text) from public, anon, authenticated;

/* The account's push topic: user_ and 32 hex of an HMAC of the user id. */
create or replace function public.notify_push_topic(p_user uuid)
returns text language sql stable security definer set search_path = public, extensions as $$
  select case when p_user is null then null
    else 'user_' || left(encode(extensions.hmac(p_user::text, public.notify_salt('notify_push_topic_salt'), 'sha256'), 'hex'), 32) end
$$;

revoke all on function public.notify_push_topic(uuid) from public, anon, authenticated;

/* The signed-in app subscribes to its own topic, which it asks for here. */
create or replace function public.my_push_topic()
returns text language plpgsql stable security definer set search_path = public as $$
<<mt>>
declare
  v_t text;
begin
  if auth.uid() is null then
    raise exception using errcode = '42501', message = 'Sign in to receive push messages.';
  end if;
  v_t := public.notify_push_topic(auth.uid());
  return v_t;
end mt $$;

revoke all on function public.my_push_topic() from public, anon, authenticated;
grant execute on function public.my_push_topic() to authenticated;

/* What the log may show: the masked form spec 25 already uses. */
create or replace function public.notify_address_hint(p_needs text, p_address text)
returns text language sql immutable set search_path = public as $$
  select case
    when p_address is null then null
    when p_needs = 'phone' then public.pii_mask('phone', 'partial_phone', p_address)
    when p_needs = 'email' then public.pii_mask('email', 'partial_email', p_address)
    when p_needs = 'device' then 'App on this account'
    else null end
$$;

revoke all on function public.notify_address_hint(text, text) from public, anon;
grant execute on function public.notify_address_hint(text, text) to authenticated;

/* The recipient's address for a kind, read through the `_protected` views as
   the service role, so it is unmasked whoever caused the message. Never
   returned through the API: only definer functions call it, and only to
   hash it, mask it, test it for presence or put it in a send-time payload.
   Push goes to the account's own FCM topic (the app subscribes to it at
   sign-in), so it needs no device table. */
create or replace function public.notify_address_raw(p_kind text, p_user uuid, p_partner text)
returns text language plpgsql volatile security definer set search_path = public as $$
<<ar>>
declare
  v_needs text;
  v_prev  text;
  v_out   text;
begin
  select k.needs into v_needs from public.notification_kinds k where k.id = p_kind;
  if v_needs is null or v_needs = 'none' then
    return null;
  end if;
  if v_needs = 'device' then
    if p_user is not null and exists (select 1 from public.consumer_profile cp where cp.user_id = p_user) then
      return 'fcm:' || public.notify_push_topic(p_user);
    end if;
    return null;
  end if;

  v_prev := current_setting('request.jwt.claims', true);
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  begin
    if v_needs = 'phone' then
      if p_user is not null then
        select nullif(btrim(cp.msisdn), '') into v_out
          from public.consumer_profile_protected cp where cp.user_id = p_user order by cp.id limit 1;
        if v_out is null then
          select nullif(btrim(eu.phone), '') into v_out
            from public.enterprise_users_protected eu
           where eu.user_id = p_user and eu.status <> 'removed' order by eu.id limit 1;
        end if;
      end if;
      if v_out is null and p_partner is not null then
        select nullif(btrim(pc.value), '') into v_out
          from public.partner_contacts_protected pc
         where pc.partner_id = p_partner and pc.kind = 'phone' and pc.verified
         order by (pc.purpose = 'escalation') desc, (pc.purpose = 'notices') desc, pc.sort_order, pc.id
         limit 1;
      end if;
    elsif v_needs = 'email' then
      if p_user is not null then
        select nullif(btrim(cp.email), '') into v_out
          from public.consumer_profile_protected cp where cp.user_id = p_user order by cp.id limit 1;
        if v_out is null then
          select nullif(btrim(eu.email), '') into v_out
            from public.enterprise_users_protected eu
           where eu.user_id = p_user and eu.status <> 'removed' order by eu.id limit 1;
        end if;
        if v_out is null then
          /* Operator staff: not personal data under spec 25's catalogue. */
          select nullif(btrim(ou.email), '') into v_out
            from public.operator_users ou where ou.user_id = p_user and ou.status = 'active' order by ou.id limit 1;
        end if;
      end if;
      if v_out is null and p_partner is not null then
        select nullif(btrim(pc.value), '') into v_out
          from public.partner_contacts_protected pc
         where pc.partner_id = p_partner and pc.kind = 'email' and pc.verified
         order by (pc.purpose = 'notices') desc, (pc.purpose = 'settlement') desc, pc.sort_order, pc.id
         limit 1;
        if v_out is null then
          select nullif(btrim(pp.email), '') into v_out from public.partners_protected pp where pp.id = p_partner;
        end if;
      end if;
    end if;
  exception when others then
    perform set_config('request.jwt.claims', v_prev, true);
    raise;
  end;
  /* Put back exactly what was there (null stays null). */
  perform set_config('request.jwt.claims', v_prev, true);
  return v_out;
end ar $$;

revoke all on function public.notify_address_raw(text, uuid, text) from public, anon, authenticated;

/* Whether the recipient can be reached on a kind, without the address. */
create or replace function public.notify_has_address(p_kind text, p_user uuid, p_partner text)
returns boolean language sql volatile security definer set search_path = public as $$
  select public.notify_address_raw(p_kind, p_user, p_partner) is not null
$$;

revoke all on function public.notify_has_address(text, uuid, text) from public, anon, authenticated;

/* ======================================== 5. segments, clocks, gateways === */

/* SMS segments by encoding: GSM-7 at 160 and 153 (an extension character
   counts twice); any character outside GSM-7 (Arabic, emoji) makes it UCS-2
   at 70 and 67, counted in UTF-16 units. */
create or replace function public.notify_sms_segments(p_body text)
returns integer language plpgsql immutable set search_path = public as $$
<<seg>>
declare
  v_basic constant text := '@£$¥èéùìòÇ' || chr(10) || 'Øø' || chr(13) || 'ÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&''()*+,-./0123456789:;<=>?'
                           || '¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà';
  v_ext   constant text := '^{}\[~]|€' || chr(12);
  v_c     text;
  v_sept  integer := 0;
  v_units integer := 0;
  v_ucs   boolean := false;
  v_i     integer;
begin
  if p_body is null or p_body = '' then
    return 1;
  end if;
  for v_i in 1 .. char_length(p_body) loop
    v_c := substr(p_body, v_i, 1);
    v_units := v_units + case when ascii(v_c) > 65535 then 2 else 1 end;
    if position(v_c in v_basic) > 0 then
      v_sept := v_sept + 1;
    elsif position(v_c in v_ext) > 0 then
      v_sept := v_sept + 2;
    else
      v_ucs := true;
    end if;
  end loop;
  if v_ucs then
    if v_units <= 70 then
      return 1;
    end if;
    return ceil(v_units::numeric / 67)::integer;
  end if;
  if v_sept <= 160 then
    return 1;
  end if;
  return ceil(v_sept::numeric / 153)::integer;
end seg $$;

revoke all on function public.notify_sms_segments(text) from public, anon;
grant execute on function public.notify_sms_segments(text) to authenticated;

/* "Asia/Kolkata (IST)" → Asia/Kolkata, when Postgres knows the zone. */
create or replace function public.notify_iana(p_zone text)
returns text language plpgsql stable set search_path = public as $$
<<iana>>
declare
  v_z text := split_part(btrim(coalesce(p_zone, '')), ' ', 1);
  v_t timestamp;
begin
  if v_z = '' then
    return null;
  end if;
  v_t := now() at time zone v_z;
  return v_z;
exception when others then
  return null;
end iana $$;

revoke all on function public.notify_iana(text) from public, anon;
grant execute on function public.notify_iana(text) to authenticated;

/* The recipient's clock: their own setting, else their market's. Time zones
   are not personal data in spec 25's catalogue. */
create or replace function public.notify_recipient_tz(p_user uuid, p_partner text, p_market text)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select public.notify_iana(cp.time_zone) from public.consumer_profile cp where cp.user_id = p_user order by cp.id limit 1),
    (select public.notify_iana(eu.timezone) from public.enterprise_users eu where eu.user_id = p_user order by eu.id limit 1),
    (select public.notify_iana(m.time_zone) from public.markets m where m.code = p_market),
    'UTC')
$$;

revoke all on function public.notify_recipient_tz(uuid, text, text) from public, anon, authenticated;

/* When a held message may go: the end of the market's quiet period, or null
   when it is not held. Transactional is never held (voice is phase 2); email
   is never held, because it does not wake anybody. */
create or replace function public.notify_quiet_until(p_class text, p_kind text, p_market text, p_tz text, p_at timestamptz)
returns timestamptz language plpgsql stable set search_path = public as $$
<<qu>>
declare
  q       record;
  v_local timestamp;
  v_t     time;
  v_end   timestamp;
begin
  if p_class is null or p_class = 'transactional' or p_kind = 'email' or p_kind = 'inapp' then
    return null;
  end if;
  select h.starts, h.ends, h.classes into q from public.notify_quiet_hours h where h.market = p_market;
  if not found or not (p_class = any (q.classes)) then
    return null;
  end if;
  v_local := p_at at time zone coalesce(p_tz, 'UTC');
  v_t := v_local::time;
  if q.starts > q.ends then
    if v_t >= q.starts then
      v_end := (v_local::date + 1) + q.ends;
    elsif v_t < q.ends then
      v_end := v_local::date + q.ends;
    else
      return null;
    end if;
  elsif v_t >= q.starts and v_t < q.ends then
    v_end := v_local::date + q.ends;
  else
    return null;
  end if;
  return v_end at time zone coalesce(p_tz, 'UTC');
end qu $$;

revoke all on function public.notify_quiet_until(text, text, text, text, timestamptz) from public, anon;
grant execute on function public.notify_quiet_until(text, text, text, text, timestamptz) to authenticated;

/* The gateway for a kind and destination. Sandbox mode: the kind's sandbox
   gateway. Live mode: enabled, live, verified, circuit closed, priced for the
   destination (or default); the primary first. None: null. */
create or replace function public.notify_pick_channel(p_kind text, p_destination text)
returns text language plpgsql stable security definer set search_path = public as $$
<<pc>>
declare
  v_mode text;
  v_id   text;
begin
  select s.mode into v_mode from public.notify_settings s where s.id;
  if coalesce(v_mode, 'sandbox') = 'sandbox' then
    select oc.id into v_id from public.operator_channels oc
     where oc.kind = p_kind and oc.mode = 'sandbox' and oc.enabled
     order by oc.sort_order, oc.id limit 1;
    return v_id;
  end if;
  select oc.id into v_id
    from public.operator_channels oc
    join public.channel_integration ci on ci.channel_id = oc.id
    left join public.notify_gateway_state gs on gs.channel_id = oc.id
   where oc.kind = p_kind and oc.mode = 'live' and oc.enabled and ci.status = 'verified'
     and gs.circuit_opened_at is null
     and exists (select 1 from public.channel_rate r
                  where r.channel_id = oc.id and r.effective_to is null
                    and r.destination in (coalesce(p_destination, 'default'), 'default'))
   order by oc.is_primary desc, oc.sort_order, oc.id
   limit 1;
  return v_id;
end pc $$;

revoke all on function public.notify_pick_channel(text, text) from public, anon, authenticated;

/* A state's place: a receipt that would move a message backwards is stale. */
create or replace function public.notify_state_rank(p_state text)
returns integer language sql immutable set search_path = public as $$
  select case p_state when 'queued' then 0 when 'sending' then 1 when 'sent' then 2
                      when 'delivered' then 3 when 'read' then 4 else null end
$$;

revoke all on function public.notify_state_rank(text) from public, anon;
grant execute on function public.notify_state_rank(text) to authenticated;

/* The house schedule from spec 36 without the 720-minute step, which no
   message's time to live reaches: after the 1st, 2nd, 3rd and 4th failed
   attempt; the 5th is the last. */
create or replace function public.notify_retry_delay(p_attempts integer)
returns interval language sql immutable set search_path = public as $$
  select case p_attempts when 1 then interval '1 minute' when 2 then interval '5 minutes'
                         when 3 then interval '30 minutes' when 4 then interval '120 minutes' else null end
$$;

revoke all on function public.notify_retry_delay(integer) from public, anon;
grant execute on function public.notify_retry_delay(integer) to authenticated;

/* A receipt's time, or null when it is not one. */
create or replace function public.notify_ts(p_text text)
returns timestamptz language plpgsql stable set search_path = public as $$
<<nts>>
begin
  return nullif(btrim(p_text), '')::timestamptz;
exception when others then
  return null;
end nts $$;

revoke all on function public.notify_ts(text) from public, anon;

/* ====================================== 6. replaced: the integration record === */

/* 20260807110000, with the credential read from Vault: "a credential is set"
   for a live gateway is a secret named notify_<id>_api, and a sandbox
   gateway needs none. Stable now, because it reads Vault. `secret_hash` is
   no longer read (existing hashes are left in place). */
create or replace function public.channel_configured(ci public.channel_integration)
returns boolean language sql stable security definer set search_path = public as $$
  select ci.endpoint is not null and length(trim(ci.endpoint)) > 0
     and (ci.auth_mode = 'none'
          or coalesce((select oc.mode = 'sandbox' from public.operator_channels oc where oc.id = ci.channel_id), false)
          or public.notify_secret_present('notify_' || ci.channel_id || '_api'))
$$;

revoke all on function public.channel_configured(public.channel_integration) from public, anon;
grant execute on function public.channel_configured(public.channel_integration) to authenticated;

/* 20260807120000, with only the stated changes: operator only (or the
   schedule) and audited; the credential check reads Vault; a sandbox gateway
   passes at once and says so; a live gateway that passes the completeness
   checks (and names an adapter) queues a provider ping, which sends no
   message, and is verified only by its answer through notify_mark_ping, with
   the measured latency. */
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
  if not public.notify_is_operator() and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator tests a gateway.';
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

/* 20260807110000, refusing: a secret never comes through the API, and
   `secret_hash` is no longer written. */
create or replace function public.set_channel_secret(p_channel text, p_secret text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions as $$
begin
  return jsonb_build_object('ok', false,
    'why', 'Secrets are not saved here. Put them in Vault (select vault.create_secret(''<secret>'', ''notify_'
           || coalesce(p_channel, '<channel id>') || '_api'')), then give the last four characters as the hint.');
end $$;

revoke all on function public.set_channel_secret(text, text) from public, anon;
grant execute on function public.set_channel_secret(text, text) to authenticated;

/* Save a gateway's integration record: everything but the secret. A hint
   longer than eight characters is a secret pasted in the wrong place.
   `p`: {channel_id, endpoint, port, auth_mode, auth_user, secret_hint,
   sender_registry, sender_ref, sender_ok, dlr_url, timeout_ms,
   retry_attempts, retry_backoff, retry_after_ms, failover_id, note,
   webhook_token_hint}. */
create or replace function public.save_channel_integration(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sci>>
declare
  v_ch     text := p ->> 'channel_id';
  v_mode   text;
  v_hint   text := nullif(btrim(p ->> 'secret_hint'), '');
  v_whint  text := nullif(btrim(p ->> 'webhook_token_hint'), '');
  v_before text;
  v_out    jsonb;
  v_adapter  text;
  v_old_ep   text;
  v_old_user text;
  v_old_auth text;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator changes a gateway.';
  end if;
  select oc.mode into v_mode from public.operator_channels oc where oc.id = v_ch;
  if not found then
    raise exception 'There is no gateway %.', v_ch;
  end if;
  if nullif(btrim(coalesce(p ->> 'secret', p ->> 'api_key', p ->> 'password', '')), '') is not null
     or char_length(coalesce(v_hint, '')) > 8 or char_length(coalesce(v_whint, '')) > 8 then
    raise exception 'Secrets are not saved here. Put them in Vault (select vault.create_secret(''<secret>'', ''notify_%_api'') and ''notify_%_webhook''), then give only the last four characters as the hint.', v_ch, v_ch;
  end if;
  if v_mode = 'sandbox' then
    raise exception 'The sandbox gateway runs inside the database, so there is nothing to configure.';
  end if;
  select oc.adapter into v_adapter from public.operator_channels oc where oc.id = v_ch;
  if nullif(btrim(p ->> 'endpoint'), '') is not null and v_adapter is not null
     and not public.notify_endpoint_ok(v_adapter, btrim(p ->> 'endpoint')) then
    raise exception 'The endpoint must be an https address on %''s own host (for example %).', v_adapter,
      case v_adapter when 'twilio' then 'https://api.twilio.com' when 'meta_whatsapp' then 'https://graph.facebook.com/v19.0'
                     when 'sendgrid' then 'https://api.sendgrid.com' when 'fcm' then 'https://fcm.googleapis.com'
                     when 'ses' then 'https://email.ap-south-1.amazonaws.com' else 'https://api.rmlconnect.net' end;
  end if;
  select format('%s, %s, %s', coalesce(ci.endpoint, 'no endpoint'), ci.auth_mode, ci.status),
         ci.endpoint, ci.auth_user, ci.auth_mode
    into v_before, v_old_ep, v_old_user, v_old_auth
    from public.channel_integration ci where ci.channel_id = v_ch;

  insert into public.channel_integration as ci
    (channel_id, endpoint, port, auth_mode, auth_user, secret_hint, secret_set_on, sender_registry, sender_ref,
     sender_ok, dlr_url, timeout_ms, retry_attempts, retry_backoff, retry_after_ms, failover_id, note)
  values
    (v_ch, nullif(btrim(p ->> 'endpoint'), ''), (p ->> 'port')::integer, coalesce(nullif(p ->> 'auth_mode', ''), 'none'),
     nullif(btrim(p ->> 'auth_user'), ''), v_hint, case when v_hint is not null then current_date end,
     nullif(btrim(p ->> 'sender_registry'), ''), nullif(btrim(p ->> 'sender_ref'), ''),
     coalesce((p ->> 'sender_ok')::boolean, false), nullif(btrim(p ->> 'dlr_url'), ''),
     coalesce((p ->> 'timeout_ms')::integer, 5000), coalesce((p ->> 'retry_attempts')::integer, 2),
     coalesce(nullif(p ->> 'retry_backoff', ''), 'exponential'), coalesce((p ->> 'retry_after_ms')::integer, 2000),
     nullif(p ->> 'failover_id', ''), nullif(btrim(p ->> 'note'), ''))
  on conflict (channel_id) do update set
    endpoint = excluded.endpoint, port = excluded.port, auth_mode = excluded.auth_mode, auth_user = excluded.auth_user,
    secret_hint = coalesce(excluded.secret_hint, ci.secret_hint),
    secret_set_on = case when excluded.secret_hint is not null and excluded.secret_hint is distinct from ci.secret_hint
                         then current_date else ci.secret_set_on end,
    sender_registry = excluded.sender_registry, sender_ref = excluded.sender_ref, sender_ok = excluded.sender_ok,
    dlr_url = excluded.dlr_url, timeout_ms = excluded.timeout_ms, retry_attempts = excluded.retry_attempts,
    retry_backoff = excluded.retry_backoff, retry_after_ms = excluded.retry_after_ms, failover_id = excluded.failover_id,
    note = excluded.note;

  /* What is called, or who calls it, changed: the old ping proves nothing
     about the new one. */
  if v_old_ep is distinct from nullif(btrim(p ->> 'endpoint'), '')
     or v_old_user is distinct from nullif(btrim(p ->> 'auth_user'), '')
     or v_old_auth is distinct from coalesce(nullif(p ->> 'auth_mode', ''), 'none') then
    update public.channel_integration ci
       set status = 'configured', last_test_at = null, last_test_ms = null,
           last_test_note = 'Changed since the last test: test the connection again.'
     where ci.channel_id = v_ch and ci.status in ('verified', 'failing');
  end if;

  if v_whint is not null then
    update public.operator_channels oc set webhook_token_hint = v_whint where oc.id = v_ch;
  end if;

  select jsonb_build_object('channel_id', ci.channel_id, 'endpoint', ci.endpoint, 'auth_mode', ci.auth_mode,
                            'secret_hint', ci.secret_hint, 'secret_set_on', ci.secret_set_on, 'status', ci.status)
    into v_out from public.channel_integration ci where ci.channel_id = v_ch;
  perform public.notify_audit('Gateway integration saved', v_ch, v_before,
    format('%s, %s, %s', coalesce(v_out ->> 'endpoint', 'no endpoint'), v_out ->> 'auth_mode', v_out ->> 'status'));
  return v_out;
end sci $$;

revoke all on function public.save_channel_integration(jsonb) from public, anon, authenticated;
grant execute on function public.save_channel_integration(jsonb) to authenticated;

/* Writes to the integration record and its tests go through the functions
   above, which audit and refuse secrets: the API's direct writes go. */
revoke insert, update, delete on public.channel_integration from authenticated, anon;
revoke insert, update, delete on public.channel_test from authenticated, anon;

/* Only a passing test verifies a gateway: the sandbox's own test, or a
   provider ping (notify_mark_ping), each of which sets the flag for its one
   write; or the schedule (migrations, the tick closing a circuit). */
create or replace function public.guard_channel_verified() returns trigger
language plpgsql set search_path = public as $$
<<gv>>
begin
  if new.status = 'verified' and (tg_op = 'INSERT' or old.status is distinct from 'verified')
     and coalesce(current_setting('aventa.notify_verify', true), '') <> 'on'
     /* is_scheduler(), inline: a signed-in caller cannot execute it, and the
        refusal below should be the one they see. */
     and not (auth.uid() is null and session_user::text in ('postgres', 'supabase_admin')) then
    raise exception using errcode = '42501', message = 'Only a passing connection test verifies a gateway.';
  end if;
  return new;
end gv $$;

revoke all on function public.guard_channel_verified() from public, anon, authenticated;

drop trigger if exists channel_integration_verified_guard on public.channel_integration;
create trigger channel_integration_verified_guard
  before insert or update on public.channel_integration
  for each row execute function public.guard_channel_verified();

/* Consent to marketing is the recipient's own, given through
   save_my_marketing_consent (which sets the flag for its one write). Nobody
   else may set or move the date; a kind added later another way carries no
   consent, so the date is cleared. */
create or replace function public.guard_preference_consent() returns trigger
language plpgsql set search_path = public as $$
<<gc>>
declare
  v_mine boolean := coalesce(current_setting('aventa.notify_consent', true), '') = 'on'
                    and auth.uid() is not null and auth.uid() = new.user_id;
  v_old  timestamptz := case when tg_op = 'UPDATE' then old.consented_at end;
begin
  if new.consented_at is distinct from v_old and not v_mine
     and not (auth.uid() is null and session_user::text in ('postgres', 'supabase_admin')) then
    if new.consented_at is null then
      return new;
    end if;
    raise exception using errcode = '42501', message = 'Consent to marketing is given only by the recipient, on their own preferences page.';
  end if;
  if tg_op = 'UPDATE' and not v_mine and new.consented_at is not null
     and exists (select 1 from unnest(new.kinds) k where not (k = any (old.kinds))) then
    new.consented_at := null;
  end if;
  return new;
end gc $$;

revoke all on function public.guard_preference_consent() from public, anon, authenticated;

drop trigger if exists notification_preferences_consent_guard on public.notification_preferences;
create trigger notification_preferences_consent_guard
  before insert or update on public.notification_preferences
  for each row execute function public.guard_preference_consent();

/* ================================================= 7. pricing, routing === */

/* 20260807110000, with only the stated changes: SMS segments follow the
   encoding (notify_sms_segments), and an update that changes nothing priced
   (a state move, a receipt, an attempt) keeps the estimate it was written
   with, so a retry is billed once. */
create or replace function public.z_price_notification()
returns trigger language plpgsql as $$
declare
  q jsonb;
  segs integer;
begin
  if tg_op = 'UPDATE'
     and new.channel_id is not distinct from old.channel_id and new.body is not distinct from old.body
     and new.destination is not distinct from old.destination and new.kind_id is not distinct from old.kind_id then
    return new;
  end if;

  new.destination := coalesce(new.destination,
                              public.recipient_market(new.user_id, new.partner_id));

  if new.channel_id is null then
    /* In-app costs nothing because nothing carries it. That is a fact about
       the channel, not a missing rate. */
    new.segments := 1; new.cost := 0; new.cost_currency := null;
    return new;
  end if;

  q := public.channel_cost(new.channel_id, new.destination, length(coalesce(new.body, '')));
  if (q->>'priced')::boolean then
    new.segments := (q->>'segments')::integer;
    new.cost := (q->>'amount')::numeric;
    new.cost_currency := q->>'currency';
    /* An SMS billed by length: by its encoding, not its character count. */
    if new.kind_id = 'sms' and (select r.segment_chars from public.channel_rate r where r.id = q->>'rate_id') is not null then
      segs := public.notify_sms_segments(coalesce(new.body, ''));
      new.segments := segs;
      new.cost := greatest((q->>'unit_rate')::numeric * segs,
                           coalesce((select r.min_charge from public.channel_rate r where r.id = q->>'rate_id'), 0));
    end if;
  else
    new.segments := 1; new.cost := 0; new.cost_currency := null;
  end if;
  return new;
end $$;

revoke all on function public.z_price_notification() from public, anon, authenticated;

/* Which template a row was written from, for WhatsApp's approved name: the
   rule's, or the reminder step's. */
create or replace function public.notify_template_of(p_log text, p_rule text, p_kind text)
returns table (wa_template text, wa_language text, wa_params text[], body text)
language sql stable security definer set search_path = public as $$
  select x.wa_template, x.wa_language, x.wa_params, x.body from (
    select t.wa_template, t.wa_language, t.wa_params, t.body, 1 as pri
      from public.notification_templates t where t.rule_id = p_rule and t.kind_id = p_kind
    union all
    select st.wa_template, st.wa_language, st.wa_params, st.body, 2
      from public.notification_schedule_log h
      join public.notification_step_templates st on st.step_id = h.step_id and st.kind_id = p_kind
     where p_log = any (h.notification_ids)
  ) x
  order by (x.wa_template is not null) desc, x.pri
  limit 1
$$;

revoke all on function public.notify_template_of(text, text, text) from public, anon, authenticated;

/* The values of a template's placeholders, read back from the filled body:
   the template with each {key} as a lazy group, matched whole. Null when the
   body no longer matches (it was cut to fit, say). */
create or replace function public.notify_wa_params(p_template text, p_body text, p_keys text[])
returns text[] language plpgsql immutable set search_path = public as $$
<<wp>>
declare
  v_order text[];
  v_pat   text;
  v_m     text[];
  v_out   text[] := array[]::text[];
  v_k     text;
  v_i     integer;
begin
  if p_template is null or p_body is null or coalesce(cardinality(p_keys), 0) = 0 then
    return array[]::text[];
  end if;
  v_order := array(select m[1] from regexp_matches(p_template, '\{([a-z_][a-z0-9_]*)\}', 'g') as m);
  v_pat := regexp_replace(p_template, '\{[a-z_][a-z0-9_]*\}', chr(1), 'g');
  v_pat := regexp_replace(v_pat, '([.^$*+?()\[\]{}|\\])', '\\\1', 'g');
  v_pat := replace(v_pat, chr(1), '(.*?)');
  v_m := regexp_match(p_body, '^' || v_pat || '$');
  if v_m is null then
    return null;
  end if;
  foreach v_k in array p_keys loop
    v_i := array_position(v_order, v_k);
    if v_i is null then
      return null;
    end if;
    v_out := v_out || v_m[v_i];
  end loop;
  return v_out;
end wp $$;

revoke all on function public.notify_wa_params(text, text, text[]) from public, anon;
grant execute on function public.notify_wa_params(text, text, text[]) to authenticated;

/*
 * The router. A BEFORE INSERT trigger on notification_log, named to run
 * before z_price_notification (triggers fire in name order), so the price is
 * taken against the gateway chosen here.
 *
 * It takes an external row written `queued`, or `suppressed` with exactly
 * the detail 'No gateway is connected for <kind>'. That clause is a
 * transitional bridge: it is the wording `enquiry_send` (20261105100000) and
 * `run_reminders` (20261214200000) write, so neither is copied here. A text
 * check in the tests holds it to their wording. When either sender is next
 * replaced for another reason, it should write `queued` and the clause can go.
 *
 * In order: the class; consent (marketing opt-in, the preference, opt-outs);
 * the gateway (a gateway the writer named is kept, as a test send names one);
 * the address; quiet hours; the time to live; the address hash and hint;
 * queued. A refusal is `suppressed` with the reason. A fault in any of it is
 * recorded on the row as `suppressed` ("Not routed: …"), never raised, so no
 * sender's insert fails because of this trigger.
 */
create or replace function public.notification_route()
returns trigger language plpgsql security definer set search_path = public, extensions as $$
<<rt>>
declare
  v_o_kind    text := new.kind_id;
  v_o_body    text := new.body;
  v_o_dest    text := new.destination;
  v_rule      record;
  v_has_rule  boolean := false;
  v_class     text;
  v_mand      boolean := false;
  v_pref      record;
  v_has_pref  boolean := false;
  v_kind      text := new.kind_id;
  v_label     text;
  v_needs     text;
  v_dest      text;
  v_ch        text;
  v_addr      text;
  v_hash      text;
  v_opt       record;
  v_alt       text;
  v_alt_ch    text;
  v_alt_addr  text;
  v_alt_hash  text;
  v_alt_needs text;
  v_found     boolean := false;
  v_note      text;
  v_tz        text;
  v_nb        timestamptz;
  v_max       integer;
  v_sandbox   boolean;
  v_salt      text;
begin
  if new.kind_id is null or new.kind_id = 'inapp' then
    return new;
  end if;
  if not (new.state = 'queued'
          or (new.state = 'suppressed' and new.detail = 'No gateway is connected for ' || new.kind_id)) then
    return new;
  end if;

  begin
    select k.needs, k.label into v_needs, v_label from public.notification_kinds k where k.id = v_kind;
    if v_needs is null or v_needs = 'none' then
      return new;
    end if;

    /* 1. The class: the rule's, or transactional when there is no rule. */
    /* Always run, so the record is assigned (nulls when there is no rule). */
    select r.name, r.class, r.mandatory, r.enabled, r.kinds into v_rule
      from public.notification_rules r where r.id = new.rule_id;
    v_has_rule := found;
    if v_has_rule then
      v_class := v_rule.class;
      v_mand := v_rule.mandatory;
    else
      v_class := 'transactional';
    end if;
    new.class := v_class;

    if v_has_rule and not v_rule.enabled then
      new.state := 'suppressed';
      new.detail := 'The rule "' || v_rule.name || '" is switched off. Nothing was sent.';
      return new;
    end if;

    /* 2. Consent: the recipient's preference for this rule, read as
       run_reminders reads it. */
    select p.enabled, p.kinds, p.consented_at into v_pref
      from public.notification_preferences p
     where p.rule_id = new.rule_id
       and ((new.user_id is not null and p.user_id = new.user_id)
            or (new.partner_id is not null and p.scope = 'partner' and p.partner_id = new.partner_id))
     order by (p.scope = 'user') desc, p.id
     limit 1;
    v_has_pref := found;

    if v_class = 'marketing'
       and not (v_has_pref and v_pref.enabled and v_kind = any (v_pref.kinds) and v_pref.consented_at is not null) then
      new.state := 'suppressed';
      new.detail := 'Marketing by ' || v_label || ' needs the recipient''s dated consent, and there is none.';
      return new;
    end if;
    if v_has_pref and not v_mand then
      if not v_pref.enabled then
        new.state := 'suppressed';
        new.detail := 'The recipient switched "' || v_rule.name || '" off.';
        return new;
      end if;
      if not (v_kind = any (v_pref.kinds)) then
        new.state := 'suppressed';
        new.detail := 'The recipient chose not to get "' || v_rule.name || '" by ' || v_label || '.';
        return new;
      end if;
    end if;

    /* 3. The gateway. A gateway the writer named, of this kind and enabled,
       is kept (a test send goes through that gateway only). */
    v_dest := coalesce(new.destination, public.recipient_market(new.user_id, new.partner_id));
    if new.channel_id is not null
       and exists (select 1 from public.operator_channels oc where oc.id = new.channel_id and oc.kind = v_kind and oc.enabled) then
      v_ch := new.channel_id;
    else
      v_ch := public.notify_pick_channel(v_kind, v_dest);
    end if;
    if v_ch is null then
      new.state := 'suppressed';
      new.channel_id := null;
      new.detail := 'No connected gateway for ' || v_kind || ' to ' || coalesce(v_dest, 'this destination');
      return new;
    end if;

    /* 4. The address, without keeping it. */
    v_addr := public.notify_address_raw(v_kind, new.user_id, new.partner_id);
    if v_addr is null then
      new.state := 'suppressed';
      new.channel_id := null;
      new.detail := case v_needs when 'phone' then 'No phone number on file'
                                 when 'email' then 'No email address on file'
                                 else 'No device on file: the recipient has not signed in to the app' end;
      return new;
    end if;
    v_salt := public.notify_salt('notify_address_salt');
    v_hash := public.notify_address_hash_with(v_salt, v_needs, v_addr);

    /* Opt-outs. A non-mandatory row is not sent; a mandatory one is moved to
       the recipient's next chosen kind, or in-app, never silenced. */
    select o.created_at, o.source into v_opt
      from public.notification_optouts o
     where o.address_hash = v_hash and o.kind_id = v_kind
       and (o.scope = 'all_non_mandatory' or (o.scope = 'marketing' and v_class = 'marketing'))
     order by o.created_at
     limit 1;
    if found then
      if not v_mand then
        new.state := 'suppressed';
        new.channel_id := null;
        new.detail := v_label || ' stopped by the recipient on ' || to_char(v_opt.created_at, 'DD Mon YYYY') || '.';
        return new;
      end if;
      for v_alt in
        select u.k from unnest(case when v_has_pref then v_pref.kinds else v_rule.kinds end) with ordinality as u(k, n)
         where u.k <> v_kind and u.k <> 'inapp'
         order by u.n
      loop
        v_alt_ch := public.notify_pick_channel(v_alt, v_dest);
        if v_alt_ch is null then
          continue;
        end if;
        v_alt_addr := public.notify_address_raw(v_alt, new.user_id, new.partner_id);
        if v_alt_addr is null then
          continue;
        end if;
        select k.needs into v_alt_needs from public.notification_kinds k where k.id = v_alt;
        v_alt_hash := public.notify_address_hash_with(v_salt, v_alt_needs, v_alt_addr);
        if exists (select 1 from public.notification_optouts o
                    where o.address_hash = v_alt_hash and o.kind_id = v_alt and o.scope = 'all_non_mandatory') then
          continue;
        end if;
        v_found := true;
        exit;
      end loop;
      if v_found then
        select k.max_chars into v_max from public.notification_kinds k where k.id = v_alt;
        v_note := v_label || ' stopped by the recipient on ' || to_char(v_opt.created_at, 'DD Mon') || '; sent by '
                  || (select k.label from public.notification_kinds k where k.id = v_alt) || ' instead';
        v_kind := v_alt;
        v_needs := v_alt_needs;
        v_ch := v_alt_ch;
        v_addr := v_alt_addr;
        v_hash := v_alt_hash;
        if v_max is not null then
          new.body := left(new.body, v_max);
        end if;
      else
        new.kind_id := 'inapp';
        new.channel_id := null;
        new.body := left(new.body, 240);
        new.state := 'delivered';
        new.detail := v_label || ' stopped by the recipient on ' || to_char(v_opt.created_at, 'DD Mon') || '; sent in-app instead';
        return new;
      end if;
    end if;

    /* 5. Quiet hours; 6. the time to live. */
    v_tz := public.notify_recipient_tz(new.user_id, new.partner_id, v_dest);
    v_nb := public.notify_quiet_until(v_class, v_kind, v_dest, v_tz, now());
    select oc.mode = 'sandbox' into v_sandbox from public.operator_channels oc where oc.id = v_ch;

    /* 7, 8. The hash and hint; queued. */
    new.kind_id := v_kind;
    new.channel_id := v_ch;
    new.destination := v_dest;
    new.address_hash := v_hash;
    new.address_hint := public.notify_address_hint(v_needs, v_addr);
    new.sandbox := coalesce(v_sandbox, false);
    new.not_before := v_nb;
    new.next_attempt_at := coalesce(v_nb, now());
    new.expires_at := coalesce(v_nb, now()) + case when v_class = 'marketing' then interval '12 hours' else interval '24 hours' end;
    new.attempts := 0;
    new.lease_until := null;
    new.state := 'queued';
    new.detail := nullif(concat_ws('. ', v_note,
                    case when v_nb is not null then 'Held for quiet hours until ' || to_char(v_nb at time zone v_tz, 'HH24:MI') end), '');
    return new;
  exception when others then
    new.channel_id := null;
    new.kind_id := v_o_kind;
    new.body := v_o_body;
    new.destination := v_o_dest;
    new.address_hash := null;
    new.address_hint := null;
    new.sandbox := false;
    new.state := 'suppressed';
    new.detail := left('Not routed: ' || sqlerrm, 500);
    return new;
  end;
end rt $$;

revoke all on function public.notification_route() from public, anon, authenticated;

drop trigger if exists notification_route on public.notification_log;
create trigger notification_route
  before insert on public.notification_log
  for each row execute function public.notification_route();

/* ============================================ 8. dispatch, for the HTTP side === */

/* The payload of one message, built at send time and never stored: the
   address (read through the `_protected` views as the service role), the
   sender, subject and body, WhatsApp's approved template with its
   parameters, and the idempotency key (the log id). Nothing is written back. */
create or replace function public.notify_payload_core(p_log text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<pl>>
declare
  l      record;
  g      record;
  v_wat  text;
  v_wal  text;
  v_wap  text[];
  v_wab  text;
  v_addr text;
  v_wa   jsonb;
  v_err  text;
  v_try  integer;
begin
  select x.id, x.kind_id, x.channel_id, x.user_id, x.partner_id, x.rule_id, x.subject, x.body, x.sandbox, x.class,
         x.requeued_at
    into l from public.notification_log x where x.id = p_log;
  if not found then
    raise exception 'There is no message %.', p_log;
  end if;
  select oc.sender, oc.adapter, oc.mode, ci.endpoint, ci.port, ci.auth_user, ci.sender_ref, ci.timeout_ms
    into g
    from public.operator_channels oc left join public.channel_integration ci on ci.channel_id = oc.id
   where oc.id = l.channel_id;
  v_addr := public.notify_address_raw(l.kind_id, l.user_id, l.partner_id);
  if v_addr is null then
    v_err := 'The address is no longer on file';
  end if;
  /* The send this payload is for. An attempt lost to a lapsed lease did not
     report back, so the next send reuses its key: a provider that honours
     idempotency keys (Twilio) then refuses the duplicate. */
  select count(*) + 1 into v_try from public.notification_attempts a
   where a.log_id = l.id and coalesce(a.provider_code, '') <> 'lease_lapsed'
     and a.at > coalesce(l.requeued_at, '-infinity'::timestamptz);
  if l.kind_id = 'whatsapp' then
    select tt.wa_template, tt.wa_language, tt.wa_params, tt.body into v_wat, v_wal, v_wap, v_wab
      from public.notify_template_of(l.id, l.rule_id, 'whatsapp') tt;
    if v_wat is null then
      /* The sandbox simulates without one; a live gateway never sends free-form. */
      if not l.sandbox then
        v_err := coalesce(v_err, 'No approved WhatsApp template');
      end if;
    else
      v_wa := jsonb_build_object('template', v_wat, 'language', coalesce(v_wal, 'en'),
                'params', to_jsonb(coalesce(public.notify_wa_params(v_wab, l.body, v_wap), array[]::text[])));
      if public.notify_wa_params(v_wab, l.body, v_wap) is null then
        v_err := coalesce(v_err, 'The WhatsApp template''s parameters could not be read from the message');
      end if;
    end if;
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'log_id', l.id, 'idempotency_key', l.id || ':' || v_try, 'attempt', v_try, 'kind', l.kind_id, 'class', l.class,
    'channel_id', l.channel_id, 'adapter', g.adapter, 'endpoint', g.endpoint, 'port', g.port,
    'auth_user', g.auth_user, 'sender', coalesce(g.sender_ref, g.sender), 'timeout_ms', g.timeout_ms,
    'address', v_addr,
    /* A push lands on a lock screen and an open topic: it says only that
       there is something to read, never what (defence in depth). */
    'subject', case when l.kind_id = 'push' then 'Aventa' else l.subject end,
    'body', case when l.kind_id = 'push' then 'You have an update in Aventa. Open the app to read it.' else l.body end,
    'whatsapp', v_wa,
    'sandbox', l.sandbox, 'error', v_err));
end pl $$;

revoke all on function public.notify_payload_core(text) from public, anon, authenticated;

create or replace function public.notify_outbound_payload(p_log text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<op>>
declare
  v_p jsonb;
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the notification dispatcher builds a payload.';
  end if;
  v_p := public.notify_payload_core(p_log);
  return v_p;
end op $$;

revoke all on function public.notify_outbound_payload(text) from public, anon, authenticated;
grant execute on function public.notify_outbound_payload(text) to service_role;

/* Claim the due messages of live gateways under a two-minute lease (skip
   locked, so two dispatchers never send a row twice), transactional first
   and then oldest; and the provider pings the connection test queued. A row
   on a gateway whose circuit is open moves to its verified failover first.
   Sandbox rows are never here: the tick answers them in the database. */
create or replace function public.notify_due_core(p_limit integer default 25, p_only text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<nd>>
declare
  v_msgs  jsonb;
  v_pings jsonb;
begin
  /* A row on a gateway that is disabled, or whose circuit is open, moves to
     that gateway's failover when it is enabled, live, verified and closed;
     otherwise it waits, queued. */
  update public.notification_log l
     set channel_id = ci.failover_id,
         detail = 'Moved to ' || fo.name || ': ' || oc.name
                  || case when oc.enabled then ' has its circuit open' else ' is disabled' end
    from public.channel_integration ci
    join public.operator_channels oc on oc.id = ci.channel_id
    left join public.notify_gateway_state gs on gs.channel_id = ci.channel_id
    join public.operator_channels fo on fo.id = ci.failover_id
    join public.channel_integration fi on fi.channel_id = fo.id
    left join public.notify_gateway_state fs on fs.channel_id = fo.id
   where l.channel_id = ci.channel_id and l.state = 'queued' and not l.sandbox
     and (not oc.enabled or gs.circuit_opened_at is not null)
     and fo.enabled and fo.mode = 'live' and fo.kind = l.kind_id and fi.status = 'verified' and fs.circuit_opened_at is null
     and (p_only is null or l.id = p_only);

  /* At most 25 a call; the lease outlasts the dispatcher's time budget (50 s)
     plus twice the gateway's timeout, so a row still in flight is not handed
     to a second run. */
  with c as (
    select l.id, ci.timeout_ms
      from public.notification_log l
      join public.operator_channels oc on oc.id = l.channel_id
      join public.channel_integration ci on ci.channel_id = l.channel_id
      left join public.notify_gateway_state gs on gs.channel_id = l.channel_id
     where l.state = 'queued' and not l.sandbox and oc.mode = 'live' and oc.enabled
       and ci.status <> 'not_configured' and gs.circuit_opened_at is null
       and (p_only is null or l.id = p_only)
       and coalesce(l.not_before, '-infinity'::timestamptz) <= now()
       and coalesce(l.next_attempt_at, '-infinity'::timestamptz) <= now()
       and (l.expires_at is null or l.expires_at > now())
     order by (l.class = 'transactional') desc nulls last, l.sent_at
     limit least(greatest(coalesce(p_limit, 25), 1), 25)
     for update of l skip locked
  ), u as (
    update public.notification_log l
       set state = 'sending',
           lease_until = now() + greatest(interval '120 seconds',
                                          interval '50 seconds' + make_interval(secs => 2 * coalesce(c.timeout_ms, 10000) / 1000.0))
      from c where l.id = c.id
    returning l.id, l.channel_id, l.kind_id, l.attempts
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'channel_id', u.channel_id, 'kind', u.kind_id,
                                               'adapter', oc.adapter, 'attempts', u.attempts) order by u.id), '[]'::jsonb)
    into v_msgs
    from u join public.operator_channels oc on oc.id = u.channel_id;

  if p_only is null then
    with p as (
      update public.notify_gateway_state gs
         set ping_requested_at = null, ping_sent_at = now(), updated_at = now()
        from public.operator_channels oc
       where oc.id = gs.channel_id and oc.mode = 'live' and oc.enabled and gs.ping_requested_at is not null
      returning gs.channel_id, oc.adapter
    )
    select coalesce(jsonb_agg(jsonb_build_object('channel_id', p.channel_id, 'adapter', p.adapter)), '[]'::jsonb)
      into v_pings from p;
  end if;

  return jsonb_build_object('messages', v_msgs, 'pings', coalesce(v_pings, '[]'::jsonb));
end nd $$;

revoke all on function public.notify_due_core(integer, text) from public, anon, authenticated;

create or replace function public.notify_due(p_limit integer default 25, p_only text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<du>>
declare
  v_r jsonb;
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the notification dispatcher reads the queue.';
  end if;
  v_r := public.notify_due_core(p_limit, p_only);
  return v_r;
end du $$;

revoke all on function public.notify_due(integer, text) from public, anon, authenticated;
grant execute on function public.notify_due(integer, text) to service_role;

/* Claims the dispatcher did not get to before its time budget ran out go
   back to the queue at once, with no attempt counted. */
create or replace function public.notify_release(p_ids text[])
returns integer language plpgsql volatile security definer set search_path = public as $$
<<rl>>
declare
  v_n integer;
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the notification dispatcher hands claims back.';
  end if;
  update public.notification_log l set state = 'queued', lease_until = null
   where l.state = 'sending' and l.id = any (coalesce(p_ids, array[]::text[]));
  get diagnostics v_n = row_count;
  return v_n;
end rl $$;

revoke all on function public.notify_release(text[]) from public, anon, authenticated;
grant execute on function public.notify_release(text[]) to service_role;

/* What one attempt came to. Success: `sent` (push: `delivered` on
   acceptance, FCM having no device receipt). A permanent failure: `failed`
   at once with the provider's reason (Twilio 21610 also writes an opt-out).
   A transient one: queued again after 1, 5, 30 and 120 minutes (one tick in
   the sandbox); after the gateway's retry_attempts on one gateway the row
   moves to its verified failover with a closed circuit, and the count starts
   again there; the 5th attempt in all is the last. Ten failed attempts in
   five minutes on a gateway open its circuit. */
create or replace function public.notify_mark_sent_core(p_log text, p_ok boolean, p_http integer, p_provider_message_id text,
                                                        p_provider_status text, p_permanent boolean, p_error text,
                                                        p_cost numeric default null, p_cost_currency text default null,
                                                        p_ms integer default null)
returns text language plpgsql volatile security definer set search_path = public as $$
<<mk>>
declare
  l        record;
  v_n      integer;
  v_no     integer;
  v_on_gw  integer;
  v_limit  integer;
  v_fo     text;
  v_to     text;
  v_note   text;
  v_delay  interval;
  v_fails  integer;
  v_cur    text := case when upper(btrim(coalesce(p_cost_currency, ''))) ~ '^[A-Z]{3}$' then upper(btrim(p_cost_currency)) end;
begin
  select x.id, x.state, x.kind_id, x.channel_id, x.attempts, x.sandbox, x.address_hash, x.address_hint, x.detail, x.requeued_at
    into l from public.notification_log x where x.id = p_log for update;
  if not found then
    raise exception 'There is no message %.', p_log;
  end if;
  if l.state not in ('queued', 'sending') then
    return l.state;
  end if;
  /* Provider text can name the number or the address: never stored as it came. */
  p_error := public.notify_scrub(p_error);

  select count(*) + 1 into v_no from public.notification_attempts a where a.log_id = p_log;
  insert into public.notification_attempts (log_id, attempt_no, channel_id, ms, http_status, provider_code, error, permanent, ok, sandbox)
  values (p_log, v_no, l.channel_id, p_ms, p_http, left(p_provider_status, 80), left(p_error, 500),
          coalesce(p_permanent, false) and not coalesce(p_ok, false), coalesce(p_ok, false), l.sandbox);
  v_n := l.attempts + 1;

  if coalesce(p_ok, false) then
    update public.notification_log x
       set state = case when l.kind_id = 'push' then 'delivered' else 'sent' end,
           attempts = v_n, dispatched_at = now(),
           delivered_at = case when l.kind_id = 'push' then now() else x.delivered_at end,
           detail = case when l.kind_id = 'push' and l.sandbox then 'Accepted by the sandbox: no device receipt'
                         when l.kind_id = 'push' then 'Accepted by FCM: no device receipt'
                         else null end,
           provider_message_id = coalesce(p_provider_message_id, x.provider_message_id),
           provider_status = p_provider_status, last_http_status = p_http, last_error = null, lease_until = null,
           provider_cost = coalesce(abs(p_cost), x.provider_cost),
           provider_cost_currency = case when p_cost is not null then v_cur else x.provider_cost_currency end
     where x.id = p_log;
    /* A passing attempt closes the circuit. */
    update public.notify_gateway_state gs set circuit_opened_at = null, updated_at = now()
     where gs.channel_id = l.channel_id and gs.circuit_opened_at is not null;
    return case when l.kind_id = 'push' then 'delivered' else 'sent' end;
  end if;

  if coalesce(p_permanent, false) then
    update public.notification_log x
       set state = 'failed', failed_at = now(), attempts = v_n, lease_until = null,
           detail = left(coalesce(nullif(btrim(p_error), ''), 'The provider refused it'), 500),
           last_error = left(p_error, 500), last_http_status = p_http, provider_status = p_provider_status
     where x.id = p_log;
    /* 21610: the recipient replied STOP at the carrier. */
    if p_provider_status = '21610' and l.address_hash is not null then
      insert into public.notification_optouts (address_hash, address_hint, kind_id, scope, source, created_by)
      values (l.address_hash, l.address_hint, l.kind_id, 'all_non_mandatory', 'provider', 'Carrier (STOP)')
      on conflict (address_hash, kind_id, scope) do nothing;
    end if;
    return 'failed';
  end if;

  /* The circuit: ten failed attempts on this gateway in five minutes, since
     its last success. */
  select count(*) into v_fails
    from public.notification_attempts a
   where a.channel_id = l.channel_id and not a.ok and a.at > now() - interval '5 minutes'
     and a.at > coalesce((select max(b.at) from public.notification_attempts b where b.channel_id = l.channel_id and b.ok),
                         '-infinity'::timestamptz);
  if v_fails >= 10 and not l.sandbox then
    insert into public.notify_gateway_state (channel_id, circuit_opened_at, updated_at)
    values (l.channel_id, now(), now())
    on conflict (channel_id) do update set circuit_opened_at = coalesce(notify_gateway_state.circuit_opened_at, now()), updated_at = now();
    begin
      update public.channel_integration ci
         set status = 'failing', last_test_note = 'Circuit open: ten failed attempts in five minutes'
       where ci.channel_id = l.channel_id and ci.status = 'verified';
    exception when others then
      raise warning 'Messaging: the circuit on % is open, but its integration record could not say so: %', l.channel_id, sqlerrm;
    end;
  end if;

  if v_n >= 5 then
    update public.notification_log x
       set state = 'failed', failed_at = now(), attempts = v_n, lease_until = null,
           detail = left('Not sent after 5 attempts: ' || coalesce(p_error, 'the provider did not answer'), 500),
           last_error = left(p_error, 500), last_http_status = p_http, provider_status = p_provider_status
     where x.id = p_log;
    return 'failed';
  end if;

  select count(*) into v_on_gw from public.notification_attempts a
   where a.log_id = p_log and a.channel_id = l.channel_id and a.at > coalesce(l.requeued_at, '-infinity'::timestamptz);
  select greatest(coalesce(ci.retry_attempts, 2), 1), ci.failover_id into v_limit, v_fo
    from public.channel_integration ci where ci.channel_id = l.channel_id;
  v_to := l.channel_id;
  if v_on_gw >= coalesce(v_limit, 2) and v_fo is not null
     and exists (select 1 from public.operator_channels oc
                   join public.channel_integration fi on fi.channel_id = oc.id
                   left join public.notify_gateway_state fs on fs.channel_id = oc.id
                  where oc.id = v_fo and oc.enabled and oc.kind = l.kind_id and fi.status = 'verified'
                    and fs.circuit_opened_at is null
                    and oc.mode = (select c.mode from public.operator_channels c where c.id = l.channel_id)) then
    v_to := v_fo;
    v_note := format('Moved from %s to %s after %s attempts',
                     (select c.name from public.operator_channels c where c.id = l.channel_id),
                     (select c.name from public.operator_channels c where c.id = v_fo), v_on_gw);
  end if;
  v_delay := case when l.sandbox then interval '0 minutes' else public.notify_retry_delay(v_n) end;
  update public.notification_log x
     set state = 'queued', attempts = v_n, channel_id = v_to, next_attempt_at = now() + v_delay, lease_until = null,
         last_error = left(p_error, 500), last_http_status = p_http, provider_status = p_provider_status,
         detail = coalesce(v_note, x.detail)
   where x.id = p_log;
  return 'queued';
end mk $$;

revoke all on function public.notify_mark_sent_core(text, boolean, integer, text, text, boolean, text, numeric, text, integer)
  from public, anon, authenticated;

create or replace function public.notify_mark_sent(p_log text, p_ok boolean, p_http integer, p_provider_message_id text,
                                                   p_provider_status text, p_permanent boolean, p_error text,
                                                   p_cost numeric default null, p_cost_currency text default null,
                                                   p_ms integer default null)
returns text language plpgsql volatile security definer set search_path = public as $$
<<ms>>
declare
  v_s text;
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the notification dispatcher marks a message sent.';
  end if;
  v_s := public.notify_mark_sent_core(p_log, p_ok, p_http, p_provider_message_id, p_provider_status, p_permanent, p_error,
                                      p_cost, p_cost_currency, p_ms);
  return v_s;
end ms $$;

revoke all on function public.notify_mark_sent(text, boolean, integer, text, text, boolean, text, numeric, text, integer)
  from public, anon, authenticated;
grant execute on function public.notify_mark_sent(text, boolean, integer, text, text, boolean, text, numeric, text, integer)
  to service_role;

/* A provider ping's answer: the only thing that verifies a live gateway. */
create or replace function public.notify_mark_ping(p_channel text, p_ok boolean, p_ms integer, p_http integer, p_error text)
returns text language plpgsql volatile security definer set search_path = public as $$
<<mp>>
declare
  v_detail text;
  v_status text;
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the notification dispatcher records a ping.';
  end if;
  if not exists (select 1 from public.operator_channels oc where oc.id = p_channel) then
    raise exception 'There is no gateway %.', p_channel;
  end if;
  v_detail := case when p_ok then format('Provider answered the ping (HTTP %s)', coalesce(p_http, 200))
                   else left('Provider ping failed: ' || coalesce(public.notify_scrub(p_error), 'no answer') || coalesce(format(' (HTTP %s)', p_http), ''), 500) end;
  insert into public.channel_test (id, channel_id, ran_by, ok, ms, detail, checks)
  values ('CT-' || to_char(now(), 'YYYYMMDDHH24MISS') || '-' || upper(substr(md5(p_channel || random()::text), 1, 4)),
          p_channel, 'Provider ping', coalesce(p_ok, false), case when p_ok then greatest(coalesce(p_ms, 0), 0) end, v_detail,
          jsonb_build_array(v_detail));
  update public.notify_gateway_state gs set ping_sent_at = null, updated_at = now() where gs.channel_id = p_channel;
  begin
    perform set_config('aventa.notify_verify', 'on', true);
    update public.channel_integration ci
       set status = case when p_ok then 'verified' else 'failing' end, last_test_at = now(),
           last_test_ms = case when p_ok then greatest(coalesce(p_ms, 0), 0) end, last_test_note = v_detail
     where ci.channel_id = p_channel
    returning ci.status into v_status;
    perform set_config('aventa.notify_verify', 'off', true);
  exception when others then
    perform set_config('aventa.notify_verify', 'off', true);
    raise warning 'Messaging: the ping of % was recorded, but its integration record refused the result: %', p_channel, sqlerrm;
  end;
  return coalesce(v_status, case when p_ok then 'verified' else 'failing' end);
end mp $$;

revoke all on function public.notify_mark_ping(text, boolean, integer, integer, text) from public, anon, authenticated;
grant execute on function public.notify_mark_ping(text, boolean, integer, integer, text) to service_role;

/* =================================================== 9. receipts === */

/* One mapped receipt: {event_id, provider_message_id, status, at, cost,
   cost_currency, error, error_code}. A repeat is `duplicate`; a move
   backwards is `stale` (failed may follow sent, never delivered or read); an
   unknown message is `unmatched`; a word with no mapping is `unmapped`. */
create or replace function public.notify_ingest_receipt_core(p_channel text, p_receipt jsonb)
returns text language plpgsql volatile security definer set search_path = public as $$
<<ir>>
declare
  v_pmid    text := nullif(btrim(p_receipt ->> 'provider_message_id'), '');
  v_ps      text := nullif(btrim(p_receipt ->> 'status'), '');
  v_event   text := nullif(btrim(p_receipt ->> 'event_id'), '');
  v_at      timestamptz := coalesce(public.notify_ts(p_receipt ->> 'at'), now());
  v_cost    numeric;
  v_cur     text := case when upper(btrim(coalesce(p_receipt ->> 'cost_currency', ''))) ~ '^[A-Z]{3}$'
                         then upper(btrim(p_receipt ->> 'cost_currency')) end;
  v_err     text := public.notify_scrub(nullif(btrim(p_receipt ->> 'error'), ''));
  v_rid     bigint;
  v_adapter text;
  v_to      text;
  l         record;
  v_out     text;
begin
  begin
    v_cost := abs(nullif(btrim(p_receipt ->> 'cost'), '')::numeric);
  exception when others then
    v_cost := null;
  end;
  v_event := coalesce(v_event, coalesce(v_pmid, '?') || ':' || coalesce(v_ps, '?'));
  insert into public.notification_receipts (channel_id, event_id, provider_message_id, provider_status, outcome, at, cost, cost_currency, error)
  values (p_channel, left(v_event, 200), v_pmid, left(v_ps, 80), 'unmatched', v_at, v_cost, case when v_cost is not null then v_cur end, left(v_err, 500))
  on conflict (channel_id, event_id) do nothing
  returning id into v_rid;
  if v_rid is null then
    update public.notification_receipts r set duplicates = r.duplicates + 1
     where r.channel_id = p_channel and r.event_id = left(v_event, 200);
    return 'duplicate';
  end if;
  insert into public.notify_gateway_state (channel_id, last_receipt_at, updated_at) values (p_channel, now(), now())
  on conflict (channel_id) do update set last_receipt_at = now(), updated_at = now();

  select oc.adapter into v_adapter from public.operator_channels oc where oc.id = p_channel;
  select x.id, x.state, x.kind_id, x.address_hash, x.address_hint into l
    from public.notification_log x
   where x.channel_id = p_channel and x.provider_message_id = v_pmid
   order by x.sent_at desc limit 1
   for update;
  if v_pmid is null or not found then
    return 'unmatched';
  end if;
  select m.status into v_to from public.notify_status_map m
   where m.adapter = coalesce(v_adapter, '') and lower(m.provider_status) = lower(coalesce(v_ps, ''));
  if v_to is null then
    update public.notification_receipts r set outcome = 'unmapped', log_id = l.id where r.id = v_rid;
    return 'unmapped';
  end if;

  if l.state in ('failed', 'suppressed') then
    v_out := 'stale';
  elsif v_to = 'failed' then
    v_out := case when public.notify_state_rank(l.state) >= 3 then 'stale' else 'applied' end;
  elsif public.notify_state_rank(v_to) <= public.notify_state_rank(l.state) then
    v_out := 'stale';
  else
    v_out := 'applied';
  end if;

  if v_out = 'applied' then
    update public.notification_log x
       set state = v_to, provider_status = left(v_ps, 80), lease_until = null,
           delivered_at = case when v_to in ('delivered', 'read') then coalesce(x.delivered_at, v_at) else x.delivered_at end,
           read_at = case when v_to = 'read' then v_at else x.read_at end,
           failed_at = case when v_to = 'failed' then v_at else x.failed_at end,
           detail = case when v_to = 'failed'
                         then left(coalesce(v_err, 'The carrier reported it undeliverable (' || coalesce(v_ps, '?') || ')'), 500)
                         else x.detail end,
           provider_cost = coalesce(v_cost, x.provider_cost),
           provider_cost_currency = case when v_cost is not null then v_cur else x.provider_cost_currency end
     where x.id = l.id;
  end if;
  if p_receipt ->> 'error_code' = '21610' and l.address_hash is not null then
    insert into public.notification_optouts (address_hash, address_hint, kind_id, scope, source, created_by)
    values (l.address_hash, l.address_hint, l.kind_id, 'all_non_mandatory', 'provider', 'Carrier (STOP)')
    on conflict (address_hash, kind_id, scope) do nothing;
  end if;
  update public.notification_receipts r set outcome = v_out, mapped_status = v_to, log_id = l.id where r.id = v_rid;
  return v_out;
end ir $$;

revoke all on function public.notify_ingest_receipt_core(text, jsonb) from public, anon, authenticated;

create or replace function public.notify_ingest_receipt(p_channel text, p_receipt jsonb)
returns text language plpgsql volatile security definer set search_path = public as $$
<<ie>>
declare
  v_s text;
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the notification webhook records a receipt.';
  end if;
  v_s := public.notify_ingest_receipt_core(p_channel, p_receipt);
  return v_s;
end ie $$;

revoke all on function public.notify_ingest_receipt(text, jsonb) from public, anon, authenticated;
grant execute on function public.notify_ingest_receipt(text, jsonb) to service_role;

/* A webhook whose signature did not match: counted, nothing else written. */
create or replace function public.notify_webhook_rejected(p_channel text)
returns void language plpgsql volatile security definer set search_path = public as $$
<<wr>>
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the notification webhook counts a refusal.';
  end if;
  if exists (select 1 from public.operator_channels oc where oc.id = p_channel) then
    insert into public.notify_gateway_state (channel_id, webhook_rejected, webhook_rejected_at, updated_at)
    values (p_channel, 1, now(), now())
    on conflict (channel_id) do update
      set webhook_rejected = notify_gateway_state.webhook_rejected + 1, webhook_rejected_at = now(), updated_at = now();
  end if;
end wr $$;

revoke all on function public.notify_webhook_rejected(text) from public, anon, authenticated;
grant execute on function public.notify_webhook_rejected(text) to service_role;

/* ============================================== 10. the sandbox, the tick === */

/* The two digits a sandbox outcome is chosen by: a phone's last two, or the
   digits that end an email's local part (demo13@…). */
create or replace function public.notify_sandbox_digits(p_address text)
returns text language sql immutable set search_path = public as $$
  select case
    when p_address is null then null
    when position('@' in p_address) > 0 then substring(split_part(p_address, '@', 1) from '([0-9]{2})$')
    else right(regexp_replace(p_address, '[^0-9]', '', 'g'), 2) end
$$;

revoke all on function public.notify_sandbox_digits(text) from public, anon;
grant execute on function public.notify_sandbox_digits(text) to authenticated;

/* Answer one sandbox row the way a provider would, one step per call, feeding
   receipts through notify_ingest_receipt like the webhook. 13: a permanent
   failure. 77: two transient failures, then success. Anything else: sent,
   then delivered, then (WhatsApp) read. Push is accepted and delivered. */
create or replace function public.notify_sandbox_run(p_log text)
returns text language plpgsql volatile security definer set search_path = public as $$
<<sb>>
declare
  l        record;
  v_p      jsonb;
  v_digits text;
  v_s      text;
begin
  select x.id, x.state, x.kind_id, x.channel_id, x.sandbox, x.attempts, x.read_at
    into l from public.notification_log x where x.id = p_log for update;
  if not found or not l.sandbox then
    return 'not_sandbox';
  end if;

  if l.state = 'queued' then
    v_p := public.notify_payload_core(p_log);
    v_digits := public.notify_sandbox_digits(v_p ->> 'address');
    if v_p ->> 'address' is null then
      v_s := public.notify_mark_sent_core(p_log, false, 0, null, 'no_address', true, 'Sandbox: the address is no longer on file', null, null, 1);
    elsif v_digits = '13' and l.kind_id <> 'push' then
      v_s := public.notify_mark_sent_core(p_log, false, 400, null, 'unreachable', true, 'Sandbox: number not reachable', null, null, 12);
    elsif v_digits = '77' and l.attempts < 2 and l.kind_id <> 'push' then
      v_s := public.notify_mark_sent_core(p_log, false, 503, null, 'timeout', false, 'Sandbox: simulated timeout', null, null, 3000);
    else
      v_s := public.notify_mark_sent_core(p_log, true, 202, 'sbx-' || p_log, 'accepted', false, null, null, null,
                                          20 + abs(hashtext(p_log)) % 180);
      if l.kind_id = 'whatsapp' and v_p -> 'whatsapp' is null then
        update public.notification_log x
           set detail = 'Sandbox: no approved WhatsApp template; a live gateway would refuse this'
         where x.id = p_log;
      end if;
    end if;
    return v_s;
  end if;

  if l.state = 'sent' then
    v_s := public.notify_ingest_receipt_core(l.channel_id, jsonb_build_object(
             'event_id', 'sbx-' || p_log || '-delivered', 'provider_message_id', 'sbx-' || p_log,
             'status', 'delivered', 'at', now()));
    return v_s;
  end if;

  if l.state = 'delivered' and l.kind_id = 'whatsapp' and l.read_at is null then
    v_s := public.notify_ingest_receipt_core(l.channel_id, jsonb_build_object(
             'event_id', 'sbx-' || p_log || '-read', 'provider_message_id', 'sbx-' || p_log,
             'status', 'read', 'at', now()));
    return v_s;
  end if;
  return l.state;
end sb $$;

revoke all on function public.notify_sandbox_run(text) from public, anon, authenticated;

/* The database tick, every minute (pg_cron 'notify-tick'): lapsed leases back
   to queued; rows past their time to live failed; due sandbox rows answered
   one step each; circuits closed after five minutes. Idempotent, needs no
   key, and one at a time (an advisory lock). */
create or replace function public.notify_tick()
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<tk>>
declare
  v_lease   integer := 0;
  v_expired integer := 0;
  v_sbx     integer := 0;
  v_err     integer := 0;
  v_closed  integer := 0;
  v_id      text;
  v_s       text;
begin
  if not public.notify_is_service() then
    raise exception using errcode = '42501', message = 'Only the schedule runs the notification tick.';
  end if;
  if not pg_try_advisory_xact_lock(hashtext('notify_tick')) then
    return jsonb_build_object('skipped', true);
  end if;

  /* A lapsed lease is an attempt the dispatcher never reported: it counts,
     so a crashing dispatcher cannot resend for ever. */
  for v_id in
    select x.id from public.notification_log x where x.state = 'sending' and x.lease_until < now() order by x.lease_until limit 500
  loop
    begin
      v_s := public.notify_mark_sent_core(v_id, false, 0, null, 'lease_lapsed', false,
                                          'The dispatcher did not report back before its lease lapsed', null, null, null);
      v_lease := v_lease + 1;
    exception when others then
      v_err := v_err + 1;
      raise warning 'Messaging: a lapsed lease on % could not be put back (% %)', v_id, sqlerrm, sqlstate;
    end;
  end loop;

  update public.notification_log x
     set state = 'failed', failed_at = now(), lease_until = null,
         detail = format('Not sent within its time to live (%s h)', case when x.class = 'marketing' then 12 else 24 end)
   where x.state = 'queued' and x.expires_at < now();
  get diagnostics v_expired = row_count;

  for v_id in
    select x.id from public.notification_log x
     where x.sandbox
       and ((x.state = 'queued' and coalesce(x.next_attempt_at, '-infinity'::timestamptz) <= now()
                                and coalesce(x.not_before, '-infinity'::timestamptz) <= now())
            or x.state = 'sent'
            or (x.state = 'delivered' and x.kind_id = 'whatsapp' and x.read_at is null))
     order by x.sent_at
     limit 500
  loop
    begin
      v_s := public.notify_sandbox_run(v_id);
      v_sbx := v_sbx + 1;
    exception when others then
      v_err := v_err + 1;
      raise warning 'Messaging: the sandbox could not answer % (% %)', v_id, sqlerrm, sqlstate;
    end;
  end loop;

  update public.notify_gateway_state gs set circuit_opened_at = null, updated_at = now()
   where gs.circuit_opened_at < now() - interval '5 minutes';
  get diagnostics v_closed = row_count;
  if v_closed > 0 then
    begin
      perform set_config('aventa.notify_verify', 'on', true);
      update public.channel_integration ci set status = 'verified', last_test_note = 'Circuit closed after five minutes; trying again'
       where ci.status = 'failing' and ci.last_test_note like 'Circuit open%'
         and not exists (select 1 from public.notify_gateway_state gs where gs.channel_id = ci.channel_id and gs.circuit_opened_at is not null);
      perform set_config('aventa.notify_verify', 'off', true);
    exception when others then
      perform set_config('aventa.notify_verify', 'off', true);
      raise warning 'Messaging: a closed circuit could not be written to its integration record: %', sqlerrm;
    end;
  end if;

  return jsonb_build_object('leases', v_lease, 'expired', v_expired, 'sandbox', v_sbx, 'errors', v_err, 'circuits_closed', v_closed);
end tk $$;

revoke all on function public.notify_tick() from public, anon, authenticated;
grant execute on function public.notify_tick() to service_role;

/* ================================================ 11. the operator's calls === */

/* Sandbox or live. Live is refused while a kind an enabled rule uses has no
   verified live gateway, naming each one. */
create or replace function public.save_notify_mode(p_mode text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<sm>>
declare
  v_was     text;
  v_missing text[];
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator changes the delivery mode.';
  end if;
  if p_mode not in ('sandbox', 'live') then
    raise exception 'The delivery mode is sandbox or live, not %.', p_mode;
  end if;
  select s.mode into v_was from public.notify_settings s where s.id;
  if p_mode = 'live' then
    v_missing := public.notify_live_blockers();
    if cardinality(v_missing) > 0 then
      raise exception 'Live mode needs a verified live gateway for every kind an enabled rule uses. Missing: %.',
        array_to_string(v_missing, ', ');
    end if;
  end if;
  insert into public.notify_settings (id, mode, updated_by, updated_at)
  values (true, p_mode, public.requirement_actor(), now())
  on conflict (id) do update set mode = excluded.mode, updated_by = excluded.updated_by, updated_at = now();
  perform public.notify_audit('Delivery mode changed', 'notify_settings', v_was, p_mode,
                              case when p_mode = 'live' then 'warning' else 'info' end);
  return jsonb_build_object('mode', p_mode, 'was', v_was);
end sm $$;

/* The kinds that would stop live mode: used by an enabled rule, with no
   enabled, verified live gateway. */
create or replace function public.notify_live_blockers()
returns text[] language sql stable security definer set search_path = public as $$
  select coalesce(array(
    select distinct k
      from public.notification_rules r, unnest(r.kinds) as k
     where r.enabled and k <> 'inapp'
       and not exists (select 1 from public.operator_channels oc
                         join public.channel_integration ci on ci.channel_id = oc.id
                        where oc.kind = k and oc.mode = 'live' and oc.enabled and ci.status = 'verified')
     order by k), array[]::text[])
$$;

revoke all on function public.save_notify_mode(text) from public, anon, authenticated;
grant execute on function public.save_notify_mode(text) to authenticated;
revoke all on function public.notify_live_blockers() from public, anon, authenticated;

/* A test message through one gateway, to a chosen operator or demo user, no
   fallback. Ten an hour per gateway. A sandbox gateway answers its first
   step at once; a live one is sent by notify-dispatch (on demand). */
create or replace function public.notify_test_send(p_channel text, p_user uuid)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<ts>>
declare
  g       record;
  v_id    text := 'NL-TEST-' || replace(gen_random_uuid()::text, '-', '');
  v_n     integer;
  v_pers  text;
  v_s     text;
  v_state text;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator sends a test message.';
  end if;
  select oc.id, oc.name, oc.kind, oc.mode, oc.enabled into g from public.operator_channels oc where oc.id = p_channel;
  if not found then
    raise exception 'There is no gateway %.', p_channel;
  end if;
  if g.kind is null or g.kind = 'inapp' then
    raise exception '% carries no message kind, so there is nothing to test.', g.name;
  end if;
  if not g.enabled then
    raise exception '% is disabled. Enable it before sending a test.', g.name;
  end if;
  if not exists (select 1 from jsonb_array_elements(public.notify_test_recipients()) r where r ->> 'user_id' = p_user::text) then
    raise exception 'Test messages go only to operator staff or the demo shoppers listed on the screen.';
  end if;
  /* Ten an hour per operator, counted under a lock on their own profile row,
     so two clicks at once cannot both pass. */
  perform 1 from public.profiles p where p.id = auth.uid() for update;
  select count(*) into v_n from public.notification_log x
   where x.ref = 'test-send:' || auth.uid()::text and x.sent_at > now() - interval '1 hour';
  if v_n >= 10 then
    raise exception 'Ten test messages an hour is the limit for each operator. Try again later.';
  end if;
  select p.persona into v_pers from public.profiles p where p.id = p_user;
  if v_pers is null then
    raise exception 'There is no such user to send a test to.';
  end if;

  insert into public.notification_log
    (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id, subject, body, sent_at, state, detail, cost, ref)
  values
    (v_id, null, g.kind, p_channel, v_pers, 'Test recipient', p_user, null, 'Test message from Aventa',
     'This is a test of ' || g.name || ' from the Aventa operator console. No reply is needed.', now(), 'queued', null, 0,
     'test-send:' || auth.uid()::text);

  select x.state into v_state from public.notification_log x where x.id = v_id;
  if v_state = 'queued' and g.mode = 'sandbox' then
    v_s := public.notify_sandbox_run(v_id);
  end if;
  select x.state into v_state from public.notification_log x where x.id = v_id;
  perform public.notify_audit('Test message sent', p_channel, null, format('%s to %s: %s', g.kind, p_user, v_state));
  return jsonb_build_object('log_id', v_id, 'state', v_state, 'sandbox', g.mode = 'sandbox');
end ts $$;

revoke all on function public.notify_test_send(text, uuid) from public, anon, authenticated;
grant execute on function public.notify_test_send(text, uuid) to authenticated;

/* Whom a test can go to: operator staff and the demo shoppers, named without
   their personal data. */
create or replace function public.notify_test_recipients()
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<tr>>
declare
  v_out jsonb;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator picks a test recipient.';
  end if;
  /* Shoppers are read through consumer_profile_protected, like every other
     read of a shopper here; only untagged columns (user_id, customer_id,
     market) are used. The order shown is set by x.o. */
  select coalesce(jsonb_agg(x.j order by x.o, x.l), '[]'::jsonb) into v_out from (
    select jsonb_build_object('user_id', cp.user_id, 'label', 'Shopper ' || cp.customer_id || ' (' || cp.market || ')', 'persona', 'consumer') as j,
           2 as o, cp.customer_id as l
      from (select c.user_id, c.customer_id, c.market from public.consumer_profile_protected c
             where c.user_id is not null order by c.customer_id limit 10) cp
    union all
    select jsonb_build_object('user_id', ou.user_id, 'label', ou.name || ' (' || ou.role_name || ')', 'persona', 'operator'),
           1, ou.name
      from public.operator_users ou where ou.user_id is not null and ou.status = 'active'
  ) x;
  return v_out;
end tr $$;

revoke all on function public.notify_test_recipients() from public, anon, authenticated;
grant execute on function public.notify_test_recipients() to authenticated;

/* "Retry now" on a failed message: re-queued once, audited. */
create or replace function public.retry_notification(p_log text)
returns text language plpgsql volatile security definer set search_path = public as $$
<<rn>>
declare
  l record;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator re-queues a message.';
  end if;
  select x.id, x.state, x.channel_id, x.requeued_at, x.class, x.kind_id, x.rule_id, x.user_id, x.partner_id, x.address_hash
    into l from public.notification_log x where x.id = p_log for update;
  if not found then
    raise exception 'There is no message %.', p_log;
  end if;
  if l.state <> 'failed' or l.channel_id is null then
    raise exception 'Only a failed message that went to a gateway can be retried.';
  end if;
  if l.requeued_at is not null then
    raise exception 'This message was already retried once, on %.', to_char(l.requeued_at, 'DD Mon YYYY HH24:MI');
  end if;
  /* Consent can have changed since it was written. */
  if not coalesce((select r.mandatory from public.notification_rules r where r.id = l.rule_id), false)
     and exists (select 1 from public.notification_optouts o
                  where o.address_hash = l.address_hash and o.kind_id = l.kind_id
                    and (o.scope = 'all_non_mandatory' or (o.scope = 'marketing' and l.class = 'marketing'))) then
    raise exception 'The recipient has since stopped these messages, so it cannot be retried.';
  end if;
  if l.class = 'marketing' and not exists (
       select 1 from public.notification_preferences p
        where p.rule_id = l.rule_id and p.enabled and l.kind_id = any (p.kinds) and p.consented_at is not null
          and ((l.user_id is not null and p.user_id = l.user_id) or (l.partner_id is not null and p.partner_id = l.partner_id))) then
    raise exception 'The recipient''s consent to this marketing message is no longer on file, so it cannot be retried.';
  end if;
  update public.notification_log x
     set state = 'queued', attempts = 0, next_attempt_at = now(), lease_until = null, failed_at = null,
         expires_at = now() + case when l.class = 'marketing' then interval '12 hours' else interval '24 hours' end,
         requeued_at = now(), detail = 'Re-queued by ' || public.requirement_actor(),
         /* A fresh send: the old provider id belongs to the failed one. */
         provider_message_id = null, provider_status = null, dispatched_at = null,
         delivered_at = null, read_at = null, last_http_status = null, last_error = null
   where x.id = p_log;
  perform public.notify_audit('Message re-queued', p_log, 'failed', 'queued');
  return 'queued';
end rn $$;

revoke all on function public.retry_notification(text) from public, anon, authenticated;
grant execute on function public.retry_notification(text) to authenticated;

/* Whether each gateway's keys are actually in Vault: booleans only. */
create or replace function public.notify_key_status()
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<ks>>
declare
  v_out jsonb;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator reads the key status.';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('channel_id', oc.id,
           'api', public.notify_secret_present('notify_' || oc.id || '_api'),
           'webhook', public.notify_secret_present('notify_' || oc.id || '_webhook')) order by oc.sort_order), '[]'::jsonb)
    into v_out from public.operator_channels oc where oc.mode = 'live';
  return v_out;
end ks $$;

revoke all on function public.notify_key_status() from public, anon, authenticated;
grant execute on function public.notify_key_status() to authenticated;

/* Enable or disable a gateway, audited. A disabled gateway's queue moves to
   its failover or waits (notify_due_core). */
create or replace function public.save_gateway_enabled(p_channel text, p_enabled boolean)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<ge>>
declare
  v_name text;
  v_was  boolean;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator enables or disables a gateway.';
  end if;
  select oc.name, oc.enabled into v_name, v_was from public.operator_channels oc where oc.id = p_channel for update;
  if not found then
    raise exception 'There is no gateway %.', p_channel;
  end if;
  update public.operator_channels oc set enabled = coalesce(p_enabled, oc.enabled) where oc.id = p_channel;
  perform public.notify_audit(case when p_enabled then 'Gateway enabled' else 'Gateway disabled' end, p_channel,
                              v_was::text, p_enabled::text, case when p_enabled then 'info' else 'warning' end);
  return jsonb_build_object('channel_id', p_channel, 'name', v_name, 'enabled', p_enabled);
end ge $$;

revoke all on function public.save_gateway_enabled(text, boolean) from public, anon, authenticated;
grant execute on function public.save_gateway_enabled(text, boolean) to authenticated;

create or replace function public.save_quiet_hours(p_market text, p_starts time, p_ends time, p_classes text[])
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<sq>>
declare
  v_before text;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator sets quiet hours.';
  end if;
  if p_starts is null or p_ends is null or p_starts = p_ends then
    raise exception 'Quiet hours need a start and an end that differ.';
  end if;
  if not (coalesce(p_classes, array[]::text[]) <@ array['service', 'marketing']::text[]) then
    raise exception 'Only service and marketing messages are held; transactional ones never are.';
  end if;
  select format('%s–%s %s', q.starts, q.ends, q.classes) into v_before from public.notify_quiet_hours q where q.market = p_market;
  insert into public.notify_quiet_hours (market, starts, ends, classes, updated_by, updated_at)
  values (p_market, p_starts, p_ends, coalesce(p_classes, array[]::text[]), public.requirement_actor(), now())
  on conflict (market) do update set starts = excluded.starts, ends = excluded.ends, classes = excluded.classes,
    updated_by = excluded.updated_by, updated_at = now();
  perform public.notify_audit('Quiet hours saved', p_market, v_before, format('%s–%s %s', p_starts, p_ends, p_classes));
  return jsonb_build_object('market', p_market, 'starts', p_starts, 'ends', p_ends, 'classes', to_jsonb(p_classes));
end sq $$;

revoke all on function public.save_quiet_hours(text, time, time, text[]) from public, anon, authenticated;
grant execute on function public.save_quiet_hours(text, time, time, text[]) to authenticated;

create or replace function public.save_notify_keyword(p_market text, p_word text, p_language text, p_action text,
                                                      p_remove boolean default false)
returns text language plpgsql volatile security definer set search_path = public as $$
<<sk>>
declare
  v_word text := upper(btrim(coalesce(p_word, '')));
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator edits the keywords.';
  end if;
  if v_word = '' then
    raise exception 'Give the word.';
  end if;
  if coalesce(p_remove, false) then
    delete from public.notify_keywords k where k.market = p_market and k.word = v_word;
    perform public.notify_audit('Keyword removed', p_market || ' ' || v_word, null, null);
    return 'removed';
  end if;
  insert into public.notify_keywords (market, word, language, action, updated_by, updated_at)
  values (p_market, v_word, coalesce(nullif(btrim(p_language), ''), 'English'), p_action, public.requirement_actor(), now())
  on conflict (market, word) do update set language = excluded.language, action = excluded.action,
    updated_by = excluded.updated_by, updated_at = now();
  perform public.notify_audit('Keyword saved', p_market || ' ' || v_word, null, p_action);
  return 'saved';
end sk $$;

revoke all on function public.save_notify_keyword(text, text, text, text, boolean) from public, anon, authenticated;
grant execute on function public.save_notify_keyword(text, text, text, text, boolean) to authenticated;

/* ============================================== 12. the recipient's calls === */

/* Explicit, dated consent to a marketing rule on the kinds named (none
   withdraws it). The caller's own preference only. */
create or replace function public.save_my_marketing_consent(p_rule text, p_kinds text[])
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<mc>>
declare
  v_uid   uuid := auth.uid();
  r       record;
  v_kinds text[] := coalesce(p_kinds, array[]::text[]);
  v_at    timestamptz;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to give or withdraw consent.';
  end if;
  select x.id, x.persona, x.class, x.kinds, x.name into r from public.notification_rules x where x.id = p_rule;
  if not found or r.class <> 'marketing' then
    raise exception 'That is not a marketing message, so it needs no consent.';
  end if;
  if r.persona is distinct from public.current_persona() then
    raise exception using errcode = '42501', message = 'That message is not one sent to you.';
  end if;
  if not (v_kinds <@ r.kinds) then
    raise exception '% is not sent on every channel you picked.', r.name;
  end if;
  v_at := case when cardinality(v_kinds) > 0 then now() end;
  perform set_config('aventa.notify_consent', 'on', true);
  update public.notification_preferences p
     set enabled = cardinality(v_kinds) > 0, kinds = v_kinds, consented_at = v_at
   where p.rule_id = p_rule and p.user_id = v_uid;
  if not found then
    insert into public.notification_preferences (id, rule_id, scope, user_id, enabled, kinds, consented_at)
    values ('NP-' || left(v_uid::text, 8) || '-' || p_rule, p_rule, 'user', v_uid, cardinality(v_kinds) > 0, v_kinds, v_at);
  end if;
  perform set_config('aventa.notify_consent', 'off', true);
  return jsonb_build_object('rule', p_rule, 'kinds', to_jsonb(v_kinds), 'consented_at', v_at);
end mc $$;

revoke all on function public.save_my_marketing_consent(text, text[]) from public, anon, authenticated;
grant execute on function public.save_my_marketing_consent(text, text[]) to authenticated;

/* Stop or resume every non-mandatory message on one kind, for the caller's
   own address. */
create or replace function public.save_my_optout(p_kind text, p_stop boolean)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<mo>>
declare
  v_uid   uuid := auth.uid();
  v_needs text;
  v_addr  text;
  v_hash  text;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to change where messages reach you.';
  end if;
  select k.needs into v_needs from public.notification_kinds k where k.id = p_kind;
  if v_needs is null or v_needs = 'none' then
    raise exception 'In-app messages cannot be stopped; they are only seen in the app.';
  end if;
  v_addr := public.notify_address_raw(p_kind, v_uid, null);
  if v_addr is null then
    raise exception 'There is nothing on file to stop for %.', p_kind;
  end if;
  v_hash := public.notify_address_hash(v_needs, v_addr);
  if coalesce(p_stop, false) then
    insert into public.notification_optouts (address_hash, address_hint, kind_id, scope, source, created_by)
    values (v_hash, public.notify_address_hint(v_needs, v_addr), p_kind, 'all_non_mandatory', 'recipient', 'Recipient')
    on conflict (address_hash, kind_id, scope) do nothing;
  else
    delete from public.notification_optouts o where o.address_hash = v_hash and o.kind_id = p_kind and o.scope = 'all_non_mandatory';
  end if;
  return jsonb_build_object('kind', p_kind, 'stopped', coalesce(p_stop, false));
end mo $$;

revoke all on function public.save_my_optout(text, boolean) from public, anon, authenticated;
grant execute on function public.save_my_optout(text, boolean) to authenticated;

/* What the preferences page states: the caller's stopped kinds (with when
   and why) and their market's quiet hours. */
create or replace function public.my_notify_status()
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<ns>>
declare
  v_uid    uuid := auth.uid();
  v_k      record;
  v_addr   text;
  v_hash   text;
  v_stops  jsonb := '[]'::jsonb;
  v_market text;
  v_quiet  jsonb;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to see where messages reach you.';
  end if;
  for v_k in select k.id, k.needs, k.label from public.notification_kinds k where k.needs <> 'none' order by k.sort_order loop
    v_addr := public.notify_address_raw(v_k.id, v_uid, null);
    if v_addr is null then
      continue;
    end if;
    v_hash := public.notify_address_hash(v_k.needs, v_addr);
    select v_stops || coalesce(jsonb_agg(jsonb_build_object('kind', o.kind_id, 'label', v_k.label, 'source', o.source,
                                                             'at', o.created_at, 'scope', o.scope)), '[]'::jsonb)
      into v_stops
      from public.notification_optouts o where o.address_hash = v_hash and o.kind_id = v_k.id;
  end loop;
  v_market := public.recipient_market(v_uid, null);
  select jsonb_build_object('market', q.market, 'market_name', m.name, 'starts', to_char(q.starts, 'HH24:MI'),
                            'ends', to_char(q.ends, 'HH24:MI'), 'classes', to_jsonb(q.classes),
                            'time_zone', public.notify_recipient_tz(v_uid, null, v_market))
    into v_quiet
    from public.notify_quiet_hours q join public.markets m on m.code = q.market where q.market = v_market;
  return jsonb_build_object('stopped', v_stops, 'quiet', v_quiet);
end ns $$;

revoke all on function public.my_notify_status() from public, anon, authenticated;
grant execute on function public.my_notify_status() to authenticated;

/* ================================================================ 13. seed === */

/* The six live gateways get their adapters; they stay enabled and live. */
update public.operator_channels oc
   set adapter = v.adapter
  from (values ('ch-001', 'route_mobile'), ('ch-002', 'twilio'), ('ch-003', 'ses'),
               ('ch-004', 'sendgrid'), ('ch-005', 'fcm'), ('ch-006', 'meta_whatsapp')) as v(id, adapter)
 where oc.id = v.id and oc.adapter is null and oc.mode = 'live';

/* None of them is verified until a real key and a passing provider ping
   exist: a "verified" from the old form check is put back to what the record
   says (configured or not), unless a provider ping has since passed. */
do $$
<<unv>>
declare
  v_id text;
begin
  for v_id in
    select ci.channel_id from public.channel_integration ci
     where ci.channel_id in ('ch-001', 'ch-002', 'ch-003', 'ch-004', 'ch-005', 'ch-006')
       and ci.status = 'verified'
       and not exists (select 1 from public.channel_test t
                        where t.channel_id = ci.channel_id and t.ran_by = 'Provider ping' and t.ok)
  loop
    begin
      update public.channel_integration ci set status = 'configured' where ci.channel_id = v_id;
    exception when others then
      raise notice 'SPEC 37: % stays as it is: its record refused the change (%).', v_id, sqlerrm;
    end;
  end loop;
end unv $$;

/* One sandbox gateway per kind. */
insert into public.operator_channels
  (id, name, type, transport, protocol, sender, throughput, success_rate, region, has_receipt, is_primary, enabled,
   note, sort_order, kind, mode, adapter)
values
  ('ch-sbx-email',    'Email Sandbox',    'digital', 'Aventa Sandbox', 'In-database', 'sandbox@aventa.invalid', 10000, 0, 'global', true,  false, true,
   'Sandbox: simulated, nothing leaves the platform', 101, 'email',    'sandbox', 'sandbox'),
  ('ch-sbx-sms',      'SMS Sandbox',      'telecom', 'Aventa Sandbox', 'In-database', 'AVENTA',                 10000, 0, 'global', true,  false, true,
   'Sandbox: simulated, nothing leaves the platform', 102, 'sms',      'sandbox', 'sandbox'),
  ('ch-sbx-push',     'Push Sandbox',     'digital', 'Aventa Sandbox', 'In-database', 'aventa-app',             10000, 0, 'global', false, false, true,
   'Sandbox: simulated, nothing leaves the platform', 103, 'push',     'sandbox', 'sandbox'),
  ('ch-sbx-whatsapp', 'WhatsApp Sandbox', 'digital', 'Aventa Sandbox', 'In-database', 'Aventa',                 10000, 0, 'global', true,  false, true,
   'Sandbox: simulated, nothing leaves the platform', 104, 'whatsapp', 'sandbox', 'sandbox')
on conflict (id) do nothing;

insert into public.channel_integration
  (channel_id, endpoint, port, auth_mode, dlr_url, timeout_ms, retry_attempts, retry_backoff, retry_after_ms, status, note)
select v.id, 'sandbox://in-database', null, 'none', 'sandbox://in-database', 5000, 5, 'none', 100, 'verified',
       'Sandbox: simulated, nothing leaves the platform'
  from (values ('ch-sbx-email'), ('ch-sbx-sms'), ('ch-sbx-push'), ('ch-sbx-whatsapp')) as v(id)
 where exists (select 1 from public.operator_channels oc where oc.id = v.id)
on conflict (channel_id) do nothing;

/* Rates copied from the matching live gateway, so the demo's costs are
   realistic. A destination the sandbox already prices is left alone. */
insert into public.channel_rate (id, channel_id, destination, currency, unit_rate, segment_chars, multipart_chars, min_charge, effective_from, note)
select 'RATE-SBX-' || v.kind || '-' || r.destination, v.sbx, r.destination, r.currency, r.unit_rate, r.segment_chars,
       r.multipart_chars, r.min_charge, current_date, 'Copied from ' || r.channel_id || ': an estimate (sandbox)'
  from (values ('email', 'ch-sbx-email', 'ch-003'), ('sms', 'ch-sbx-sms', 'ch-001'),
               ('push', 'ch-sbx-push', 'ch-005'), ('whatsapp', 'ch-sbx-whatsapp', 'ch-006')) as v(kind, sbx, src)
  join public.channel_rate r on r.channel_id = v.src and r.effective_to is null
 where exists (select 1 from public.operator_channels oc where oc.id = v.sbx)
   and not exists (select 1 from public.channel_rate x
                    where x.channel_id = v.sbx and x.destination = r.destination and x.effective_to is null)
on conflict (id) do nothing;

insert into public.notify_gateway_state (channel_id)
select oc.id from public.operator_channels oc
on conflict (channel_id) do nothing;

/* Each adapter's words. */
insert into public.notify_status_map (adapter, provider_status, status, note) values
  ('sandbox', 'accepted', 'sent', null), ('sandbox', 'delivered', 'delivered', null),
  ('sandbox', 'read', 'read', null), ('sandbox', 'failed', 'failed', null),
  ('route_mobile', 'ACCEPTD', 'sent', 'Accepted by the carrier'), ('route_mobile', 'DELIVRD', 'delivered', null),
  ('route_mobile', 'UNDELIV', 'failed', 'Undeliverable'), ('route_mobile', 'EXPIRED', 'failed', 'Expired at the carrier'),
  ('route_mobile', 'REJECTD', 'failed', 'Rejected by the carrier'), ('route_mobile', 'DELETED', 'failed', 'Deleted at the carrier'),
  ('twilio', 'queued', 'sent', null), ('twilio', 'accepted', 'sent', null), ('twilio', 'sending', 'sent', null),
  ('twilio', 'sent', 'sent', null), ('twilio', 'delivered', 'delivered', null), ('twilio', 'read', 'read', null),
  ('twilio', 'undelivered', 'failed', null), ('twilio', 'failed', 'failed', null), ('twilio', 'canceled', 'failed', null),
  ('ses', 'Send', 'sent', null), ('ses', 'Delivery', 'delivered', null), ('ses', 'Open', 'read', null),
  ('ses', 'Bounce', 'failed', 'Permanent bounce'), ('ses', 'Reject', 'failed', null),
  ('ses', 'Complaint', 'delivered', 'Delivered, and marked as spam'), ('ses', 'DeliveryDelay', 'sent', null),
  ('sendgrid', 'processed', 'sent', null), ('sendgrid', 'deferred', 'sent', null), ('sendgrid', 'delivered', 'delivered', null),
  ('sendgrid', 'open', 'read', null), ('sendgrid', 'bounce', 'failed', null), ('sendgrid', 'dropped', 'failed', null),
  ('sendgrid', 'spamreport', 'delivered', 'Delivered, and marked as spam'),
  ('fcm', 'accepted', 'delivered', 'FCM has no device receipt'),
  ('meta_whatsapp', 'sent', 'sent', null), ('meta_whatsapp', 'delivered', 'delivered', null),
  ('meta_whatsapp', 'read', 'read', null), ('meta_whatsapp', 'failed', 'failed', null)
on conflict (adapter, provider_status) do nothing;

/* STOP, START and HELP: English everywhere, plus ROKO (IN), SIMAMA (KE) and
   إيقاف (AE). */
insert into public.notify_keywords (market, word, language, action) values
  ('*', 'STOP', 'English', 'stop'), ('*', 'STOPALL', 'English', 'stop'), ('*', 'UNSUBSCRIBE', 'English', 'stop'),
  ('*', 'CANCEL', 'English', 'stop'), ('*', 'END', 'English', 'stop'), ('*', 'QUIT', 'English', 'stop'),
  ('*', 'START', 'English', 'start'), ('*', 'UNSTOP', 'English', 'start'), ('*', 'HELP', 'English', 'help'),
  ('IN', 'ROKO', 'Hindi', 'stop'), ('KE', 'SIMAMA', 'Kiswahili', 'stop'), ('AE', 'إيقاف', 'Arabic', 'stop')
on conflict (market, word) do nothing;

insert into public.notify_quiet_hours (market, starts, ends, classes)
select v.market, v.starts::time, v.ends::time, array['service', 'marketing']
  from (values ('IN', '21:00', '09:00'), ('AE', '21:00', '08:00'), ('KE', '20:00', '08:00')) as v(market, starts, ends)
 where exists (select 1 from public.markets m where m.code = v.market)
on conflict (market) do nothing;

/* ================================================================ 14. views === */

/* Per gateway, the last 24 hours and 7 days. */
create or replace view public.notify_channel_health with (security_invoker = on) as
select oc.id as channel_id, oc.name, oc.kind, oc.mode,
       d.sent_24h, d.delivered_24h, d.failed_24h,
       case when d.attempted_24h > 0 then round(100.0 * d.delivered_24h / d.attempted_24h, 1) end as delivery_rate_24h,
       d.sent_7d, d.delivered_7d, d.failed_7d,
       case when d.attempted_7d > 0 then round(100.0 * d.delivered_7d / d.attempted_7d, 1) end as delivery_rate_7d,
       d.median_latency_s_24h,
       gs.last_receipt_at,
       (select a.error from public.notification_attempts a
         where a.channel_id = oc.id and not a.ok and a.error is not null order by a.at desc limit 1) as last_error,
       case when gs.circuit_opened_at is not null then 'open' else 'closed' end as circuit,
       gs.circuit_opened_at,
       coalesce(gs.webhook_rejected, 0) as webhook_rejected,
       (select count(*) from public.notification_receipts r
         where r.channel_id = oc.id and r.outcome = 'unmapped' and r.received_at > now() - interval '24 hours') as unmapped_24h
  from public.operator_channels oc
  left join public.notify_gateway_state gs on gs.channel_id = oc.id
  cross join lateral (
    select count(*) filter (where l.dispatched_at > now() - interval '24 hours') as sent_24h,
           count(*) filter (where l.dispatched_at > now() - interval '24 hours' and l.state in ('delivered', 'read')) as delivered_24h,
           count(*) filter (where l.failed_at > now() - interval '24 hours') as failed_24h,
           count(*) filter (where l.dispatched_at > now() - interval '24 hours' or l.failed_at > now() - interval '24 hours') as attempted_24h,
           count(*) filter (where l.dispatched_at > now() - interval '7 days') as sent_7d,
           count(*) filter (where l.dispatched_at > now() - interval '7 days' and l.state in ('delivered', 'read')) as delivered_7d,
           count(*) filter (where l.failed_at > now() - interval '7 days') as failed_7d,
           count(*) filter (where l.dispatched_at > now() - interval '7 days' or l.failed_at > now() - interval '7 days') as attempted_7d,
           percentile_cont(0.5) within group (order by extract(epoch from (l.delivered_at - l.dispatched_at)))
             filter (where l.delivered_at > now() - interval '24 hours' and l.dispatched_at is not null) as median_latency_s_24h
      from public.notification_log l
     where l.channel_id = oc.id and l.sent_at > now() - interval '8 days'
  ) d;

/* The estimate and the billed figure per gateway, kind, destination,
   currency and month. Nothing is converted. */
create or replace view public.notify_cost_by_provider with (security_invoker = on) as
select l.channel_id, oc.name as gateway, l.kind_id, l.destination,
       date_trunc('month', l.sent_at)::date as month,
       l.cost_currency as estimate_currency, sum(l.cost) as estimate,
       l.provider_cost_currency as billed_currency, sum(l.provider_cost) as billed,
       count(*) as messages, count(*) filter (where l.sandbox) as sandbox_messages
  from public.notification_log l
  join public.operator_channels oc on oc.id = l.channel_id
 where l.state <> 'suppressed'
 group by l.channel_id, oc.name, l.kind_id, l.destination, date_trunc('month', l.sent_at)::date,
          l.cost_currency, l.provider_cost_currency;

revoke all on public.notify_channel_health, public.notify_cost_by_provider from public, anon, authenticated;
grant select on public.notify_channel_health, public.notify_cost_by_provider to authenticated;

/* ======================================================= 15. personal data === */

/* The recipient is free text: a name, an email or a phone number. */
insert into public.pii_tables (table_name, area, label, pk_column, subject_kind_sql, subject_id_sql, subject_kinds, person_sql, sort_order)
values ('notification_log', 'Messaging', 'Notification log', 'id',
        'case when t.partner_id is not null then ''seller'' when t.user_id is not null then ''shopper'' end',
        'coalesce(t.partner_id, t.user_id::text)', '{seller,shopper}', 't.user_id::text', 70)
on conflict (table_name) do update set area = excluded.area, label = excluded.label, pk_column = excluded.pk_column,
  subject_kind_sql = excluded.subject_kind_sql, subject_id_sql = excluded.subject_id_sql,
  subject_kinds = excluded.subject_kinds, person_sql = excluded.person_sql;

insert into public.pii_columns (table_name, column_name, class, kind, rule, note, tagged_by)
values ('notification_log', 'recipient', 'pi', 'free_text', 'redact',
        'Who a message went to: a name, an email or a phone number', 'Seeded by 20261224100000')
on conflict (table_name, column_name) do nothing;

update public.pii_columns pc
   set visibility = jsonb_build_object(
         'seller_counterparty', public.pii_default_visibility('seller_counterparty', pc.class, pc.kind),
         'business_colleague',  public.pii_default_visibility('business_colleague', pc.class, pc.kind))
 where pc.table_name = 'notification_log' and pc.column_name = 'recipient' and pc.visibility = '{}'::jsonb;

select public.pii_build_view('notification_log');

/* `pii_build_view` grants the untagged columns to anon as well; nobody
   signed out reads the log. Revoking at table level revokes the column
   grants with it. */
revoke select on public.notification_log from anon;
revoke all on public.notification_log_protected from anon;

/* ================================================================= 16. help === */

do $$
<<kb>>
declare
  v_id text;
  n    integer;
begin
  if not exists (select 1 from kb_articles where view = 'op-channels' and title = 'How messages are delivered') then
    select coalesce(max(substring(id from '^KB-O(\d+)$')::int), 0) + 1 into n from kb_articles where id ~ '^KB-O\d+$';
    v_id := 'KB-O' || lpad(n::text, 2, '0');
    insert into kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'operator', 'howto', 'How messages are delivered', 4, to_char(current_date, 'DD Mon YYYY'), 'op-channels',
      array['OR-ADMIN'], array['notifications', 'channels', 'gateways', 'sandbox', 'delivery'],
      'Sandbox and live modes, how a message is routed, consent and quiet hours, retries and failover, receipts and costs.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Sandbox and live',
          'text', 'In sandbox mode every email, SMS, push and WhatsApp message goes to a sandbox gateway that answers inside the database, once a minute: nothing leaves the platform and every such row says "Sandbox: simulated". Live mode is refused until every kind an enabled rule uses has a verified live gateway.'),
        jsonb_build_object('kind', 'prose', 'heading', 'How a message is routed',
          'text', 'Each message is checked as it is written: its class (transactional, service or marketing), the recipient''s consent and preferences, a gateway for the kind and destination, an address on file, and quiet hours. A message that cannot go is kept as "Not sent" with the reason.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Consent and quiet hours',
          'text', 'Marketing needs the recipient''s dated consent. A recipient who stops a kind gets no non-mandatory message on it; a mandatory one is moved to another kind they chose, or in-app. Service and marketing SMS, push and WhatsApp are held during each market''s quiet hours; transactional messages and email never are.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Retries, failover and the circuit',
          'text', 'A timeout or a provider error is retried after 1, 5, 30 and 120 minutes, moving to the gateway''s failover after its retry count; five attempts in all. A refusal (an invalid number, an unsubscribed recipient) fails at once. Ten failures in five minutes open a gateway''s circuit for five minutes.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Keys, receipts and costs',
          'text', 'Provider keys are kept in Vault as notify_<gateway>_api and notify_<gateway>_webhook; the screen shows only their last characters. A live gateway is verified by a provider ping. Delivery receipts arrive at the gateway''s webhook URL. The cost shown is the estimate from the rate card; the billed figure is added when the provider reports it, in its own currency.')),
      'published', n, array['operator'], '', array[]::text[]);
  end if;
end kb $$;

/* ================================================================= 17. cron === */

/* The tick runs every minute, outside the nightly run. */
do $$
<<cr>>
begin
  if exists (select 1 from cron.job j where j.jobname = 'notify-tick') then
    perform cron.unschedule('notify-tick');
  end if;
  perform cron.schedule('notify-tick', '* * * * *', 'select public.notify_tick()');
end cr $$;

/* ========================================================== 18. self-check === */

/* Fixtures, as temporary functions dropped at the end: ZZ shoppers with a
   phone and an email, ZZ rules, ZZ log rows written the way the senders
   write them, and two ZZ live gateways. They are the self-check's own rows,
   so a fault in them raises: it is a defect of this migration. */
create or replace function pg_temp.zz37_user(p_tag text, p_msisdn text, p_email text)
returns uuid language plpgsql as $$
<<zu>>
declare
  v_uid uuid := gen_random_uuid();
begin
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                          email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                          confirmation_token, recovery_token, email_change, email_change_token_new)
  values ('00000000-0000-0000-0000-000000000000', v_uid, 'authenticated', 'authenticated',
          'zz37-' || p_tag || '@selfcheck.invalid', '', now(), now(), now(),
          '{"persona":"consumer","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
  insert into public.profiles (id, persona) values (v_uid, 'consumer')
  on conflict (id) do update set persona = 'consumer';
  if p_msisdn is not null then
    insert into public.consumer_profile (
      id, user_id, name, customer_id, msisdn, city, since, wallet, payment_method, email,
      mfa_enabled, active_sessions, pwd_changed, preferred_language, time_zone, currency, market, identity_source)
    values (
      'cp-zz37-' || p_tag, v_uid, 'ZZ Spec37 ' || p_tag, 'CUS-ZZ37-' || upper(p_tag), p_msisdn, 'ZZ City', 'ZZ', 0, 'Card', p_email,
      false, 0, 'Never', 'English', 'Asia/Kolkata (IST)', 'INR', 'IN', 'self');
  end if;
  return v_uid;
end zu $$;

create or replace function pg_temp.zz37_rule(p_id text, p_event text, p_kinds text[], p_class text, p_mandatory boolean)
returns text language plpgsql as $$
<<zr>>
begin
  insert into public.notification_rules (id, persona, event_id, name, audience, kinds, throttle, severity, enabled, mandatory,
                                         why, last_sent, sort_order, class)
  values (p_id, 'consumer', p_event, 'ZZ ' || p_id, 'You', p_kinds, 'Every time', 'normal', true, p_mandatory,
          'ZZ spec 37 self-check', null, 9937, p_class);
  return p_id;
end zr $$;

/* A row as enquiry_send writes one (or queued, as a new writer would). */
create or replace function pg_temp.zz37_log(p_id text, p_rule text, p_kind text, p_user uuid, p_legacy boolean,
                                            p_channel text default null, p_body text default 'ZZ spec 37 message')
returns text language plpgsql as $$
<<zl>>
begin
  insert into public.notification_log (id, rule_id, kind_id, channel_id, persona, recipient,
                                       user_id, partner_id, subject, body, sent_at, state, detail, cost, ref)
  values (p_id, p_rule, p_kind, p_channel, 'consumer', 'ZZ Spec37 recipient', p_user, null, 'ZZ spec 37', p_body, now(),
          case when p_kind = 'inapp' then 'delivered' when p_legacy then 'suppressed' else 'queued' end,
          case when p_kind = 'inapp' then null when p_legacy then 'No gateway is connected for ' || p_kind else null end,
          0, 'ZZ37');
  return p_id;
end zl $$;

create or replace function pg_temp.zz37_gateway(p_id text, p_retry integer, p_failover text)
returns text language plpgsql as $$
<<zg>>
begin
  insert into public.operator_channels (id, name, type, transport, protocol, sender, throughput, success_rate, region,
                                        has_receipt, is_primary, enabled, note, sort_order, kind, mode, adapter)
  values (p_id, 'ZZ ' || p_id, 'telecom', 'ZZ', 'REST', 'ZZ', 1, 0, 'global', false, false, true, 'ZZ spec 37', 9937,
          'sms', 'live', 'twilio');
  insert into public.channel_integration (channel_id, endpoint, auth_mode, retry_attempts, retry_backoff, failover_id, status)
  values (p_id, 'https://zz37.invalid', 'none', p_retry, 'exponential', p_failover, 'verified');
  return p_id;
end zg $$;

/* The live-data writer the checks call. A fault in it on live rows is said
   and the case is skipped (ZZ999); a syntax, name or constraint fault (class
   42 or 23) is a defect of notify_tick itself, whose per-row work catches
   live-data faults: raised. */
create or replace function pg_temp.zz37_tick()
returns jsonb language plpgsql as $$
<<zt>>
declare
  v_r jsonb;
begin
  v_r := public.notify_tick();
  return v_r;
exception when others then
  if left(sqlstate, 2) in ('42', '23') then
    raise;
  end if;
  raise notice 'SPEC 37 SELF-CHECK: notify_tick failed on live data (% %), so this case did not run.', sqlerrm, sqlstate;
  raise exception using errcode = 'ZZ999', message = 'live fault';
end zt $$;

do $$
<<chk>>
declare
  v_n     integer;
  v_s     text;
  v_t     text;
  v_b     boolean;
  v_res   jsonb;
  v_res2  jsonb;
  v_u1    uuid;
  v_u13   uuid;
  v_u77   uuid;
  v_unone uuid;
  v_op    uuid;
  v_hash  text;
  v_k     integer;
  v_at    timestamptz;
  v_r     record;
  v_fn    record;
  v_m     text[];
begin
  if not public.is_scheduler() then
    raise notice 'SPEC 37 SELF-CHECK: this session (%) is not one the schedule runs as, so the checks did not run.', session_user;
    return;
  end if;

  /* ---- 11. segments ---- */
  if public.notify_sms_segments(repeat('ب', 70)) <> 1 or public.notify_sms_segments(repeat('ب', 71)) <> 2
     or public.notify_sms_segments(repeat('a', 160)) <> 1 or public.notify_sms_segments(repeat('a', 161)) <> 2
     or public.notify_sms_segments(repeat('€', 80)) <> 1 or public.notify_sms_segments(repeat('€', 81)) <> 2 then
    raise exception 'SMS segments do not follow the encoding (GSM-7 160/153, UCS-2 70/67)';
  end if;

  /* ---- 12. the senders and the night are unchanged ---- */
  select count(*) into v_n
    from s37_before b
    left join pg_proc p on p.oid = to_regprocedure(b.what)
   where p.oid is null or md5(pg_get_functiondef(p.oid)) <> b.digest;
  if v_n > 0 then
    raise exception 'this migration changed % of enquiry_send, run_reminders and run_nightly', v_n;
  end if;
  if (select count(*) from s37_before) < 3 then
    raise notice 'SPEC 37 SELF-CHECK: only % of enquiry_send, run_reminders and run_nightly exist here.', (select count(*) from s37_before);
  end if;

  /* ---- 10. grants: anon reads nothing of the log; the payload is the service role's ---- */
  if has_table_privilege('anon', 'public.notification_log', 'select')
     or has_any_column_privilege('anon', 'public.notification_log', 'select')
     or has_table_privilege('anon', 'public.notification_log_protected', 'select')
     or has_column_privilege('authenticated', 'public.notification_log', 'recipient', 'select')
     or not has_table_privilege('authenticated', 'public.notification_log_protected', 'select') then
    raise exception 'the log''s grants are wrong: anon can read it, or authenticated reads the recipient from the base table';
  end if;
  if has_function_privilege('authenticated', 'public.notify_outbound_payload(text)', 'execute')
     or has_function_privilege('anon', 'public.notify_outbound_payload(text)', 'execute')
     or not has_function_privilege('service_role', 'public.notify_outbound_payload(text)', 'execute')
     or has_function_privilege('authenticated', 'public.notify_secret(text)', 'execute')
     or has_function_privilege('authenticated', 'public.notify_address_raw(text,uuid,text)', 'execute')
     or has_function_privilege('authenticated', 'public.notify_tick()', 'execute') then
    raise exception 'a service-only notification function is executable by the API''s roles';
  end if;

  /* No new function reads a tagged column from a base table. */
  for v_fn in
    select p.proname, pg_get_functiondef(p.oid) as def
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and (p.proname like 'notify\_%' or p.proname in ('notification_route', 'test_channel', 'save_channel_integration',
            'retry_notification', 'save_notify_mode', 'save_quiet_hours', 'save_notify_keyword',
            'save_my_marketing_consent', 'save_my_optout', 'my_notify_status', 'channel_configured', 'z_price_notification'))
       and p.proname <> 'notify_enquiry'
  loop
    for v_m in
      select m from regexp_matches(v_fn.def,
        'select([^;]*?)from\s+public\.(consumer_profile|enterprise_users|partner_contacts|partners|partner_users|notification_log)\s', 'gi') as m
    loop
      if (v_m[2] = 'consumer_profile' and v_m[1] ~* '\m(msisdn|email|name|dob)\M')
         or (v_m[2] = 'enterprise_users' and v_m[1] ~* '\m(phone|email|name)\M')
         or (v_m[2] = 'partner_contacts' and v_m[1] ~* '\mvalue\M')
         or (v_m[2] = 'partners' and v_m[1] ~* '\m(email|contact)\M')
         or (v_m[2] = 'partner_users' and v_m[1] ~* '\m(email|name)\M')
         or (v_m[2] = 'notification_log' and v_m[1] ~* '\mrecipient\M') then
        raise exception '% reads a tagged column from public.%', v_fn.proname, v_m[2];
      end if;
    end loop;
  end loop;

  /* ---- 9. secrets ---- */
  begin
    v_s := public.notify_secret('not a name');
    raise exception 'notify_secret took a name that is not a notification secret';
  exception when sqlstate '22023' then
    null;
  end;

  /* ---- 5. quiet hours (the function, at a chosen time) ---- */
  if exists (select 1 from public.notify_quiet_hours q
              where q.market = 'IN' and q.starts = '21:00' and q.ends = '09:00' and 'service' = any (q.classes)) then
    v_at := public.notify_quiet_until('service', 'sms', 'IN', 'Asia/Kolkata', '2026-12-24 22:00:00+05:30'::timestamptz);
    if v_at is distinct from '2026-12-25 09:00:00+05:30'::timestamptz then
      raise exception 'a service SMS at 22:00 IST is held until %, not 09:00 IST', v_at;
    end if;
    if public.notify_quiet_until('transactional', 'sms', 'IN', 'Asia/Kolkata', '2026-12-24 22:00:00+05:30'::timestamptz) is not null
       or public.notify_quiet_until('service', 'email', 'IN', 'Asia/Kolkata', '2026-12-24 22:00:00+05:30'::timestamptz) is not null
       or public.notify_quiet_until('service', 'sms', 'IN', 'Asia/Kolkata', '2026-12-24 12:00:00+05:30'::timestamptz) is not null
       or public.notify_quiet_until('service', 'sms', 'IN', 'Asia/Kolkata', '2026-12-24 08:30:00+05:30'::timestamptz)
          is distinct from '2026-12-24 09:00:00+05:30'::timestamptz then
      raise exception 'quiet hours hold a transactional SMS or an email, or misplace the window';
    end if;
  else
    raise notice 'SPEC 37 SELF-CHECK: India''s quiet hours were changed since the seed, so the quiet-hours check did not run.';
  end if;
  if public.notify_iana('Asia/Kolkata (IST)') is distinct from 'Asia/Kolkata' or public.notify_iana('Nowhere/Else') is not null then
    raise exception 'the time zone is not read from "Asia/Kolkata (IST)"';
  end if;

  /* The sandbox gateways must be there and enabled for the journeys. */
  if (select count(*) from public.operator_channels oc
       where oc.id in ('ch-sbx-sms', 'ch-sbx-email', 'ch-sbx-whatsapp') and oc.enabled and oc.mode = 'sandbox') < 3
     or not exists (select 1 from public.markets m where m.code = 'IN') then
    raise notice 'SPEC 37 SELF-CHECK: a sandbox gateway is disabled or missing here, so the delivery checks did not run.';
    raise notice 'SPEC 37 SELF-CHECK: passed (definitions only).';
    return;
  end if;

  /* ---- 1-7, 9, 10: the journeys, in sandbox mode ---- */
  begin
    update public.notify_settings s set mode = 'sandbox' where s.id;
    v_u1 := pg_temp.zz37_user('a', '+91 98000 00042', 'zz37-a@selfcheck.invalid');
    v_u13 := pg_temp.zz37_user('b', '+91 98000 00013', 'zz37-b13@selfcheck.invalid');
    v_u77 := pg_temp.zz37_user('c', '+91 98000 00077', 'zz37-c@selfcheck.invalid');
    v_unone := pg_temp.zz37_user('d', null, null);
    v_s := pg_temp.zz37_rule('NR-ZZ37-S', 'order.stage', array['inapp', 'sms', 'email', 'whatsapp'], 'service', false);
    v_s := pg_temp.zz37_rule('NR-ZZ37-X', 'order.stage', array['sms', 'email', 'whatsapp'], 'transactional', false);
    v_s := pg_temp.zz37_rule('NR-ZZ37-M', 'digest.weekly', array['sms', 'email'], 'marketing', false);
    v_s := pg_temp.zz37_rule('NR-ZZ37-T', 'order.failed', array['sms', 'email'], 'transactional', true);

    /* 1. A legacy row is routed; in-app is untouched. */
    v_s := pg_temp.zz37_log('NL-ZZ37-A', 'NR-ZZ37-S', 'sms', v_u1, true);
    select x.state, x.channel_id, x.class, x.address_hint, x.address_hash, x.expires_at, x.cost, x.cost_currency, x.sandbox, x.detail
      into v_r from public.notification_log x where x.id = 'NL-ZZ37-A';
    if v_r.state <> 'queued' or v_r.channel_id <> 'ch-sbx-sms' or v_r.class <> 'service' or v_r.address_hint <> '•••• ••42'
       or v_r.address_hash is null or v_r.expires_at is null or not v_r.sandbox then
      raise exception 'a legacy suppressed SMS was not routed to the sandbox: %', row_to_json(v_r);
    end if;
    if exists (select 1 from public.channel_rate r where r.channel_id = 'ch-sbx-sms' and r.effective_to is null and r.destination in ('IN', 'default'))
       and (v_r.cost <= 0 or v_r.cost_currency is null) then
      raise exception 'a routed sandbox SMS was not priced';
    end if;
    v_s := pg_temp.zz37_log('NL-ZZ37-I', 'NR-ZZ37-S', 'inapp', v_u1, true);
    select x.state, x.channel_id, x.class into v_r from public.notification_log x where x.id = 'NL-ZZ37-I';
    if v_r.state <> 'delivered' or v_r.channel_id is not null or v_r.class is not null then
      raise exception 'an in-app row was touched by the router';
    end if;
    v_s := pg_temp.zz37_log('NL-ZZ37-N', 'NR-ZZ37-X', 'sms', v_unone, true);
    select x.state, x.detail into v_r from public.notification_log x where x.id = 'NL-ZZ37-N';
    if v_r.state <> 'suppressed' or v_r.detail <> 'No phone number on file' then
      raise exception 'a recipient with no phone was not suppressed with the reason: %', row_to_json(v_r);
    end if;

    /* 2. The sandbox lifecycle. */
    v_s := pg_temp.zz37_log('NL-ZZ37-B', 'NR-ZZ37-X', 'sms', v_u1, false);
    v_s := public.notify_sandbox_run('NL-ZZ37-B');
    v_t := public.notify_sandbox_run('NL-ZZ37-B');
    if v_s <> 'sent' or (select x.state from public.notification_log x where x.id = 'NL-ZZ37-B') <> 'delivered' then
      raise exception 'an ordinary sandbox SMS went % then %, not sent then delivered', v_s, v_t;
    end if;
    v_s := pg_temp.zz37_log('NL-ZZ37-C', 'NR-ZZ37-X', 'whatsapp', v_u1, true);
    v_s := public.notify_sandbox_run('NL-ZZ37-C');
    v_s := public.notify_sandbox_run('NL-ZZ37-C');
    v_s := public.notify_sandbox_run('NL-ZZ37-C');
    select x.state, x.read_at, x.delivered_at into v_r from public.notification_log x where x.id = 'NL-ZZ37-C';
    if v_r.state <> 'read' or v_r.read_at is null or v_r.delivered_at is null then
      raise exception 'a sandbox WhatsApp message did not reach read: %', row_to_json(v_r);
    end if;
    v_s := pg_temp.zz37_log('NL-ZZ37-D', 'NR-ZZ37-X', 'sms', v_u13, false);
    v_s := public.notify_sandbox_run('NL-ZZ37-D');
    select x.state, x.detail into v_r from public.notification_log x where x.id = 'NL-ZZ37-D';
    if v_r.state <> 'failed' or v_r.detail <> 'Sandbox: number not reachable' then
      raise exception 'a 13 address was not a permanent failure: %', row_to_json(v_r);
    end if;
    v_s := pg_temp.zz37_log('NL-ZZ37-E', 'NR-ZZ37-X', 'sms', v_u77, false);
    v_s := public.notify_sandbox_run('NL-ZZ37-E');
    v_t := public.notify_sandbox_run('NL-ZZ37-E');
    v_res := to_jsonb(public.notify_sandbox_run('NL-ZZ37-E'));
    select count(*) filter (where not a.ok) into v_n from public.notification_attempts a where a.log_id = 'NL-ZZ37-E';
    if v_s <> 'queued' or v_t <> 'queued' or v_res #>> '{}' <> 'sent' or v_n <> 2 then
      raise exception 'a 77 address went %, %, % with % failures, not two failures and then sent', v_s, v_t, v_res, v_n;
    end if;

    /* 3. Receipts. */
    v_s := pg_temp.zz37_log('NL-ZZ37-F', 'NR-ZZ37-X', 'sms', v_u1, false);
    v_s := public.notify_sandbox_run('NL-ZZ37-F');
    v_s := public.notify_ingest_receipt_core('ch-sbx-sms', '{"event_id":"zz37-e1","provider_message_id":"sbx-NL-ZZ37-F","status":"delivered"}');
    v_t := public.notify_ingest_receipt_core('ch-sbx-sms', '{"event_id":"zz37-e1","provider_message_id":"sbx-NL-ZZ37-F","status":"delivered"}');
    if v_s <> 'applied' or v_t <> 'duplicate'
       or (select x.state from public.notification_log x where x.id = 'NL-ZZ37-F') <> 'delivered' then
      raise exception 'the same receipt twice gave % then %', v_s, v_t;
    end if;
    v_s := public.notify_ingest_receipt_core('ch-sbx-whatsapp', '{"event_id":"zz37-e2","provider_message_id":"sbx-NL-ZZ37-C","status":"delivered"}');
    if v_s <> 'stale' or (select x.state from public.notification_log x where x.id = 'NL-ZZ37-C') <> 'read' then
      raise exception 'delivered after read was % and moved the message', v_s;
    end if;
    v_s := public.notify_ingest_receipt_core('ch-sbx-sms', '{"event_id":"zz37-e3","provider_message_id":"sbx-NL-ZZ37-F","status":"wibble"}');
    v_t := public.notify_ingest_receipt_core('ch-sbx-sms', '{"event_id":"zz37-e4","provider_message_id":"zz37-nobody","status":"delivered"}');
    if v_s <> 'unmapped' or v_t <> 'unmatched' then
      raise exception 'an unknown status was % and an unknown message %', v_s, v_t;
    end if;

    /* 4. Consent. */
    v_s := pg_temp.zz37_log('NL-ZZ37-M', 'NR-ZZ37-M', 'sms', v_u1, false);
    select x.state, x.detail into v_r from public.notification_log x where x.id = 'NL-ZZ37-M';
    if v_r.state <> 'suppressed' or v_r.detail not like 'Marketing by SMS needs%' then
      raise exception 'a marketing SMS without dated consent was %: %', v_r.state, v_r.detail;
    end if;
    v_hash := public.notify_address_hash('phone', '+91 98000 00042');
    insert into public.notification_optouts (address_hash, kind_id, scope, source)
    values (v_hash, 'sms', 'all_non_mandatory', 'stop_keyword');
    v_s := pg_temp.zz37_log('NL-ZZ37-O', 'NR-ZZ37-S', 'sms', v_u1, true);
    select x.state, x.detail into v_r from public.notification_log x where x.id = 'NL-ZZ37-O';
    if v_r.state <> 'suppressed' or v_r.detail not like 'SMS stopped by the recipient%' then
      raise exception 'an opted-out SMS address got a service row: %', row_to_json(v_r);
    end if;
    v_s := pg_temp.zz37_log('NL-ZZ37-T', 'NR-ZZ37-T', 'sms', v_u1, true);
    select x.state, x.kind_id, x.channel_id, x.detail into v_r from public.notification_log x where x.id = 'NL-ZZ37-T';
    if v_r.state <> 'queued' or v_r.kind_id <> 'email' or v_r.channel_id <> 'ch-sbx-email'
       or v_r.detail not like 'SMS stopped by the recipient on % sent by Email instead%' then
      raise exception 'a mandatory SMS to an opted-out address was not moved to email: %', row_to_json(v_r);
    end if;

    /* 6. Retries and failover on two ZZ live gateways. */
    v_s := pg_temp.zz37_gateway('ch-zz37-b', 3, null);
    v_s := pg_temp.zz37_gateway('ch-zz37-a', 2, 'ch-zz37-b');
    v_s := pg_temp.zz37_log('NL-ZZ37-G', null, 'sms', v_u77, false, 'ch-zz37-a');
    if (select x.channel_id from public.notification_log x where x.id = 'NL-ZZ37-G') <> 'ch-zz37-a'
       or (select x.sandbox from public.notification_log x where x.id = 'NL-ZZ37-G') then
      raise exception 'a row naming a live gateway was not kept on it';
    end if;
    for v_k in 1 .. 5 loop
      v_s := public.notify_mark_sent_core('NL-ZZ37-G', false, 503, null, '503', false, 'ZZ unavailable', null, null, 10);
      select x.state, x.channel_id, x.next_attempt_at, x.attempts into v_r from public.notification_log x where x.id = 'NL-ZZ37-G';
      if v_k < 5 and (v_r.state <> 'queued'
                      or v_r.next_attempt_at < now() + public.notify_retry_delay(v_k) - interval '5 seconds'
                      or v_r.next_attempt_at > now() + public.notify_retry_delay(v_k) + interval '5 seconds') then
        raise exception 'failure % was not retried after %: %', v_k, public.notify_retry_delay(v_k), row_to_json(v_r);
      end if;
      if v_k = 1 and v_r.channel_id <> 'ch-zz37-a' then
        raise exception 'the first failure moved the row before the gateway''s two attempts';
      end if;
      if v_k = 2 and v_r.channel_id <> 'ch-zz37-b' then
        raise exception 'the row did not fail over after the gateway''s two attempts';
      end if;
    end loop;
    if v_r.state <> 'failed' or v_r.attempts <> 5 then
      raise exception 'a message that failed five times is % after % attempts', v_r.state, v_r.attempts;
    end if;
    v_s := pg_temp.zz37_log('NL-ZZ37-H', null, 'sms', v_u77, false, 'ch-zz37-a');
    v_s := public.notify_mark_sent_core('NL-ZZ37-H', false, 400, null, '21211', true, 'ZZ invalid number', null, null, 10);
    if v_s <> 'failed' or (select x.detail from public.notification_log x where x.id = 'NL-ZZ37-H') <> 'ZZ invalid number' then
      raise exception 'a permanent failure was %, not failed at once with the reason', v_s;
    end if;

    /* 7. Leases: two claims never return the same row; a lapsed lease is queued again. */
    v_s := pg_temp.zz37_log('NL-ZZ37-L', null, 'sms', v_u77, false, 'ch-zz37-b');
    v_res := public.notify_due_core(25, 'NL-ZZ37-L');
    v_res2 := public.notify_due_core(25, 'NL-ZZ37-L');
    v_t := (public.notify_due_core(25, 'NL-ZZ37-A') -> 'messages')::text;
    if not (v_res -> 'messages') @> '[{"id": "NL-ZZ37-L"}]'::jsonb or (v_res2 -> 'messages') @> '[{"id": "NL-ZZ37-L"}]'::jsonb
       or v_t <> '[]' then
      raise exception 'the claims were wrong: a live row was not claimed, was claimed twice, or a sandbox row was claimed';
    end if;
    if (select x.lease_until from public.notification_log x where x.id = 'NL-ZZ37-L') < now() + interval '110 seconds' then
      raise exception 'a claim''s lease is shorter than the dispatcher''s budget';
    end if;
    update public.notification_log x set lease_until = now() - interval '1 minute' where x.id = 'NL-ZZ37-L';
    v_res := pg_temp.zz37_tick();
    select x.state, x.attempts into v_r from public.notification_log x where x.id = 'NL-ZZ37-L';
    if v_r.state <> 'queued' or v_r.attempts <> 1 then
      raise exception 'a lapsed lease was not put back as a counted attempt: %', row_to_json(v_r);
    end if;
    /* A disabled gateway's queue is not claimed. */
    update public.notification_log x set next_attempt_at = now() where x.id = 'NL-ZZ37-L';
    update public.operator_channels oc set enabled = false where oc.id = 'ch-zz37-b';
    v_res := public.notify_due_core(25, 'NL-ZZ37-L');
    if (v_res -> 'messages') @> '[{"id": "NL-ZZ37-L"}]'::jsonb then
      raise exception 'a row on a disabled gateway was claimed';
    end if;
    update public.operator_channels oc set enabled = true where oc.id = 'ch-zz37-b';

    /* Scrubbing, endpoints and the push topic. */
    if public.notify_scrub('The To number +91 98000 00042 is invalid; mail priya@example.com') <> 'The To number [number] is invalid; mail [email]'
       or public.notify_scrub('Error 21610') <> 'Error 21610' then
      raise exception 'provider text is not scrubbed of numbers and emails: %', public.notify_scrub('The To number +91 98000 00042 is invalid; mail priya@example.com');
    end if;
    if public.notify_endpoint_ok('meta_whatsapp', 'https://graph.facebook.com.attacker.net/v19.0')
       or not public.notify_endpoint_ok('meta_whatsapp', 'https://graph.facebook.com/v19.0')
       or public.notify_endpoint_ok('route_mobile', 'http://api.rmlconnect.net')
       or not public.notify_endpoint_ok('route_mobile', 'https://api.rmlconnect.net/bulksms')
       or public.notify_endpoint_ok('twilio', 'https://api.twilio.com@evil.example') then
      raise exception 'the endpoint allowlist lets a look-alike host through, or refuses a real one';
    end if;
    v_s := public.notify_push_topic(v_u1);
    if v_s !~ '^user_[0-9a-f]{32}$' or position(replace(v_u1::text, '-', '') in v_s) > 0 then
      raise exception 'the push topic is not an HMAC of the user id: %', v_s;
    end if;
    update public.channel_integration ci set status = 'configured' where ci.channel_id = 'ch-zz37-a';

    /* N1: a message the carrier failed after `sent` is resent by Retry now,
       with no provider id left over from the failed send. */
    v_s := pg_temp.zz37_log('NL-ZZ37-R', 'NR-ZZ37-X', 'email', v_u77, false);
    v_s := public.notify_sandbox_run('NL-ZZ37-R');
    v_s := public.notify_ingest_receipt_core('ch-sbx-email', '{"event_id":"zz37-r1","provider_message_id":"sbx-NL-ZZ37-R","status":"failed"}');
    if v_s <> 'applied' or (select x.state from public.notification_log x where x.id = 'NL-ZZ37-R') <> 'failed' then
      raise exception 'a carrier failure after sent was %, not applied', v_s;
    end if;

    /* 9, 10. As an operator whose role does not see personal information. */
    v_op := gen_random_uuid();
    insert into public.operator_roles (id, name, description, is_builtin, assigned_count, audit_categories, capabilities, sort_order)
    values ('role-zz37-analyst', 'ZZ spec 37 analyst', 'Self-check', false, 0, '{}',
            '{"dashboard":"read","pii.view_pi":"none","pii.view_pii":"none"}'::jsonb, 9937);
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at,
                            raw_app_meta_data, raw_user_meta_data, confirmation_token, recovery_token, email_change, email_change_token_new)
    values ('00000000-0000-0000-0000-000000000000', v_op, 'authenticated', 'authenticated', 'zz37-op@selfcheck.invalid', '',
            now(), now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
    insert into public.profiles (id, persona) values (v_op, 'operator') on conflict (id) do update set persona = 'operator';
    insert into public.operator_users (id, name, email, role_id, role_name, status, mfa_enabled, sort_order, user_id)
    values ('ou-zz37', 'ZZ Spec37 Analyst', 'zz37-op@selfcheck.invalid', 'role-zz37-analyst', 'ZZ spec 37 analyst', 'active', false, 9937, v_op);

    perform set_config('aventa.pii_caps', '', true);
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select p.recipient into v_s from public.notification_log_protected p where p.id = 'NL-ZZ37-A';
    reset role;
    if v_s is distinct from '[hidden]' then
      raise exception 'notification_log_protected showed the recipient (%) to a role without pii.view_pi', v_s;
    end if;
    begin
      v_s := public.notify_secret('notify_ch-001_api');
      raise exception 'notify_secret gave a secret to a signed-in operator';
    exception when sqlstate '42501' then
      null;
    end;
    v_s := public.retry_notification('NL-ZZ37-R');
    select x.state, x.provider_message_id, x.dispatched_at, x.attempts into v_r from public.notification_log x where x.id = 'NL-ZZ37-R';
    if v_r.state <> 'queued' or v_r.provider_message_id is not null or v_r.dispatched_at is not null or v_r.attempts <> 0 then
      raise exception 'Retry now kept the failed send''s provider id, so it would not resend: %', row_to_json(v_r);
    end if;
    v_res := public.notify_payload_core('NL-ZZ37-R');
    if v_res ->> 'idempotency_key' <> 'NL-ZZ37-R:1' or v_res ? 'provider_message_id' then
      raise exception 'the retried payload carries %, not a fresh key and no old provider id', v_res ->> 'idempotency_key';
    end if;
    begin
      update public.channel_integration ci set status = 'verified' where ci.channel_id = 'ch-zz37-a';
      raise exception 'an operator verified a gateway by a direct update';
    exception when sqlstate '42501' then
      null;
    end;
    begin
      insert into public.notification_preferences (id, rule_id, scope, user_id, enabled, kinds, consented_at)
      values ('NP-ZZ37-forged', 'NR-ZZ37-M', 'user', v_u1, true, array['sms'], now());
      raise exception 'an operator gave marketing consent for somebody else';
    exception when sqlstate '42501' then
      null;
    end;
    begin
      v_res := public.save_channel_integration(jsonb_build_object('channel_id', 'ch-zz37-a', 'secret_hint', 'sk_live_0123456789abcdef'));
      raise exception 'save_channel_integration took a secret as a hint';
    exception when others then
      if sqlerrm not like 'Secrets are not saved here.%' then
        raise;
      end if;
    end;
    perform set_config('request.jwt.claims', null, true);
    perform set_config('aventa.pii_caps', '', true);

    raise exception using errcode = 'ZZ999', message = 'rolling the delivery checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  reset role;
  perform set_config('request.jwt.claims', null, true);
  perform set_config('aventa.pii_caps', '', true);

  /* ---- 8. live mode is refused while a kind in use has no verified live gateway ---- */
  begin
    v_m := public.notify_live_blockers();
    if not ('sms' = any (v_m)) then
      raise notice 'SPEC 37 SELF-CHECK: SMS has a verified live gateway here, so the live-mode refusal was not checked on it.';
    else
      v_op := gen_random_uuid();
      insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at,
                              raw_app_meta_data, raw_user_meta_data, confirmation_token, recovery_token, email_change, email_change_token_new)
      values ('00000000-0000-0000-0000-000000000000', v_op, 'authenticated', 'authenticated', 'zz37-op2@selfcheck.invalid', '',
              now(), now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
      insert into public.profiles (id, persona) values (v_op, 'operator') on conflict (id) do update set persona = 'operator';
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_b := false;
      begin
        v_res := public.save_notify_mode('live');
      exception when others then
        if sqlerrm like 'Live mode needs a verified live gateway%' and sqlerrm like '%sms%' then
          v_b := true;
        else
          raise;
        end if;
      end;
      perform set_config('request.jwt.claims', null, true);
      if not v_b then
        raise exception 'save_notify_mode went live with no verified live SMS gateway';
      end if;
    end if;
    raise exception using errcode = 'ZZ999', message = 'rolling the mode check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  raise notice 'SPEC 37 SELF-CHECK: passed. % gateways (% sandbox), mode %.',
    (select count(*) from public.operator_channels),
    (select count(*) from public.operator_channels oc where oc.mode = 'sandbox'),
    (select s.mode from public.notify_settings s where s.id);
end chk $$;

drop function if exists pg_temp.zz37_user(text, text, text);
drop function if exists pg_temp.zz37_rule(text, text, text[], text, boolean);
drop function if exists pg_temp.zz37_log(text, text, text, uuid, boolean, text, text);
drop function if exists pg_temp.zz37_gateway(text, integer, text);
drop function if exists pg_temp.zz37_tick();

notify pgrst, 'reload schema';

commit;
