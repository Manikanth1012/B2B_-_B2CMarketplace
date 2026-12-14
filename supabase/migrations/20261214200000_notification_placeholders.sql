/*
 * Spec 26: notification placeholders the operator manages.
 *
 * docs/superpowers/specs/2026-12-14-notification-placeholders-design.md
 * Applies after 20261213100000.
 *
 *   1. `notification_placeholders`: one row per `{key}` a template may use:
 *      label, source (event / recipient / fixed), the fixed value, format,
 *      sample, the events that provide it (empty = every event), a personal-data
 *      flag, and when it was retired. Seeded with the 13 keys in use, each with
 *      its real events, plus the fixed `support_email` and `support_phone`.
 *      Read by the operator; written only by `save_notification_placeholder`
 *      and `retire_notification_placeholder`, both audited. A key never
 *      changes. Retiring is refused while a live template uses the key, and
 *      names the templates; a retired key cannot be put into a template.
 *
 *   2. `notification_fill(text, jsonb, event, recipient)` is the one fill
 *      function: the catalogue's fixed values, then the recipient's name when
 *      the sender did not pass it, then the sender's own fields, which always
 *      win. A key in no live row, or one the event does not provide, is left as
 *      written. `reminder_fill(text, jsonb)` stays as a wrapper.
 *
 *   3. `run_reminders` (copied from 20261127400000, its latest definition)
 *      fills through `notification_fill` and no longer hard-codes the
 *      marketplace name, so the catalogue's value is the one sent.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================================ 1. table === */

create table if not exists public.notification_placeholders (
  key          text primary key check (key ~ '^[a-z]+(_[a-z]+)*$' and length(key) <= 40),
  label        text not null check (btrim(label) <> ''),
  description  text not null default '',
  source       text not null default 'event' check (source in ('event', 'recipient', 'fixed')),
  fixed_value  text,
  format       text not null default 'text' check (format in ('text', 'date', 'money', 'number', 'link')),
  sample       text not null check (btrim(sample) <> ''),
  events       text[] not null default '{}',
  personal     text not null default 'none' check (personal in ('none', 'pi', 'pii')),
  retired_at   timestamptz,
  updated_by   text,
  updated_at   timestamptz not null default now(),
  check ((source = 'fixed') = (fixed_value is not null and btrim(fixed_value) <> ''))
);

comment on table public.notification_placeholders is
  'The {key} placeholders a notification template may use, and what fills each. Written only by save_notification_placeholder and retire_notification_placeholder; every change is in operator_audit_log.';

alter table public.notification_placeholders enable row level security;

drop policy if exists "operator_read_notification_placeholders" on public.notification_placeholders;
create policy "operator_read_notification_placeholders" on public.notification_placeholders
  for select to authenticated using (public.current_persona() = 'operator');

revoke all on public.notification_placeholders from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.notification_placeholders from authenticated;
grant select on public.notification_placeholders to authenticated;

/* The seed. `where not exists`, so a row the operator has since edited stays as they left it. */
insert into public.notification_placeholders
  (key, label, description, source, fixed_value, format, sample, events, personal, updated_by)
select v.key, v.label, v.description, v.source, v.fixed_value, v.format, v.sample, v.events, v.personal, 'Seeded by spec 26'
  from (values
    ('recipient',   'Recipient name',  'The person being told.', 'recipient', null::text, 'text', 'Rajesh',
       array[]::text[], 'pii'),
    ('order',       'Order',           'The order, invoice or quote reference the message is about.', 'event', null, 'text', 'ORD-881489',
       array['order.placed','order.stage','order.failed','order.delivered','refund.decided','dispute.raised','dispute.sla','invoice.due','quote.expiry'], 'none'),
    ('listing',     'Listing',         'The listing, product or agreement title.', 'event', null, 'text', 'Nimbus Cold-chain sensor',
       array['order.placed','order.stage','order.failed','order.delivered','listing.decided','listing.policyfail','refund.decided','dispute.raised','payment.failed','sub.renewing','sub.pricechange','subscription.renewal','agreement.notice','invoice.due','quote.expiry'], 'none'),
    ('partner',     'Seller',          'The seller''s trading name.', 'event', null, 'text', 'Nimbus Sensors',
       array['order.placed','order.stage','order.failed','order.delivered','listing.decided','partner.gatefail','partner.golive','onboarding.task','refund.decided','dispute.raised','dispute.sla','sub.pricechange'], 'none'),
    ('buyer',       'Buyer',           'The buying business or shopper, by name.', 'event', null, 'text', 'Brightline Foods',
       array['order.placed','order.stage','order.failed','order.delivered','refund.decided','dispute.raised','dispute.sla'], 'pi'),
    ('amount',      'Amount',          'A sum of money, with its currency.', 'event', null, 'money', '$142.00',
       array['order.placed','dispute.raised','payment.failed','refund.decided','settlement.ready','settlement.paid','statement.ready','invoice.issued','invoice.due','sub.renewing','sub.pricechange','subscription.renewal','cap.reached','approval.pending','approval.decided'], 'none'),
    ('due',         'Due date',        'The date something falls due, renews or lapses.', 'event', null, 'date', '01 Aug 2026',
       array['payment.failed','refund.decided','dispute.raised','statement.ready','invoice.issued','sub.renewing','sub.pricechange','dispute.sla','doc.expiring','basket.abandoned','basket.clearing','invoice.due','subscription.renewal','agreement.notice','quote.expiry'], 'none'),
    ('reason',      'Reason',          'The reason given for a failure, refusal or claim.', 'event', null, 'text', 'Two units short on a delivery of eight',
       array['order.failed','listing.decided','listing.policyfail','partner.gatefail','payment.failed','refund.decided','dispute.raised','approval.decided'], 'none'),
    ('link',        'Link',            'Where the person goes to act on the message.', 'event', null, 'link', 'https://aventa.example/o/881489',
       array[]::text[], 'none'),
    ('marketplace', 'Marketplace name','The marketplace''s own name.', 'fixed', 'Aventa', 'text', 'Aventa',
       array[]::text[], 'none'),
    ('anchor_date', 'Date of the event','On a scheduled step, the date the step is measured from.', 'event', null, 'date', '04 Dec 2026',
       array['basket.abandoned','basket.clearing','invoice.due','subscription.renewal','agreement.notice','quote.expiry'], 'none'),
    ('days_left',   'Days left',       'On a scheduled step, the days from today to the date, in words.', 'event', null, 'text', 'in 7 days',
       array['basket.abandoned','basket.clearing','invoice.due','subscription.renewal','agreement.notice','quote.expiry'], 'none'),
    ('items',       'Items',           'How many lines a basket holds.', 'event', null, 'number', '3',
       array['basket.abandoned','basket.clearing'], 'none'),
    ('support_email','Support email',  'The address people write to for help.', 'fixed', 'support@aventa.example', 'text', 'support@aventa.example',
       array[]::text[], 'none'),
    ('support_phone','Support phone',  'The number people ring for help.', 'fixed', '+1 800 555 0100', 'text', '+1 800 555 0100',
       array[]::text[], 'none')
  ) as v(key, label, description, source, fixed_value, format, sample, events, personal)
 where not exists (select 1 from public.notification_placeholders p where p.key = v.key);

/* ================================================== 2. who may write === */

/* Which live templates use a key: a rule's own wording on a rule that is on, or
   a step's wording on a step that is on of a rule that is on. Names, for the refusal. */
create or replace function public.notification_placeholder_users(p_key text)
returns text[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(x.name order by x.name), '{}'::text[]) from (
    select r.name || ' (' || t.kind_id || ')' as name
      from public.notification_templates t
      join public.notification_rules r on r.id = t.rule_id
     where r.enabled and position('{' || p_key || '}' in t.subject || ' ' || t.body) > 0
    union
    select r.name || ' (step ' || s.offset_days || ', ' || t.kind_id || ')'
      from public.notification_step_templates t
      join public.notification_rule_steps s on s.id = t.step_id
      join public.notification_rules r on r.id = s.rule_id
     where r.enabled and s.enabled and position('{' || p_key || '}' in t.subject || ' ' || t.body) > 0
  ) x
$$;

revoke all on function public.notification_placeholder_users(text) from public, anon, authenticated;

create or replace function public.notification_placeholder_actor()
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select ou.name from public.operator_users ou
       join auth.users u on lower(u.email) = lower(ou.email)
      where u.id = auth.uid() limit 1),
    'Marketplace operations')
$$;

revoke all on function public.notification_placeholder_actor() from public, anon, authenticated;

create or replace function public.save_notification_placeholder(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $fn$
<<sp>>
declare
  v_key      text := lower(btrim(coalesce(p ->> 'key', '')));
  v_label    text := nullif(btrim(coalesce(p ->> 'label', '')), '');
  v_desc     text := btrim(coalesce(p ->> 'description', ''));
  v_source   text := coalesce(nullif(btrim(coalesce(p ->> 'source', '')), ''), 'event');
  v_fixed    text := nullif(btrim(coalesce(p ->> 'fixed_value', '')), '');
  v_format   text := coalesce(nullif(btrim(coalesce(p ->> 'format', '')), ''), 'text');
  v_sample   text := nullif(btrim(coalesce(p ->> 'sample', '')), '');
  v_personal text := coalesce(nullif(btrim(coalesce(p ->> 'personal', '')), ''), 'none');
  v_events   text[] := '{}';
  v_bad      text[];
  v_old      public.notification_placeholders;
  v_row      public.notification_placeholders;
  v_found    boolean;
begin
  if coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace operator changes placeholders.';
  end if;
  if v_key !~ '^[a-z]+(_[a-z]+)*$' or length(v_key) > 40 then
    raise exception using errcode = '22023',
      message = 'A key is lower-case words joined by underscores, for example support_email.';
  end if;
  if v_label is null then
    raise exception using errcode = '22023', message = 'Give the placeholder a label.';
  end if;
  if v_source not in ('event', 'recipient', 'fixed') then
    raise exception using errcode = '22023', message = format('Unknown source %s.', v_source);
  end if;
  if v_format not in ('text', 'date', 'money', 'number', 'link') then
    raise exception using errcode = '22023', message = format('Unknown format %s.', v_format);
  end if;
  if v_personal not in ('none', 'pi', 'pii') then
    raise exception using errcode = '22023', message = format('Unknown personal-data level %s.', v_personal);
  end if;
  if v_source = 'fixed' and v_fixed is null then
    raise exception using errcode = '22023', message = 'A fixed placeholder needs its value.';
  end if;
  if v_source <> 'fixed' and v_fixed is not null then
    raise exception using errcode = '22023', message = 'Only a fixed placeholder has a fixed value.';
  end if;
  if v_source = 'fixed' and v_sample is null then
    v_sample := v_fixed;
  end if;
  if v_sample is null then
    raise exception using errcode = '22023', message = 'Give a sample for the preview.';
  end if;
  if jsonb_typeof(p -> 'events') = 'array' then
    v_events := array(select distinct e from jsonb_array_elements_text(p -> 'events') e order by e);
  end if;
  v_bad := array(select e from unnest(v_events) e
                  where not exists (select 1 from public.notification_events ev where ev.id = e));
  if cardinality(v_bad) > 0 then
    raise exception using errcode = '22023',
      message = format('No such event: %s.', array_to_string(v_bad, ', '));
  end if;

  select * into v_old from public.notification_placeholders x where x.key = v_key for update;
  v_found := found;
  if v_found and v_old.retired_at is not null then
    raise exception using errcode = '22023', message = format('{%s} is retired and cannot be changed.', v_key);
  end if;

  insert into public.notification_placeholders
    (key, label, description, source, fixed_value, format, sample, events, personal, updated_by, updated_at)
  values
    (v_key, v_label, v_desc, v_source, v_fixed, v_format, v_sample, v_events, v_personal,
     public.notification_placeholder_actor(), now())
  on conflict (key) do update set
    label = excluded.label, description = excluded.description, source = excluded.source,
    fixed_value = excluded.fixed_value, format = excluded.format, sample = excluded.sample,
    events = excluded.events, personal = excluded.personal,
    updated_by = excluded.updated_by, updated_at = excluded.updated_at
  returning * into v_row;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-NPH-' || replace(gen_random_uuid()::text, '-', ''), now(), public.notification_placeholder_actor(),
     'Marketplace operations',
     case when v_found then 'Placeholder edited' else 'Placeholder added' end,
     'notification_placeholders:' || v_key, 'Notifications', 'info',
     case when v_found then format('%s; %s; %s; events: %s; personal: %s', v_old.label, v_old.source,
                                   coalesce(v_old.fixed_value, 'no fixed value'),
                                   coalesce(nullif(array_to_string(v_old.events, ', '), ''), 'every event'), v_old.personal)
          else null end,
     format('%s; %s; %s; events: %s; personal: %s', v_row.label, v_row.source,
            coalesce(v_row.fixed_value, 'no fixed value'),
            coalesce(nullif(array_to_string(v_row.events, ', '), ''), 'every event'), v_row.personal),
     'success');

  return to_jsonb(v_row);
end $fn$;

revoke all on function public.save_notification_placeholder(jsonb) from public, anon;
grant execute on function public.save_notification_placeholder(jsonb) to authenticated;

create or replace function public.retire_notification_placeholder(p_key text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $fn$
<<rt>>
declare
  v_key   text := lower(btrim(coalesce(p_key, '')));
  v_note  text := nullif(btrim(coalesce(p_note, '')), '');
  v_row   public.notification_placeholders;
  v_users text[];
begin
  if coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace operator retires placeholders.';
  end if;
  if v_note is null then
    raise exception using errcode = '22023', message = 'Say why it is being retired.';
  end if;
  select * into v_row from public.notification_placeholders x where x.key = v_key for update;
  if not found then
    raise exception using errcode = '22023', message = format('There is no placeholder {%s}.', v_key);
  end if;
  if v_row.retired_at is not null then
    raise exception using errcode = '22023', message = format('{%s} is already retired.', v_key);
  end if;
  v_users := public.notification_placeholder_users(v_key);
  if cardinality(v_users) > 0 then
    raise exception using errcode = '22023',
      message = format('{%s} is still used by %s. Take it out of their wording first.', v_key, array_to_string(v_users, '; '));
  end if;

  update public.notification_placeholders x
     set retired_at = now(), updated_by = public.notification_placeholder_actor(), updated_at = now()
   where x.key = v_key
  returning * into v_row;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-NPH-' || replace(gen_random_uuid()::text, '-', ''), now(), public.notification_placeholder_actor(),
     'Marketplace operations', 'Placeholder retired', 'notification_placeholders:' || v_key, 'Notifications', 'info',
     'In use', 'Retired: ' || v_note, 'success');

  return to_jsonb(v_row);
end $fn$;

revoke all on function public.retire_notification_placeholder(text, text) from public, anon;
grant execute on function public.retire_notification_placeholder(text, text) to authenticated;

/* A retired key cannot go into a template: refused when the new wording names
   one the old wording did not. */
create or replace function public.guard_template_placeholders() returns trigger
language plpgsql security definer set search_path = public as $$
<<gt>>
declare
  v_key  text;
  v_old  text := '';
  v_new  text := coalesce(new.subject, '') || ' ' || coalesce(new.body, '');
begin
  if tg_op = 'UPDATE' then
    v_old := coalesce(old.subject, '') || ' ' || coalesce(old.body, '');
  end if;
  for v_key in select p.key from public.notification_placeholders p where p.retired_at is not null loop
    if position('{' || v_key || '}' in v_new) > 0 and position('{' || v_key || '}' in v_old) = 0 then
      raise exception using errcode = '23514',
        message = format('{%s} is retired and cannot be used in new wording.', v_key);
    end if;
  end loop;
  return new;
end $$;

revoke all on function public.guard_template_placeholders() from public, anon, authenticated;

drop trigger if exists notification_templates_placeholders on public.notification_templates;
create trigger notification_templates_placeholders before insert or update on public.notification_templates
  for each row execute function public.guard_template_placeholders();

drop trigger if exists notification_step_templates_placeholders on public.notification_step_templates;
create trigger notification_step_templates_placeholders before insert or update on public.notification_step_templates
  for each row execute function public.guard_template_placeholders();

/* ============================================================ 3. fill === */

/* A template's placeholders filled: the catalogue's fixed values (live rows the
   event provides), the recipient's name for a `recipient` row when the sender
   passed none, and the sender's fields over both. Anything not covered is left
   as written. */
create or replace function public.notification_fill(
  p_text text, p_fields jsonb, p_event text default null, p_recipient text default null)
returns text language plpgsql stable security definer set search_path = public as $$
<<nf>>
declare
  v_all   jsonb := '{}'::jsonb;
  v_key   text;
  v_value text;
  v_text  text := p_text;
begin
  if v_text is null then return null; end if;

  select coalesce(jsonb_object_agg(p.key, p.fixed_value), '{}'::jsonb) into v_all
    from public.notification_placeholders p
   where p.retired_at is null and p.source = 'fixed' and p.fixed_value is not null
     and (p_event is null or cardinality(p.events) = 0 or p_event = any (p.events));

  if p_recipient is not null then
    select nf.v_all || coalesce(jsonb_object_agg(p.key, p_recipient), '{}'::jsonb) into v_all
      from public.notification_placeholders p
     where p.retired_at is null and p.source = 'recipient'
       and (p_event is null or cardinality(p.events) = 0 or p_event = any (p.events));
  end if;

  if p_fields is not null and jsonb_typeof(p_fields) = 'object' then
    v_all := v_all || p_fields;
  end if;

  for v_key, v_value in select f.key, f.value from jsonb_each_text(v_all) f loop
    v_text := replace(v_text, '{' || v_key || '}', coalesce(v_value, ''));
  end loop;
  return nf.v_text;
end $$;

revoke all on function public.notification_fill(text, jsonb, text, text) from public, anon, authenticated;

/* Kept so nothing else breaks: the sender's fields plus the catalogue's fixed values. */
create or replace function public.reminder_fill(p_text text, p_fields jsonb)
returns text language sql stable security definer set search_path = public as $$
  select public.notification_fill(p_text, p_fields, null, null)
$$;

revoke all on function public.reminder_fill(text, jsonb) from public, anon, authenticated;

/* `run_reminders`, copied from 20261127400000 (its latest definition). Changed
   only: `marketplace` is no longer passed by the sender (the catalogue's fixed
   value fills it) and both wordings go through `notification_fill` with the
   rule's event and the recipient. */
create or replace function public.run_reminders(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rr>>
declare
  st          record;
  c           record;
  v_pref      record;
  v_has_pref  boolean;
  v_tpl       record;
  v_anchor    date;
  v_days      integer;
  v_log       bigint;
  v_kinds     text[];
  v_narrow    text[];
  v_k         text;
  v_ids       text[];
  v_missing   text[];
  v_outcome   text;
  v_detail    text;
  v_fields    jsonb;
  v_subject   text;
  v_body      text;
  v_max       integer;
  v_id        text;
  v_n         integer;
  n_steps     integer := 0;
  n_sent      integer := 0;
  n_already   integer := 0;
  n_pref      integer := 0;
  n_template  integer := 0;
  n_deferred  integer := 0;
  n_expired   integer := 0;
  n_messages  integer := 0;
  n_delivered integer := 0;
  n_suppress  integer := 0;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the schedule, or the marketplace, sends the reminders.';
  end if;
  if p_as_of is null or p_as_of > current_date then
    raise exception 'Reminders cannot be sent as of %: that day has not come yet.', coalesce(p_as_of::text, 'no date');
  end if;

  /* Deferred rows that can no longer go: the step was removed or is off
     (or its rule is), it was due more than 7 days ago, or it was a reminder
     before the date and the date has come (its wording, "clears tomorrow",
     would no longer be true). */
  update public.notification_schedule_log h
     set outcome = 'expired', updated_at = now(),
         detail = coalesce(h.detail || ' ', '') || 'Expired on ' || to_char(p_as_of, 'DD Mon YYYY') || ': '
                  || case when h.step_id is null then 'its step was removed.'
                          when not exists (select 1 from public.notification_rule_steps s
                                             join public.notification_rules r on r.id = s.rule_id
                                            where s.id = h.step_id and s.enabled and r.enabled) then 'its step or rule is off.'
                          when h.offset_days < 0 and h.anchor_date <= p_as_of then 'the date it was a reminder for has come.'
                          else 'it was due on ' || to_char(h.due_on, 'DD Mon YYYY') || ', more than 7 days ago.' end
   where h.outcome = 'deferred'
     and (h.step_id is null
          or not exists (select 1 from public.notification_rule_steps s
                           join public.notification_rules r on r.id = s.rule_id
                          where s.id = h.step_id and s.enabled and r.enabled)
          or (h.offset_days < 0 and h.anchor_date <= p_as_of)
          or h.due_on < p_as_of - 7);
  get diagnostics v_n = row_count;
  n_expired := n_expired + v_n;

  for st in
    select s.id, s.rule_id, s.offset_days, s.kinds, r.persona, r.event_id, r.kinds as rule_kinds,
           r.throttle, r.mandatory, r.name as rule_name
      from public.notification_rule_steps s
      join public.notification_rules r on r.id = s.rule_id
      join public.notification_events e on e.id = r.event_id
     where s.enabled and r.enabled and e.anchor is not null
     order by r.sort_order, r.id, s.sort_order, s.offset_days, s.id
  loop
    n_steps  := n_steps + 1;
    v_anchor := p_as_of - st.offset_days;
    v_days   := case st.throttle
                  when 'At most once a day'  then 1
                  when 'Digest — once a day' then 1
                  when 'Digest — weekly'     then 7
                  else 0
                end;

    /* 1. Deferred rows of this step whose subject no longer has that date. */
    update public.notification_schedule_log h
       set outcome = 'expired', updated_at = now(),
           detail = coalesce(h.detail || ' ', '') || 'Expired on ' || to_char(p_as_of, 'DD Mon YYYY')
                    || ': its date moved, or it is gone.'
     where h.step_id = st.id and h.outcome = 'deferred'
       and not exists (select 1 from public.reminder_subjects(st.event_id, st.persona, h.anchor_date) s
                        where s.s_subject = h.subject_id);
    get diagnostics v_n = row_count;
    n_expired := n_expired + v_n;

    /* 1 and 2: deferred rows to try again, then today's subjects. */
    for c in
      select h.id as log_id, h.anchor_date as anchor, s.s_subject, s.s_user, s.s_partner, s.s_recipient, s.s_ref, s.s_fields
        from public.notification_schedule_log h
       cross join lateral public.reminder_subjects(st.event_id, st.persona, h.anchor_date) s
       where h.step_id = st.id and h.outcome = 'deferred' and s.s_subject = h.subject_id
      union all
      select null::bigint, rr.v_anchor, s.s_subject, s.s_user, s.s_partner, s.s_recipient, s.s_ref, s.s_fields
        from public.reminder_subjects(st.event_id, st.persona, rr.v_anchor) s
    loop
      v_log := null;
      if c.log_id is not null then
        update public.notification_schedule_log h
           set outcome = 'claimed', updated_at = now()
         where h.id = c.log_id and h.outcome = 'deferred'
        returning h.id into v_log;
      else
        insert into public.notification_schedule_log
          (step_id, rule_id, event_id, offset_days, step_label, subject_id, anchor_date, due_on, sent_on, outcome,
           recipient, user_id, partner_id, ref)
        values
          (st.id, st.rule_id, st.event_id, st.offset_days, public.reminder_step_label(st.offset_days),
           c.s_subject, c.anchor, c.anchor + st.offset_days, p_as_of, 'claimed', c.s_recipient, c.s_user, c.s_partner, c.s_ref)
        on conflict do nothing
        returning id into v_log;
      end if;
      if v_log is null then
        n_already := n_already + 1;
        continue;
      end if;

      v_outcome := 'sent';
      v_detail  := null;
      v_ids     := array[]::text[];
      v_missing := array[]::text[];
      v_kinds   := array(select k.kind from unnest(st.kinds) with ordinality as k(kind, n)
                          where k.kind = any (st.rule_kinds) order by k.n);

      /* The recipient's preference for this rule. */
      select p.enabled, p.kinds into v_pref
        from public.notification_preferences p
       where p.rule_id = st.rule_id
         and ((c.s_user is not null and p.user_id = c.s_user)
              or (c.s_partner is not null and p.scope = 'partner' and p.partner_id = c.s_partner))
       order by (p.scope = 'user') desc, p.id
       limit 1;
      v_has_pref := found;

      if v_has_pref then
        if not v_pref.enabled and not st.mandatory then
          v_outcome := 'skipped_preference';
          v_detail  := 'The recipient switched "' || st.rule_name || '" off.';
        else
          v_narrow := array(select k.kind from unnest(v_kinds) with ordinality as k(kind, n)
                             where k.kind = any (v_pref.kinds) order by k.n);
          if cardinality(v_narrow) > 0 then
            v_kinds := v_narrow;
          elsif not st.mandatory then
            v_outcome := 'skipped_preference';
            v_detail  := 'The recipient chose none of this step''s channels (' || array_to_string(v_kinds, ', ') || ').';
          end if;
        end if;
      end if;

      /* The throttle, by day: held back, and tried again tomorrow. */
      if v_outcome = 'sent' and v_days > 0
         and exists (select 1
                       from public.notification_schedule_log h
                       join public.notification_log l on l.id = any (h.notification_ids)
                      where h.rule_id = st.rule_id
                        and h.subject_id = c.s_subject
                        and h.user_id is not distinct from c.s_user
                        and h.id <> rr.v_log
                        and h.outcome = 'sent'
                        and l.state in ('delivered', 'sent', 'queued')
                        and (l.sent_at at time zone 'UTC')::date > p_as_of - rr.v_days) then
        v_outcome := 'deferred';
        v_detail  := format('"%s" is sent %s, and this recipient was reached within it on %s; held back to try again.',
                            st.rule_name, lower(st.throttle), to_char(p_as_of, 'DD Mon YYYY'));
      end if;

      if v_outcome = 'sent' then
        /* No `marketplace` here: the catalogue's fixed value fills it. */
        v_fields := coalesce(c.s_fields, '{}'::jsonb) || jsonb_build_object(
                      'recipient',   coalesce(c.s_recipient, ''),
                      'anchor_date', to_char(c.anchor, 'DD Mon YYYY'),
                      'due',         to_char(c.anchor, 'DD Mon YYYY'),
                      'days_left',   public.reminder_days_left(c.anchor - p_as_of),
                      'link',        '');

        foreach v_k in array v_kinds loop
          select t.subject, t.body into v_tpl
            from public.notification_step_templates t
           where t.step_id = st.id and t.kind_id = v_k;
          if not found then
            v_missing := v_missing || v_k;
            continue;
          end if;
          select k.max_chars into v_max from public.notification_kinds k where k.id = v_k;
          v_subject := left(public.notification_fill(v_tpl.subject, v_fields, st.event_id, c.s_recipient), 200);
          v_body    := public.notification_fill(v_tpl.body, v_fields, st.event_id, c.s_recipient);
          if v_max is not null then
            v_body := left(v_body, v_max);
          end if;
          v_id := 'NL-REM-' || replace(gen_random_uuid()::text, '-', '');

          insert into public.notification_log
            (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id,
             subject, body, sent_at, state, detail, cost, ref)
          values
            (v_id, st.rule_id, v_k, null, st.persona, coalesce(c.s_recipient, 'Recipient'), c.s_user, c.s_partner,
             v_subject, v_body, now(),
             case when v_k = 'inapp' then 'delivered' else 'suppressed' end,
             case when v_k = 'inapp' then null else 'No gateway is connected for ' || v_k end,
             0, c.s_ref);
          v_ids := v_ids || v_id;
          n_messages := n_messages + 1;
          if v_k = 'inapp' then
            n_delivered := n_delivered + 1;
          else
            n_suppress := n_suppress + 1;
          end if;
        end loop;

        if cardinality(v_kinds) = 0 then
          v_outcome := 'skipped_no_template';
          v_detail  := 'None of this step''s channels is still one of its rule''s.';
        elsif cardinality(v_ids) = 0 then
          v_outcome := 'skipped_no_template';
          v_detail  := 'No template is written for ' || array_to_string(v_missing, ', ') || ' on this step.';
        elsif cardinality(v_missing) > 0 then
          v_detail  := 'Not sent on ' || array_to_string(v_missing, ', ') || ': no template is written for it on this step.';
        end if;
      end if;

      update public.notification_schedule_log h
         set outcome = v_outcome, detail = v_detail, notification_ids = v_ids, sent_on = p_as_of,
             recipient = c.s_recipient, user_id = c.s_user, partner_id = c.s_partner, ref = c.s_ref,
             updated_at = now()
       where h.id = rr.v_log;

      if v_outcome = 'sent' then
        n_sent := n_sent + 1;
      elsif v_outcome = 'deferred' then
        n_deferred := n_deferred + 1;
      elsif v_outcome = 'skipped_preference' then
        n_pref := n_pref + 1;
      else
        n_template := n_template + 1;
      end if;
    end loop;
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'steps', n_steps, 'sent', n_sent, 'already_sent', n_already,
                            'skipped', n_pref + n_template,
                            'skipped_preference', n_pref, 'skipped_no_template', n_template,
                            'deferred', n_deferred, 'expired', n_expired,
                            'messages', n_messages, 'delivered', n_delivered, 'suppressed', n_suppress);
end $$;

revoke all on function public.run_reminders(date) from public, anon, authenticated;

/* ======================================================= 4. self-check === */

do $$
<<chk>>
declare
  v_op      uuid;
  v_other   uuid;
  v_res     jsonb;
  v_txt     text;
  v_ev      text[];
  v_tpl     record;
  v_old     text;
  v_new     text;
  v_f_old   jsonb;
  v_f_new   jsonb;
  v_key     text;
  v_val     text;
  v_n       integer;
  v_checked integer := 0;
  v_skipped integer := 0;
  v_def    text;
  v_missing text[];
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.notification_placeholders') is null then
    raise exception 'the placeholder catalogue is missing';
  end if;
  if has_function_privilege('anon', 'public.save_notification_placeholder(jsonb)', 'execute')
     or has_function_privilege('anon', 'public.retire_notification_placeholder(text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.notification_fill(text,jsonb,text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.reminder_fill(text,jsonb)', 'execute')
     or has_function_privilege('authenticated', 'public.notification_placeholder_users(text)', 'execute') then
    raise exception 'an anonymous caller can write placeholders, or a client can call an internal function';
  end if;
  if has_table_privilege('authenticated', 'public.notification_placeholders', 'insert')
     or has_table_privilege('authenticated', 'public.notification_placeholders', 'update')
     or has_table_privilege('authenticated', 'public.notification_placeholders', 'delete') then
    raise exception 'a client can write the placeholder catalogue directly';
  end if;
  /* The exact signatures; an overload added elsewhere is not this migration's to refuse. */
  if to_regprocedure('public.notification_fill(text,jsonb,text,text)') is null
     or to_regprocedure('public.reminder_fill(text,jsonb)') is null
     or to_regprocedure('public.run_reminders(date)') is null
     or to_regprocedure('public.save_notification_placeholder(jsonb)') is null
     or to_regprocedure('public.retire_notification_placeholder(text,text)') is null
     or to_regprocedure('public.notification_placeholder_users(text)') is null then
    raise exception 'a placeholder function is missing with its expected signature';
  end if;
  v_def := pg_get_functiondef('public.run_reminders(date)'::regprocedure);
  if v_def like '%''marketplace'', ''Aventa''%' or v_def not like '%notification_fill%' then
    raise exception 'run_reminders still hard-codes the marketplace name or does not fill through notification_fill';
  end if;

  /* ---- the seed covers every key the app knows ---- */
  v_missing := array(select k from unnest(array['recipient','order','listing','partner','buyer','amount','due',
                       'reason','link','marketplace','anchor_date','days_left','items','support_email','support_phone']) k
                      where not exists (select 1 from public.notification_placeholders p where p.key = k));
  if cardinality(v_missing) > 0 then
    raise exception 'the catalogue lacks seeded keys: %', array_to_string(v_missing, ', ');
  end if;

  /* Keys live templates use that the catalogue does not hold live: the operator's data, so named, not refused. */
  select string_agg(distinct m[1], ', ') into v_txt from (
    select regexp_matches(t.subject || ' ' || t.body, '\{([a-z_]+)\}', 'g') as m
      from public.notification_templates t join public.notification_rules r on r.id = t.rule_id where r.enabled
    union all
    select regexp_matches(t.subject || ' ' || t.body, '\{([a-z_]+)\}', 'g')
      from public.notification_step_templates t
      join public.notification_rule_steps s on s.id = t.step_id
      join public.notification_rules r on r.id = s.rule_id where r.enabled and s.enabled
  ) x
  where not exists (select 1 from public.notification_placeholders p where p.key = m[1] and p.retired_at is null);
  if v_txt is not null then
    raise notice 'PLACEHOLDERS SELF-CHECK: live templates use keys the catalogue does not hold live: %.', v_txt;
  end if;

  /* ---- the same wording, before and after, on the seeded step templates ---- */
  if exists (select 1 from public.notification_placeholders p
              where p.key = 'marketplace' and p.retired_at is null and p.source = 'fixed' and p.fixed_value = 'Aventa' and cardinality(p.events) = 0) then
    v_f_old := jsonb_build_object('recipient', 'Rae', 'anchor_date', '04 Dec 2026', 'due', '04 Dec 2026',
                                  'days_left', 'in 7 days', 'marketplace', 'Aventa', 'link', '');
    v_f_new := v_f_old - 'marketplace';
    for v_tpl in
      select t.subject, t.body, r.event_id
        from public.notification_step_templates t
        join public.notification_rule_steps s on s.id = t.step_id
        join public.notification_rules r on r.id = s.rule_id
    loop
      /* Only the 13 original keys are compared. A template using any other key
         (a fixed key added since) would render differently by design: counted, not refused. */
      if exists (select 1 from regexp_matches(v_tpl.subject || ' ' || v_tpl.body, '\{([a-z_]+)\}', 'g') m
                  where m[1] <> all (array['recipient','order','listing','partner','buyer','amount','due',
                                           'reason','link','marketplace','anchor_date','days_left','items'])) then
        v_skipped := v_skipped + 1;
        continue;
      end if;
      v_old := v_tpl.subject || E'\u0001' || v_tpl.body;
      for v_key, v_val in select f.key, f.value from jsonb_each_text(v_f_old) f loop
        v_old := replace(v_old, '{' || v_key || '}', coalesce(v_val, ''));
      end loop;
      v_new := public.notification_fill(v_tpl.subject, v_f_new, v_tpl.event_id, 'Rae') || E'\u0001'
            || public.notification_fill(v_tpl.body, v_f_new, v_tpl.event_id, 'Rae');
      if v_old is distinct from v_new then
        raise exception 'a step template renders differently now: before %, after %', v_old, v_new;
      end if;
      v_checked := v_checked + 1;
    end loop;
  else
    raise notice 'PLACEHOLDERS SELF-CHECK SKIPPED: the marketplace name was changed from Aventa, so the before-and-after wording check did not run.';
  end if;

  /* ---- rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    if v_op is null then
      raise notice 'PLACEHOLDERS SELF-CHECK SKIPPED: no operator profile, so the write checks did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_ev := array(select e.id from public.notification_events e order by e.sort_order, e.id limit 2);

    /* Fill: fixed, recipient, sender wins, event limits, unknown left as written. */
    insert into public.notification_placeholders (key, label, source, fixed_value, format, sample, events)
    values ('zz_check_fixed', 'Self-check fixed', 'fixed', 'ZED', 'text', 'ZED', '{}'),
           ('zz_check_one', 'Self-check one event', 'fixed', 'ONE', 'text', 'ONE', array[v_ev[1]]);
    if public.notification_fill('A {zz_check_fixed} B {zz_check_fixed}', '{}'::jsonb, null, null) <> 'A ZED B ZED' then
      raise exception 'a fixed value is not filled';
    end if;
    if public.notification_fill('{zz_check_fixed}', jsonb_build_object('zz_check_fixed', 'ME'), null, null) <> 'ME' then
      raise exception 'the sender''s key does not win over the catalogue';
    end if;
    if exists (select 1 from public.notification_placeholders p
                where p.key = 'recipient' and p.retired_at is null and p.source = 'recipient' and cardinality(p.events) = 0) then
      if public.notification_fill('Hi {recipient}', '{}'::jsonb, v_ev[1], 'Rae') <> 'Hi Rae' then
        raise exception 'the recipient''s name is not filled';
      end if;
    else
      raise notice 'PLACEHOLDERS SELF-CHECK: the recipient key was changed, so the recipient-fill check did not run.';
    end if;
    if public.notification_fill('Hi {recipient}', jsonb_build_object('recipient', 'Sam'), v_ev[1], 'Rae') <> 'Hi Sam' then
      raise exception 'the sender''s recipient does not win';
    end if;
    if public.notification_fill('{zz_nope}', '{}'::jsonb, null, null) <> '{zz_nope}' then
      raise exception 'an unknown key is not left as written';
    end if;
    if cardinality(v_ev) >= 2 then
      if public.notification_fill('{zz_check_one}', '{}'::jsonb, v_ev[1], null) <> 'ONE'
         or public.notification_fill('{zz_check_one}', '{}'::jsonb, v_ev[2], null) <> '{zz_check_one}' then
        raise exception 'a key is filled on an event that does not provide it';
      end if;
    end if;
    if public.reminder_fill('{zz_check_fixed}', '{}'::jsonb) <> 'ZED' then
      raise exception 'reminder_fill does not go through the catalogue';
    end if;
    delete from public.notification_placeholders where key in ('zz_check_fixed', 'zz_check_one');

    /* Writes: the operator adds, edits, and is audited. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.save_notification_placeholder(jsonb_build_object(
      'key', 'zz_check_key', 'label', 'Self-check', 'source', 'fixed', 'fixed_value', 'ZED', 'format', 'text'));
    if v_res ->> 'sample' <> 'ZED' then
      raise exception 'a fixed placeholder did not take its value as its sample (%)', v_res;
    end if;
    v_res := public.save_notification_placeholder(jsonb_build_object(
      'key', 'zz_check_key', 'label', 'Self-check edited', 'source', 'fixed', 'fixed_value', 'ZED2', 'sample', 'ZED2'));
    if v_res ->> 'label' <> 'Self-check edited' then
      raise exception 'an edit did not save (%)', v_res;
    end if;
    if (select count(*) from public.operator_audit_log a where a.object = 'notification_placeholders:zz_check_key') <> 2 then
      raise exception 'the placeholder changes were not audited';
    end if;
    begin
      perform public.save_notification_placeholder(jsonb_build_object(
        'key', 'zz_check_bad', 'label', 'x', 'source', 'event', 'sample', 'x', 'events', jsonb_build_array('no.such.event')));
      raise exception 'a placeholder on an event that does not exist was accepted';
    exception when sqlstate '22023' then
      null;
    end;

    /* Retiring a key a live template uses is refused, naming it; unused, it retires; then it cannot be added. */
    select t.id, t.body, r.name into v_tpl
      from public.notification_templates t join public.notification_rules r on r.id = t.rule_id
     where r.enabled and t.kind_id = 'inapp' order by t.id limit 1;
    if not found then
      raise notice 'PLACEHOLDERS SELF-CHECK: no live in-app template, so the retire-while-in-use check did not run.';
    else
      /* Its own block: editing a live template can be refused by a guard this migration
         does not know about, which is not a failure of this feature. */
      begin
        update public.notification_templates t set body = t.body || ' {zz_check_key}' where t.id = v_tpl.id;
        begin
          perform public.retire_notification_placeholder('zz_check_key', 'self-check');
          raise exception using errcode = 'P0001', message = 'a key in use was retired';
        exception when sqlstate '22023' then
          get stacked diagnostics v_txt = message_text;
          if position(v_tpl.name in v_txt) = 0 then
            raise exception using errcode = 'P0001', message = format('the refusal does not name the template: %s', v_txt);
          end if;
        end;
        update public.notification_templates t set body = v_tpl.body where t.id = v_tpl.id;
        v_res := public.retire_notification_placeholder('zz_check_key', 'self-check');
        if v_res ->> 'retired_at' is null then
          raise exception using errcode = 'P0001', message = 'an unused key did not retire';
        end if;
        begin
          update public.notification_templates t set body = t.body || ' {zz_check_key}' where t.id = v_tpl.id;
          raise exception using errcode = 'P0001', message = 'a retired key went into a template';
        exception when check_violation then
          null;
        end;
      exception when others then
        if sqlerrm like 'a key in use was retired' or sqlerrm like 'the refusal does not name%'
           or sqlerrm like 'an unused key did not retire' or sqlerrm like 'a retired key went into a template' then
          raise;
        end if;
        raise notice 'PLACEHOLDERS SELF-CHECK: the retire-while-in-use check did not run (%).', sqlerrm;
      end;
    end if;
    perform set_config('request.jwt.claims', null, true);

    /* A non-operator cannot write. */
    select pr.id into v_other from public.profiles pr where pr.persona <> 'operator' order by pr.id limit 1;
    if v_other is null then
      raise notice 'PLACEHOLDERS SELF-CHECK: no non-operator profile, so the refusal check did not run.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_other, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        perform public.save_notification_placeholder(jsonb_build_object('key', 'zz_check_no', 'label', 'x', 'sample', 'x'));
        reset role;
        raise exception 'a non-operator saved a placeholder';
      exception when insufficient_privilege then
        reset role;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the placeholder check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);
  raise notice 'PLACEHOLDERS SELF-CHECK: % step templates render the same (% use a key added since, and were not compared).',
    v_checked, v_skipped;
end $$;

notify pgrst, 'reload schema';

commit;
