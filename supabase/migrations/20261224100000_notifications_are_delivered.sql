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
