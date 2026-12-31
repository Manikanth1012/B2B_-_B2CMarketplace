/*
 * Links and personal data (spec 38 part 8, security hardening).
 *
 * Spec: docs/superpowers/specs/2026-12-29-security-hardening-design.md,
 * section 10 and "Part 8" under "Migration". Findings SEC-15, SEC-16 and
 * SEC-17 of docs/security/2026-12-29-security-assessment.md.
 *
 * 20261231300000 (the spec names 20261229800000; this file must sort after
 * parts 4 and 6, 20261231100000 and 20261231200000, which are being built at
 * the same time). Applies after 20261229100000 (part 1: has_capability,
 * require_capability, default privileges that give no one EXECUTE on a new
 * function) and 20261230100000 (the December demo data). It does not need
 * parts 4 or 6.
 *
 *   1. Links (SEC-15). is_safe_external_url(url, allowed hosts): https only,
 *      no user name or password, no localhost, *.localhost, *.local or
 *      *.internal, no IP literal in a private, loopback, link-local, CGNAT,
 *      unspecified, documentation, reserved or multicast range in any form
 *      (decimal, hex, octal, short IPv4, IPv6, IPv4-mapped, IPv4-compatible,
 *      NAT64; spec 34's tmf_ipv4_from_numeric reads the numeric forms), and
 *      the host equal to an allowed entry or a subdomain of one. It is
 *      checked against the same case table as the client's safeExternalUrl
 *      (src/lib/urlCases.json). financing_providers gains allowed_hosts (the
 *      sandbox: aventa.example). save_financing_connection refuses an
 *      endpoint off those hosts; the webhook ingest and the dispatcher's
 *      answer (financing_ingest_core, financing_mark_sent_core) keep a
 *      manage_url or redirect_url only on them, and otherwise drop it and say
 *      "Link refused: not on the provider's allowed hosts"; financing_apply
 *      hands the buyer a redirect only on them.
 *   2. Masking (SEC-16). refunds.customer, detail and evidence,
 *      stock_unit.customer and notification_log.body are tagged in
 *      pii_columns (notification_log.recipient was tagged by spec 37), and
 *      refunds_protected and stock_unit_protected are built, with
 *      notification_log_protected rebuilt. A seller sees the buyer's name on
 *      a refund and a unit masked (initials). anon loses the untagged columns
 *      pii_build_view hands back (no signed-out page reads these tables).
 *      notification_log.destination is not tagged: it is the recipient's
 *      market code (KE, IN), not an address, and the cost report reads it.
 *      loyalty_ledger is checked and waived: `member` is a member id and
 *      `note` is written by the platform about the order, never a name or a
 *      contact detail.
 *   3. Retention (SEC-17). retention_policies, read by operators, changed
 *      only through save_retention_policy (compliance at full). run_retention
 *      (the scheduler or the service role) clears or deletes only what a
 *      policy says is due, on an allow-list of tables written in the function
 *      itself; orders, invoices, the ledger, settlement, refunds, payments and
 *      the audit logs are seeded as `keep` (statutory, 8 years) and can never
 *      be a clearing or deleting policy (a check constraint). run_nightly
 *      runs it last: sixteen jobs.
 *   4. Erasure (SEC-17). consumer_data_requests gains its decision and
 *      completion; a shopper inserts only an open request.
 *      decide_data_request (compliance at full) approves or refuses one.
 *      erase_customer (compliance at full, an approved erasure request for
 *      that shopper) anonymises the profile, the address book, the
 *      household, the notification log, the names on orders, refunds, units,
 *      tickets and loyalty, deletes saved payment methods (their PSP tokens
 *      are kept, for the PSP-side delete, in erasure_psp_tokens, service role
 *      only) and marks the request completed. Amounts and references stay.
 *      erase_customer_auth (service role only, from the erase-customer Edge
 *      Function) deletes the login's sessions, refresh tokens and factors,
 *      blanks its e-mail and metadata and bans it.
 *
 * Replaced, each its latest copy with only the stated change:
 *   save_financing_connection, financing_ingest_core, financing_mark_sent_core
 *   and financing_apply (20261220200000); z_price_notification
 *   (20261224100000); run_nightly (20261221100000).
 *
 * Grants: every function here is revoked from public and anon, then granted
 * to authenticated, to service_role, or marked "internal: no client role".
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
  if to_regprocedure('public.has_capability(text,text)') is null
     or to_regprocedure('public.require_capability(text,text)') is null
     or to_regclass('public.anon_callable') is null then
    raise exception 'Spec 38 part 8: apply 20261229100000 (spec 38 part 1, signed out runs nothing it should not) first.';
  end if;
  if to_regprocedure('public.pii_build_view(text)') is null
     or to_regprocedure('public.pii_audit(text,text,text,text,text)') is null
     or to_regprocedure('public.pii_mask_json(text,text,jsonb)') is null then
    raise exception 'Spec 38 part 8: apply 20261215100000 (spec 25, personal data masked by role) first.';
  end if;
  if to_regclass('public.notification_log_protected') is null
     or not exists (select 1 from public.pii_columns pc
                     where pc.table_name = 'notification_log' and pc.column_name = 'recipient') then
    raise exception 'Spec 38 part 8: apply 20261224100000 (spec 37, notifications are delivered) first.';
  end if;
  if to_regclass('public.consumer_data_requests') is null then
    raise exception 'Spec 38 part 8: apply 20260730130000 (privacy and data requests) first.';
  end if;
  if to_regprocedure('public.run_nightly(date)') is null
     or to_regprocedure('public.release_due_protections(date)') is null then
    raise exception 'Spec 38 part 8: apply 20261221100000 (spec 33, the fifteen-job night) first.';
  end if;
  if to_regprocedure('public.tmf_ipv4_from_numeric(text)') is null then
    raise exception 'Spec 38 part 8: apply 20261222100000 (spec 34: tmf_ipv4_from_numeric, the host normalisation) first.';
  end if;
  if to_regclass('public.financing_providers') is null
     or to_regprocedure('public.financing_ingest_core(text,text,jsonb,bigint)') is null then
    raise exception 'Spec 38 part 8: apply 20261220200000 (spec 36, device financing) first.';
  end if;
  if to_regclass('public.consumer_payment_tokens') is null then
    raise exception 'Spec 38 part 8: apply 20261229200000 (spec 38 part 2: consumer_payment_tokens) first.';
  end if;
  if to_regclass('auth.users') is null or to_regclass('auth.sessions') is null
     or to_regclass('auth.refresh_tokens') is null or to_regclass('auth.mfa_factors') is null
     or to_regrole('service_role') is null then
    raise exception 'Spec 38 part 8: the auth schema or the service_role role is missing. This migration is for a Supabase project.';
  end if;
  /* Review M1: erase_customer_auth writes the auth schema as this migration's
     owner. Without these privileges every Erase closes no login (502). */
  if not (has_table_privilege(current_user, 'auth.sessions', 'delete')
          and has_table_privilege(current_user, 'auth.refresh_tokens', 'delete')
          and has_table_privilege(current_user, 'auth.mfa_factors', 'delete')
          and has_table_privilege(current_user, 'auth.users', 'update')
          and has_table_privilege(current_user, 'auth.identities', 'update')) then
    raise warning 'SPEC 38 PART 8: % cannot delete auth sessions, refresh tokens or factors, or update auth users and identities, so erase_customer_auth will fail and Erase will not close a login. Grant them, or run this migration as a role that holds them.', current_user;
  end if;
end pre $$;

/* ==================================================== 1. the URL rule === */

/* One authority (host[:port]) read as a browser reads it, or null when it
   cannot be: no user name, no percent-encoding, no backslash, no space or
   control character. A host name is lowercased with its trailing dots
   dropped, and must be ASCII labels; a host whose last label is a number is
   an IPv4 address in one of inet_aton's forms (spec 34's
   tmf_ipv4_from_numeric) or nothing; a bracketed host is an IPv6 address,
   written as inet writes it. The port is the number, with 443 (https's own)
   as no port. Returns {host, port, 'name' | 'ip'}. */
create or replace function public.safe_url_authority(p_auth text)
returns text[] language plpgsql immutable set search_path = public as $$
<<sa>>
declare
  v_auth text := lower(coalesce(p_auth, ''));
  v_host text;
  v_port text;
  v_ip   inet;
  v_v4   text;
begin
  if v_auth = '' or position('@' in v_auth) > 0 or position('%' in v_auth) > 0
     or position(chr(92) in v_auth) > 0 or v_auth ~ '[[:space:][:cntrl:]]' then
    return null;
  end if;
  if v_auth ~ '^\[[0-9a-f:.]+\](:[0-9]*)?$' then
    v_host := substring(v_auth from '^\[([0-9a-f:.]+)\]');
    v_port := substring(v_auth from '^\[[0-9a-f:.]+\]:?([0-9]*)$');
    begin
      v_ip := v_host::inet;
    exception when invalid_text_representation then
      return null;
    end;
    if family(v_ip) <> 6 or masklen(v_ip) <> 128 then
      return null;
    end if;
    v_host := '[' || host(v_ip) || ']';
  elsif v_auth ~ '^[a-z0-9_.-]+(:[0-9]*)?$' then
    v_host := regexp_replace(substring(v_auth from '^([a-z0-9_.-]+)'), '\.+$', '');
    v_port := substring(v_auth from '^[a-z0-9_.-]+:?([0-9]*)$');
    if v_host !~ '^[a-z0-9_-]+(\.[a-z0-9_-]+)*$' then
      return null;
    end if;
    if regexp_replace(v_host, '^.*\.', '') ~ '^(0x[0-9a-f]*|[0-9]+)$' then
      v_v4 := public.tmf_ipv4_from_numeric(v_host);
      if v_v4 is null then
        return null;
      end if;
      v_host := v_v4;
      v_ip := v_v4::inet;
    end if;
  else
    return null;
  end if;

  v_port := coalesce(v_port, '');
  if v_port <> '' then
    if v_port ~ '^0+$' then
      return null;
    end if;
    v_port := ltrim(v_port, '0');
    if char_length(v_port) > 5 then
      return null;
    end if;
    if v_port::integer > 65535 then
      return null;
    end if;
    if v_port = '443' then
      v_port := '';
    end if;
  end if;
  return array[v_host, v_port, case when v_ip is null then 'name' else 'ip' end];
end sa $$;

comment on function public.safe_url_authority(text) is
  'Spec 38 part 8: an authority (host[:port]) normalised as a browser reads it, {host, port, name|ip}, or null when it cannot be read. Used by is_safe_external_url.';

revoke all on function public.safe_url_authority(text) from public, anon, authenticated;
grant execute on function public.safe_url_authority(text) to service_role;

/* The URL rule (section 10). True only for an https URL with no
   credentials, on a public host that is an allowed entry or a subdomain of
   one, on the entry's port. An entry is `host`, `host:port` or
   `https://host[:port]`; an IP literal entry matches only exactly. The
   blocked ranges are spec 34's callback list. */
create or replace function public.is_safe_external_url(p_url text, p_allowed text[])
returns boolean language plpgsql immutable set search_path = public as $$
<<su>>
declare
  v_url text := btrim(coalesce(p_url, ''), ' ');
  v_a   text[];
  v_e   text[];
  v_ent text;
  v_ea  text;
begin
  if v_url = '' or char_length(v_url) > 2048 or v_url ~ '[[:cntrl:]]' or v_url !~* '^https://' then
    return false;
  end if;
  v_a := public.safe_url_authority(substring(v_url from '^[A-Za-z]+://([^/?#]*)'));
  if v_a is null then
    return false;
  end if;
  if v_a[3] = 'name' then
    if v_a[1] = 'localhost' or v_a[1] ~ '\.(localhost|local|internal)$' then
      return false;
    end if;
  elsif (case when v_a[1] like '[%' then substr(v_a[1], 2, char_length(v_a[1]) - 2) else v_a[1] end)::inet
        <<= any (array['0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12',
                       '192.0.0.0/24', '192.0.2.0/24', '192.168.0.0/16', '198.18.0.0/15', '198.51.100.0/24',
                       '203.0.113.0/24', '224.0.0.0/3',
                       '::/96', '::ffff:0:0/96', '64:ff9b::/32', '100::/64', '2001::/32', '2001:db8::/32',
                       '2002::/16', 'fc00::/7', 'fe80::/10', 'fec0::/10', 'ff00::/8']::inet[]) then
    return false;
  end if;

  foreach v_ent in array coalesce(p_allowed, '{}'::text[]) loop
    v_ea := lower(btrim(coalesce(v_ent, '')));
    if v_ea ~ '^[a-z][a-z0-9+.-]*://' then
      if v_ea !~ '^https://' then
        continue;
      end if;
      v_ea := substring(v_ea from '^https://([^/?#]*)');
    else
      v_ea := substring(v_ea from '^([^/?#]*)');
    end if;
    v_e := public.safe_url_authority(v_ea);
    if v_e is null or v_e[2] is distinct from v_a[2] then
      continue;
    end if;
    if v_a[1] = v_e[1] then
      return true;
    end if;
    if v_a[3] = 'name' and v_e[3] = 'name' and right(v_a[1], char_length(v_e[1]) + 1) = '.' || v_e[1] then
      return true;
    end if;
  end loop;
  return false;
end su $$;

comment on function public.is_safe_external_url(text, text[]) is
  'Spec 38 section 10: true only for an https URL with no credentials, on a public host (no private, loopback, link-local, CGNAT or other reserved IP literal in any form, no localhost, *.local or *.internal) that equals an allowed entry or is a subdomain of one. Tested against src/lib/urlCases.json, as the client''s safeExternalUrl is.';

revoke all on function public.is_safe_external_url(text, text[]) from public, anon, authenticated;
grant execute on function public.is_safe_external_url(text, text[]) to service_role;

/* ====================================== 2. the financier's own hosts === */

alter table public.financing_providers
  add column if not exists allowed_hosts text[] not null default '{}'::text[];

comment on column public.financing_providers.allowed_hosts is
  'Spec 38 part 8: the hosts this financier''s endpoint and links may be on (host, host:port or https://host[:port]; a subdomain of an entry passes). Written by migrations only. An endpoint, a redirect_url or a manage_url elsewhere is refused.';

/* The seeded sandbox financier's pages are on aventa.example. Any other
   provider without a list takes the hosts of the pages the operator
   configured for it (plans, complaints), with www. dropped: the client's
   financierHosts rule. A list already set is left alone. */
update public.financing_providers pr
   set allowed_hosts = array['aventa.example']
 where pr.id = 'sandbox' and pr.allowed_hosts = '{}'::text[];

update public.financing_providers pr
   set allowed_hosts = coalesce((
         select array_agg(distinct y.h order by y.h)
           from (select regexp_replace(substring(lower(x.u) from '^https://([a-z0-9_.-]+)(:[0-9]+)?(/|$)'), '^www\.', '') as h
                   from unnest(array[pr.manage_url, pr.complaints_url]) as x(u)) y
          where y.h is not null and y.h <> ''), '{}'::text[])
 where pr.allowed_hosts = '{}'::text[];

create or replace function public.financing_provider_hosts(p_provider text)
returns text[] language sql stable set search_path = public as $$
  select coalesce((select pr.allowed_hosts from public.financing_providers pr where pr.id = p_provider), '{}'::text[])
$$;

comment on function public.financing_provider_hosts(text) is
  'Spec 38 part 8: a financier''s allowed hosts (none for an unknown provider).';

revoke all on function public.financing_provider_hosts(text) from public, anon, authenticated; -- internal: no client role

/* save_financing_connection: 20261220200000 (its latest definition).
   Changed only: an endpoint that is new, or saved in live mode, must pass
   is_safe_external_url against the provider's allowed hosts (the sandbox
   financier's in-database endpoint excepted), checked before anything is
   written. An unchanged endpoint in sandbox mode is not re-checked, so a
   connection can always be paused. */
create or replace function public.save_financing_connection(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sc>>
declare
  c        public.financing_connections%rowtype;
  v_ep     text;
  v_mid    text;
  v_auth   text;
  v_mode   text;
  v_hint   text;
  v_whint  text;
  v_dirty  boolean;
  v_ok     boolean;
  v_paused timestamptz;
  v_reason text;
  v_before text;
begin
  if not public.financing_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator changes a financing connection.';
  end if;
  select * into c from public.financing_connections x where x.id = p ->> 'id' for update;
  if not found then
    raise exception 'There is no financing connection %.', p ->> 'id';
  end if;
  v_ep := coalesce(nullif(btrim(p ->> 'endpoint'), ''), c.endpoint);
  v_mid := coalesce(nullif(btrim(p ->> 'merchant_id'), ''), c.merchant_id);
  v_auth := coalesce(nullif(p ->> 'auth_method', ''), c.auth_method);
  v_mode := coalesce(nullif(p ->> 'mode', ''), c.mode);
  if v_mode not in ('sandbox', 'live') then
    raise exception 'A connection is sandbox or live, not %.', v_mode;
  end if;
  /* Spec 38 part 8 (SEC-15): a new endpoint, or any endpoint in live mode,
     is https on the financier's own hosts. */
  if v_ep is not null and (v_ep is distinct from c.endpoint or v_mode = 'live')
     and not (v_ep = 'sandbox://in-database'
              and exists (select 1 from public.financing_providers pr where pr.id = c.provider_id and pr.kind = 'sandbox'))
     and not public.is_safe_external_url(v_ep, public.financing_provider_hosts(c.provider_id)) then
    raise exception using errcode = '22023',
      message = format('The endpoint must be an https address on the financier''s own hosts (%s), with no user name, password or private address.',
                       coalesce(nullif(array_to_string(public.financing_provider_hosts(c.provider_id), ', '), ''), 'none are set'));
  end if;
  /* A secret is never taken here: it is put in Vault by SQL, under the
     connection's name, and only its last characters are given here. */
  if nullif(btrim(coalesce(p ->> 'secret', p ->> 'webhook_secret', '')), '') is not null then
    raise exception 'Secrets are not saved here. Put them in Vault (select vault.create_secret(''<secret>'', ''financing_%_%_api'') and ''…_webhook''), then give their last four characters as the hints.',
      c.provider_id, lower(c.market);
  end if;
  v_hint := coalesce(nullif(btrim(p ->> 'secret_hint'), ''), c.secret_hint);
  v_whint := coalesce(nullif(btrim(p ->> 'webhook_secret_hint'), ''), c.webhook_secret_hint);
  if length(coalesce(v_hint, '')) > 8 or length(coalesce(v_whint, '')) > 8 then
    raise exception 'A hint is the last four characters of a secret, never the secret.';
  end if;
  if v_mode = 'live' and exists (select 1 from public.financing_providers pr where pr.id = c.provider_id and pr.kind = 'sandbox') then
    raise exception 'The sandbox financier runs inside the database and cannot go live.';
  end if;
  /* A test in one mode is not a test of the other. */
  v_dirty := v_ep is distinct from c.endpoint or v_mid is distinct from c.merchant_id
          or v_auth is distinct from c.auth_method or v_hint is distinct from c.secret_hint
          or v_whint is distinct from c.webhook_secret_hint or v_mode is distinct from c.mode;
  v_ok := case when v_dirty then null else c.last_test_ok end;
  /* Go live only from a passing test of exactly what is saved. The switch
     itself resets the test: the connection is not `connected` (and offers
     nothing) until a test passes in live mode. */
  if v_mode = 'live' and c.mode <> 'live'
     and (c.last_test_ok is not true or v_ep is distinct from c.endpoint or v_mid is distinct from c.merchant_id
          or v_auth is distinct from c.auth_method or v_hint is distinct from c.secret_hint) then
    raise exception 'Test the connection as saved before going live.';
  end if;
  if coalesce((p ->> 'paused')::boolean, c.paused_at is not null) then
    v_reason := coalesce(nullif(btrim(p ->> 'pause_reason'), ''), c.pause_reason);
    if v_reason is null then
      raise exception 'Say why the connection is paused.';
    end if;
    v_paused := coalesce(c.paused_at, now());
  else
    v_paused := null;
    v_reason := null;
  end if;
  v_before := format('%s, %s, %s; %s', coalesce(c.endpoint, 'no endpoint'), c.auth_method, c.mode, c.status);

  update public.financing_connections x
     set endpoint = v_ep, merchant_id = v_mid, auth_method = v_auth, mode = v_mode,
         secret_hint = v_hint, webhook_secret_hint = v_whint,
         funding_days = coalesce((p ->> 'funding_days')::integer, x.funding_days),
         last_test_ok = v_ok,
         last_test_note = case when v_dirty then 'Changed since the last test.' else x.last_test_note end,
         paused_at = v_paused, pause_reason = v_reason,
         status = public.financing_connection_status_for(v_ep, v_mode, v_ok, v_paused is not null),
         updated_at = now(), updated_by = public.requirement_actor()
   where x.id = c.id
  returning * into c;

  perform public.financing_audit('Financing connection saved', c.id, v_before,
    format('%s, %s, %s; %s', coalesce(c.endpoint, 'no endpoint'), c.auth_method, c.mode, c.status));
  return to_jsonb(c);
end sc $$;

revoke all on function public.save_financing_connection(jsonb) from public, anon, authenticated;
grant execute on function public.save_financing_connection(jsonb) to authenticated;

/* financing_ingest_core: 20261220200000 (its latest definition). Changed
   only: a manage_url or redirect_url in the event that is not on the
   provider's allowed hosts is dropped before the event is stored or applied
   (so the plan keeps the link it had), and the event's error says "Link
   refused: not on the provider's allowed hosts". The handler around
   financing_apply_event is kept as it was: it records any fault on the event
   so the financier is answered. */
create or replace function public.financing_ingest_core(p_provider text, p_market text, p_event jsonb,
                                                        p_replay bigint default null)
returns text language plpgsql security definer set search_path = public as $$
<<ic>>
declare
  v_eid   text := p_event ->> 'event_id';
  v_type  text := p_event ->> 'type';
  v_id    bigint;
  v_state text;
  v_err   text;
  v_event jsonb := p_event;
  v_hosts text[];
  v_key   text;
  v_link  text;
begin
  if v_eid is null or v_type is null then
    raise exception 'An event needs an event_id and a type.';
  end if;
  /* Spec 38 part 8 (SEC-15): a link the financier sends is kept only on its
     own hosts. */
  v_hosts := public.financing_provider_hosts(p_provider);
  foreach v_key in array array['manage_url', 'redirect_url'] loop
    if v_event ->> v_key is not null and not public.is_safe_external_url(v_event ->> v_key, v_hosts) then
      v_event := v_event - v_key;
      v_link := 'Link refused: not on the provider''s allowed hosts';
    end if;
  end loop;
  if p_replay is null then
    insert into public.financing_events (provider_id, market, event_id, type, occurred_at, application_ref, body)
    values (p_provider, p_market, v_eid, v_type, (v_event ->> 'occurred_at')::timestamptz,
            coalesce(v_event ->> 'application_ref', v_event ->> 'provider_ref'), public.financing_event_body(v_event))
    on conflict (provider_id, event_id) do nothing
    returning id into v_id;
    if v_id is null then
      update public.financing_events e set duplicates = e.duplicates + 1, last_duplicate_at = now()
       where e.provider_id = p_provider and e.event_id = ic.v_eid;
      return 'duplicate';
    end if;
  else
    v_id := p_replay;
  end if;

  begin
    v_state := public.financing_apply_event(p_provider, p_market, v_event);
  exception when others then
    v_state := 'failed';
    v_err := left(format('%s (%s)', sqlerrm, sqlstate), 500);
  end;

  update public.financing_events e
     set state = v_state, error = coalesce(v_err, v_link), ignored_reason = null
   where e.id = v_id;
  return v_state;
end ic $$;

revoke all on function public.financing_ingest_core(text, text, jsonb, bigint) from public, anon, authenticated; -- internal: no client role

/* financing_mark_sent_core: 20261220200000 (its latest definition). Changed
   only: a redirect_url the financier answers with that is not on its
   allowed hosts is not kept, and the call's last_error says so. */
create or replace function public.financing_mark_sent_core(p_outbox uuid, p_ok boolean, p_http integer,
                                                           p_error text, p_response jsonb)
returns text language plpgsql security definer set search_path = public as $$
<<ms>>
declare
  v_ob    public.financing_outbox%rowtype;
  v_delay interval;
  v_state text;
  v_keep  jsonb;
  v_link  text;
begin
  select * into v_ob from public.financing_outbox o where o.id = p_outbox for update;
  if not found then
    raise exception 'There is no call %.', p_outbox;
  end if;
  if v_ob.state in ('confirmed', 'dropped') then
    return v_ob.state;
  end if;
  v_keep := jsonb_strip_nulls(jsonb_build_object('provider_ref', p_response ->> 'provider_ref',
                                                 'redirect_url', p_response ->> 'redirect_url'));
  /* Spec 38 part 8 (SEC-15): a redirect is kept only on the financier's own hosts. */
  if v_keep ->> 'redirect_url' is not null
     and not public.is_safe_external_url(v_keep ->> 'redirect_url', public.financing_provider_hosts(
           (select c.provider_id from public.financing_connections c where c.id = v_ob.connection_id))) then
    v_keep := v_keep - 'redirect_url';
    v_link := 'Link refused: not on the provider''s allowed hosts';
  end if;
  if p_ok then
    if v_ob.kind in ('ping', 'status', 'rate_card') then
      v_state := 'confirmed';
    else
      v_state := 'sent';
    end if;
    update public.financing_outbox o
       set state = v_state, attempts = o.attempts + 1, sent_at = now(),
           confirmed_at = case when v_state = 'confirmed' then now() else o.confirmed_at end,
           last_http_status = p_http, last_error = v_link, response = v_keep
     where o.id = v_ob.id;
    update public.financing_connections c set last_call_at = now(), last_error = null where c.id = v_ob.connection_id;
    if v_ob.kind = 'create_application' then
      update public.financing_applications fa
         set provider_ref = coalesce(v_keep ->> 'provider_ref', fa.provider_ref),
             redirect_url = coalesce(v_keep ->> 'redirect_url', fa.redirect_url)
       where fa.id = v_ob.application_id;
    elsif v_ob.kind = 'ping' then
      update public.financing_connections c
         set last_test_at = now(), last_test_ok = true, last_test_note = format('Test call answered (HTTP %s).', coalesce(p_http, 200)),
             status = public.financing_connection_status_for(c.endpoint, c.mode, true, c.paused_at is not null)
       where c.id = v_ob.connection_id;
    end if;
    return v_state;
  end if;

  v_delay := public.financing_retry_delay(v_ob.attempts + 1);
  if v_delay is null then
    v_state := 'failed';
  else
    v_state := 'pending';
  end if;
  update public.financing_outbox o
     set state = v_state, attempts = o.attempts + 1,
         next_attempt_at = case when v_delay is null then o.next_attempt_at else now() + v_delay end,
         last_http_status = p_http, last_error = left(coalesce(p_error, 'The call failed.'), 500)
   where o.id = v_ob.id;
  update public.financing_connections c
     set last_error = left(coalesce(p_error, 'The call failed.'), 500), last_error_at = now(),
         status = case when c.status = 'connected' and v_state = 'failed' then 'failing' else c.status end
   where c.id = v_ob.connection_id;
  if v_ob.kind = 'ping' then
    update public.financing_connections c
       set last_test_at = now(), last_test_ok = false, last_test_note = left(coalesce(p_error, 'The test call failed.'), 300),
           status = public.financing_connection_status_for(c.endpoint, c.mode, false, c.paused_at is not null)
     where c.id = v_ob.connection_id;
  end if;
  return v_state;
end ms $$;

revoke all on function public.financing_mark_sent_core(uuid, boolean, integer, text, jsonb) from public, anon, authenticated; -- internal: no client role

/* financing_apply: 20261220200000 (its latest definition). Changed only:
   the redirect it hands the buyer (both answers) is the stored one only when
   it is on the provider's allowed hosts, else null (the sandbox's in-app
   `sandbox://` address included, which the client never followed). */
create or replace function public.financing_apply(p_attempt text, p_product text, p_consent boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ap>>
declare
  v_uid  uuid := auth.uid();
  v_pa   public.payment_attempts%rowtype;
  v_m    public.payment_methods%rowtype;
  v_fp   public.financing_products%rowtype;
  v_pr   public.financing_providers%rowtype;
  v_c    public.financing_connections%rowtype;
  v_mm   public.payment_method_markets%rowtype;
  v_pre  jsonb;
  v_why  text;
  v_id   text;
  v_ob   uuid;
  v_run  text;
  v_refs text[];
  v_out  jsonb;
begin
  if v_uid is null then
    raise exception using errcode = '42501', message = 'Sign in to apply.';
  end if;
  /* Shoppers only in phase 1: a business buys on its account terms. */
  if coalesce(public.current_persona(), '') <> 'consumer' then
    raise exception using errcode = '42501', message = 'Device plans are for shoppers. A business account buys on its own terms.';
  end if;
  select * into v_pa from public.payment_attempts pa where pa.id = p_attempt for update;
  if not found then
    raise exception 'There is no payment %.', p_attempt;
  end if;
  if v_pa.user_id is distinct from v_uid then
    raise exception using errcode = '42501', message = 'That payment is not yours.';
  end if;

  /* Asked twice (a double click, a reload): the first answer. */
  select jsonb_build_object('application', fa.id, 'state', fa.state, 'redirect_url', case when public.is_safe_external_url(fa.redirect_url, public.financing_provider_hosts(fa.provider_id)) then fa.redirect_url end, 'already', true)
    into v_out
    from public.financing_applications fa where fa.attempt_id = v_pa.id;
  if v_out is not null then
    return v_out;
  end if;

  select * into v_m from public.payment_methods m where m.id = v_pa.method_id;
  if v_m.kind is distinct from 'financing' or v_pa.purpose <> 'order' then
    raise exception '% is not a device plan payment.', v_pa.reference;
  end if;
  if v_pa.state <> 'initiated' then
    raise exception 'Payment % is already %.', v_pa.reference, v_pa.state;
  end if;
  if not coalesce(p_consent, false) then
    raise exception 'Tick the box to agree to what is sent to the financier before you continue.';
  end if;

  select * into v_fp from public.financing_products fp where fp.id = p_product;
  if not found or v_fp.market is distinct from v_pa.market_code or v_fp.currency is distinct from v_pa.currency
     or v_fp.effective_from > current_date or (v_fp.effective_to is not null and v_fp.effective_to < current_date) then
    raise exception 'That plan is not offered for this payment.';
  end if;
  select * into v_c from public.financing_connections c where c.provider_id = v_fp.provider_id and c.market = v_fp.market;
  if not found or not public.financing_offerable(v_c.id) or not public.financing_product_consistent(v_fp.id) then
    raise exception 'That plan is not offered at the moment. Pay another way.';
  end if;
  select * into v_pr from public.financing_providers pr where pr.id = v_fp.provider_id;
  select * into v_mm from public.payment_method_markets l where l.method_id = v_m.id and l.market_code = v_pa.market_code;
  if (v_fp.min_amount is not null and v_pa.amount < v_fp.min_amount) or (v_fp.max_amount is not null and v_pa.amount > v_fp.max_amount)
     or (v_mm.min_amount is not null and v_pa.amount < v_mm.min_amount) or (v_mm.max_amount is not null and v_pa.amount > v_mm.max_amount) then
    raise exception 'A % plan covers % to %; this basket is %.', v_fp.term_months, v_fp.min_amount, v_fp.max_amount, v_pa.amount;
  end if;

  if exists (select 1 from public.orders o where o.payment_ref = v_pa.reference and o.account_id is not null) then
    raise exception using errcode = '42501', message = 'Device plans are for shoppers. A business account buys on its own terms.';
  end if;
  v_why := public.financing_basket_problem(v_fp.category_ids, public.financing_basket_items(v_pa.reference));
  if v_why is not null then
    raise exception '%', v_why;
  end if;
  v_pre := public.financing_prescreen(v_uid, v_pa.amount, v_pa.market_code);
  if not coalesce((v_pre ->> 'eligible')::boolean, false) then
    raise exception '%', v_pre -> 'reasons' -> 0 ->> 'text';
  end if;
  v_why := public.financing_meets_minimums(v_uid, v_fp.id);
  if v_why = 'verify_identity' then
    raise exception 'Instalments need a verified identity. Verify your account to apply.';
  elsif v_why is not null then
    raise exception 'This plan needs a little longer on the network. Choose another term, or pay another way.';
  end if;

  select array_agg(o.order_ref order by o.order_ref) into v_refs
    from public.orders o where o.payment_ref = v_pa.reference and o.status = 'awaiting_payment';

  v_id := 'FA-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into public.financing_applications
    (id, user_id, provider_id, connection_id, product_id, market, currency, attempt_id, payment_ref, order_refs,
     amount, term_months, state, sandbox, consent_at, consent_fields, prescreen_codes, hold_until)
  values
    (v_id, v_uid, v_pr.id, v_c.id, v_fp.id, v_fp.market, v_fp.currency, v_pa.id, v_pa.reference, coalesce(v_refs, '{}'),
     v_pa.amount, v_fp.term_months, 'submitted', v_pr.kind = 'sandbox', now(),
     array['name', 'email', 'mobile', 'delivery city', 'order lines', 'amount'],
     coalesce((select array_agg(r ->> 'code') from jsonb_array_elements(v_pre -> 'reasons') as e(r)), '{}'),
     now() + interval '30 minutes');

  v_ob := public.financing_enqueue(v_id, 'create_application', null, null, null, now() + interval '30 minutes');
  if v_pr.kind = 'sandbox' and v_c.mode = 'sandbox' then
    v_run := public.financing_sandbox_run(v_ob);
  end if;

  select jsonb_build_object('application', fa.id, 'state', fa.state, 'redirect_url', case when public.is_safe_external_url(fa.redirect_url, public.financing_provider_hosts(fa.provider_id)) then fa.redirect_url end, 'already', false)
    into v_out
    from public.financing_applications fa where fa.id = v_id;
  return v_out;
end ap $$;

revoke all on function public.financing_apply(text, text, boolean) from public, anon, authenticated;
grant execute on function public.financing_apply(text, text, boolean) to authenticated;

/* A connection saved before this migration with an endpoint off its
   provider's hosts is named, so the operator fixes it (the dispatcher
   refuses it before reading the secret, part 9). Nothing is changed. */
do $$
<<legacy>>
declare
  v_s text;
begin
  select string_agg(c.id || ' (' || c.endpoint || ')', ', ' order by c.id) into v_s
    from public.financing_connections c
    join public.financing_providers pr on pr.id = c.provider_id
   where c.endpoint is not null
     and not (c.endpoint = 'sandbox://in-database' and pr.kind = 'sandbox')
     and not public.is_safe_external_url(c.endpoint, pr.allowed_hosts);
  if v_s is not null then
    raise notice 'SPEC 38 PART 8: these financing connections have an endpoint off their financier''s allowed hosts; the next save refuses it until it is fixed: %', v_s;
  end if;
end legacy $$;

/* ==================================================== 3. the masking === */

/* When the marketplace first held a subscriber's directory row, so the
   retention clock starts at apply, not at whatever date the telco gave. */
alter table public.telco_identities
  add column if not exists created_at timestamptz not null default now();

comment on column public.telco_identities.created_at is
  'Spec 38 part 8: when the marketplace first held this row (the retention clock for a subscriber never linked to an account).';

/* Whose data a refund and a unit hold: the buyer, a business or a shopper. A
   unit names its buyer through its order. */
insert into public.pii_tables (table_name, area, label, pk_column, subject_kind_sql, subject_id_sql, subject_kinds, person_sql, sort_order)
values
  ('refunds', 'Orders', 'Refunds', 'id',
   'case when t.account_id is not null then ''business'' when t.user_id is not null then ''shopper'' end',
   'case when t.account_id is not null then t.account_id else t.user_id::text end', '{business,shopper}', 't.user_id::text', 11),
  ('stock_unit', 'Orders', 'Serialised units', 'serial',
   '(select case when o.account_id is not null then ''business'' when o.user_id is not null then ''shopper'' end from public.orders o where o.id = t.order_id)',
   '(select case when o.account_id is not null then o.account_id else o.user_id::text end from public.orders o where o.id = t.order_id)', '{business,shopper}',
   '(select o.user_id::text from public.orders o where o.id = t.order_id)', 12)
on conflict (table_name) do update set area = excluded.area, label = excluded.label, pk_column = excluded.pk_column,
  subject_kind_sql = excluded.subject_kind_sql, subject_id_sql = excluded.subject_id_sql,
  subject_kinds = excluded.subject_kinds, person_sql = excluded.person_sql, sort_order = excluded.sort_order;

/* The tags. Spec 37's notification_log.recipient stays as it is. A tag the
   operator has since changed or removed on the screen is not re-imposed by a
   re-run unless the row is missing. */
insert into public.pii_columns (table_name, column_name, class, kind, rule, note, tagged_by)
select v.t, v.c, v.cls, v.k, v.r, v.n, 'Seeded by 20261231300000'
  from (values
    ('refunds',          'customer', 'pi', 'name',      'initials', 'Who asked for the refund'),
    ('refunds',          'detail',   'pi', 'free_text', 'redact',   'The buyer''s own account of what went wrong'),
    ('refunds',          'evidence', 'pi', 'free_text', 'redact',   'What the buyer offered as evidence'),
    ('stock_unit',       'customer', 'pi', 'name',      'initials', 'Who the unit went to'),
    ('notification_log', 'body',     'pi', 'free_text', 'redact',   'What a message said')
  ) as v(t, c, cls, k, r, n)
  join information_schema.columns ic
    on ic.table_schema = 'public' and ic.table_name = v.t and ic.column_name = v.c
on conflict (table_name, column_name) do nothing;

/* Who sees them (a grid the operator has set is left alone). A seller sees
   the buyer's name masked on a refund and on a unit: deciding a refund and
   shipping a unit need the order, not the name (the order's own buyer name
   follows its own grid). A seller deciding a refund reads what the buyer
   wrote and offered in full, because that is the claim it is deciding. A
   colleague in the same business sees all of it. Operators follow their
   role's "See personal information". */
update public.pii_columns pc
   set visibility = jsonb_build_object(
         'seller_counterparty', case
           when pc.column_name = 'customer' then 'masked'
           when pc.table_name = 'refunds' then 'full'
           else public.pii_default_visibility('seller_counterparty', pc.class, pc.kind) end,
         'business_colleague', public.pii_default_visibility('business_colleague', pc.class, pc.kind))
 where pc.visibility = '{}'::jsonb
   and (pc.table_name, pc.column_name) in (('refunds', 'customer'), ('refunds', 'detail'), ('refunds', 'evidence'),
                                           ('stock_unit', 'customer'), ('notification_log', 'body'));

select public.pii_build_view('refunds');
select public.pii_build_view('stock_unit');
select public.pii_build_view('notification_log');
select public.pii_build_view('telco_identities');

/* pii_build_view grants the untagged columns to anon as well (the spec 37
   follow-up). No signed-out page reads these tables (grepped in src/: the
   refunds, units and log screens are all signed in, and the Telco sign-in
   reads its directory through definer functions), so anon loses them again.
   Revoking at table level revokes the column grants with it. */
revoke select on public.refunds, public.stock_unit, public.notification_log, public.telco_identities from anon;
revoke all on public.refunds_protected, public.stock_unit_protected, public.notification_log_protected,
              public.telco_identities_protected from anon;

/* ============================================ 4. requests to be erased === */

alter table public.consumer_data_requests
  add column if not exists decided_by      text,
  add column if not exists decided_at      timestamptz,
  add column if not exists decision_note   text,
  add column if not exists completed_by    text,
  add column if not exists completed_at    timestamptz,
  add column if not exists erasure_summary jsonb,
  add column if not exists auth_done_at    timestamptz;

comment on column public.consumer_data_requests.kind is
  'What was asked for: one of the copy kinds on the Privacy card, or ''erasure'' (erase my personal data, spec 38 part 8).';

alter table public.consumer_data_requests drop constraint if exists consumer_data_requests_status_check;
alter table public.consumer_data_requests add constraint consumer_data_requests_status_check
  check (status in ('open', 'approved', 'refused', 'completed')) not valid;

do $$
<<dv>>
begin
  if exists (select 1 from public.consumer_data_requests r where r.status not in ('open', 'approved', 'refused', 'completed')) then
    raise notice 'SPEC 38 PART 8: some data requests carry a status other than open, approved, refused or completed, so the status check holds for new writes only.';
  else
    alter table public.consumer_data_requests validate constraint consumer_data_requests_status_check;
  end if;
end dv $$;

/* One erasure in hand per shopper at a time. */
create unique index if not exists consumer_data_requests_one_erasure
  on public.consumer_data_requests (user_id) where kind = 'erasure' and status in ('open', 'approved');

/* A shopper raises a request, open, and nothing else: the decision and the
   completion are written by the functions below. The insert policy now says
   `open`, and the shopper's insert grant names the five columns the Privacy
   card writes (the owner is the column default). */
drop policy if exists "owner_insert_consumer_data_requests" on public.consumer_data_requests;
create policy "owner_insert_consumer_data_requests" on public.consumer_data_requests
  for insert to authenticated
  with check (user_id = auth.uid() and current_persona() = 'consumer' and status = 'open');

revoke all on public.consumer_data_requests from anon;
revoke insert, update, delete, truncate on public.consumer_data_requests from authenticated;
grant select on public.consumer_data_requests to authenticated;
grant insert (id, kind, raised, due, status) on public.consumer_data_requests to authenticated;

/* Who decided, as the shopper may see it (review M5): the operator's role,
   never their name. The name is in the audit (pii_audit). */
create or replace function public.data_request_desk()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select r.name from public.operator_roles r where r.id = public.current_operator_role_id()),
                  'The marketplace')
$$;

revoke all on function public.data_request_desk() from public, anon, authenticated; -- internal: no client role

/* Approve or refuse a request: compliance at full. A refusal says why. */
create or replace function public.decide_data_request(p_request text, p_decision text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dd>>
declare
  v_r    public.consumer_data_requests%rowtype;
  v_to   text;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  perform public.require_capability('compliance', 'full');
  if p_decision is null or p_decision not in ('approve', 'refuse') then
    raise exception 'A request is approved or refused.';
  end if;
  select * into v_r from public.consumer_data_requests r where r.id = p_request for update;
  if not found then
    raise exception 'There is no data request %.', coalesce(p_request, '');
  end if;
  if v_r.status <> 'open' then
    raise exception 'Request % is already %.', v_r.id, v_r.status;
  end if;
  if p_decision = 'refuse' and char_length(coalesce(v_note, '')) < 5 then
    raise exception 'Say why the request is refused: the shopper is told.';
  end if;
  v_to := case p_decision when 'approve' then 'approved' else 'refused' end;
  update public.consumer_data_requests r
     set status = v_to, decided_by = public.data_request_desk(), decided_at = now(), decision_note = v_note
   where r.id = v_r.id;
  perform public.pii_audit(case p_decision when 'approve' then 'Data request approved' else 'Data request refused' end,
    'consumer_data_requests:' || v_r.id, 'open', format('%s (%s)%s', v_to, v_r.kind, coalesce(': ' || v_note, '')),
    case when v_r.kind = 'erasure' then 'warning' else 'info' end);
  return jsonb_build_object('request', v_r.id, 'status', v_to);
end dd $$;

comment on function public.decide_data_request(text, text, text) is
  'Spec 38 part 8: approve or refuse an open data request (compliance at full). A refusal needs a reason. Audited under Data protection.';

revoke all on function public.decide_data_request(text, text, text) from public, anon;
grant execute on function public.decide_data_request(text, text, text) to authenticated;

/* The PSP tokens of the payment methods an erasure deleted, kept only for
   the PSP-side delete (the operator, or a live adapter, asks the PSP to
   forget them). The service role only: a token is the PSP's handle on the
   card, not something an operator screen shows. */
create table if not exists public.erasure_psp_tokens (
  request_id text not null references public.consumer_data_requests(id) on delete cascade,
  method_id  text not null,
  psp        text not null,
  psp_token  text not null,
  listed_at  timestamptz not null default now(),
  deleted_at timestamptz,
  primary key (request_id, method_id)
);

comment on table public.erasure_psp_tokens is
  'Spec 38 part 8: PSP tokens of payment methods deleted by an erasure, waiting for the PSP-side delete. Service role only.';

alter table public.erasure_psp_tokens enable row level security;
revoke all on public.erasure_psp_tokens from public, anon, authenticated;
grant select, insert, update, delete on public.erasure_psp_tokens to service_role;

/* ===================================== 5. clearing keeps what was billed === */

/* z_price_notification: 20261224100000 (its latest definition). Changed
   only: an update made while retention or erasure clears a message
   (aventa.pii_scrub, set by run_retention and erase_customer around their
   own updates) keeps the row's priced figures, so clearing a body never
   re-prices a message already billed. */
create or replace function public.z_price_notification()
returns trigger language plpgsql as $$
declare
  q jsonb;
  segs integer;
begin
  /* Spec 38 part 8: retention and erasure clear a message's content and keep
     what it was priced at. */
  if tg_op = 'UPDATE' and coalesce(current_setting('aventa.pii_scrub', true), '') = 'on' then
    return new;
  end if;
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

revoke all on function public.z_price_notification() from public, anon, authenticated; -- internal: no client role

/* ============================================ 5b. unit events name nobody === */

/* log_stock_unit: 20260807140000 (its latest definition). Changed only: a
   delivery and a return say "the customer" and the order, never the buyer's
   name, because every holder of the unit (its supplier among them) reads
   stock_unit_event and the name is masked on the unit itself (review I1). */
create or replace function public.log_stock_unit()
returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and new.state is not distinct from old.state then
    return new;
  end if;
  insert into public.stock_unit_event (serial, actor, from_state, to_state, detail, order_ref)
  values (
    new.serial,
    coalesce(current_setting('request.jwt.claim.email', true), 'Warehouse'),
    case when tg_op = 'UPDATE' then old.state end,
    new.state,
    case new.state
      when 'in_stock'    then 'Received into ' || new.warehouse_id
                              || coalesce(' on ' || new.grn_ref, '')
      when 'reserved'    then case new.hold_reason
                                when 'order' then 'Allocated to ' || coalesce(new.order_ref, 'an order')
                                when 'quarantine' then 'Held in quarantine'
                                when 'allocation' then 'Held against a channel allocation'
                                when 'demo' then 'Held for the demo pool'
                                else 'Held for engineering' end
      when 'despatched'  then 'Picked and despatched on ' || coalesce(new.order_ref, 'an order')
      when 'delivered'   then 'Delivered to the customer' || coalesce(' on ' || new.order_ref, '')
      when 'returned'    then 'Came back from the customer' || coalesce(' on ' || new.order_ref, '')
      when 'faulty'      then coalesce(new.note, 'Failed inspection')
      when 'written_off' then coalesce(new.note, 'Written off')
      else new.state end,
    new.order_ref);
  return new;
end $$;

revoke all on function public.log_stock_unit() from public, anon, authenticated; -- internal: no client role

/* The events written before, once: the name goes, the event and its order
   stay. */
update public.stock_unit_event e
   set detail = substring(e.detail from '^(Delivered to|Came back from) ') || ' the customer'
                || coalesce(' on ' || e.order_ref, '')
 where e.detail ~ '^(Delivered to|Came back from) '
   and e.detail !~ '^(Delivered to|Came back from) the customer( on |$)';

/* ======================================================= 6. erasure === */

/* Erase one shopper (section 10): compliance at full, and an approved
   erasure request of theirs. Their name on financial rows becomes "Erased
   customer <short hash>" (a hash of the user and the request, so it cannot
   be worked back); amounts, references, dates and states stay. In detail:
     - consumer_profile: name, e-mail, mobile and date of birth;
     - the address book: deleted (each order keeps the city it was sent to);
     - the household: names and e-mails;
     - saved payment methods: deleted, their PSP tokens listed in
       erasure_psp_tokens for the PSP-side delete;
     - the Telco link: deleted (the directory row then ages out);
     - orders (a shopper's own, not a business's): buyer name and e-mail,
       and the delivery address down to its city and country;
     - refunds: the name, and what the buyer wrote (detail, evidence);
     - units sent on those orders: the name;
     - the notification log: recipient, body and address hint, and a
       message still queued is not sent;
     - tickets the shopper raised: who raised it;
     - loyalty membership: the name.
   Identity documents and device-plan applications are kept: they are held
   under KYC and consumer-credit retention, and the summary says so. The
   login's sessions, factors, e-mail and ban follow from the Edge Function,
   with the service role (erase_customer_auth).
   The writes run as the database rather than as the operator's session
   (the claims are cleared and put back around them): the persona guards on
   orders, refunds and tickets are for application users, and this is the
   marketplace's own correction under an approved request. */
create or replace function public.erase_customer(p_user uuid, p_request text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ec>>
declare
  v_r      public.consumer_data_requests%rowtype;
  v_claims text := current_setting('request.jwt.claims', true);
  v_sub    text := current_setting('request.jwt.claim.sub', true);
  v_tag    text;
  v_mail   text;
  v_name   text;
  v_n      jsonb := '{}'::jsonb;
  v_c      integer;
  v_kept   jsonb;
  v_sum    jsonb;
begin
  perform public.require_capability('compliance', 'full');
  select * into v_r from public.consumer_data_requests r where r.id = p_request for update;
  if not found or v_r.user_id is distinct from p_user or v_r.kind is distinct from 'erasure' then
    raise exception using errcode = '42501',
      message = format('There is no erasure request %s for this customer.', coalesce(p_request, ''));
  end if;
  if v_r.status = 'completed' then
    return jsonb_build_object('request', v_r.id, 'already', true, 'summary', v_r.erasure_summary,
                              'auth_pending', v_r.auth_done_at is null);
  end if;
  if v_r.status <> 'approved' then
    raise exception using errcode = '42501',
      message = format('Request %s is %s. Erasure needs an approved request.', v_r.id, v_r.status);
  end if;
  if not exists (select 1 from public.profiles pr where pr.id = p_user and pr.persona = 'consumer') then
    raise exception using errcode = '42501', message = 'Only a shopper''s account is erased here.';
  end if;

  v_tag := 'Erased customer ' || upper(left(md5(p_user::text || ':' || v_r.id), 6));
  v_mail := 'erased-' || left(md5(p_user::text || ':' || v_r.id), 12) || '@erased.invalid';

  insert into public.erasure_psp_tokens (request_id, method_id, psp, psp_token)
  select v_r.id, t.method_id, t.psp, t.psp_token
    from public.consumer_payment_tokens t
    join public.consumer_payment_methods m on m.id = t.method_id
   where m.user_id = p_user
  on conflict (request_id, method_id) do nothing;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('psp_tokens', v_c);

  select jsonb_build_object(
           'identity_documents', (select count(*) from public.consumer_documents d where d.user_id = p_user),
           'device_plan_applications', (select count(*) from public.financing_applications fa where fa.user_id = p_user),
           'audit_logs', 'kept: statutory, append-only')
    into v_kept;
  /* The name as it was, to find it in ticket messages (review I2). */
  select nullif(btrim(p.name), '') into v_name from public.consumer_profile p where p.user_id = p_user;

  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('aventa.pii_scrub', 'on', true);

  /* Review I2: everything that points at the person goes too: the saved
     payment label (card digits), the city, and who verified them. The market,
     currency, language and time zone stay: they price and word the account's
     records and name nobody. */
  update public.consumer_profile p
     set name = v_tag, email = v_mail, msisdn = '', dob = null,
         city = '', payment_method = '', verified_by = null, verified_at = null, identity_source = 'self'
   where p.user_id = p_user;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('profile', v_c);

  delete from public.consumer_addresses a where a.user_id = p_user;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('addresses', v_c);

  update public.consumer_household h
     set name = case when h.is_you then v_tag else 'Erased member' end, email = v_mail
   where h.user_id = p_user;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('household', v_c);

  delete from public.consumer_payment_methods m where m.user_id = p_user;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('payment_methods', v_c);

  delete from public.identity_links l where l.user_id = p_user;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('telco_link', v_c);

  update public.orders o
     set buyer_name = v_tag,
         buyer_email = case when o.buyer_email is null then null else v_mail end,
         shipping_address = case when o.shipping_address is null then null
                                 else public.pii_mask_json('address', 'city_only', o.shipping_address) end
   where o.user_id = p_user and o.account_id is null;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('orders', v_c);

  update public.refunds r
     set customer = v_tag,
         detail = case when r.detail is null then null else '[erased]' end,
         evidence = case when r.evidence is null then null else '[erased]' end
   where r.user_id = p_user and r.account_id is null;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('refunds', v_c);

  update public.stock_unit su
     set customer = v_tag
   where su.customer is not null
     and su.order_id in (select o.id from public.orders o where o.user_id = p_user and o.account_id is null);
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('units', v_c);

  update public.stock_unit_event e
     set detail = substring(e.detail from '^(Delivered to|Came back from) ') || ' the customer'
                  || coalesce(' on ' || e.order_ref, '')
   where e.detail ~ '^(Delivered to|Came back from) '
     and e.detail !~ '^(Delivered to|Came back from) the customer( on |$)'
     and e.serial in (select su.serial from public.stock_unit su
                       where su.order_id in (select o.id from public.orders o where o.user_id = p_user and o.account_id is null));
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('unit_events', v_c);

  update public.notification_log l
     set recipient = v_tag, body = '[erased]', address_hint = null, address_hash = null,
         state = case when l.state in ('queued', 'sending') then 'suppressed' else l.state end,
         detail = case when l.state in ('queued', 'sending') then 'Not sent: the recipient was erased.' else l.detail end
   where l.user_id = p_user;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('messages', v_c);

  /* Who raised it, and in its messages (review I2): the shopper's own
     messages lose their text, and their name in anybody else's message is
     replaced. */
  update public.support_tickets st
     set opened_by = v_tag,
         messages = case when jsonb_typeof(st.messages) = 'array' then (
           select coalesce(jsonb_agg(
                    case
                      when jsonb_typeof(msg.value) = 'object'
                           and (msg.value ->> 'who' = v_name or msg.value ->> 'who' = st.opened_by)
                        then msg.value || jsonb_build_object('who', v_tag, 'text', '[erased]')
                      when jsonb_typeof(msg.value) = 'object' and char_length(coalesce(v_name, '')) >= 3
                           and position(v_name in coalesce(msg.value ->> 'text', '')) > 0
                        then msg.value || jsonb_build_object('text', replace(msg.value ->> 'text', v_name, v_tag))
                      else msg.value
                    end order by msg.ordinality), '[]'::jsonb)
             from jsonb_array_elements(st.messages) with ordinality as msg(value, ordinality))
           else st.messages end
   where st.user_id = p_user and st.account_id is null;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('tickets', v_c);

  update public.loyalty_members lm
     set name = v_tag
   where lm.user_id = p_user;
  get diagnostics v_c = row_count;
  v_n := v_n || jsonb_build_object('loyalty', v_c);

  perform set_config('aventa.pii_scrub', 'off', true);
  perform set_config('request.jwt.claims', coalesce(v_claims, ''), true);
  perform set_config('request.jwt.claim.sub', coalesce(v_sub, ''), true);

  v_sum := jsonb_build_object('erased_as', v_tag, 'counts', v_n, 'kept', v_kept, 'erased_at', now());
  update public.consumer_data_requests r
     set status = 'completed', completed_at = now(), completed_by = public.data_request_desk(), erasure_summary = v_sum
   where r.id = v_r.id;

  perform public.pii_audit('Customer erased', 'consumer_data_requests:' || v_r.id, 'approved',
    format('%s: %s', v_tag, v_n::text), 'warning');
  return jsonb_build_object('request', v_r.id, 'already', false, 'summary', v_sum, 'auth_pending', true);
end ec $$;

comment on function public.erase_customer(uuid, text) is
  'Spec 38 part 8: erase one shopper under an approved erasure request (compliance at full). Names become "Erased customer <hash>"; amounts and references stay. The login is finished by erase_customer_auth (service role) from the erase-customer Edge Function.';

revoke all on function public.erase_customer(uuid, text) from public, anon;
grant execute on function public.erase_customer(uuid, text) to authenticated;

/* The login's half, with the service role (the erase-customer Edge Function
   calls it after erase_customer answered for the operator): sessions,
   refresh tokens and MFA factors deleted, the e-mail and phone replaced,
   the metadata emptied, the login banned for a century. Only for a request
   erase_customer completed; a repeat changes nothing more. */
create or replace function public.erase_customer_auth(p_user uuid, p_request text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ea>>
declare
  v_claims text := nullif(current_setting('request.jwt.claims', true), '');
  v_r      public.consumer_data_requests%rowtype;
  v_mail   text;
  v_s      integer;
  v_t      integer;
  v_f      integer;
begin
  if not ((v_claims is not null and (v_claims::jsonb ->> 'role') = 'service_role') or public.is_scheduler()) then
    raise exception using errcode = '42501', message = 'Only the erase-customer function finishes an erasure.';
  end if;
  select * into v_r from public.consumer_data_requests r where r.id = p_request for update;
  if not found or v_r.user_id is distinct from p_user or v_r.kind is distinct from 'erasure'
     or v_r.status is distinct from 'completed' then
    raise exception using errcode = '42501', message = 'That erasure has not been carried out.';
  end if;
  if v_r.auth_done_at is not null then
    return jsonb_build_object('request', v_r.id, 'already', true);
  end if;
  v_mail := 'erased-' || left(md5(p_user::text || ':' || v_r.id), 12) || '@erased.invalid';

  delete from auth.refresh_tokens rt where rt.user_id = p_user::text;
  get diagnostics v_t = row_count;
  delete from auth.sessions s where s.user_id = p_user;
  get diagnostics v_s = row_count;
  delete from auth.mfa_factors f where f.user_id = p_user;
  get diagnostics v_f = row_count;
  /* Review M2: one-time tokens (they carry the old address) go too, and a
     pending address change is blanked. auth.audit_log_entries is Auth's own
     append-only log and is kept. */
  if to_regclass('auth.one_time_tokens') is not null then
    execute 'delete from auth.one_time_tokens t where t.user_id = $1' using p_user;
  end if;
  update auth.users u
     set email = v_mail, phone = null, raw_user_meta_data = '{}'::jsonb,
         email_change = '', phone_change = '', email_change_token_new = '',
         banned_until = now() + interval '100 years', updated_at = now()
   where u.id = p_user;
  update auth.identities i
     set identity_data = jsonb_build_object('sub', p_user::text, 'email', v_mail), updated_at = now()
   where i.user_id = p_user;

  update public.consumer_data_requests r set auth_done_at = now() where r.id = v_r.id;
  perform public.pii_audit('Erased customer''s login closed', 'consumer_data_requests:' || v_r.id, null,
    format('%s sessions, %s refresh tokens, %s factors removed; banned', v_s, v_t, v_f), 'warning');
  return jsonb_build_object('request', v_r.id, 'already', false, 'sessions', v_s, 'refresh_tokens', v_t, 'factors', v_f);
end ea $$;

comment on function public.erase_customer_auth(uuid, text) is
  'Spec 38 part 8: the login half of an erasure (service role only): sessions, refresh tokens and factors deleted, e-mail replaced, banned.';

revoke all on function public.erase_customer_auth(uuid, text) from public, anon, authenticated;
grant execute on function public.erase_customer_auth(uuid, text) to service_role;

/* ===================================================== 7. retention === */

create table if not exists public.retention_policies (
  id          text primary key,
  table_name  text not null,
  column_name text,
  action      text not null check (action in ('null_column', 'delete_row', 'keep')),
  after       interval not null check (after >= interval '1 day'),
  why         text not null check (char_length(btrim(why)) >= 10),
  enabled     boolean not null default true,
  sort_order  integer not null default 0,
  updated_at  timestamptz not null default now(),
  updated_by  text not null default 'Seeded by 20261231300000',
  constraint retention_policies_column_check check ((action = 'null_column') = (column_name is not null)),
  /* Statutory records are kept, never cleared or deleted by a policy. */
  constraint retention_policies_statutory_check check (
    action = 'keep' or table_name not in ('orders', 'order_items', 'order_part', 'consumer_bills', 'enterprise_invoices',
      'enterprise_invoice_lines', 'gl_postings', 'wallet_ledger', 'wallets', 'payment_attempts', 'payment_events',
      'settlement_lines', 'settlement_statements', 'settlement_run', 'settlement_refund_applied', 'refunds',
      'financing_payouts', 'financing_payout_lines', 'financing_plans', 'financing_applications',
      'operator_audit_log', 'consumer_audit_log', 'einvoice_clearance', 'consumer_data_requests'))
);

comment on table public.retention_policies is
  'Spec 38 part 8: how long personal data is kept. null_column clears a column, delete_row deletes rows, keep is a statutory record the retention job never acts on. Read by operators; changed only with save_retention_policy (compliance at full).';

alter table public.retention_policies enable row level security;
drop policy if exists operator_read_retention_policies on public.retention_policies;
create policy operator_read_retention_policies on public.retention_policies for select to authenticated
  using (public.current_persona() = 'operator');
revoke all on public.retention_policies from public, anon, authenticated;
grant select on public.retention_policies to authenticated;

/* The API call log policy is seeded switched off on this demo project
   (the controller's decision, fix round 1): its history dates from July and
   August 2026, so the first night would empty the developer portal. Switching
   it on is compliance at full (save_retention_policy). The others are on. */
insert into public.retention_policies (id, table_name, column_name, action, after, why, enabled, sort_order) values
  ('api_call_log', 'api_call_log', null, 'delete_row', interval '90 days',
   'Who called which API and when: kept for support and abuse review, then deleted. Off on the demo project, whose API history (July and August 2026) the developer portal shows; switch it on for production.',
   false, 10)
on conflict (id) do nothing;

insert into public.retention_policies (id, table_name, column_name, action, after, why, sort_order) values
  ('notification_log.body', 'notification_log', 'body', 'null_column', interval '180 days',
   'What a message said: cleared once a delivery question is unlikely. The row stays as the record it was sent.', 20),
  ('notification_log.recipient', 'notification_log', 'recipient', 'null_column', interval '180 days',
   'Who a message went to, by name, e-mail or number: cleared with the body. (The spec''s "destination" is the recipient''s market, not an address, and is kept for the cost report.)', 21),
  ('notification_log.address_hint', 'notification_log', 'address_hint', 'null_column', interval '180 days',
   'The masked address a message went to: cleared with the body.', 22),
  ('notification_log.address_hash', 'notification_log', 'address_hash', 'null_column', interval '180 days',
   'The hash of the address a message went to: cleared with the body (an opt-out keeps its own hash).', 22),
  ('notification_log', 'notification_log', null, 'delete_row', interval '2 years',
   'The record that a message was sent: deleted after two years. A message still queued or sending is never touched.', 23),
  ('pii_access_log', 'pii_access_log', null, 'delete_row', interval '3 years',
   'Who read a masked value under a grant: kept three years for review, then deleted.', 30),
  ('scheduled_job_log', 'scheduled_job_log', null, 'delete_row', interval '1 year',
   'What each nightly job did: kept a year.', 40),
  ('sso_attempts', 'sso_attempts', null, 'delete_row', interval '30 days',
   'Single sign-on attempts (spec 38 part 7): kept a month for lock-out review. Skipped until the table exists.', 50),
  ('telco_identities', 'telco_identities', null, 'delete_row', interval '1 year',
   'A subscriber in the Telco directory who never linked a marketplace account: deleted a year after the marketplace first held it.', 60),
  ('statutory.orders', 'orders', null, 'keep', interval '8 years',
   'Orders and their lines: statutory records, kept eight years. Never purged by this job.', 100),
  ('statutory.order_items', 'order_items', null, 'keep', interval '8 years',
   'Order lines: statutory records, kept eight years. Never purged by this job.', 101),
  ('statutory.consumer_bills', 'consumer_bills', null, 'keep', interval '8 years',
   'Shopper bills: statutory records, kept eight years. Never purged by this job.', 102),
  ('statutory.enterprise_invoices', 'enterprise_invoices', null, 'keep', interval '8 years',
   'Business invoices and their lines: statutory records, kept eight years. Never purged by this job.', 103),
  ('statutory.gl_postings', 'gl_postings', null, 'keep', interval '8 years',
   'The ledger: statutory records, kept eight years. Never purged by this job.', 104),
  ('statutory.wallet_ledger', 'wallet_ledger', null, 'keep', interval '8 years',
   'Wallet movements: statutory records, kept eight years. Never purged by this job.', 105),
  ('statutory.payment_attempts', 'payment_attempts', null, 'keep', interval '8 years',
   'Payments: statutory records, kept eight years. Never purged by this job.', 106),
  ('statutory.settlement_lines', 'settlement_lines', null, 'keep', interval '8 years',
   'Settlement lines and statements: statutory records, kept eight years. Never purged by this job.', 107),
  ('statutory.refunds', 'refunds', null, 'keep', interval '8 years',
   'Refunds: statutory records, kept eight years. Never purged by this job (an erasure replaces the name).', 108),
  ('statutory.operator_audit_log', 'operator_audit_log', null, 'keep', interval '8 years',
   'The operator audit log: kept eight years. Never purged by this job.', 109),
  ('statutory.consumer_audit_log', 'consumer_audit_log', null, 'keep', interval '8 years',
   'The shopper audit log: kept eight years. Never purged by this job.', 110)
on conflict (id) do nothing;

/* Change how long a policy keeps, or switch it off: compliance at full. A
   statutory row is not changed here. 7 days to 10 years. */
create or replace function public.save_retention_policy(p_id text, p_days integer, p_enabled boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sp>>
declare
  v_p public.retention_policies%rowtype;
  v_after interval;
begin
  perform public.require_capability('compliance', 'full');
  select * into v_p from public.retention_policies rp where rp.id = p_id for update;
  if not found then
    raise exception 'There is no retention policy %.', coalesce(p_id, '');
  end if;
  if v_p.action = 'keep' then
    raise exception using errcode = '42501',
      message = format('%s is a statutory record. It is kept and is not changed here.', v_p.table_name);
  end if;
  if p_days is not null and (p_days < 7 or p_days > 3650) then
    raise exception 'Keep it between 7 days and 10 years (3650 days).';
  end if;
  v_after := coalesce(make_interval(days => p_days), v_p.after);
  update public.retention_policies rp
     set after = v_after, enabled = coalesce(p_enabled, rp.enabled),
         updated_at = now(), updated_by = public.requirement_actor()
   where rp.id = v_p.id
  returning * into v_p;
  perform public.pii_audit('Retention policy changed', 'retention_policies:' || v_p.id, null,
    format('%s after %s, %s', v_p.action, v_p.after, case when v_p.enabled then 'on' else 'off' end), 'warning');
  return to_jsonb(v_p);
end sp $$;

comment on function public.save_retention_policy(text, integer, boolean) is
  'Spec 38 part 8: change how long a retention policy keeps (7 to 3650 days) or switch it off (compliance at full). Statutory rows are refused. Audited.';

revoke all on function public.save_retention_policy(text, integer, boolean) from public, anon;
grant execute on function public.save_retention_policy(text, integer, boolean) to authenticated;

/* The nightly retention job. Only what a policy says is due, and only on the
   tables written here, each with the date it is measured from and what is
   never touched (a message still queued or sending; a Telco subscriber
   linked to an account). A policy for any other table is skipped and said
   so; a statutory (`keep`) policy is never acted on. A cleared column takes
   null, or "[removed by retention]" where it cannot be null. p_dry_run
   counts without changing anything. The scheduler and the service role
   only. Writes nothing to scheduled_job_log itself: run_nightly writes the
   job's row with this answer, the counts per policy. */
create or replace function public.run_retention(p_as_of date default current_date, p_dry_run boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rr>>
declare
  v_claims  text := nullif(current_setting('request.jwt.claims', true), '');
  v_p       record;
  v_date    text;
  v_cond    text;
  v_cut     timestamptz;
  v_val     text;
  v_n       bigint;
  v_out     jsonb := '[]'::jsonb;
  v_deleted bigint := 0;
  v_cleared bigint := 0;
begin
  if not ((v_claims is not null and (v_claims::jsonb ->> 'role') = 'service_role') or public.is_scheduler()) then
    raise exception using errcode = '42501', message = 'Retention runs only on the schedule.';
  end if;
  perform set_config('aventa.pii_scrub', 'on', true);

  for v_p in
    select rp.* from public.retention_policies rp
     where rp.enabled and rp.action <> 'keep'
     order by case rp.action when 'null_column' then 0 else 1 end, rp.sort_order, rp.id
  loop
    v_date := null;
    v_cond := 'true';
    if v_p.table_name = 'api_call_log' then
      v_date := 'called_at';
    elsif v_p.table_name = 'notification_log' then
      v_date := 'sent_at';
      v_cond := 't.state not in (''queued'', ''sending'')';
    elsif v_p.table_name = 'pii_access_log' then
      v_date := 'read_at';
    elsif v_p.table_name = 'scheduled_job_log' then
      v_date := 'started_at';
    elsif v_p.table_name = 'telco_identities' then
      v_date := 'created_at';
      v_cond := 'not exists (select 1 from public.identity_links l where l.subject = t.subject)';
    elsif v_p.table_name = 'sso_attempts' and to_regclass('public.sso_attempts') is not null then
      select a.attname::text into v_date
        from pg_attribute a
       where a.attrelid = 'public.sso_attempts'::regclass and a.attnum > 0 and not a.attisdropped
         and a.attname in ('attempted_at', 'created_at', 'at')
       order by array_position(array['attempted_at', 'created_at', 'at'], a.attname::text)
       limit 1;
    end if;
    if v_date is null then
      v_out := v_out || jsonb_build_object('policy', v_p.id, 'table', v_p.table_name, 'skipped',
        case when v_p.table_name = 'sso_attempts' then 'The table is not there yet.'
             else 'Not a table the retention job acts on.' end);
      continue;
    end if;
    /* Only the columns a policy may clear, never a key or a date. */
    if v_p.action = 'null_column'
       and (v_p.table_name, v_p.column_name) not in (('notification_log', 'body'), ('notification_log', 'recipient'),
                                                    ('notification_log', 'address_hint'), ('notification_log', 'address_hash'),
                                                    ('notification_log', 'subject')) then
      v_out := v_out || jsonb_build_object('policy', v_p.id, 'table', v_p.table_name, 'skipped',
        'Not a column the retention job clears.');
      continue;
    end if;

    v_cut := p_as_of::timestamptz - v_p.after;
    if v_p.action = 'delete_row' then
      if p_dry_run then
        execute format('select count(*) from public.%I t where t.%I < $1 and (%s)', v_p.table_name, v_date, v_cond)
          into v_n using v_cut;
      else
        execute format('delete from public.%I t where t.%I < $1 and (%s)', v_p.table_name, v_date, v_cond)
          using v_cut;
        get diagnostics v_n = row_count;
      end if;
      v_deleted := v_deleted + v_n;
    else
      select case when a.attnotnull then quote_literal('[removed by retention]') else 'null' end into v_val
        from pg_attribute a
       where a.attrelid = to_regclass('public.' || quote_ident(v_p.table_name))
         and a.attname = v_p.column_name and a.attnum > 0 and not a.attisdropped;
      if v_val is null then
        v_out := v_out || jsonb_build_object('policy', v_p.id, 'table', v_p.table_name, 'skipped', 'The column is not there.');
        continue;
      end if;
      if p_dry_run then
        execute format('select count(*) from public.%I t where t.%I < $1 and (%s) and t.%I is distinct from %s',
                       v_p.table_name, v_date, v_cond, v_p.column_name, v_val)
          into v_n using v_cut;
      else
        execute format('update public.%I t set %I = %s where t.%I < $1 and (%s) and t.%I is distinct from %s',
                       v_p.table_name, v_p.column_name, v_val, v_date, v_cond, v_p.column_name, v_val)
          using v_cut;
        get diagnostics v_n = row_count;
      end if;
      v_cleared := v_cleared + v_n;
    end if;
    v_out := v_out || jsonb_build_object('policy', v_p.id, 'table', v_p.table_name, 'column', v_p.column_name,
      'action', v_p.action, 'after_days', extract(day from v_p.after)::integer
                                         + 365 * extract(year from v_p.after)::integer
                                         + 30 * extract(month from v_p.after)::integer,
      'before', v_cut, 'count', v_n);
  end loop;

  perform set_config('aventa.pii_scrub', 'off', true);
  return jsonb_build_object('ran_on', p_as_of, 'dry_run', p_dry_run, 'deleted', v_deleted, 'cleared', v_cleared,
                            'policies', v_out);
end rr $$;

comment on function public.run_retention(date, boolean) is
  'Spec 38 part 8: the nightly retention job (the scheduler and the service role only). Clears or deletes only what a policy says is due, on the tables written in the function; statutory policies are never acted on. p_dry_run counts only.';

revoke all on function public.run_retention(date, boolean) from public, anon, authenticated;
grant execute on function public.run_retention(date, boolean) to service_role;

/* ===================================================== 8. the night === */

/* run_nightly, copied from 20261221100000 (spec 33, its latest definition).
   Changed only: the `retention` job, last, so sixteen; the other fifteen
   keep their order. Retention runs only on the schedule: a night run by an
   operator's session logs it as skipped. Replaced only when the night on
   file is spec 33's fifteen-job copy (or this one, on a re-run); otherwise
   it is left as it is and said so. The per-job handler is kept as it was:
   one job's fault is logged with its SQLSTATE and never stops the night. */
do $$
<<night>>
declare
  v_def text := pg_get_functiondef('public.run_nightly(date)'::regprocedure);
  v_15  text := 'array[''reminders'', ''agreements'', ''enterprise subscriptions'', ''subscriptions'', ''documents'', ''payments'', ''bundle selections'', ''baskets'', ''tax-rules'', ''usage'', ''invoices'', ''risk'', ''protection'', ''financing'', ''settlements'']';
  v_16  text := 'array[''reminders'', ''agreements'', ''enterprise subscriptions'', ''subscriptions'', ''documents'', ''payments'', ''bundle selections'', ''baskets'', ''tax-rules'', ''usage'', ''invoices'', ''risk'', ''protection'', ''financing'', ''settlements'', ''retention'']';
begin
  if position(v_15 in v_def) = 0 and position(v_16 in v_def) = 0 then
    raise notice 'SPEC 38 PART 8: run_nightly is not spec 33''s fifteen-job copy, so the retention job was not added. run_retention still works from the SQL editor; re-run this migration once the night is spec 33''s.';
    return;
  end if;
  execute $ddl$
create or replace function public.run_nightly(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $fn$
<<rn>>
declare
  j    text;
  res  jsonb;
  err  text;
  t0   timestamptz;
  outs jsonb := '[]'::jsonb;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the schedule, or the marketplace, runs the night.';
  end if;

  foreach j in array array['reminders', 'agreements', 'enterprise subscriptions', 'subscriptions', 'documents', 'payments', 'bundle selections', 'baskets', 'tax-rules', 'usage', 'invoices', 'risk', 'protection', 'financing', 'settlements', 'retention'] loop
    t0 := clock_timestamp(); res := null; err := null;
    begin
      res := case j
        when 'reminders'                then public.run_reminders(p_as_of)
        when 'agreements'               then public.auto_renew_contracts(p_as_of, 'Nightly schedule')
        when 'enterprise subscriptions' then public.renew_enterprise_subscriptions(p_as_of, 'Nightly schedule')
        when 'subscriptions'            then public.renew_subscriptions(p_as_of, 'Nightly schedule')
        when 'documents'                then public.lapse_expired_documents(p_as_of)
        when 'payments'                 then jsonb_build_object('expired', public.expire_stale_payments())
        when 'bundle selections'        then public.delete_unused_bundle_selections(p_as_of)
        when 'baskets'                  then public.run_baskets_night(p_as_of)
        when 'tax-rules'                then jsonb_build_object('applied', public.tax_regime_promote_due())
        when 'usage'                    then public.rate_usage(p_as_of)
        when 'invoices'                 then public.run_invoicing(p_as_of)
        when 'risk'                     then public.refresh_account_risk(p_as_of)
        when 'protection'               then public.release_due_protections(p_as_of)
        when 'financing'                then public.run_financing(p_as_of)
        when 'settlements'              then public.settle_to_date(p_as_of)
        when 'retention'                then (case when public.is_scheduler() then public.run_retention(p_as_of, false)
                                                   else jsonb_build_object('skipped', 'Retention runs only on the schedule.') end)
      end;
    exception when others then
      err := format('%s (%s)', sqlerrm, sqlstate);
    end;
    insert into public.scheduled_job_log (job, ran_on, started_at, finished_at, ok, result, error)
    values (j, p_as_of, t0, clock_timestamp(), err is null, res, err);
    outs := outs || jsonb_build_object('job', j, 'ok', err is null, 'error', err);
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'jobs', outs);
end rn $fn$
$ddl$;
  execute 'revoke all on function public.run_nightly(date) from public, anon, authenticated';
end night $$;

/* pg_cron runs the night as the scheduler; an operator runs it by hand in the SQL editor. */
revoke all on function public.run_nightly(date) from public, anon, authenticated; -- internal: no client role

/* The Scheduled jobs help article: sixteen jobs, Retention last. */
update public.kb_articles
   set body = replace(replace(body::text,
                'runs fifteen jobs, one after the other',
                'runs sixteen jobs, one after the other'),
                '"The fifteen jobs"',
                '"The sixteen jobs"')::jsonb
              || jsonb_build_array(jsonb_build_object('kind', 'prose', 'heading', 'Retention, last',
                   'text', 'Retention runs last and only on the schedule. It clears or deletes personal data a policy on Data protection › Retention says is due (the API call log, old message bodies and recipients, the access log, the job log, single sign-on attempts and Telco subscribers who never linked an account), and writes its counts per policy here. Orders, invoices, the ledger, settlement, refunds, payments and the audit logs are statutory records and are never purged by it.')),
       updated = to_char(current_date, 'DD Mon YYYY')
 where view = 'op-jobs'
   and jsonb_typeof(body) = 'array'
   and jsonb_typeof(body -> 0) = 'object'
   and body::text not like '%Retention, last%';

/* ======================================================= 9. self-check === */

do $$
<<chk>>
declare
  v_client   text[] := array[
    'public.decide_data_request(text,text,text)',
    'public.erase_customer(uuid,text)',
    'public.save_retention_policy(text,integer,boolean)',
    'public.save_financing_connection(jsonb)',
    'public.financing_apply(text,text,boolean)'];
  v_service  text[] := array[
    'public.run_retention(date,boolean)',
    'public.erase_customer_auth(uuid,text)',
    'public.is_safe_external_url(text,text[])',
    'public.safe_url_authority(text)'];
  v_internal text[] := array[
    'public.financing_provider_hosts(text)',
    'public.financing_ingest_core(text,text,jsonb,bigint)',
    'public.financing_mark_sent_core(uuid,boolean,integer,text,jsonb)',
    'public.z_price_notification()',
    'public.log_stock_unit()',
    'public.data_request_desk()'];
  v_anon_calls text[] := array[
    'select public.erase_customer(gen_random_uuid(), ''DSR-ZZ999'')',
    'select public.erase_customer_auth(gen_random_uuid(), ''DSR-ZZ999'')',
    'select public.decide_data_request(''DSR-ZZ999'', ''approve'')',
    'select public.save_retention_policy(''api_call_log'', 30, true)',
    'select public.run_retention(current_date, true)',
    'select public.is_safe_external_url(''https://finance.example/'', array[''finance.example''])',
    'select public.safe_url_authority(''finance.example'')'];
  v_allowed  text[] := array['finance.example', 'https://apply.lender.test:8443'];
  v_sig      text;
  v_call     text;
  v_t        record;
  v_bad      text[] := '{}';
  v_skipped  integer := 0;
  v_def      text;
  v_n        integer;
  v_n2       integer;
  v_s        text;
  v_s2       text;
  v_raw      text;
  v_ok       boolean;
  v_res      jsonb;
  v_res2     jsonb;
  v_officer  uuid := gen_random_uuid();
  v_analyst  uuid := gen_random_uuid();
  v_shop     uuid;
  v_seller   uuid;
  v_rid      text;
  v_tag      text;
  v_orders   integer;
  v_total    numeric;
  v_refunds  numeric;
  v_tokens   integer;
  v_conn     text;
  v_market   text;
  v_ob       uuid;
  v_cost     numeric;
  v_oldname  text;
begin
  /* ---- 1. grants, tables and columns: this migration's own objects ---- */
  foreach v_sig in array v_client || v_service || v_internal loop
    if to_regprocedure(v_sig) is null then
      raise exception 'SPEC 38 PART 8 SELF-CHECK: % is missing', v_sig;
    end if;
    if has_function_privilege('anon', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': anon can execute it');
    end if;
  end loop;
  foreach v_sig in array v_client loop
    if not has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': authenticated cannot execute it');
    end if;
  end loop;
  foreach v_sig in array v_service loop
    if has_function_privilege('authenticated', v_sig, 'execute')
       or not has_function_privilege('service_role', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': not service role only');
    end if;
  end loop;
  foreach v_sig in array v_internal loop
    if has_function_privilege('authenticated', v_sig, 'execute') then
      v_bad := v_bad || (v_sig || ': authenticated can execute it');
    end if;
  end loop;
  if has_function_privilege('authenticated', 'public.run_nightly(date)', 'execute') then
    v_bad := v_bad || 'authenticated can run the night'::text;
  end if;

  foreach v_sig in array array['public.retention_policies', 'public.erasure_psp_tokens'] loop
    if not exists (select 1 from pg_class c where c.oid = v_sig::regclass and c.relrowsecurity) then
      v_bad := v_bad || (v_sig || ': no row level security');
    end if;
    if has_table_privilege('authenticated', v_sig, 'insert') or has_table_privilege('authenticated', v_sig, 'update')
       or has_table_privilege('authenticated', v_sig, 'delete') or has_table_privilege('anon', v_sig, 'select')
       or has_table_privilege('anon', v_sig, 'insert') then
      v_bad := v_bad || (v_sig || ': a client role can write it, or anon can read it');
    end if;
  end loop;
  if has_table_privilege('authenticated', 'public.erasure_psp_tokens', 'select') then
    v_bad := v_bad || 'a signed-in user can read the PSP tokens of erased customers'::text;
  end if;
  if not has_table_privilege('authenticated', 'public.retention_policies', 'select') then
    v_bad := v_bad || 'operators cannot read the retention policies'::text;
  end if;

  /* The new tags: not readable from the base table by a client role; the
     untagged columns and the protected view are. */
  for v_t in
    select x.t, x.c from (values ('refunds', 'customer'), ('refunds', 'detail'), ('refunds', 'evidence'),
                                 ('stock_unit', 'customer'), ('notification_log', 'body'),
                                 ('notification_log', 'recipient')) as x(t, c)
  loop
    if not exists (select 1 from public.pii_columns pc where pc.table_name = v_t.t and pc.column_name = v_t.c) then
      raise notice 'SPEC 38 PART 8 SELF-CHECK: %.% is not tagged any more (an operator untagged it), so its grant was not checked.', v_t.t, v_t.c;
      v_skipped := v_skipped + 1;
    elsif has_column_privilege('authenticated', 'public.' || v_t.t, v_t.c, 'select')
          or has_column_privilege('anon', 'public.' || v_t.t, v_t.c, 'select') then
      v_bad := v_bad || format('%s.%s is still readable from the base table', v_t.t, v_t.c);
    end if;
  end loop;
  for v_t in
    select x.t, x.c from (values ('refunds', 'id'), ('refunds', 'amount'), ('stock_unit', 'serial'),
                                 ('notification_log', 'id'), ('telco_identities', 'created_at')) as x(t, c)
  loop
    if not has_column_privilege('authenticated', 'public.' || v_t.t, v_t.c, 'select') then
      v_bad := v_bad || format('%s.%s (untagged) is no longer readable by a signed-in user', v_t.t, v_t.c);
    end if;
    if has_column_privilege('anon', 'public.' || v_t.t, v_t.c, 'select') then
      v_bad := v_bad || format('anon can read %s.%s', v_t.t, v_t.c);
    end if;
  end loop;
  foreach v_sig in array array['public.refunds_protected', 'public.stock_unit_protected',
                               'public.notification_log_protected', 'public.telco_identities_protected'] loop
    if to_regclass(v_sig) is null then
      v_bad := v_bad || (v_sig || ' is missing');
    elsif has_table_privilege('anon', v_sig, 'select') or not has_table_privilege('authenticated', v_sig, 'select') then
      v_bad := v_bad || (v_sig || ': anon can read it, or a signed-in user cannot');
    end if;
  end loop;
  if has_column_privilege('authenticated', 'public.consumer_data_requests', 'decided_by', 'insert')
     or has_column_privilege('authenticated', 'public.consumer_data_requests', 'status', 'update')
     or has_table_privilege('authenticated', 'public.consumer_data_requests', 'delete')
     or has_table_privilege('anon', 'public.consumer_data_requests', 'select')
     or not has_column_privilege('authenticated', 'public.consumer_data_requests', 'kind', 'insert') then
    v_bad := v_bad || 'a shopper can write a data request''s decision, or can no longer raise one'::text;
  end if;
  if exists (select 1 from public.financing_providers pr where pr.id = 'sandbox' and not ('aventa.example' = any (pr.allowed_hosts))) then
    raise notice 'SPEC 38 PART 8 SELF-CHECK: the sandbox financier''s allowed hosts were set by hand and do not name aventa.example.';
  end if;

  v_def := pg_get_functiondef('public.run_nightly(date)'::regprocedure);
  v_s := substring(v_def from 'foreach j in array array\[([^\]]+)\]');
  if position('''retention''' in coalesce(v_s, '')) = 0 then
    raise notice 'SPEC 38 PART 8 SELF-CHECK: the night on file was not spec 33''s, so retention is not in it (see the NOTICE above).';
    v_skipped := v_skipped + 1;
  else
    select count(*)::integer into v_n from regexp_split_to_table(v_s, ',') x;
    if v_n <> 16 or btrim(regexp_replace(v_s, '^.*,', '')) <> '''retention''' then
      v_bad := v_bad || format('the night does not run sixteen jobs with retention last (%s: %s)', v_n, v_s);
    end if;
    if position('when ''retention''' in v_def) = 0 or position('public.run_retention' in v_def) = 0 then
      v_bad := v_bad || 'the night lists retention but does not run it'::text;
    end if;
  end if;
  if array_length(v_bad, 1) is not null then
    raise exception 'SPEC 38 PART 8 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 2. the URL rule against the shared case table ---- */
  for v_t in select * from (values
    ('the allowed host'::text, 'https://finance.example/apply?id=1'::text, true),
    ('a subdomain of it'::text, 'https://www.finance.example/apply'::text, true),
    ('upper case and a trailing dot'::text, 'https://WWW.Finance.Example./x'::text, true),
    ('the allowed host and port'::text, 'https://apply.lender.test:8443/a'::text, true),
    ('the scheme in capitals'::text, 'HTTPS://finance.example/x'::text, true),
    ('the default port written out'::text, 'https://finance.example:443/x'::text, true),
    ('a port with a leading zero'::text, 'https://apply.lender.test:08443/a'::text, true),
    ('the right host on another port'::text, 'https://apply.lender.test/a'::text, false),
    ('a port the entry does not name'::text, 'https://finance.example:444/a'::text, false),
    ('http'::text, 'http://finance.example/apply'::text, false),
    ('ftp'::text, 'ftp://finance.example/'::text, false),
    ('javascript:'::text, 'javascript:alert(1)'::text, false),
    ('data:'::text, 'data:text/html,<script>alert(1)</script>'::text, false),
    ('credentials'::text, 'https://user:pass@finance.example/'::text, false),
    ('a user name alone'::text, 'https://user@finance.example/'::text, false),
    ('a backslash before an @'::text, 'https://evil.test\@finance.example/'::text, false),
    ('a look-alike suffix'::text, 'https://evilfinance.example/'::text, false),
    ('the allowed host as a subdomain of another'::text, 'https://finance.example.evil.test/'::text, false),
    ('another host'::text, 'https://evil.test/'::text, false),
    ('a number as the last label'::text, 'https://finance.example.0x1/'::text, false),
    ('localhost'::text, 'https://localhost/'::text, false),
    ('a .localhost host'::text, 'https://app.localhost/'::text, false),
    ('a .local host'::text, 'https://printer.local/'::text, false),
    ('a .internal host'::text, 'https://db.internal/'::text, false),
    ('loopback'::text, 'https://127.0.0.1/'::text, false),
    ('loopback in hex'::text, 'https://0x7f.1/'::text, false),
    ('loopback in octal'::text, 'https://0177.0.0.1/'::text, false),
    ('loopback, short form'::text, 'https://127.1/'::text, false),
    ('loopback as one number'::text, 'https://2130706433/'::text, false),
    ('loopback as one hex number'::text, 'https://0x7f000001/'::text, false),
    ('a percent-encoded loopback'::text, 'https://%31%32%37.0.0.1/'::text, false),
    ('private 10/8'::text, 'https://10.0.0.1/'::text, false),
    ('private 172.16/12'::text, 'https://172.20.0.1/'::text, false),
    ('private 192.168/16'::text, 'https://192.168.1.1/'::text, false),
    ('link-local (cloud metadata)'::text, 'https://169.254.169.254/latest'::text, false),
    ('the cloud metadata address as one number'::text, 'https://2852039166/'::text, false),
    ('CGNAT'::text, 'https://100.100.1.1/'::text, false),
    ('0.0.0.0'::text, 'https://0.0.0.0/'::text, false),
    ('IPv6 loopback'::text, 'https://[::1]/'::text, false),
    ('IPv6 unspecified'::text, 'https://[::]/'::text, false),
    ('IPv6 unique local'::text, 'https://[fd00::1]/'::text, false),
    ('IPv6 link-local'::text, 'https://[fe80::1]/'::text, false),
    ('IPv6 multicast'::text, 'https://[ff02::1]/'::text, false),
    ('IPv4-mapped loopback'::text, 'https://[::ffff:127.0.0.1]/'::text, false),
    ('IPv4-mapped loopback in hex'::text, 'https://[::ffff:7f00:1]/'::text, false),
    ('IPv4-compatible loopback'::text, 'https://[::127.0.0.1]/'::text, false),
    ('NAT64 of loopback'::text, 'https://[64:ff9b::7f00:1]/'::text, false),
    ('an IPv4 address in brackets'::text, 'https://[127.0.0.1]/'::text, false),
    ('6to4 of loopback'::text, 'https://[2002:7f00:1::1]/'::text, false),
    ('Teredo'::text, 'https://[2001:0:4136:e378::1]/'::text, false),
    ('IPv6 documentation'::text, 'https://[2001:db8::1]/'::text, false),
    ('IPv6 site-local'::text, 'https://[fec0::1]/'::text, false),
    ('not a URL'::text, 'not a url'::text, false),
    ('relative'::text, '/apply'::text, false),
    ('empty'::text, ''::text, false),
    ('null'::text, null::text, false)
  ) as x(why, url, kept)
  loop
    if public.is_safe_external_url(v_t.url, v_allowed) is distinct from v_t.kept then
      v_bad := v_bad || format('is_safe_external_url(%s) is %s, the case table says %s (%s)',
                               coalesce(quote_literal(v_t.url), 'null'), not v_t.kept, v_t.kept, v_t.why);
    end if;
  end loop;
  if public.is_safe_external_url('https://finance.example/', null)
     or public.is_safe_external_url('https://finance.example/', '{}'::text[])
     or public.is_safe_external_url('https://finance.example/', array['http://finance.example'])
     or not public.is_safe_external_url('https://8.8.8.8/x', array['8.8.8.8'])
     or public.is_safe_external_url('https://8.8.8.8/x', array['8.8'])
     or not public.is_safe_external_url('https://[2001:4860:4860::8888]/', array['[2001:4860:4860:0::8888]']) then
    v_bad := v_bad || 'is_safe_external_url accepts with no list, an http entry or a partial IP, or refuses an exact IP entry'::text;
  end if;
  if array_length(v_bad, 1) is not null then
    raise exception 'SPEC 38 PART 8 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 3. anon runs none of them ---- */
  foreach v_call in array v_anon_calls loop
    begin
      set local role anon;
      execute v_call;
      reset role;
      v_bad := v_bad || ('anon ran: ' || v_call);
    exception when insufficient_privilege then
      reset role;
    end;
  end loop;
  if array_length(v_bad, 1) is not null then
    raise exception 'SPEC 38 PART 8 SELF-CHECK: %', array_to_string(v_bad, '; ');
  end if;

  /* ---- 4. the behaviour, rolled back ---- */
  begin
    perform set_config('request.jwt.claims', null, true);
    perform set_config('aventa.pii_caps', '', true);

    /* Two operators of our own: an officer with compliance in full, and one
       without it. */
    insert into public.operator_roles (id, name, description, is_builtin, assigned_count, audit_categories, capabilities, sort_order) values
      ('role-zz999-p8-officer', 'ZZ999 part 8 officer', 'Self-check', false, 0, '{}',
       '{"compliance":"full","pii.view_pi":"none","pii.view_pii":"none"}'::jsonb, 9981),
      ('role-zz999-p8-analyst', 'ZZ999 part 8 analyst', 'Self-check', false, 0, '{}',
       '{"compliance":"none","pii.view_pi":"none","pii.view_pii":"none"}'::jsonb, 9982);
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                            email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                            confirmation_token, recovery_token, email_change, email_change_token_new)
    values
      ('00000000-0000-0000-0000-000000000000', v_officer, 'authenticated', 'authenticated', 'zz999-p8-officer@selfcheck.invalid', '',
       now(), now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', ''),
      ('00000000-0000-0000-0000-000000000000', v_analyst, 'authenticated', 'authenticated', 'zz999-p8-analyst@selfcheck.invalid', '',
       now(), now(), now(), '{"persona":"operator","provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, '', '', '', '');
    insert into public.profiles (id, persona) values (v_officer, 'operator'), (v_analyst, 'operator')
    on conflict (id) do update set persona = 'operator';
    insert into public.operator_users (id, name, email, role_id, role_name, status, mfa_enabled, sort_order, user_id) values
      ('ou-zz999-p8-1', 'ZZ999 Officer', 'zz999-p8-officer@selfcheck.invalid', 'role-zz999-p8-officer', 'ZZ999 part 8 officer', 'active', false, 9981, v_officer),
      ('ou-zz999-p8-2', 'ZZ999 Analyst', 'zz999-p8-analyst@selfcheck.invalid', 'role-zz999-p8-analyst', 'ZZ999 part 8 analyst', 'active', false, 9982, v_analyst);

    /* The shopper with the most of their own orders, and a seller. */
    select cp.user_id into v_shop
      from public.consumer_profile cp join public.profiles pr on pr.id = cp.user_id and pr.persona = 'consumer'
     order by (select count(*) from public.orders o where o.user_id = cp.user_id and o.account_id is null) desc, cp.user_id
     limit 1;
    select pr.id into v_seller
      from public.profiles pr
     where pr.persona = 'partner' and pr.partner_id is not null
       and exists (select 1 from public.refunds r where r.partner_id = pr.partner_id and char_length(r.customer) > 3)
     order by pr.id limit 1;

    /* 4a. A seller reads the buyer's name on a refund masked, what they
       wrote in full, and nothing tagged from the base table. */
    if v_seller is null then
      raise notice 'SPEC 38 PART 8 SELF-CHECK: no seller with a refund, so the seller masking case was skipped.';
      v_skipped := v_skipped + 1;
    else
      select r.id, r.customer, r.detail into v_rid, v_raw, v_s2
        from public.refunds r join public.profiles pr on pr.partner_id = r.partner_id
       where pr.id = v_seller and char_length(r.customer) > 3
       order by r.id limit 1;
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_seller, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      set local role authenticated;
      select rp.customer, rp.detail into v_s, v_def from public.refunds_protected rp where rp.id = v_rid;
      get diagnostics v_n = row_count;
      reset role;
      if v_n = 0 then
        v_bad := v_bad || format('the seller cannot see its own refund %s through refunds_protected', v_rid);
      elsif (select pc.visibility ->> 'seller_counterparty' from public.pii_columns pc
              where pc.table_name = 'refunds' and pc.column_name = 'customer') is distinct from 'masked' then
        raise notice 'SPEC 38 PART 8 SELF-CHECK: the seller''s grid for refunds.customer was changed by hand, so the masking case was skipped.';
        v_skipped := v_skipped + 1;
      else
        if v_s is distinct from public.pii_mask('name', 'initials', v_raw) or v_s = v_raw then
          v_bad := v_bad || format('a seller reads refund %s''s customer as %s, not masked', v_rid, coalesce(v_s, 'null'));
        end if;
        if (select pc.visibility ->> 'seller_counterparty' from public.pii_columns pc
             where pc.table_name = 'refunds' and pc.column_name = 'detail') = 'full'
           and v_def is distinct from v_s2 then
          v_bad := v_bad || format('a seller cannot read what the buyer wrote on refund %s', v_rid);
        end if;
      end if;
      begin
        set local role authenticated;
        select r.customer into v_s from public.refunds r where r.id = v_rid;
        reset role;
        v_bad := v_bad || 'a seller read refunds.customer from the base table'::text;
      exception when insufficient_privilege then
        reset role;
      end;
      begin
        set local role authenticated;
        select su.customer into v_s from public.stock_unit su limit 1;
        reset role;
        v_bad := v_bad || 'a seller read stock_unit.customer from the base table'::text;
      exception when insufficient_privilege then
        reset role;
      end;
      set local role authenticated;
      select su.serial, su.customer into v_s2, v_s
        from public.stock_unit_protected su where su.customer is not null order by su.serial limit 1;
      get diagnostics v_n = row_count;
      reset role;
      if v_n > 0 then
        select su.customer into v_raw from public.stock_unit su where su.serial = v_s2;
        if (select pc.visibility ->> 'seller_counterparty' from public.pii_columns pc
             where pc.table_name = 'stock_unit' and pc.column_name = 'customer') = 'masked'
           and v_s is distinct from public.pii_mask('name', 'initials', v_raw) then
          v_bad := v_bad || format('a seller reads unit %s''s customer as %s, not masked', v_s2, coalesce(v_s, 'null'));
        end if;
      end if;
      perform set_config('request.jwt.claims', null, true);
    end if;

    /* 4a2. Unit events name nobody (review I1): none written before does, and
       a delivery written now says "the customer". */
    select count(*)::integer into v_n from public.stock_unit_event e
     where e.detail ~ '^(Delivered to|Came back from) '
       and e.detail !~ '^(Delivered to|Came back from) the customer( on |$)';
    if v_n > 0 then
      v_bad := v_bad || format('%s unit events still name the buyer', v_n);
    end if;
    select su.serial into v_s2 from public.stock_unit su
     where su.state = 'despatched' and su.order_id is not null and su.despatched_on is not null
     order by su.serial limit 1;
    if v_s2 is null then
      raise notice 'SPEC 38 PART 8 SELF-CHECK: no despatched unit, so the new delivery event was not checked.';
      v_skipped := v_skipped + 1;
    else
      update public.stock_unit su
         set state = 'delivered', delivered_on = current_date, customer = 'ZZ999 Named Buyer'
       where su.serial = v_s2;
      select e.detail into v_s from public.stock_unit_event e
       where e.serial = v_s2 and e.to_state = 'delivered' order by e.at desc, e.id desc limit 1;
      if v_s is null or v_s like '%ZZ999 Named%' or v_s not like 'Delivered to the customer%' then
        v_bad := v_bad || format('a delivery event reads %s', coalesce(v_s, 'nothing'));
      end if;
    end if;

    /* 4b. Retention policies: statutory rows can never clear or delete, and
       only compliance in full changes a policy. */
    begin
      insert into public.retention_policies (id, table_name, column_name, action, after, why)
      values ('zz999-orders', 'orders', null, 'delete_row', interval '1 day', 'ZZ999 statutory probe');
      v_bad := v_bad || 'a policy to delete orders was accepted'::text;
    exception when check_violation then
      null;
    end;
    perform set_config('request.jwt.claims',
      json_build_object('sub', v_analyst, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    begin
      set local role authenticated;
      v_res := public.save_retention_policy('api_call_log', 120, true);
      reset role;
      v_bad := v_bad || 'an operator without compliance changed a retention policy'::text;
    exception when insufficient_privilege then
      reset role;
    end;
    begin
      set local role authenticated;
      update public.retention_policies rp set enabled = false where rp.id = 'api_call_log';
      reset role;
      v_bad := v_bad || 'a signed-in operator updated retention_policies directly'::text;
    exception when insufficient_privilege then
      reset role;
    end;
    perform set_config('request.jwt.claims',
      json_build_object('sub', v_officer, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    begin
      set local role authenticated;
      v_res := public.save_retention_policy('statutory.orders', 30, true);
      reset role;
      v_bad := v_bad || 'a statutory policy was changed'::text;
    exception when insufficient_privilege then
      reset role;
    end;
    begin
      set local role authenticated;
      v_res := public.save_retention_policy('api_call_log', 3, true);
      reset role;
      v_bad := v_bad || 'a policy was set to 3 days'::text;
    exception
      when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
      when insufficient_privilege then
        reset role;
        v_bad := v_bad || 'compliance in full could not change a policy'::text;
      when others then
        reset role;
    end;
    set local role authenticated;
    v_res := public.save_retention_policy('api_call_log', 120, true);
    reset role;
    select count(*)::integer into v_n from public.retention_policies rp
     where rp.id = 'api_call_log' and rp.after = interval '120 days' and rp.updated_by = 'ZZ999 Officer';
    if v_n <> 1 then
      v_bad := v_bad || 'save_retention_policy did not keep 120 days, by the officer'::text;
    end if;

    /* 4c. The financier's hosts: a new endpoint elsewhere is refused. */
    select c.id into v_conn
      from public.financing_connections c join public.financing_providers pr on pr.id = c.provider_id
     where pr.id = 'sandbox' and 'aventa.example' = any (pr.allowed_hosts)
     order by c.id limit 1;
    if v_conn is null then
      raise notice 'SPEC 38 PART 8 SELF-CHECK: no sandbox financing connection, so the endpoint and link cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      foreach v_s in array array['https://evil.test/api', 'http://aventa.example/api', 'https://user:pw@aventa.example/api',
                                 'https://169.254.169.254/latest', 'https://aventa.example.evil.test/'] loop
        begin
          set local role authenticated;
          v_res := public.save_financing_connection(jsonb_build_object('id', v_conn, 'endpoint', v_s));
          reset role;
          v_bad := v_bad || format('save_financing_connection kept the endpoint %s', v_s);
        exception
          when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
          when sqlstate '22023' then
            reset role;
          when others then
            reset role;
            v_bad := v_bad || format('save_financing_connection refused %s for another reason: %s', v_s, sqlerrm);
        end;
      end loop;
      set local role authenticated;
      v_res := public.save_financing_connection(jsonb_build_object('id', v_conn, 'endpoint', 'https://api.aventa.example/v1'));
      reset role;
      if v_res ->> 'endpoint' is distinct from 'https://api.aventa.example/v1' then
        v_bad := v_bad || 'save_financing_connection refused an endpoint on the financier''s own host'::text;
      end if;
      perform set_config('request.jwt.claims', null, true);

      select c.market into v_market from public.financing_connections c where c.id = v_conn;
      v_s := public.financing_ingest_core('sandbox', v_market,
        jsonb_build_object('event_id', 'ZZ999-P8-EV1', 'type', 'plan.updated', 'application_ref', 'FA-ZZ999-NONE',
                           'provider_status', 'ACTIVE', 'manage_url', 'https://evil.test/plans'));
      select count(*)::integer into v_n from public.financing_events e
       where e.provider_id = 'sandbox' and e.event_id = 'ZZ999-P8-EV1' and not (e.body ? 'manage_url');
      if v_n <> 1 then
        v_bad := v_bad || 'the webhook ingest kept a manage_url off the financier''s hosts'::text;
      end if;
      v_s := public.financing_ingest_core('sandbox', v_market,
        jsonb_build_object('event_id', 'ZZ999-P8-EV2', 'type', 'plan.updated', 'application_ref', 'FA-ZZ999-NONE',
                           'provider_status', 'ACTIVE', 'manage_url', 'https://www.aventa.example/plans/1'));
      select count(*)::integer into v_n from public.financing_events e
       where e.provider_id = 'sandbox' and e.event_id = 'ZZ999-P8-EV2'
         and e.body ->> 'manage_url' = 'https://www.aventa.example/plans/1';
      if v_n <> 1 then
        v_bad := v_bad || 'the webhook ingest dropped a manage_url on the financier''s own host'::text;
      end if;

      insert into public.financing_outbox (connection_id, kind) values (v_conn, 'ping') returning id into v_ob;
      v_s := public.financing_mark_sent_core(v_ob, true, 200, null,
        jsonb_build_object('provider_ref', 'ZZ999-REF', 'redirect_url', 'https://evil.test/apply'));
      select count(*)::integer into v_n from public.financing_outbox fo
       where fo.id = v_ob and not (fo.response ? 'redirect_url') and fo.response ->> 'provider_ref' = 'ZZ999-REF'
         and fo.last_error = 'Link refused: not on the provider''s allowed hosts';
      if v_n <> 1 then
        v_bad := v_bad || 'the dispatcher''s answer kept a redirect off the financier''s hosts'::text;
      end if;
    end if;

    /* 4d. Erasure. */
    if v_shop is null then
      raise notice 'SPEC 38 PART 8 SELF-CHECK: no shopper with a profile, so the erasure cases were skipped.';
      v_skipped := v_skipped + 1;
    elsif exists (select 1 from public.consumer_data_requests r
                   where r.user_id = v_shop and r.kind = 'erasure' and r.status in ('open', 'approved')) then
      raise notice 'SPEC 38 PART 8 SELF-CHECK: the shopper already has an erasure request in hand, so the erasure cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      /* The wrong persona: the shopper themselves. */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_shop, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      foreach v_call in array array[
        format('select public.erase_customer(%L::uuid, ''DSR-ZZ999-P8'')', v_shop),
        'select public.decide_data_request(''DSR-ZZ999-P8'', ''approve'')',
        'select public.save_retention_policy(''api_call_log'', 30, true)'] loop
        begin
          set local role authenticated;
          execute v_call;
          reset role;
          v_bad := v_bad || ('a shopper ran: ' || v_call);
        exception when insufficient_privilege then
          reset role;
        end;
      end loop;
      /* A shopper raises an open request, and nothing more. */
      begin
        set local role authenticated;
        insert into public.consumer_data_requests (id, kind, raised, due, status)
        values ('DSR-ZZ999-P8-X', 'erasure', current_date, current_date + 30, 'approved');
        reset role;
        v_bad := v_bad || 'a shopper raised an already approved request'::text;
      exception when insufficient_privilege then
        reset role;
      end;
      begin
        set local role authenticated;
        insert into public.consumer_data_requests (id, kind, raised, due, status, decided_by)
        values ('DSR-ZZ999-P8-Y', 'erasure', current_date, current_date + 30, 'open', 'Me');
        reset role;
        v_bad := v_bad || 'a shopper wrote who decided their request'::text;
      exception when insufficient_privilege then
        reset role;
      end;
      set local role authenticated;
      insert into public.consumer_data_requests (id, kind, raised, due, status)
      values ('DSR-ZZ999-P8', 'erasure', current_date, current_date + 30, 'open');
      reset role;

      /* An operator without compliance. */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_analyst, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      foreach v_call in array array[
        format('select public.erase_customer(%L::uuid, ''DSR-ZZ999-P8'')', v_shop),
        'select public.decide_data_request(''DSR-ZZ999-P8'', ''approve'')'] loop
        begin
          set local role authenticated;
          execute v_call;
          reset role;
          v_bad := v_bad || ('an operator without compliance ran: ' || v_call);
        exception when insufficient_privilege then
          reset role;
        end;
      end loop;

      /* The officer: no request, an open request, another customer's. */
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_officer, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      foreach v_call in array array[
        format('select public.erase_customer(%L::uuid, ''DSR-ZZ999-P8-NONE'')', v_shop),
        format('select public.erase_customer(%L::uuid, ''DSR-ZZ999-P8'')', v_shop),
        format('select public.erase_customer(%L::uuid, ''DSR-ZZ999-P8'')', gen_random_uuid())] loop
        begin
          set local role authenticated;
          execute v_call;
          reset role;
          v_bad := v_bad || ('erasure ran without an approved request of that customer: ' || v_call);
        exception when insufficient_privilege then
          reset role;
        end;
      end loop;
      begin
        set local role authenticated;
        v_res := public.erase_customer_auth(v_shop, 'DSR-ZZ999-P8');
        reset role;
        v_bad := v_bad || 'an operator ran erase_customer_auth'::text;
      exception when insufficient_privilege then
        reset role;
      end;

      set local role authenticated;
      v_res := public.decide_data_request('DSR-ZZ999-P8', 'approve', 'ZZ999 self-check');
      reset role;
      select r.status into v_s from public.consumer_data_requests r where r.id = 'DSR-ZZ999-P8';
      if v_s is distinct from 'approved' then
        v_bad := v_bad || format('decide_data_request left the request %s', coalesce(v_s, 'missing'));
      end if;

      select count(*)::integer, coalesce(sum(o.total), 0) into v_orders, v_total
        from public.orders o where o.user_id = v_shop and o.account_id is null;
      select coalesce(sum(r.amount), 0) into v_refunds from public.refunds r where r.user_id = v_shop and r.account_id is null;
      select count(*)::integer into v_tokens
        from public.consumer_payment_tokens t join public.consumer_payment_methods m on m.id = t.method_id
       where m.user_id = v_shop;

      select p.name into v_oldname from public.consumer_profile p where p.user_id = v_shop;
      set local role authenticated;
      v_res := public.erase_customer(v_shop, 'DSR-ZZ999-P8');
      reset role;
      v_tag := v_res -> 'summary' ->> 'erased_as';

      if v_tag is null or v_tag !~ '^Erased customer [0-9A-F]{6}$' then
        v_bad := v_bad || format('erase_customer answered %s', v_res::text);
      else
        if exists (select 1 from public.consumer_profile p
                    where p.user_id = v_shop
                      and (p.name <> v_tag or p.email !~ '^erased-[0-9a-f]{12}@erased\.invalid$' or p.dob is not null or p.msisdn <> ''
                           or p.city <> '' or p.payment_method <> '' or p.verified_by is not null or p.verified_at is not null)) then
          v_bad := v_bad || 'the shopper''s profile still carries their name, e-mail, number, date of birth, city, payment label or verifier'::text;
        end if;
        if char_length(coalesce(v_oldname, '')) >= 3 and exists (
             select 1 from public.support_tickets st, jsonb_array_elements(st.messages) msg(value)
              where st.user_id = v_shop and st.account_id is null and jsonb_typeof(st.messages) = 'array'
                and (msg.value ->> 'who' = v_oldname or position(v_oldname in coalesce(msg.value ->> 'text', '')) > 0)) then
          v_bad := v_bad || 'a ticket message still names the erased shopper'::text;
        end if;
        if exists (select 1 from public.support_tickets st where st.user_id = v_shop and st.account_id is null and st.opened_by <> v_tag) then
          v_bad := v_bad || 'a ticket still says the erased shopper raised it'::text;
        end if;
        if exists (select 1 from public.consumer_addresses a where a.user_id = v_shop)
           or exists (select 1 from public.consumer_payment_methods m where m.user_id = v_shop)
           or exists (select 1 from public.identity_links l where l.user_id = v_shop) then
          v_bad := v_bad || 'an address, a saved payment method or the Telco link is left'::text;
        end if;
        select count(*)::integer, coalesce(sum(o.total), 0) into v_n, v_cost
          from public.orders o where o.user_id = v_shop and o.account_id is null;
        if v_n <> v_orders or v_cost <> v_total
           or exists (select 1 from public.orders o where o.user_id = v_shop and o.account_id is null and o.buyer_name is distinct from v_tag) then
          v_bad := v_bad || format('the orders changed beyond the name (%s orders for %s, were %s for %s)', v_n, v_cost, v_orders, v_total);
        end if;
        if (select coalesce(sum(r.amount), 0) from public.refunds r where r.user_id = v_shop and r.account_id is null) <> v_refunds
           or exists (select 1 from public.refunds r where r.user_id = v_shop and r.account_id is null and r.customer <> v_tag) then
          v_bad := v_bad || 'the refunds changed beyond the name'::text;
        end if;
        if exists (select 1 from public.notification_log l
                    where l.user_id = v_shop and (l.recipient <> v_tag or l.body <> '[erased]' or l.state in ('queued', 'sending'))) then
          v_bad := v_bad || 'a message still names the shopper, or is still queued for them'::text;
        end if;
        select count(*)::integer into v_n from public.erasure_psp_tokens e where e.request_id = 'DSR-ZZ999-P8';
        if v_n <> v_tokens then
          v_bad := v_bad || format('%s PSP tokens were listed for the PSP-side delete, not %s', v_n, v_tokens);
        end if;
        select r.status into v_s from public.consumer_data_requests r where r.id = 'DSR-ZZ999-P8';
        if v_s is distinct from 'completed' then
          v_bad := v_bad || format('the erased request is %s, not completed', coalesce(v_s, 'missing'));
        end if;
      end if;

      set local role authenticated;
      v_res2 := public.erase_customer(v_shop, 'DSR-ZZ999-P8');
      reset role;
      if coalesce((v_res2 ->> 'already')::boolean, false) is distinct from true then
        v_bad := v_bad || 'a second erasure under the same request ran again'::text;
      end if;

      /* The login's half, as the schedule (the service role in production). */
      perform set_config('request.jwt.claims', null, true);
      begin
        v_res2 := public.erase_customer_auth(v_shop, 'DSR-ZZ999-P8');
        if exists (select 1 from auth.sessions s where s.user_id = v_shop)
           or exists (select 1 from auth.users u where u.id = v_shop and (u.banned_until is null or u.banned_until < now() + interval '50 years'
                                                                          or u.email !~ '@erased\.invalid$')) then
          v_bad := v_bad || 'erase_customer_auth left a session, or did not ban the login and replace its e-mail'::text;
        end if;
      exception
        when sqlstate '42703' or sqlstate '42883' or sqlstate '42P01' or sqlstate '42804' or sqlstate '42702' then raise;
        when insufficient_privilege then
          raise notice 'SPEC 38 PART 8 SELF-CHECK: this database does not let the migration owner write the auth schema (%), so erase_customer_auth cannot close a login here. Report it: the Edge Function would fail the same way.', sqlerrm;
          v_skipped := v_skipped + 1;
      end;
    end if;

    /* 4e. Retention on ZZ999 rows only: everything dated before 1995, so no
       live row is due on 1 January 1995. */
    perform set_config('request.jwt.claims', null, true);
    update public.retention_policies rp
       set enabled = true,
           after = case rp.id when 'api_call_log' then interval '90 days'
                              when 'notification_log' then interval '2 years'
                              when 'pii_access_log' then interval '3 years'
                              when 'scheduled_job_log' then interval '1 year'
                              when 'telco_identities' then interval '1 year'
                              else interval '180 days' end
     where rp.id in ('api_call_log', 'notification_log', 'pii_access_log', 'scheduled_job_log', 'telco_identities',
                     'notification_log.body', 'notification_log.recipient', 'notification_log.address_hint',
                     'notification_log.address_hash');
    insert into public.api_call_log (environment, method, path, status_code, called_at) values
      ('sandbox', 'GET', '/zz999/old', 200, '1990-01-01'), ('sandbox', 'GET', '/zz999/recent', 200, '1994-12-20');
    insert into public.scheduled_job_log (job, ran_on, started_at, ok) values
      ('zz999-old', '1990-01-01', '1990-01-01', true), ('zz999-recent', '1994-12-20', '1994-12-20', true);
    insert into public.pii_access_log (viewer, viewer_name, subject_kind, subject_id, table_name, column_name, read_at) values
      (v_officer, 'ZZ999', 'shopper', 'ZZ999-OLD', 'consumer_profile', 'email', '1990-01-01'),
      (v_officer, 'ZZ999', 'shopper', 'ZZ999-RECENT', 'consumer_profile', 'email', '1994-12-20');
    select mk.code into v_market from public.markets mk order by mk.code limit 1;
    insert into public.telco_identities (subject, name, email, msisdn, market, city, line1, pin, kyc_level, kyc_id_kind,
                                         kyc_id_masked, kyc_verified_on, customer_since, plan, id_secret, created_at) values
      ('ZZ999-P8-OLD', 'ZZ999 Old', 'zz999-old@selfcheck.invalid', '+000 000 0001', v_market, 'ZZ', 'ZZ 1', '000', 'Basic',
       'ZZ', '••••', '1990-01-01', '1990-01-01', 'ZZ', 'zz999', '1990-01-01'),
      ('ZZ999-P8-RECENT', 'ZZ999 Recent', 'zz999-recent@selfcheck.invalid', '+000 000 0002', v_market, 'ZZ', 'ZZ 2', '000', 'Basic',
       'ZZ', '••••', '1994-12-20', '1994-12-20', 'ZZ', 'zz999', '1994-12-20');
    insert into public.notification_log (id, kind_id, channel_id, persona, recipient, user_id, partner_id, subject, body, sent_at, state, detail, cost) values
      ('NL-ZZ999-P8-OLD', 'inapp', null, 'consumer', 'ZZ999 Person', null, null, 'ZZ999', 'ZZ999 old body', '1990-01-01', 'delivered', null, 0),
      ('NL-ZZ999-P8-MID', 'inapp', null, 'consumer', 'ZZ999 Person', null, null, 'ZZ999', 'ZZ999 mid body', '1994-06-01', 'delivered', null, 0),
      ('NL-ZZ999-P8-RECENT', 'inapp', null, 'consumer', 'ZZ999 Person', null, null, 'ZZ999', 'ZZ999 recent body', '1994-12-20', 'delivered', null, 0),
      ('NL-ZZ999-P8-QUEUED', 'inapp', null, 'consumer', 'ZZ999 Person', null, null, 'ZZ999', 'ZZ999 queued body', '1990-01-01', 'queued', null, 0);
    /* A billed figure on the message retention clears: it must stay. */
    update public.notification_log l set cost = 1.23 where l.id = 'NL-ZZ999-P8-MID';

    v_res := public.run_retention('1995-01-01', true);
    select count(*)::integer into v_n from public.api_call_log ac where ac.path like '/zz999/%';
    if v_n <> 2 or coalesce((v_res ->> 'deleted')::integer, 0) < 5 or coalesce((v_res ->> 'cleared')::integer, 0) < 4 then
      v_bad := v_bad || format('the dry run changed something or counted short: %s', v_res::text);
    end if;

    v_res := public.run_retention('1995-01-01');
    select count(*)::integer into v_n from public.api_call_log ac where ac.path = '/zz999/old';
    select count(*)::integer into v_n2 from public.api_call_log ac where ac.path = '/zz999/recent';
    if v_n <> 0 or v_n2 <> 1 then
      v_bad := v_bad || format('api_call_log: %s old and %s recent rows left (0 and 1 expected)', v_n, v_n2);
    end if;
    select count(*)::integer into v_n from public.scheduled_job_log j where j.job = 'zz999-old';
    select count(*)::integer into v_n2 from public.scheduled_job_log j where j.job = 'zz999-recent';
    if v_n <> 0 or v_n2 <> 1 then
      v_bad := v_bad || format('scheduled_job_log: %s old and %s recent rows left', v_n, v_n2);
    end if;
    select count(*)::integer into v_n from public.pii_access_log pal where pal.subject_id = 'ZZ999-OLD';
    select count(*)::integer into v_n2 from public.pii_access_log pal where pal.subject_id = 'ZZ999-RECENT';
    if v_n <> 0 or v_n2 <> 1 then
      v_bad := v_bad || format('pii_access_log: %s old and %s recent rows left', v_n, v_n2);
    end if;
    select count(*)::integer into v_n from public.telco_identities t where t.subject = 'ZZ999-P8-OLD';
    select count(*)::integer into v_n2 from public.telco_identities t where t.subject = 'ZZ999-P8-RECENT';
    if v_n <> 0 or v_n2 <> 1 then
      v_bad := v_bad || format('telco_identities: %s old and %s recent rows left', v_n, v_n2);
    end if;
    if exists (select 1 from public.notification_log l where l.id = 'NL-ZZ999-P8-OLD')
       or not exists (select 1 from public.notification_log l where l.id = 'NL-ZZ999-P8-QUEUED' and l.body = 'ZZ999 queued body')
       or not exists (select 1 from public.notification_log l where l.id = 'NL-ZZ999-P8-RECENT'
                        and l.body = 'ZZ999 recent body' and l.recipient = 'ZZ999 Person')
       or not exists (select 1 from public.notification_log l where l.id = 'NL-ZZ999-P8-MID'
                        and l.body = '[removed by retention]' and l.recipient = '[removed by retention]' and l.cost = 1.23) then
      v_bad := v_bad || 'notification_log: retention deleted or cleared the wrong messages, or re-priced one'::text;
    end if;
    if coalesce((v_res ->> 'deleted')::integer, 0) > 5 or coalesce((v_res ->> 'cleared')::integer, 0) > 4 then
      raise notice 'SPEC 38 PART 8 SELF-CHECK: live rows dated before 1995 were also due (%).', v_res::text;
    end if;

    if array_length(v_bad, 1) is not null then
      raise exception 'SPEC 38 PART 8 SELF-CHECK: %', array_to_string(v_bad, '; ');
    end if;

    raise notice 'SPEC 38 PART 8 SELF-CHECK: the behaviour checks passed (% cases skipped on live data).', v_skipped;
    raise exception using errcode = 'ZZ999', message = 'rolling the spec 38 part 8 checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);
  perform set_config('aventa.pii_scrub', 'off', true);

  raise notice 'SPEC 38 PART 8 SELF-CHECK: passed.';
end chk $$;

notify pgrst, 'reload schema';

commit;
