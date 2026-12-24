/*
 * Notifications are delivered.
 *
 * Spec 37, phase 1 (docs/superpowers/specs/2026-12-24-omnichannel-notifications-design.md).
 * Applies after 20261220200000 (device financing, the latest migration on
 * main when this was built). Phases 2 (new kinds) and 3 (inbound to tickets)
 * are not here.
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
                  or p_name in ('notify_address_salt', 'notify_reply_token'), false)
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

revoke all on function public.notify_secret_present(text) from public, anon;
grant execute on function public.notify_secret_present(text) to authenticated;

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
end salt $$;

create or replace function public.notify_salt()
returns text language plpgsql stable security definer set search_path = public as $$
<<ns>>
declare
  v_s text;
begin
  if to_regclass('vault.decrypted_secrets') is null then
    return '';
  end if;
  execute 'select decrypted_secret from vault.decrypted_secrets where name = ''notify_address_salt'' limit 1' into v_s;
  return coalesce(v_s, '');
end ns $$;

revoke all on function public.notify_salt() from public, anon, authenticated;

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

/* Salted SHA-256: matches without revealing. */
create or replace function public.notify_address_hash(p_needs text, p_address text)
returns text language sql stable security definer set search_path = public, extensions as $$
  select case when public.notify_norm_address(p_needs, p_address) is null then null
    else encode(extensions.digest(public.notify_salt() || '|' || public.notify_norm_address(p_needs, p_address), 'sha256'), 'hex') end
$$;

revoke all on function public.notify_address_hash(text, text) from public, anon, authenticated;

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
      return 'fcm:user_' || replace(p_user::text, '-', '');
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
         where pc.partner_id = p_partner and pc.kind = 'phone'
         order by pc.verified desc, (pc.purpose = 'escalation') desc, (pc.purpose = 'notices') desc, pc.sort_order, pc.id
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
         where pc.partner_id = p_partner and pc.kind = 'email'
         order by pc.verified desc, (pc.purpose = 'notices') desc, (pc.purpose = 'settlement') desc, pc.sort_order, pc.id
         limit 1;
        if v_out is null then
          select nullif(btrim(pp.email), '') into v_out from public.partners_protected pp where pp.id = p_partner;
        end if;
      end if;
    end if;
  exception when others then
    perform set_config('request.jwt.claims', coalesce(v_prev, ''), true);
    raise;
  end;
  perform set_config('request.jwt.claims', coalesce(v_prev, ''), true);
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
    update public.channel_integration
       set status = 'verified', last_test_at = now(), last_test_ms = null, last_test_note = detail
     where channel_id = p_channel;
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
  select format('%s, %s, %s', coalesce(ci.endpoint, 'no endpoint'), ci.auth_mode, ci.status) into v_before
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
    if new.rule_id is not null then
      select r.name, r.class, r.mandatory, r.enabled, r.kinds into v_rule
        from public.notification_rules r where r.id = new.rule_id;
      v_has_rule := found;
    end if;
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
    if v_has_rule then
      select p.enabled, p.kinds, p.consented_at into v_pref
        from public.notification_preferences p
       where p.rule_id = new.rule_id
         and ((new.user_id is not null and p.user_id = new.user_id)
              or (new.partner_id is not null and p.scope = 'partner' and p.partner_id = new.partner_id))
       order by (p.scope = 'user') desc, p.id
       limit 1;
      v_has_pref := found;
    end if;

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
    v_hash := public.notify_address_hash(v_needs, v_addr);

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
        v_alt_hash := public.notify_address_hash(v_alt_needs, v_alt_addr);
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
