/*
 * Spec 20: global bill sections, and adverts on bills.
 *
 * 1. `invoice_sections.rule`: 'statutory' | 'mandatory' | 'optional'.
 *
 *    Mapped once from `locked`: true becomes statutory, everything else
 *    optional, which is exactly today's behaviour. No template changes.
 *
 *    `locked` stays, as a mirror of `rule = 'statutory'`. The trigger keeps
 *    it in step and a constraint makes drift impossible. It is kept rather
 *    than dropped because its readers are spread across the database
 *    (`guard_invoice_template`, `add_custom_section`, the
 *    `invoice_sections_custom_is_words` constraint) and the app (lock icons,
 *    the PDF), and statutory never changes, so the mirror never moves.
 *
 *    The guards (`guard_invoice_section`), which apply to every writer:
 *      - statutory is never changed: not its rule, not its audiences, not
 *        removed, and nothing becomes statutory from configuration. Its label
 *        and note can be edited.
 *      - mandatory is refused while a template offered that audience lacks
 *        the section, and the refusal names the templates. `make_section_mandatory(section, true)`
 *        (or `save_bill_section(..., p_add_to_templates => true)`) adds it to
 *        them first, in the same transaction.
 *      - an audience cannot be removed while templates of that audience
 *        carry the section. The refusal names the templates.
 *      - a custom section (one template's own words) stays optional.
 *    A mandatory section cannot be taken off a template it applies to
 *    (`guard_invoice_template`, replaced from 20260801830000). And a template
 *    in scope must carry it: a deferred constraint trigger
 *    (`check_template_mandatory`) checks at commit when a template is created,
 *    its audience changes, or a section row is removed. `save_template(jsonb,
 *    text[])` writes a template and its section list in one transaction so
 *    that check sees the finished template.
 *
 *    "Offered that audience" means a template written for one of the
 *    section's audiences. A template written for 'any' is in scope only
 *    when the section is offered to all three, because it may be sent to
 *    any of them. So an advert made mandatory for consumers never lands on
 *    the regulator format.
 *
 *    Operator-only (RLS was already operator-only for writes); every change
 *    is written to operator_audit_log by a trigger.
 *
 * 2. `bill_adverts`: one row per placement of a storefront banner on bills.
 *    Market (null = every market), audience (consumer by default,
 *    enterprise allowed, seller never), a date window, a priority (higher
 *    wins) and an on/off switch. Paused, never deleted. Operator writes, any
 *    signed-in persona reads, every change audited.
 *
 * 3. `pick_bill_advert(market, audience, on, kind, overdue)` is the one place
 *    that decides which advert a bill carries: the highest-priority enabled
 *    placement live on that date, for that market (or every market) and
 *    audience, whose banner is itself running (live or scheduled, inside its
 *    own window, so a paused, ended or draft banner drops out). Nothing on a
 *    dunning or final notice (anything but an ordinary 'bill' or 'invoice')
 *    and nothing on a bill with an overdue balance. `pickAdvert` in
 *    src/lib/billTemplate.ts mirrors it for the preview.
 *
 * Idempotent and re-runnable after operator edits: the mapping only fills a
 * rule that is still null, and nothing here resets a rule, an audience or a
 * placement. One transaction, self-check last.
 */

begin;

/* What every template looks like before this migration, so the self-check can
   say none of them changed. */
select set_config('aventa.bill_templates_before',
  coalesce((select md5(string_agg(ts.template_id || '/' || ts.section_id || '@' || ts.sort_order, ','
                                  order by ts.template_id, ts.section_id))
              from public.invoice_template_sections ts), 'none'),
  true);

/* ================================================================ 1. rule === */

alter table public.invoice_sections add column if not exists rule text;

update public.invoice_sections
   set rule = (case when locked then 'statutory' else 'optional' end)
 where rule is null;

alter table public.invoice_sections alter column rule set default 'optional';
alter table public.invoice_sections alter column rule set not null;

do $$
<<c1>>
begin
  alter table public.invoice_sections add constraint invoice_sections_rule_known
    check (rule in ('statutory', 'mandatory', 'optional'));
exception when duplicate_object then
  null;
end $$;

do $$
<<c2>>
begin
  alter table public.invoice_sections add constraint invoice_sections_locked_mirrors_rule
    check (locked = (rule = 'statutory'));
exception when duplicate_object then
  null;
end $$;

do $$
<<c3>>
begin
  alter table public.invoice_sections add constraint invoice_sections_custom_stays_optional
    check (not custom or rule = 'optional');
exception when duplicate_object then
  null;
end $$;

comment on column public.invoice_sections.rule is
  'statutory: required by law on every template, never changed. mandatory: the operator requires it on every template offered one of its audiences. optional: the template decides. locked mirrors rule = statutory.';

/* The templates of these audiences that do not carry this section, by name.
   'any' templates count only when the section is offered to all three. */
create or replace function public.bill_section_missing_from(p_section text, p_audiences text[])
returns table (template_id text, template_name text)
language sql stable security definer set search_path = public as $$
  select t.id, t.name
    from public.invoice_templates t
   where (t.audience = any (p_audiences)
          or (t.audience = 'any' and p_audiences @> array['consumer', 'enterprise', 'partner']))
     and not exists (select 1 from public.invoice_template_sections ts
                      where ts.template_id = t.id and ts.section_id = p_section)
   order by t.sort_order, t.name
$$;

revoke all on function public.bill_section_missing_from(text, text[]) from public, anon;
grant execute on function public.bill_section_missing_from(text, text[]) to authenticated;

create or replace function public.guard_invoice_section() returns trigger
language plpgsql security definer set search_path = public as $$
<<gs>>
declare
  v_gone  text[];
  v_names text;
begin
  if tg_op = 'DELETE' then
    if old.rule = 'statutory' then
      raise exception '% is required by law and cannot be removed from the catalogue.', old.label;
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    /* A writer that only knows `locked` (an older migration re-run) means statutory. */
    if new.locked and new.rule = 'optional' and public.current_persona() is null then
      new.rule := 'statutory';
    end if;
    if new.rule = 'statutory' and public.current_persona() is not null then
      raise exception 'A section required by law is added with the code that renders it, not from a screen.';
    end if;
    if new.rule = 'mandatory' then
      raise exception 'A new section starts optional. Make it mandatory once it exists, so the templates that lack it can be named.';
    end if;
    new.locked := (new.rule = 'statutory');
    return new;
  end if;

  /* UPDATE */
  if new.id is distinct from old.id then
    raise exception 'A section''s id is what templates point at, so it cannot change.';
  end if;
  if new.locked is distinct from old.locked and new.rule is not distinct from old.rule then
    raise exception 'locked follows the section''s rule. Change the rule instead.';
  end if;

  if old.rule = 'statutory' then
    if new.rule is distinct from 'statutory' then
      raise exception '% is required by law. Its rule cannot be changed: a tax document without it is not a bill.', old.label;
    end if;
    if not (new.audiences @> old.audiences and old.audiences @> new.audiences) then
      raise exception '% is required by law on every document, so who it is offered to cannot change.', old.label;
    end if;
  elsif new.rule = 'statutory' then
    raise exception '% cannot be made a legal requirement from configuration. Which sections the law requires is fixed in code.', old.label;
  end if;

  if coalesce(array_length(new.audiences, 1), 0) = 0 then
    raise exception '% has to be offered to at least one audience.', new.label;
  end if;
  if exists (select 1 from unnest(new.audiences) a where a not in ('consumer', 'enterprise', 'partner')) then
    raise exception 'A section is offered to consumers, businesses or sellers, and nothing else.';
  end if;
  if coalesce(trim(new.label), '') = '' then
    raise exception 'A section needs a label. It is what the template editor lists it by.';
  end if;

  /* Taking an audience away from a section that templates of that audience
     carry would leave them carrying a section they may not have. */
  select array_agg(a) into gs.v_gone
    from unnest(old.audiences) a
   where not (a = any (new.audiences));
  if gs.v_gone is not null then
    select string_agg(t.name, ', ' order by t.sort_order, t.name) into gs.v_names
      from public.invoice_templates t
      join public.invoice_template_sections ts on ts.template_id = t.id
     where ts.section_id = new.id and t.audience = any (gs.v_gone);
    if gs.v_names is not null then
      raise exception '% cannot stop being offered to % while these templates carry it: %. Take it off them first.',
        new.label, array_to_string(gs.v_gone, ' and '), gs.v_names;
    end if;
  end if;

  if new.rule = 'mandatory' and (old.rule <> 'mandatory' or new.audiences is distinct from old.audiences) then
    if new.custom then
      raise exception 'A section written for one template stays optional.';
    end if;
    select string_agg(m.template_name, ', ') into gs.v_names
      from public.bill_section_missing_from(new.id, new.audiences) m;
    if gs.v_names is not null then
      raise exception '% cannot be made mandatory while these templates do not carry it: %. Add it to them in the same step.',
        new.label, gs.v_names;
    end if;
  end if;

  new.locked := (new.rule = 'statutory');
  return new;
end $$;

revoke all on function public.guard_invoice_section() from public, anon, authenticated;

drop trigger if exists invoice_sections_rule_guard on public.invoice_sections;
create trigger invoice_sections_rule_guard before insert or update or delete on public.invoice_sections
  for each row execute function public.guard_invoice_section();

/* Every change to a built-in section, in the operator's audit log. */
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
    (select ou.name from public.operator_users ou
       join auth.users u on lower(u.email) = lower(ou.email)
      where u.id = auth.uid() limit 1),
    (select u.email::text from auth.users u where u.id = auth.uid()),
    'Database session');
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-BSEC-' || replace(gen_random_uuid()::text, '-', ''), now(), au.v_actor, 'Marketplace operations',
     'Bill section changed', 'invoice_sections:' || new.id, 'Billing', 'info',
     au.v_before, au.v_after, 'success');
  return null;
end $$;

revoke all on function public.audit_invoice_section() from public, anon, authenticated;

drop trigger if exists invoice_sections_audit on public.invoice_sections;
create trigger invoice_sections_audit after update on public.invoice_sections
  for each row execute function public.audit_invoice_section();

/* The latest definition, from 20260801830000, with one branch added: a
   mandatory section cannot come off a template it applies to. */
create or replace function guard_invoice_template() returns trigger
language plpgsql security definer set search_path = public as $$
<<gt>>
declare locked boolean; n integer; who text; v_rule text; v_aud text[]; v_tpl_aud text; v_label text;
begin
  if current_persona() is null then
    return case tg_op when 'DELETE' then old else new end;
  end if;

  if tg_table_name = 'invoice_template_sections' and tg_op = 'DELETE' then
    /* The template is going, so this is not somebody taking a section off it.
       Whether the template may go at all was decided on `invoice_templates`
       before this cascade ever ran. */
    if not exists (select 1 from invoice_templates where id = old.template_id) then
      return old;
    end if;

    select s.locked into gt.locked from invoice_sections s where s.id = old.section_id;
    if coalesce(gt.locked, false) then
      raise exception 'The % section cannot be switched off. A document without both parties, the tax breakdown and a summary that reconciles is not a bill.',
        (select label from invoice_sections where id = old.section_id);
    end if;

    /* Mandatory: required by the operator on every template offered one of
       its audiences ('any' templates when it is offered to all three). */
    select s.rule, s.audiences, s.label into gt.v_rule, gt.v_aud, gt.v_label
      from invoice_sections s where s.id = old.section_id;
    if gt.v_rule = 'mandatory' then
      select t.audience into gt.v_tpl_aud from invoice_templates t where t.id = old.template_id;
      if gt.v_tpl_aud = any (gt.v_aud)
         or (gt.v_tpl_aud = 'any' and gt.v_aud @> array['consumer', 'enterprise', 'partner']) then
        raise exception 'The % section is mandatory on every % template. Make it optional on the Sections tab first.',
          gt.v_label, gt.v_tpl_aud;
      end if;
    end if;
    return old;
  end if;

  if tg_table_name = 'invoice_templates' and tg_op = 'DELETE' then
    if old.system then
      raise exception '% ships with the marketplace. It can be edited but not deleted — an audience with no template has no bill.', old.name;
    end if;
    select string_agg(coalesce(party_id, audience), ', ') into who
      from invoice_template_assignments where template_id = old.id;
    if who is not null then
      raise exception '% is still assigned to %. Point them at another template first.', old.name, who;
    end if;
    return old;
  end if;

  if tg_table_name = 'invoice_template_assignments' and tg_op in ('INSERT', 'UPDATE') then
    select count(*) into n from invoice_templates
     where id = new.template_id and audience in (new.audience, 'any');
    if n = 0 then
      raise exception 'That template is not written for a % counterparty.', new.audience;
    end if;
  end if;

  return new;
end $$;

/* ---- writing a section's rule ---------------------------------------------- */

/* Put a section on every template in scope that lacks it, at the position the
   catalogue gives it (after its catalogue predecessors, never above the top
   blocks, and below the summary when it must follow the total). Returns the
   template names, for the caller and the audit log. */
create or replace function public.add_section_to_templates(p_section text, p_audiences text[])
returns text[] language plpgsql security definer set search_path = public as $$
<<ad>>
declare
  v_sec   public.invoice_sections;
  v_tpl   record;
  v_after integer;
  v_names text[] := array[]::text[];
begin
  select * into ad.v_sec from public.invoice_sections s where s.id = p_section;
  if ad.v_sec.id is null then
    raise exception '% is not a section.', p_section;
  end if;
  for v_tpl in select * from public.bill_section_missing_from(p_section, p_audiences) loop
    select coalesce(max(ts.sort_order), 0) into ad.v_after
      from public.invoice_template_sections ts
      join public.invoice_sections s on s.id = ts.section_id
     where ts.template_id = v_tpl.template_id
       and (s.sort_order < ad.v_sec.sort_order
            or s.anchor = 'top'
            or (ad.v_sec.anchor = 'after' and s.id = 'summary'));
    update public.invoice_template_sections ts
       set sort_order = ts.sort_order + 1
     where ts.template_id = v_tpl.template_id and ts.sort_order > ad.v_after;
    insert into public.invoice_template_sections (template_id, section_id, sort_order)
    values (v_tpl.template_id, p_section, ad.v_after + 1);
    ad.v_names := ad.v_names || v_tpl.template_name;
  end loop;
  return ad.v_names;
end $$;

revoke all on function public.add_section_to_templates(text, text[]) from public, anon, authenticated;

/* The Sections drawer's save: label, note, audiences and rule in one
   transaction. With p_add_to_templates, the templates that lack a section
   being made (or kept) mandatory are given it first; without it the guard
   refuses and names them. Returns {"added": [template names]}. */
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
    sv.v_actor := coalesce(
      (select ou.name from public.operator_users ou
         join auth.users u on lower(u.email) = lower(ou.email)
        where u.id = auth.uid() limit 1),
      'Marketplace operations');
    insert into public.operator_audit_log
      (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
    values
      ('AUD-BSEC-' || replace(gen_random_uuid()::text, '-', ''), now(), sv.v_actor, 'Marketplace operations',
       'Bill section added to templates', 'invoice_sections:' || p_section, 'Billing', 'info',
       null, format('Made mandatory and added to %s', array_to_string(sv.v_added, ', ')), 'success');
  end if;

  return jsonb_build_object('added', to_jsonb(sv.v_added));
end $$;

revoke all on function public.save_bill_section(text, text, text, text[], text, boolean) from public, anon;
grant execute on function public.save_bill_section(text, text, text, text[], text, boolean) to authenticated;

/* Make one section mandatory, keeping its label, note and audiences. */
create or replace function public.make_section_mandatory(p_section text, p_add_to_templates boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
<<mm>>
declare
  v_sec public.invoice_sections;
begin
  select * into mm.v_sec from public.invoice_sections s where s.id = p_section;
  if mm.v_sec.id is null then
    raise exception '% is not a section.', p_section;
  end if;
  return public.save_bill_section(p_section, mm.v_sec.label, mm.v_sec.note, mm.v_sec.audiences,
                                  'mandatory', p_add_to_templates);
end $$;

revoke all on function public.make_section_mandatory(text, boolean) from public, anon;
grant execute on function public.make_section_mandatory(text, boolean) to authenticated;

/* The catalogue's own order, which is where a section lands on a new template.
   Swaps with the next built-in section up (-1) or down (1). Existing templates
   keep their own order. A top block stays above the rest and the summary stays
   above what follows the total. */
create or replace function public.move_bill_section(p_section text, p_dir integer)
returns void language plpgsql security definer set search_path = public as $$
<<mv>>
declare
  v_me    public.invoice_sections;
  v_other public.invoice_sections;
  v_pos   integer;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace operator can change the bill sections.' using errcode = '42501';
  end if;
  if p_dir not in (-1, 1) then
    raise exception 'A section moves one place up or down.';
  end if;
  select * into mv.v_me from public.invoice_sections s where s.id = p_section and not s.custom;
  if mv.v_me.id is null then
    raise exception '% is not a built-in section.', p_section;
  end if;
  if p_dir = -1 then
    select * into mv.v_other from public.invoice_sections s
     where not s.custom and s.sort_order < mv.v_me.sort_order
     order by s.sort_order desc limit 1;
  else
    select * into mv.v_other from public.invoice_sections s
     where not s.custom and s.sort_order > mv.v_me.sort_order
     order by s.sort_order limit 1;
  end if;
  if mv.v_other.id is null then
    raise exception '% is already at that end of the list.', mv.v_me.label;
  end if;
  if (coalesce(mv.v_me.anchor, '') = 'top') <> (coalesce(mv.v_other.anchor, '') = 'top') then
    raise exception 'The masthead and the parties block open every document, so nothing moves past them.';
  end if;
  if (mv.v_me.anchor = 'after' and mv.v_other.id = 'summary')
     or (mv.v_other.anchor = 'after' and mv.v_me.id = 'summary') then
    raise exception 'A fiscal stamp or a payment slip follows the total it refers to.';
  end if;

  mv.v_pos := mv.v_me.sort_order;
  update public.invoice_sections s set sort_order = mv.v_other.sort_order where s.id = mv.v_me.id;
  update public.invoice_sections s set sort_order = mv.v_pos where s.id = mv.v_other.id;
end $$;

revoke all on function public.move_bill_section(text, integer) from public, anon;
grant execute on function public.move_bill_section(text, integer) to authenticated;

/* ---- mandatory, enforced by the database -------------------------------------
 *
 * A template offered a mandatory section's audience must carry it. Checked at
 * commit (deferred), on the template when it is created or its audience
 * changes, and on its section list when a row is taken off, so a template and
 * its sections can be written in one transaction (`save_template`) before the
 * check runs. Statutory sections are already refused at the row by
 * `guard_invoice_template`.
 */
create or replace function public.check_template_mandatory() returns trigger
language plpgsql security definer set search_path = public as $$
<<cm>>
declare
  v_tpl   text;
  v_name  text;
  v_names text;
begin
  if tg_table_name = 'invoice_templates' then
    v_tpl := new.id;
  else
    v_tpl := old.template_id;
  end if;
  select t.name into cm.v_name from public.invoice_templates t where t.id = cm.v_tpl;
  if cm.v_name is null then
    /* The template went with it: nothing left to check. */
    return null;
  end if;
  select string_agg(s.label, ', ' order by s.sort_order) into cm.v_names
    from public.invoice_sections s
   where s.rule = 'mandatory' and not s.custom
     and exists (select 1 from public.bill_section_missing_from(s.id, s.audiences) m
                  where m.template_id = cm.v_tpl);
  if cm.v_names is not null then
    raise exception '% must carry %: mandatory on every template offered its audience. Add it, or make it optional on the Sections tab.',
      cm.v_name, cm.v_names using errcode = '23514';
  end if;
  return null;
end $$;

revoke all on function public.check_template_mandatory() from public, anon, authenticated;

drop trigger if exists invoice_templates_mandatory on public.invoice_templates;
create constraint trigger invoice_templates_mandatory
  after insert or update of audience on public.invoice_templates
  deferrable initially deferred
  for each row execute function public.check_template_mandatory();

drop trigger if exists invoice_template_sections_mandatory on public.invoice_template_sections;
create constraint trigger invoice_template_sections_mandatory
  after delete on public.invoice_template_sections
  deferrable initially deferred
  for each row execute function public.check_template_mandatory();

/* A template and its sections in one transaction: upsert the template, then
   reconcile the section list to `p_sections`, in that order. The app's
   `saveTemplate` used to do this in a dozen requests, which a deferred check
   would see half-done. Positions are written in two passes (parked above
   everything in reverse, then numbered in order) so `guard_section_order`
   never sees an illegal intermediate state; the same dance `reconcileSections`
   did. The mandatory check runs before returning, so a refusal is this call's
   error. Returns {"id": template id}. */
create or replace function public.save_template(p_template jsonb, p_sections text[])
returns jsonb language plpgsql security definer set search_path = public as $$
<<st>>
declare
  v_id    text;
  v_aud   text;
  v_park  integer;
  v_base  integer;
  v_n     integer;
  v_bad   text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace operator can edit bill templates.' using errcode = '42501';
  end if;
  if p_sections is null or array_length(p_sections, 1) is null then
    raise exception 'A template needs sections.';
  end if;

  v_id := nullif(trim(coalesce(p_template ->> 'id', '')), '');
  if v_id is null then
    v_id := 'BT-' || upper(substr(md5(clock_timestamp()::text || random()::text), 1, 5));
  end if;

  if exists (select 1 from public.invoice_templates t where t.id = st.v_id) then
    update public.invoice_templates t set
      name             = coalesce(p_template ->> 'name', t.name),
      audience         = coalesce(p_template ->> 'audience', t.audience),
      doc_title        = coalesce(p_template ->> 'doc_title', t.doc_title),
      accent           = coalesce(p_template ->> 'accent', t.accent),
      note             = coalesce(p_template ->> 'note', t.note),
      numbering        = coalesce(p_template ->> 'numbering', t.numbering),
      next_seq         = coalesce((p_template ->> 'next_seq')::integer, t.next_seq),
      date_format      = coalesce(p_template ->> 'date_format', t.date_format),
      tax_label        = coalesce(p_template ->> 'tax_label', t.tax_label),
      rounding         = coalesce(p_template ->> 'rounding', t.rounding),
      language         = coalesce(p_template ->> 'language', t.language),
      logo             = coalesce((p_template ->> 'logo')::boolean, t.logo),
      show_order_lines = coalesce((p_template ->> 'show_order_lines')::boolean, t.show_order_lines),
      remittance       = coalesce(p_template ->> 'remittance', t.remittance),
      footer           = coalesce(p_template ->> 'footer', t.footer),
      updated_by       = coalesce(p_template ->> 'updated_by', t.updated_by),
      updated_on       = coalesce((p_template ->> 'updated_on')::date, current_date)
     where t.id = st.v_id;
  else
    insert into public.invoice_templates
      (id, name, audience, doc_title, accent, note, system, numbering, next_seq, date_format, tax_label,
       rounding, language, logo, show_order_lines, remittance, footer, updated_by, updated_on, sort_order)
    values
      (st.v_id, p_template ->> 'name', p_template ->> 'audience', p_template ->> 'doc_title',
       coalesce(p_template ->> 'accent', '#0D47A1'), coalesce(p_template ->> 'note', ''), false,
       p_template ->> 'numbering', coalesce((p_template ->> 'next_seq')::integer, 1),
       coalesce(p_template ->> 'date_format', 'DD MMM YYYY'), coalesce(p_template ->> 'tax_label', 'Tax'),
       coalesce(p_template ->> 'rounding', 'Half up, 2 decimal places'), coalesce(p_template ->> 'language', 'English'),
       coalesce((p_template ->> 'logo')::boolean, true), coalesce((p_template ->> 'show_order_lines')::boolean, true),
       coalesce(p_template ->> 'remittance', ''), coalesce(p_template ->> 'footer', ''),
       p_template ->> 'updated_by', coalesce((p_template ->> 'updated_on')::date, current_date),
       coalesce((p_template ->> 'sort_order')::integer, 90));
  end if;

  select t.audience into st.v_aud from public.invoice_templates t where t.id = st.v_id;

  /* Every section exists, is not another template's own, and is offered to
     this audience: a payment slip on a self-billing invoice asks the seller
     to pay us. */
  select string_agg(x, ', ') into st.v_bad
    from unnest(p_sections) x
   where not exists (select 1 from public.invoice_sections s
                      where s.id = x
                        and (not s.custom or s.owner_template = st.v_id)
                        and (st.v_aud = 'any' or st.v_aud = any (s.audiences)));
  if st.v_bad is not null then
    raise exception 'These sections cannot go on a % template: %.', st.v_aud, st.v_bad;
  end if;

  delete from public.invoice_template_sections ts
   where ts.template_id = st.v_id and not (ts.section_id = any (p_sections));

  select coalesce(max(ts.sort_order), 0) + 1000 into st.v_park
    from public.invoice_template_sections ts where ts.template_id = st.v_id;
  insert into public.invoice_template_sections (template_id, section_id, sort_order)
  select st.v_id, u.x, st.v_park + u.n::integer
    from unnest(p_sections) with ordinality u(x, n)
   where not exists (select 1 from public.invoice_template_sections ts
                      where ts.template_id = st.v_id and ts.section_id = u.x)
   order by u.n;

  select greatest(coalesce(max(ts.sort_order), 0), st.v_park + array_length(p_sections, 1)) + 1000 into st.v_base
    from public.invoice_template_sections ts where ts.template_id = st.v_id;
  /* An integer FOR declares its own variable: a label-qualified name here
     would be a new variable called "st.v_n", and the body's st.v_n the
     outer, null one. So a plain loop variable. */
  for i_pos in reverse array_length(p_sections, 1) .. 1 loop
    update public.invoice_template_sections ts set sort_order = st.v_base + i_pos
     where ts.template_id = st.v_id and ts.section_id = p_sections[i_pos];
  end loop;
  for i_pos in 1 .. array_length(p_sections, 1) loop
    update public.invoice_template_sections ts set sort_order = i_pos
     where ts.template_id = st.v_id and ts.section_id = p_sections[i_pos];
  end loop;

  set constraints public.invoice_templates_mandatory, public.invoice_template_sections_mandatory immediate;
  return jsonb_build_object('id', st.v_id);
end $$;

revoke all on function public.save_template(jsonb, text[]) from public, anon;
grant execute on function public.save_template(jsonb, text[]) to authenticated;

/* ========================================================== 2. bill adverts === */

create table if not exists public.bill_adverts (
  id         text primary key default ('BAD-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10)),
  banner_id  text not null references public.operator_banners(id) on delete restrict,
  /* Null: every market. */
  market     text references public.markets(code),
  audience   text not null default 'consumer',
  starts_on  date not null default current_date,
  /* Null: open ended. */
  ends_on    date,
  /* Higher wins. */
  priority   integer not null default 50,
  enabled    boolean not null default true,
  note       text not null default '',
  created_by text,
  created_on timestamptz not null default now(),
  edited_by  text,
  edited_on  timestamptz,
  constraint bill_adverts_audience_known check (audience in ('consumer', 'enterprise')),
  constraint bill_adverts_window_in_order check (ends_on is null or ends_on >= starts_on),
  constraint bill_adverts_priority_range check (priority between 0 and 100)
);

comment on table public.bill_adverts is
  'Which storefront banner the advert section of a bill prints, for which market and audience, and when. Chosen by pick_bill_advert. Paused, never deleted; every change in operator_audit_log.';

create index if not exists bill_adverts_pick_idx on public.bill_adverts (audience, enabled, starts_on);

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
    (select ou.name from public.operator_users ou
       join auth.users u on lower(u.email) = lower(ou.email)
      where u.id = auth.uid() limit 1),
    (select u.email::text from auth.users u where u.id = auth.uid()),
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

revoke all on function public.guard_bill_advert() from public, anon, authenticated;

drop trigger if exists bill_adverts_guard on public.bill_adverts;
create trigger bill_adverts_guard before insert or update or delete on public.bill_adverts
  for each row execute function public.guard_bill_advert();

create or replace function public.audit_bill_advert() returns trigger
language plpgsql security definer set search_path = public as $$
<<ab>>
declare
  v_before text;
  v_after  text;
  v_action text;
begin
  v_after := format('banner %s · %s · %s · %s to %s · priority %s · %s · note: %s',
                    new.banner_id, coalesce(new.market, 'every market'), new.audience,
                    new.starts_on, coalesce(new.ends_on::text, 'open'), new.priority,
                    (case when new.enabled then 'running' else 'paused' end), new.note);
  if tg_op = 'INSERT' then
    v_action := 'Bill advert added';
  else
    v_before := format('banner %s · %s · %s · %s to %s · priority %s · %s · note: %s',
                       old.banner_id, coalesce(old.market, 'every market'), old.audience,
                       old.starts_on, coalesce(old.ends_on::text, 'open'), old.priority,
                       (case when old.enabled then 'running' else 'paused' end), old.note);
    if ab.v_before = ab.v_after then
      return null;
    end if;
    if old.enabled and not new.enabled then
      v_action := 'Bill advert paused';
    elsif new.enabled and not old.enabled then
      v_action := 'Bill advert resumed';
    else
      v_action := 'Bill advert edited';
    end if;
  end if;
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-BADV-' || replace(gen_random_uuid()::text, '-', ''), now(),
     coalesce(new.edited_by, new.created_by, 'Database session'), 'Marketplace operations',
     ab.v_action, 'bill_adverts:' || new.id, 'Billing', 'info', ab.v_before, ab.v_after, 'success');
  return null;
end $$;

revoke all on function public.audit_bill_advert() from public, anon, authenticated;

drop trigger if exists bill_adverts_audit on public.bill_adverts;
create trigger bill_adverts_audit after insert or update on public.bill_adverts
  for each row execute function public.audit_bill_advert();

alter table public.bill_adverts enable row level security;

drop policy if exists "read_bill_adverts"            on public.bill_adverts;
drop policy if exists "operator_insert_bill_adverts" on public.bill_adverts;
drop policy if exists "operator_update_bill_adverts" on public.bill_adverts;

/* Anybody who can see a bill can see what may be advertised on it. */
create policy "read_bill_adverts" on public.bill_adverts for select to authenticated
  using (public.current_persona() is not null);
create policy "operator_insert_bill_adverts" on public.bill_adverts for insert to authenticated
  with check (public.current_persona() = 'operator');
create policy "operator_update_bill_adverts" on public.bill_adverts for update to authenticated
  using (public.current_persona() = 'operator') with check (public.current_persona() = 'operator');

revoke all on public.bill_adverts from anon;
revoke delete on public.bill_adverts from authenticated;
grant select, insert, update on public.bill_adverts to authenticated;

/* ===================================================== 3. which advert prints === */

create or replace function public.pick_bill_advert(
  p_market text, p_audience text, p_on date, p_kind text default 'bill', p_overdue boolean default false)
returns table (
  advert_id text, banner_id text, title text, subtitle text, cta text, accent text,
  image_url text, alt text, destination text, destination_ref text, market text, priority integer)
language sql stable security definer set search_path = public as $$
  select a.id, b.id, b.title, b.subtitle, b.cta, b.accent,
         b.image_url, b.alt, b.destination, b.destination_ref, a.market, a.priority
    from public.bill_adverts a
    join public.operator_banners b on b.id = a.banner_id
   where not coalesce(p_overdue, false)
     and lower(coalesce(p_kind, 'bill')) in ('bill', 'invoice')
     and p_audience in ('consumer', 'enterprise')
     and a.audience = p_audience
     and a.enabled
     and (a.market is null or a.market = p_market)
     and a.starts_on <= coalesce(p_on, current_date)
     and (a.ends_on is null or a.ends_on >= coalesce(p_on, current_date))
     and b.status in ('live', 'scheduled')
     and (b.starts_at is null or b.starts_at <= coalesce(p_on, current_date))
     and (b.ends_at is null or b.ends_at >= coalesce(p_on, current_date))
   order by a.priority desc, (a.market is null), a.starts_on desc, a.id
   limit 1
$$;

comment on function public.pick_bill_advert(text, text, date, text, boolean) is
  'The one advert a bill carries: highest priority enabled placement live on p_on for the market (or every market) and audience, whose banner is running. Nothing on a dunning or final notice (any kind but bill or invoice), on an overdue bill, or for a seller.';

revoke all on function public.pick_bill_advert(text, text, date, text, boolean) from public, anon;
grant execute on function public.pick_bill_advert(text, text, date, text, boolean) to authenticated;

/* ============================================================ self-check === */

do $$
<<chk>>
declare
  v_n      integer;
  v_s      text;
  v_err    text;
  v_res    jsonb;
  v_op     uuid;
  v_cons   uuid;
  v_m1     text;
  v_m2     text;
  v_slot   text;
  v_cur    text;
  v_p1     text;
  v_p2     text;
  v_p3     text;
  v_pe     text;
  v_pick   text;
  v_d      date := current_date;
  v_law    text[];
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the dry run below would be refused.', session_user;
  end if;

  /* ---- the mapping, with no template changed ---- */
  select count(*) into v_n from public.invoice_sections s
   where s.locked is distinct from (s.rule = 'statutory');
  if v_n <> 0 then raise exception '% sections have a lock that disagrees with their rule', v_n; end if;
  select string_agg(x, ', ') into v_s
    from unnest(array['masthead', 'parties', 'tax', 'summary', 'fiscal']) x
   where not exists (select 1 from public.invoice_sections s where s.id = x and s.rule = 'statutory' and s.locked);
  if v_s is not null then raise exception 'these sections are not required by law: %', v_s; end if;
  select count(*) into v_n from public.invoice_sections s where s.custom and s.rule <> 'optional';
  if v_n <> 0 then raise exception '% custom sections are not optional', v_n; end if;
  if coalesce((select md5(string_agg(ts.template_id || '/' || ts.section_id || '@' || ts.sort_order, ','
                                     order by ts.template_id, ts.section_id))
                 from public.invoice_template_sections ts), 'none')
     is distinct from current_setting('aventa.bill_templates_before', true) then
    raise exception 'the migration changed a template''s sections';
  end if;
  /* Every template still carries every section it is required to. */
  select string_agg(t.name || ' (' || s.id || ')', ', ') into v_s
    from public.invoice_templates t
    join public.invoice_sections s on s.rule = 'statutory'
   where not exists (select 1 from public.invoice_template_sections ts
                      where ts.template_id = t.id and ts.section_id = s.id);
  if v_s is not null then raise exception 'templates missing a section required by law: %', v_s; end if;

  /* The tables, their row level security, the functions. */
  if to_regclass('public.bill_adverts') is null then raise exception 'bill_adverts is missing'; end if;
  select count(*) into v_n from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
   where ns.nspname = 'public' and c.relname = 'bill_adverts' and c.relrowsecurity;
  if v_n <> 1 then raise exception 'bill_adverts has no row level security'; end if;
  if exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'bill_adverts' and cmd = 'DELETE') then
    raise exception 'bill_adverts has a delete policy; placements are paused';
  end if;
  foreach v_s in array array['public.pick_bill_advert(text, text, date, text, boolean)',
                             'public.make_section_mandatory(text, boolean)',
                             'public.save_bill_section(text, text, text, text[], text, boolean)',
                             'public.move_bill_section(text, integer)',
                             'public.save_template(jsonb, text[])'] loop
    if to_regprocedure(v_s) is null then raise exception '% is missing', v_s; end if;
  end loop;

  /* ---- statutory is never changed, for all five (dry run) ---- */
  begin
    foreach v_s in array array['masthead', 'parties', 'tax', 'summary', 'fiscal'] loop
      v_err := null;
      begin
        update public.invoice_sections s set rule = 'optional' where s.id = v_s;
        v_err := v_s || ' was made optional';
      exception when others then
        if sqlerrm not like '%required by law%' then v_err := sqlerrm; end if;
      end;
      if v_err is not null then raise exception 'statutory guard: %', v_err; end if;

      begin
        update public.invoice_sections s set rule = 'mandatory' where s.id = v_s;
        v_err := v_s || ' was made merely mandatory';
      exception when others then
        if sqlerrm not like '%required by law%' then v_err := sqlerrm; end if;
      end;
      if v_err is not null then raise exception 'statutory guard: %', v_err; end if;
    end loop;

    begin
      update public.invoice_sections s set locked = false where s.id = 'masthead';
      v_err := 'the masthead was unlocked directly';
    exception when others then
      if sqlerrm not like '%follows the section%' then v_err := sqlerrm; end if;
    end;
    if v_err is not null then raise exception 'lock mirror: %', v_err; end if;

    begin
      update public.invoice_sections s set rule = 'statutory' where s.id = 'support';
      v_err := 'support was made a legal requirement';
    exception when others then
      if sqlerrm not like '%legal requirement%' then v_err := sqlerrm; end if;
    end;
    if v_err is not null then raise exception 'statutory guard: %', v_err; end if;

    /* The label and note of a statutory section can be edited. */
    update public.invoice_sections s set note = s.note || ' (probe)' where s.id = 'tax';
    get diagnostics v_n = row_count;
    if v_n <> 1 then raise exception 'the note of a statutory section could not be edited'; end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the statutory check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* The personas the dry runs below sign in as. A database without them (a
     fresh project before its users are seeded) skips those checks with a
     NOTICE rather than refusing the whole migration. */
  select p.id into v_cons from public.profiles p where p.persona = 'consumer' order by p.id limit 1;
  select p.id into v_op   from public.profiles p where p.persona = 'operator' order by p.id limit 1;

  /* ---- mandatory: refused with the template names, then added (dry run) ---- */
  begin
    if v_cons is null or v_op is null then
      raise notice '*** 20261128200000 SELF-CHECK SKIPPED: no shopper and operator profiles, so the mandatory-section dry run did not run. Re-run the migration once users are seeded. ***';
      raise exception using errcode = 'ZZ999', message = 'skipping the mandatory check';
    end if;

    /* From a known state: nothing mandatory, support offered to everybody. */
    update public.invoice_sections s set rule = 'optional' where s.rule = 'mandatory';
    update public.invoice_sections s set audiences = array['consumer', 'enterprise', 'partner'] where s.id = 'support';

    insert into public.invoice_templates (id, name, audience, doc_title, system, numbering, sort_order)
    values ('BT-ZZ20', 'ZZ20 probe template', 'consumer', 'Probe', false, 'ZZ-{SEQ}', 999);
    insert into public.invoice_template_sections (template_id, section_id, sort_order)
    select 'BT-ZZ20', s.id, s.sort_order from public.invoice_sections s where s.rule = 'statutory' and not s.custom;

    v_err := null;
    begin
      update public.invoice_sections s set rule = 'mandatory' where s.id = 'support';
      v_err := 'support was made mandatory while a template lacked it';
    exception when others then
      if sqlerrm not like '%cannot be made mandatory%ZZ20 probe template%' then v_err := sqlerrm; end if;
    end;
    if v_err is not null then raise exception 'mandatory guard: %', v_err; end if;

    /* A shopper can read the sections and change nothing. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_cons, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select count(*) into v_n from public.invoice_sections;
    if v_n = 0 then reset role; raise exception 'a shopper cannot read the bill sections'; end if;
    update public.invoice_sections s set note = 'shopper' where s.id = 'support';
    get diagnostics v_n = row_count;
    if v_n <> 0 then reset role; raise exception 'a shopper changed a bill section'; end if;
    v_err := 'a shopper made a section mandatory';
    begin
      perform public.make_section_mandatory('support', true);
    exception when others then
      v_err := null;
    end;
    reset role;
    if v_err is not null then raise exception '%', v_err; end if;

    /* The operator: refused without add-to-templates, accepted with it. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    set local role authenticated;
    v_err := 'the operator made support mandatory without adding it to the templates that lack it';
    begin
      perform public.make_section_mandatory('support', false);
    exception when others then
      if sqlerrm like '%ZZ20 probe template%' then v_err := null; else v_err := sqlerrm; end if;
    end;
    if v_err is not null then reset role; raise exception 'mandatory refusal: %', v_err; end if;

    v_res := public.make_section_mandatory('support', true);
    if not (v_res -> 'added') ? 'ZZ20 probe template' then
      reset role; raise exception 'add-to-templates did not name the probe template: %', v_res;
    end if;

    /* And now it cannot come off a consumer template. */
    v_err := 'a mandatory section was taken off a template';
    begin
      delete from public.invoice_template_sections ts where ts.template_id = 'BT-ZZ20' and ts.section_id = 'support';
    exception when others then
      if sqlerrm like '%is mandatory%' then v_err := null; else v_err := sqlerrm; end if;
    end;
    reset role;
    perform set_config('request.jwt.claims', '', true);
    if v_err is not null then raise exception 'mandatory removal: %', v_err; end if;

    select count(*) into v_n from public.invoice_sections s where s.id = 'support' and s.rule = 'mandatory' and not s.locked;
    if v_n <> 1 then raise exception 'support is not mandatory after the operator made it so'; end if;
    select count(*) into v_n from public.bill_section_missing_from('support', array['consumer', 'enterprise', 'partner']);
    if v_n <> 0 then raise exception '% templates still lack a section made mandatory with add-to-templates', v_n; end if;
    /* Placed into the order, not on top of another section: one position each. */
    select count(*) into v_n
      from (select ts.sort_order from public.invoice_template_sections ts
             where ts.template_id = 'BT-ZZ20' group by ts.sort_order having count(*) > 1) g;
    if v_n <> 0 then raise exception 'adding support left two sections at one position on the probe template'; end if;
    if not exists (select 1 from public.operator_audit_log a
                    where a.object = 'invoice_sections:support' and a.action = 'Bill section added to templates'
                      and a.after_val like '%ZZ20 probe template%') then
      raise exception 'adding support to the templates is not in the audit log';
    end if;
    if not exists (select 1 from public.operator_audit_log a
                    where a.object = 'invoice_sections:support' and a.action = 'Bill section changed'
                      and a.after_val like '%mandatory%') then
      raise exception 'making support mandatory is not in the audit log';
    end if;

    /* ---- removing an audience templates of that audience use ---- */
    v_err := null;
    begin
      update public.invoice_sections s set audiences = array['enterprise', 'partner'] where s.id = 'support';
      v_err := 'consumers were taken off a section consumer templates carry';
    exception when others then
      if sqlerrm not like '%cannot stop being offered to consumer%ZZ20 probe template%' then v_err := sqlerrm; end if;
    end;
    if v_err is not null then raise exception 'audience guard: %', v_err; end if;

    /* And a mandatory section can go back to optional. */
    update public.invoice_sections s set rule = 'optional' where s.id = 'support';

    raise exception using errcode = 'ZZ999', message = 'rolling the mandatory check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- mandatory is enforced by the database: save_template and the deferred check (dry run) ---- */
  begin
    if v_op is null then
      raise notice '*** 20261128200000 SELF-CHECK SKIPPED: no operator profile, so save_template and the deferred mandatory check were not dry-run. ***';
      raise exception using errcode = 'ZZ999', message = 'skipping the save_template check';
    end if;

    /* A probe section of its own, so the operator's real rules are not touched. */
    update public.invoice_sections s set rule = 'optional' where s.rule = 'mandatory';
    insert into public.invoice_sections (id, label, note, audiences, sort_order)
    values ('zz20probe', 'ZZ20 probe section', 'Written and rolled back by the migration.', array['consumer'], 999);
    select array_agg(s.id order by s.sort_order) into v_law
      from public.invoice_sections s where s.rule = 'statutory' and not s.custom;

    /* An enterprise template: out of the probe section's scope. */
    insert into public.invoice_templates (id, name, audience, doc_title, system, numbering, sort_order)
    values ('BT-ZZ21', 'ZZ21 probe template', 'enterprise', 'Probe', false, 'ZZ-{SEQ}', 999);
    insert into public.invoice_template_sections (template_id, section_id, sort_order)
    select 'BT-ZZ21', x, n::integer from unnest(v_law) with ordinality u(x, n);

    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    set local role authenticated;
    perform public.make_section_mandatory('zz20probe', true);

    /* A new consumer template without it, through save_template: refused. */
    v_err := 'save_template wrote a consumer template without a mandatory section';
    begin
      perform public.save_template(jsonb_build_object('id', 'BT-ZZ22', 'name', 'ZZ22 probe template',
        'audience', 'consumer', 'doc_title', 'Probe', 'numbering', 'ZZ-{SEQ}'), v_law);
    exception when others then
      if sqlerrm like '%ZZ22 probe template must carry ZZ20 probe section%' then v_err := null; else v_err := sqlerrm; end if;
    end;
    if v_err is not null then reset role; raise exception 'save_template: %', v_err; end if;

    /* The same template written directly, not through save_template: the
       deferred check refuses it (forced now rather than at commit). */
    v_err := null;
    begin
      insert into public.invoice_templates (id, name, audience, doc_title, system, numbering, sort_order)
      values ('BT-ZZ23', 'ZZ23 probe template', 'consumer', 'Probe', false, 'ZZ-{SEQ}', 999);
      set constraints public.invoice_templates_mandatory immediate;
      v_err := 'a template written without a mandatory section passed the deferred check';
    exception when others then
      if sqlerrm not like '%ZZ23 probe template must carry ZZ20 probe section%' then v_err := sqlerrm; end if;
    end;
    set constraints public.invoice_templates_mandatory, public.invoice_template_sections_mandatory deferred;
    if v_err is not null then reset role; raise exception 'deferred mandatory check: %', v_err; end if;

    /* Moving the enterprise template into the consumer scope without the
       section is refused; with it, through save_template, it passes. */
    v_err := 'an audience change into a mandatory section''s scope passed without the section';
    begin
      perform public.save_template(jsonb_build_object('id', 'BT-ZZ21', 'audience', 'consumer'), v_law);
    exception when others then
      if sqlerrm like '%ZZ21 probe template must carry ZZ20 probe section%' then v_err := null; else v_err := sqlerrm; end if;
    end;
    set constraints public.invoice_templates_mandatory, public.invoice_template_sections_mandatory deferred;
    if v_err is not null then reset role; raise exception 'audience change: %', v_err; end if;

    v_res := public.save_template(jsonb_build_object('id', 'BT-ZZ21', 'audience', 'consumer'),
                                  v_law || array['zz20probe']);
    set constraints public.invoice_templates_mandatory, public.invoice_template_sections_mandatory deferred;
    reset role;
    perform set_config('request.jwt.claims', '', true);
    if v_res ->> 'id' is distinct from 'BT-ZZ21' then raise exception 'save_template returned %', v_res; end if;
    select count(*) into v_n from public.invoice_templates t
     where t.id = 'BT-ZZ21' and t.audience = 'consumer'
       and exists (select 1 from public.invoice_template_sections ts
                    where ts.template_id = t.id and ts.section_id = 'zz20probe');
    if v_n <> 1 then raise exception 'the audience change with the section included did not save'; end if;
    /* In the order given, one position each. */
    select count(*) into v_n from public.invoice_template_sections ts
     where ts.template_id = 'BT-ZZ21' and ts.sort_order <> array_position(v_law || array['zz20probe'], ts.section_id);
    if v_n <> 0 then raise exception 'save_template did not write the sections in the order given'; end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the save_template check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- the advert pick: window, market, priority, never on dunning (dry run) ---- */
  begin
    select m.code into v_m1 from public.markets m order by m.sort_order, m.code limit 1;
    select m.code into v_m2 from public.markets m where m.code <> v_m1 order by m.sort_order, m.code limit 1;
    select bs.id into v_slot from public.banner_slots bs order by bs.sort_order, bs.id limit 1;
    select c.code into v_cur from public.currencies c order by c.code limit 1;
    if v_m1 is null or v_m2 is null or v_slot is null or v_cur is null then
      raise notice '*** 20261128200000 SELF-CHECK SKIPPED: no two markets, banner slot and currency, so the advert pick dry run did not run. ***';
      raise exception using errcode = 'ZZ999', message = 'skipping the advert check';
    end if;

    /* Whatever the operator has placed is paused for the dry run. */
    update public.bill_adverts a set enabled = false where a.enabled;

    insert into public.operator_banners (id, slot, title, subtitle, cta, status, currency, image_url, alt, sort_order)
    values ('bn-zz20-a', v_slot, 'ZZ20 banner A', null, 'See it', 'live', v_cur, 'https://example.invalid/a.png', 'A', 999),
           ('bn-zz20-b', v_slot, 'ZZ20 banner B', null, 'See it', 'live', v_cur, 'https://example.invalid/b.png', 'B', 999);

    insert into public.bill_adverts (banner_id, market, audience, starts_on, ends_on, priority)
    values ('bn-zz20-a', v_m1, 'consumer', v_d - 5, v_d + 5, 10) returning id into v_p1;
    insert into public.bill_adverts (banner_id, market, audience, starts_on, ends_on, priority)
    values ('bn-zz20-b', null, 'consumer', v_d - 5, v_d + 5, 20) returning id into v_p2;
    insert into public.bill_adverts (banner_id, market, audience, starts_on, ends_on, priority)
    values ('bn-zz20-a', v_m1, 'consumer', v_d + 10, v_d + 20, 90) returning id into v_p3;

    select p.advert_id into v_pick from public.pick_bill_advert(v_m1, 'consumer', v_d, 'bill', false) p;
    if v_pick is distinct from v_p2 then raise exception 'priority: expected %, picked %', v_p2, v_pick; end if;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m1, 'consumer', v_d + 12, 'bill', false) p;
    if v_pick is distinct from v_p3 then raise exception 'date window: expected %, picked %', v_p3, v_pick; end if;
    v_pick := null;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m1, 'consumer', v_d + 30, 'bill', false) p;
    if v_pick is not null then raise exception 'a bill after every window carried %', v_pick; end if;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m2, 'consumer', v_d, 'invoice', false) p;
    if v_pick is distinct from v_p2 then raise exception 'every-market placement: expected %, picked %', v_p2, v_pick; end if;

    /* Paused: the next one down, in its own market only. */
    update public.bill_adverts a set enabled = false where a.id = v_p2;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m1, 'consumer', v_d, 'bill', false) p;
    if v_pick is distinct from v_p1 then raise exception 'market: expected %, picked %', v_p1, v_pick; end if;
    v_pick := null;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m2, 'consumer', v_d, 'bill', false) p;
    if v_pick is not null then raise exception 'a bill in % carried a % placement', v_m2, v_m1; end if;
    if not exists (select 1 from public.operator_audit_log a
                    where a.object = 'bill_adverts:' || v_p2 and a.action = 'Bill advert paused') then
      raise exception 'pausing a placement is not in the audit log';
    end if;

    /* Never on a dunning or final notice, an overdue bill, or a seller's statement. */
    foreach v_s in array array['dunning', 'final_notice', 'Final notice', 'credit_note'] loop
      v_pick := null;
      select p.advert_id into v_pick from public.pick_bill_advert(v_m1, 'consumer', v_d, v_s, false) p;
      if v_pick is not null then raise exception 'a % carried an advert', v_s; end if;
    end loop;
    v_pick := null;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m1, 'consumer', v_d, 'bill', true) p;
    if v_pick is not null then raise exception 'an overdue bill carried an advert'; end if;
    v_pick := null;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m1, 'partner', v_d, 'bill', false) p;
    if v_pick is not null then raise exception 'a seller statement carried an advert'; end if;

    /* A banner that stops running drops out by itself. */
    update public.operator_banners b set status = 'paused' where b.id = 'bn-zz20-a';
    v_pick := null;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m1, 'consumer', v_d, 'bill', false) p;
    if v_pick is not null then raise exception 'a paused banner was still printed (%)', v_pick; end if;

    /* Enterprise is its own audience; a seller placement is refused. */
    insert into public.bill_adverts (banner_id, market, audience, starts_on, priority)
    values ('bn-zz20-b', null, 'enterprise', v_d, 5) returning id into v_pe;
    select p.advert_id into v_pick from public.pick_bill_advert(v_m2, 'enterprise', v_d, 'invoice', false) p;
    if v_pick is distinct from v_pe then raise exception 'enterprise: expected %, picked %', v_pe, v_pick; end if;
    v_err := 'a seller placement was accepted';
    begin
      insert into public.bill_adverts (banner_id, audience) values ('bn-zz20-b', 'partner');
    exception when check_violation then
      v_err := null;
    end;
    if v_err is not null then raise exception '%', v_err; end if;

    /* Paused, never deleted. */
    v_err := 'a placement was deleted';
    begin
      delete from public.bill_adverts a where a.id = v_p1;
    exception when others then
      if sqlerrm like '%paused, not deleted%' then v_err := null; else v_err := sqlerrm; end if;
    end;
    if v_err is not null then raise exception '%', v_err; end if;

    /* A shopper reads placements and cannot write one. */
    if v_cons is null then
      raise notice '*** 20261128200000 SELF-CHECK SKIPPED: no shopper profile, so the bill adverts row level security was not checked. ***';
    else
    perform set_config('request.jwt.claims', json_build_object('sub', v_cons, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select count(*) into v_n from public.bill_adverts;
    if v_n = 0 then reset role; raise exception 'a shopper cannot read the bill adverts'; end if;
    update public.bill_adverts a set priority = 1 where a.id = v_p1;
    get diagnostics v_n = row_count;
    if v_n <> 0 then reset role; raise exception 'a shopper changed a bill advert'; end if;
    v_err := 'a shopper placed a bill advert';
    begin
      insert into public.bill_adverts (banner_id, audience) values ('bn-zz20-b', 'consumer');
    exception when insufficient_privilege then
      v_err := null;
    end;
    reset role;
    perform set_config('request.jwt.claims', '', true);
    if v_err is not null then raise exception '%', v_err; end if;
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the advert check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
end $$;

/* So the API sees save_template and pick_bill_advert straight away, rather
   than the app falling back to the request-by-request path while the
   deferred checks already exist. */
notify pgrst, 'reload schema';

commit;
