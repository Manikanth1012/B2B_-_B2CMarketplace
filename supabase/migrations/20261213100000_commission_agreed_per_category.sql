/*
 * Commission agreed per category, at onboarding and after.
 *
 * Spec 23 (docs/superpowers/specs/2026-12-05-commission-agreed-per-category-design.md).
 * 20261213100000: applies after every migration through 20261205300000 (spec 24).
 *
 * `partners.plan_id` gave each seller one plan whatever they sold, nothing
 * ever set it after the seed, and the Agreements gate's "Commission schedule
 * acknowledged" recorded nothing. Now:
 *
 *   1. `commission_plans` gains `supersedes`, `retired_at` and `retired_by`,
 *      a 0-100 rate check and a strictly ascending tier check, rates to two
 *      decimals. The operator writes plans through `save_commission_plan` and
 *      `retire_commission_plan` only; the direct-write policy is dropped. A
 *      change to the base rate, the ladder or the model of a plan in use is
 *      saved as a new version (`-v2`) and offered to the sellers on the old
 *      one; any other change (name, fees, cycle, hold) is made in place.
 *
 *   2. `partner_category_plans`: one row per proposal, per seller and
 *      category, `proposed` -> `accepted` -> `superseded`, or `withdrawn`. At
 *      most one accepted and one proposed row per seller and category.
 *      `seeded` marks the rows this migration carried over. The operator
 *      reads all rows, a seller their own; writes are functions only:
 *      `propose_category_plan`, `withdraw_category_plan`,
 *      `accept_category_plan` (the seller, or the operator with a note),
 *      `waive_category_plans` + `confirm_commission_waiver` (dual control:
 *      a second operator) and `revoke_commission_waiver`. Every change is
 *      written to `operator_audit_log`, and so is any change to
 *      `partners.plan_id` (a trigger).
 *
 *   3. `category_plan_for(partner, category, on)`: the accepted plan for that
 *      category on that date, else `partners.plan_id`.
 *
 *   4. The Agreements gate (gate key 'agree'; a trigger on `onboarding_gates`,
 *      because the gate is cleared by an update from the desk rather than by
 *      a function) refuses to clear while a requested category has no
 *      accepted plan, unless a confirmed waiver is recorded, and always while
 *      a category named in the application matches no category. Clearing it
 *      makes the accepted plans effective that day. A live seller's new
 *      category cannot be approved until a plan for it is accepted.
 *
 *   5. `run_settlements_core` (latest copy, from 20261112600000) prices each
 *      unsettled line in the period through `apply_category_plan_rates`
 *      before it adds them up. A line is repriced when the row that governs
 *      it on its date is an agreement made since this migration (not
 *      seeded), at that plan's tier for the seller's trailing twelve-month
 *      gross across all categories, to two decimals. Seeded rows and the
 *      `plan_id` fallback keep the rate the line was recorded at.
 *      `settle_to_date` (latest copy, from 20261112700000) also reprices the
 *      open period every night, and accepting an agreement reprices it at once.
 *
 *   6. Seed: an accepted, seeded row for every approved category of every
 *      seller with a plan, on that plan, effective from the approval date. So
 *      nothing is repriced and every seller settles exactly as before.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ======================================= 0. the settlement run before === */

/* A dry run of today's settlement as it stands, rolled back, kept for the
   self-check: after the copy below it must settle exactly the same. The
   values survive the rollback because they are held in variables. */
do $$
<<snap>>
declare
  v_res jsonb;
  v_stm jsonb;
begin
  create temp table if not exists commission_settle_before (res jsonb, stm jsonb) on commit drop;
  truncate commission_settle_before;
  if to_regprocedure('public.run_settlements_core(date,text,text,text)') is null
     or to_regprocedure('public.is_scheduler()') is null then
    return;
  end if;
  if not public.is_scheduler() then
    return;
  end if;
  begin
    v_res := public.run_settlements_core(current_date, 'Commission self-check', 'manual', null);
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', s.id, 'gross', s.gross, 'commission', s.commission, 'rate', s.commission_rate,
             'fees', s.fees, 'net', s.net, 'payout', s.payout_net) order by s.id), '[]'::jsonb)
      into v_stm
      from public.settlement_statements s
     where s.run_id = v_res ->> 'run_id';
    raise exception using errcode = 'ZZ999', message = 'rolling the settlement dry run back';
  exception
    when sqlstate 'ZZ999' then
      null;
    when others then
      v_res := jsonb_build_object('fault', sqlerrm);
      v_stm := null;
  end;
  insert into commission_settle_before (res, stm) values (v_res, v_stm);
end $$;

/* ================================================== 1. the plans === */

create or replace function public.commission_tiers_valid(p jsonb)
returns boolean language plpgsql immutable as $$
<<tv>>
declare
  v_e    jsonb;
  v_prev numeric := null;
  v_from numeric;
  v_rate numeric;
begin
  if p is null or jsonb_typeof(p) <> 'array' then
    return false;
  end if;
  for v_e in select a.x from jsonb_array_elements(p) as a(x) loop
    if jsonb_typeof(v_e) <> 'object'
       or coalesce(jsonb_typeof(v_e -> 'from'), '') <> 'number'
       or coalesce(jsonb_typeof(v_e -> 'rate'), '') <> 'number' then
      return false;
    end if;
    v_from := (v_e ->> 'from')::numeric;
    v_rate := (v_e ->> 'rate')::numeric;
    /* Two decimals, as `settlement_lines.commission_rate` holds them. */
    if v_from < 0 or v_rate < 0 or v_rate > 100 or v_rate <> round(v_rate, 2) then
      return false;
    end if;
    if v_prev is not null and v_from <= v_prev then
      return false;
    end if;
    v_prev := v_from;
  end loop;
  return true;
end $$;

revoke all on function public.commission_tiers_valid(jsonb) from public, anon, authenticated;

alter table public.commission_plans
  add column if not exists supersedes text references public.commission_plans(id) on delete restrict;
alter table public.commission_plans add column if not exists retired_at timestamptz;
alter table public.commission_plans add column if not exists retired_by text;

alter table public.commission_plans drop constraint if exists commission_plans_rate_ck;
alter table public.commission_plans add constraint commission_plans_rate_ck
  check (base_rate >= 0 and base_rate <= 100 and base_rate = round(base_rate, 2)) not valid;
alter table public.commission_plans drop constraint if exists commission_plans_tiers_ck;
alter table public.commission_plans add constraint commission_plans_tiers_ck
  check (public.commission_tiers_valid(tiers)) not valid;

/* Validated where the live plans allow it. A plan that breaks either rule is
   named rather than failing the migration: it is still on somebody's
   agreement, and the screen will refuse to save it until it is fixed. */
do $$
<<val>>
begin
  begin
    alter table public.commission_plans validate constraint commission_plans_rate_ck;
  exception when check_violation then
    raise notice 'COMMISSION: a plan has a base rate outside 0-100; the check holds for new writes only.';
  end;
  begin
    alter table public.commission_plans validate constraint commission_plans_tiers_ck;
  exception when check_violation then
    raise notice 'COMMISSION: a plan has tiers that do not ascend; the check holds for new writes only.';
  end;
end $$;

create index if not exists commission_plans_supersedes_idx on public.commission_plans (supersedes);

/* Writes go through the functions below, which audit them. */
drop policy if exists "operator_write_commission_plans" on public.commission_plans;
revoke insert, update, delete, truncate on public.commission_plans from anon, authenticated;

/* ============================== 2. the agreed plan per category === */

create table if not exists public.partner_category_plans (
  id                 text primary key,
  partner_id         text not null references public.partners(id) on delete cascade,
  category_id        text not null references public.categories(id) on delete cascade,
  plan_id            text not null references public.commission_plans(id) on delete restrict,
  state              text not null check (state in ('proposed', 'accepted', 'superseded', 'withdrawn')),
  proposed_by        text,
  proposed_at        timestamptz not null default now(),
  accepted_by        text,
  accepted_at        timestamptz,
  accepted_on_behalf boolean not null default false,
  accept_note        text,
  /* Null until it takes effect: at onboarding, the day the Agreements gate
     clears. After that, a date the operator chose (today or later), moved to
     the day of acceptance if the seller accepts after it. */
  effective_from     date,
  /* The first day this plan no longer applies, set when it is superseded. */
  ended_at           date,
  note               text,
  withdrawn_by       text,
  withdrawn_at       timestamptz,
  withdraw_note      text,
  /* True for the rows this migration carried over from `partners.plan_id`.
     Their lines keep the rate they were recorded at; a line governed by any
     other accepted row is priced on that row's plan. */
  seeded             boolean not null default false,
  constraint partner_category_plans_accepted_ck
    check (state not in ('accepted', 'superseded') or accepted_at is not null),
  constraint partner_category_plans_withdrawn_ck
    check (state <> 'withdrawn' or withdrawn_at is not null),
  constraint partner_category_plans_behalf_ck
    check (not accepted_on_behalf or coalesce(btrim(accept_note), '') <> '')
);

/* For a re-run over a table made before the column. */
alter table public.partner_category_plans add column if not exists seeded boolean not null default false;
update public.partner_category_plans q set seeded = true where q.id like '%-SEED' and not q.seeded;

create unique index if not exists partner_category_plans_one_accepted
  on public.partner_category_plans (partner_id, category_id) where state = 'accepted';
create unique index if not exists partner_category_plans_one_proposed
  on public.partner_category_plans (partner_id, category_id) where state = 'proposed';
create index if not exists partner_category_plans_lookup
  on public.partner_category_plans (partner_id, category_id, state);
create index if not exists partner_category_plans_plan
  on public.partner_category_plans (plan_id);

alter table public.partner_category_plans enable row level security;
drop policy if exists "operator_read_partner_category_plans" on public.partner_category_plans;
drop policy if exists "seller_read_partner_category_plans" on public.partner_category_plans;
create policy "operator_read_partner_category_plans" on public.partner_category_plans
  for select to authenticated using (public.current_persona() = 'operator');
create policy "seller_read_partner_category_plans" on public.partner_category_plans
  for select to authenticated using (partner_id = public.current_partner_id());

revoke all on public.partner_category_plans from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.partner_category_plans from authenticated;
grant select on public.partner_category_plans to authenticated;

/* The Agreements gate's commission rule, waived for one seller with a reason.
   Dual control, as the gate itself: one operator asks, a different one
   confirms, and only a confirmed waiver lets the gate clear. */
create table if not exists public.commission_agreement_waivers (
  partner_id    text primary key references public.partners(id) on delete cascade,
  reason        text not null check (btrim(reason) <> ''),
  waived_by     text not null,
  waived_uid    uuid,
  waived_at     timestamptz not null default now(),
  confirmed_by  text,
  confirmed_uid uuid,
  confirmed_at  timestamptz,
  constraint commission_waiver_two_people
    check (confirmed_at is null or (confirmed_uid is not null and confirmed_uid is distinct from waived_uid))
);
alter table public.commission_agreement_waivers add column if not exists waived_uid uuid;
alter table public.commission_agreement_waivers add column if not exists confirmed_by text;
alter table public.commission_agreement_waivers add column if not exists confirmed_uid uuid;
alter table public.commission_agreement_waivers add column if not exists confirmed_at timestamptz;

/* What each answer to "Categories you want to list in" means. The options are
   words on a form; a category is a row. An answer that maps to nothing keeps
   the Agreements gate shut until the desk corrects the application. */
create table if not exists public.commission_request_aliases (
  answer      text primary key,
  category_id text not null references public.categories(id) on delete cascade
);

insert into public.commission_request_aliases (answer, category_id)
select v.answer, v.category_id
  from (values ('iot', 'iot'), ('security', 'security'), ('devices', 'device'),
               ('digital content', 'content')) as v(answer, category_id)
 where exists (select 1 from public.categories c where c.id = v.category_id)
   and not exists (select 1 from public.commission_request_aliases a where a.answer = v.answer);

alter table public.commission_request_aliases enable row level security;
drop policy if exists "auth_read_commission_request_aliases" on public.commission_request_aliases;
create policy "auth_read_commission_request_aliases" on public.commission_request_aliases
  for select to authenticated using (true);
revoke all on public.commission_request_aliases from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.commission_request_aliases from authenticated;
grant select on public.commission_request_aliases to authenticated;

alter table public.commission_agreement_waivers enable row level security;
drop policy if exists "operator_read_commission_waivers" on public.commission_agreement_waivers;
drop policy if exists "seller_read_commission_waivers" on public.commission_agreement_waivers;
create policy "operator_read_commission_waivers" on public.commission_agreement_waivers
  for select to authenticated using (public.current_persona() = 'operator');
create policy "seller_read_commission_waivers" on public.commission_agreement_waivers
  for select to authenticated using (partner_id = public.current_partner_id());

revoke all on public.commission_agreement_waivers from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.commission_agreement_waivers from authenticated;
grant select on public.commission_agreement_waivers to authenticated;

/* ========================================================= 3. helpers === */

/* Every change, in the operator's audit log, under Partners. */
create or replace function public.commission_audit(
  p_action text, p_object text, p_before text, p_after text, p_severity text default 'info'
) returns void language sql security definer set search_path = public as $$
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-COM-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     coalesce((select 'Seller ' || pr.partner_id from public.profiles pr
                where pr.id = auth.uid() and pr.persona = 'partner'), 'Marketplace operations'),
     p_action, p_object, 'Partners', p_severity, p_before, p_after, 'success');
$$;

revoke all on function public.commission_audit(text, text, text, text, text) from public, anon, authenticated;

/* The plan that applies to a seller's category on a date: the accepted (or
   since superseded) row covering that date, else the seller's own plan. */
create or replace function public.commission_plan_on(p_partner text, p_category text, p_on date)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select q.plan_id from public.partner_category_plans q
      where q.partner_id = p_partner and q.category_id = p_category
        and q.state in ('accepted', 'superseded')
        and q.effective_from is not null and q.effective_from <= p_on
        and (q.ended_at is null or p_on < q.ended_at)
      order by q.effective_from desc, q.accepted_at desc nulls last
      limit 1),
    (select pt.plan_id from public.partners pt where pt.id = p_partner))
$$;

revoke all on function public.commission_plan_on(text, text, date) from public, anon, authenticated;

create or replace function public.category_plan_for(p_partner text, p_category text, p_on date default current_date)
returns text language plpgsql stable security definer set search_path = public as $$
<<cpf>>
begin
  if auth.uid() is not null and public.current_persona() is distinct from 'operator'
     and public.current_partner_id() is distinct from p_partner then
    raise exception 'Only the marketplace or the seller reads which plan a seller settles on.' using errcode = '42501';
  end if;
  return public.commission_plan_on(p_partner, p_category, coalesce(p_on, current_date));
end $$;

revoke all on function public.category_plan_for(text, text, date) from public, anon;
grant execute on function public.category_plan_for(text, text, date) to authenticated;

/* The rate a plan gives at a volume: the highest step at or below it, as the
   screens read the ladder (partnerCommerce.rateAt), else the base rate. To
   two decimals, as a line holds it. */
create or replace function public.commission_rate_on(p_plan text, p_volume numeric)
returns numeric language sql stable set search_path = public as $$
  select round(coalesce(
    (select (t.x ->> 'rate')::numeric
       from public.commission_plans cp
       cross join lateral jsonb_array_elements(
         case when jsonb_typeof(cp.tiers) = 'array' then cp.tiers else '[]'::jsonb end) as t(x)
      where cp.id = p_plan
        and jsonb_typeof(t.x -> 'from') = 'number' and jsonb_typeof(t.x -> 'rate') = 'number'
        and (t.x ->> 'from')::numeric <= coalesce(p_volume, 0)
      order by (t.x ->> 'from')::numeric desc
      limit 1),
    (select cp.base_rate from public.commission_plans cp where cp.id = p_plan)), 2)
$$;

revoke all on function public.commission_rate_on(text, numeric) from public, anon, authenticated;

/* The category an answer to "Categories you want to list in" names: through
   the alias table, else a category whose name or id is the answer. Null when
   it names none. */
create or replace function public.commission_answer_category(p_answer text)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select a.category_id from public.commission_request_aliases a where a.answer = lower(btrim(p_answer))),
    (select c.id from public.categories c
      where lower(c.name) = lower(btrim(p_answer)) or lower(c.id) = lower(btrim(p_answer))
      order by c.id limit 1))
$$;

revoke all on function public.commission_answer_category(text) from public, anon, authenticated;

/* Answers in a seller's application that name no category. Never dropped:
   the Agreements gate stays shut until the desk corrects them. */
create or replace function public.commission_unmatched_requests(p_partner text)
returns table (answer text) language plpgsql stable security definer set search_path = public as $$
<<um>>
begin
  if auth.uid() is not null and public.current_persona() is distinct from 'operator'
     and public.current_partner_id() is distinct from p_partner then
    raise exception 'Only the marketplace or the seller reads a seller''s application.' using errcode = '42501';
  end if;
  return query
    select distinct btrim(v.x)
      from public.applications a
      cross join lateral unnest(string_to_array(coalesce(public.answer_of(a.id, 'apply-categories'), ''), ',')) as v(x)
     where a.partner_id = p_partner and btrim(v.x) <> ''
       and public.commission_answer_category(v.x) is null;
end $$;

revoke all on function public.commission_unmatched_requests(text) from public, anon;
grant execute on function public.commission_unmatched_requests(text) to authenticated;

/* The categories a seller asked for: their category rows (approved or not)
   and the categories named in the application they came from. */
create or replace function public.commission_categories_requested(p_partner text)
returns table (category_id text) language plpgsql stable security definer set search_path = public as $$
<<cr>>
begin
  if auth.uid() is not null and public.current_persona() is distinct from 'operator'
     and public.current_partner_id() is distinct from p_partner then
    raise exception 'Only the marketplace or the seller reads which categories a seller asked for.' using errcode = '42501';
  end if;
  return query
    select pc.category_id from public.partner_categories pc where pc.partner_id = p_partner
    union
    select public.commission_answer_category(v.x)
      from public.applications a
      cross join lateral unnest(string_to_array(coalesce(public.answer_of(a.id, 'apply-categories'), ''), ',')) as v(x)
     where a.partner_id = p_partner and btrim(v.x) <> ''
       and public.commission_answer_category(v.x) is not null;
end $$;

revoke all on function public.commission_categories_requested(text) from public, anon;
grant execute on function public.commission_categories_requested(text) to authenticated;

/* The Agreements gate, by its stable key: every gate row is
   `og-<partner>-<key>`, from the gate ladder (id 'agree') or from a spec 21
   requirement step (key 'agree'). Never by its display name. */
create or replace function public.commission_is_agreements_gate(p_gate_id text, p_partner text)
returns boolean language sql immutable as $$
  select p_gate_id = 'og-' || p_partner || '-agree'
$$;

revoke all on function public.commission_is_agreements_gate(text, text) from public, anon, authenticated;

/* Past the Agreements: the gate has cleared, or the seller has none, or the
   seller trades, or an agreement of theirs has already taken effect (so a
   gate reopened later does not send their acceptances back to "waiting"). */
create or replace function public.commission_partner_agreed(p_partner text)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (
           select 1 from public.onboarding_gates g
            where g.partner_id = p_partner
              and public.commission_is_agreements_gate(g.id, g.partner_id)
              and g.status <> 'cleared')
      or exists (select 1 from public.partners pt where pt.id = p_partner and pt.status in ('live', 'suspended'))
      or exists (select 1 from public.partner_category_plans q
                  where q.partner_id = p_partner and q.state in ('accepted', 'superseded')
                    and q.effective_from is not null)
$$;

revoke all on function public.commission_partner_agreed(text) from public, anon, authenticated;

/* Whether a plan is in use, by the rule that decides versioning: a seller has
   it as their own plan, an agreement names it, or a statement settled on it. */
create or replace function public.commission_plan_used(p_plan text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.partners pt where pt.plan_id = p_plan)
      or exists (select 1 from public.partner_category_plans q where q.plan_id = p_plan)
      or exists (select 1 from public.settlement_statements s where s.plan_id = p_plan)
$$;

revoke all on function public.commission_plan_used(text) from public, anon, authenticated;

/* The same, for the operator's plan drawer. */
create or replace function public.commission_plan_in_use(p_plan text)
returns boolean language plpgsql stable security definer set search_path = public as $$
<<iu>>
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace manages commission plans.' using errcode = '42501';
  end if;
  return public.commission_plan_used(p_plan);
end $$;

revoke all on function public.commission_plan_in_use(text) from public, anon;
grant execute on function public.commission_plan_in_use(text) to authenticated;

/* Offered: not retired, and the latest version of itself. */
create or replace function public.commission_plan_offerable(p_plan text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.commission_plans cp
     where cp.id = p_plan and cp.retired_at is null
       and not exists (select 1 from public.commission_plans n where n.supersedes = cp.id))
$$;

revoke all on function public.commission_plan_offerable(text) from public, anon, authenticated;

/* A proposal, replacing any still waiting for the same seller and category. */
create or replace function public.commission_insert_proposal(
  p_partner text, p_category text, p_plan text, p_effective date, p_note text
) returns text language plpgsql security definer set search_path = public as $$
<<ip>>
declare
  v_id  text;
  v_old record;
begin
  for v_old in
    select q.id, q.plan_id from public.partner_category_plans q
     where q.partner_id = p_partner and q.category_id = p_category and q.state = 'proposed'
  loop
    update public.partner_category_plans q
       set state = 'withdrawn', withdrawn_by = public.requirement_actor(), withdrawn_at = now(),
           withdraw_note = 'Replaced by a new proposal.'
     where q.id = v_old.id;
    perform public.commission_audit('Commission proposal withdrawn',
      p_partner || '/' || p_category, v_old.plan_id || ' proposed', 'withdrawn: replaced by a new proposal');
  end loop;

  v_id := 'PCP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into public.partner_category_plans
    (id, partner_id, category_id, plan_id, state, proposed_by, proposed_at, effective_from, note)
  values
    (v_id, p_partner, p_category, p_plan, 'proposed', public.requirement_actor(), now(), p_effective,
     nullif(btrim(coalesce(p_note, '')), ''));
  perform public.commission_audit('Commission plan proposed', p_partner || '/' || p_category,
    (select q.plan_id from public.partner_category_plans q
      where q.partner_id = p_partner and q.category_id = p_category and q.state = 'accepted'),
    p_plan || coalesce(' from ' || p_effective::text, ' from the day Agreements clears')
      || coalesce(': ' || nullif(btrim(coalesce(p_note, '')), ''), ''));
  return v_id;
end $$;

revoke all on function public.commission_insert_proposal(text, text, text, date, text) from public, anon, authenticated;

/* ====================================================== 4. the writes === */

/* Add a plan, or change one. Rates are rounded to two decimals. A plan
   nobody is on, has been offered or has settled on is changed in place, and
   so is any change that does not move what a seller pays (name, fees, cycle,
   hold). A change to the base rate, the ladder or the model of a plan in use
   is saved as a new version (`<id>-v<n>`, `supersedes` the old one) and
   offered to every seller who accepted the old one and has nothing else
   waiting; they stay on the old version until they accept. */
create or replace function public.save_commission_plan(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sp>>
declare
  v_old       public.commission_plans%rowtype;
  v_id        text;
  v_name      text;
  v_cat       text;
  v_model     text;
  v_rate      numeric;
  v_tiers     jsonb;
  v_fees      text;
  v_cycle     text;
  v_hold      text;
  v_fpct      numeric := 0;
  v_fflat     numeric := 0;
  v_root      text;
  v_n         integer;
  v_used      boolean;
  v_moves     boolean;
  v_proposed  integer := 0;
  v_row       record;
  v_summary   text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace manages commission plans.' using errcode = '42501';
  end if;
  if p is null or jsonb_typeof(p) <> 'object' then
    raise exception 'A plan is sent as an object of its fields.';
  end if;

  v_name  := btrim(coalesce(p ->> 'name', ''));
  v_cat   := nullif(btrim(coalesce(p ->> 'category_id', '')), '');
  v_model := btrim(coalesce(p ->> 'model', ''));
  v_fees  := btrim(coalesce(p ->> 'fees', ''));
  v_cycle := btrim(coalesce(p ->> 'cycle', ''));
  v_hold  := btrim(coalesce(p ->> 'hold', ''));
  v_tiers := coalesce(p -> 'tiers', '[]'::jsonb);

  if v_name = '' then raise exception 'A plan needs a name.'; end if;
  if v_model = '' then raise exception 'Say how the split works (the model), for example "Commission on sale".'; end if;
  if coalesce(jsonb_typeof(p -> 'base_rate'), '') <> 'number' then
    raise exception 'The base rate is a number from 0 to 100.';
  end if;
  /* Two decimals, as a settlement line holds a rate: commission is then
     computed on exactly the rate that is stored. */
  v_rate := round((p ->> 'base_rate')::numeric, 2);
  if v_rate < 0 or v_rate > 100 then
    raise exception 'The base rate is a number from 0 to 100, not %.', v_rate;
  end if;
  if jsonb_typeof(v_tiers) = 'array' and jsonb_array_length(v_tiers) = 0 then
    v_tiers := jsonb_build_array(jsonb_build_object('from', 0, 'rate', v_rate));
  end if;
  if jsonb_typeof(v_tiers) = 'array' then
    select coalesce(jsonb_agg(case when jsonb_typeof(e.x -> 'rate') = 'number'
                                   then jsonb_set(e.x, '{rate}', to_jsonb(round((e.x ->> 'rate')::numeric, 2)))
                                   else e.x end order by e.n), '[]'::jsonb)
      into v_tiers
      from jsonb_array_elements(v_tiers) with ordinality as e(x, n);
  end if;
  if not public.commission_tiers_valid(v_tiers) then
    raise exception 'The tiers are a ladder: each step has a volume it starts from and a rate from 0 to 100, and each starts above the one before.';
  end if;
  if (v_tiers -> 0 ->> 'from')::numeric <> 0 then
    raise exception 'The ladder starts from the first sale (a volume of 0).';
  end if;
  if (v_tiers -> 0 ->> 'rate')::numeric <> v_rate then
    raise exception 'The first step of the ladder is the base rate (% here, % on the ladder).',
      v_rate, (v_tiers -> 0 ->> 'rate')::numeric;
  end if;
  if v_fees = '' then raise exception 'Say what fees apply, or "None".'; end if;
  if v_cycle = '' then raise exception 'Say the settlement cycle, for example "Monthly, net 30".'; end if;
  if v_hold = '' then raise exception 'Say the hold, or "None".'; end if;
  if jsonb_typeof(p -> 'payment_fee_pct') = 'number' then
    v_fpct := (p ->> 'payment_fee_pct')::numeric;
  end if;
  if jsonb_typeof(p -> 'payment_fee_flat') = 'number' then
    v_fflat := (p ->> 'payment_fee_flat')::numeric;
  end if;
  if v_fpct < 0 or v_fpct > 20 then raise exception 'The payment fee is from 0 to 20 per cent.'; end if;
  if v_fflat < 0 or v_fflat > 100 then raise exception 'The flat payment fee is from 0 to 100.'; end if;
  if v_cat is not null and not exists (select 1 from public.categories c where c.id = v_cat) then
    raise exception 'There is no category %.', v_cat;
  end if;

  v_summary := format('%s · %s · %s · %s%% · %s · %s · %s · %s', v_name, coalesce(v_cat, 'every category'),
                      v_model, v_rate, v_tiers::text, v_fees, v_cycle, v_hold);
  v_id := nullif(btrim(coalesce(p ->> 'id', '')), '');

  if v_id is null then
    v_id := 'CP-' || upper(coalesce(v_cat, 'all')) || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
    insert into public.commission_plans
      (id, name, category_id, model, base_rate, tiers, fees, cycle, hold, sort_order, payment_fee_pct, payment_fee_flat)
    values
      (v_id, v_name, v_cat, v_model, v_rate, v_tiers, v_fees, v_cycle, v_hold,
       (select coalesce(max(x.sort_order), 0) + 1 from public.commission_plans x), v_fpct, v_fflat);
    perform public.commission_audit('Commission plan added', v_id, null, v_summary);
    return jsonb_build_object('id', v_id, 'versioned', false, 'proposed', 0);
  end if;

  select * into v_old from public.commission_plans x where x.id = v_id for update;
  if not found then
    raise exception 'There is no plan %.', v_id;
  end if;
  if v_old.retired_at is not null then
    raise exception '% is retired. A retired plan is not changed or offered again.', v_old.id;
  end if;
  if exists (select 1 from public.commission_plans x where x.supersedes = v_old.id) then
    raise exception '% has a newer version. Change the latest version.', v_old.id;
  end if;

  if v_old.name = v_name and v_old.category_id is not distinct from v_cat and v_old.model = v_model
     and v_old.base_rate = v_rate and v_old.tiers = v_tiers and v_old.fees = v_fees
     and v_old.cycle = v_cycle and v_old.hold = v_hold
     and v_old.payment_fee_pct = v_fpct and v_old.payment_fee_flat = v_fflat then
    return jsonb_build_object('id', v_old.id, 'versioned', false, 'proposed', 0, 'unchanged', true);
  end if;

  v_used  := public.commission_plan_used(v_old.id);
  v_moves := v_old.model <> v_model or v_old.base_rate <> v_rate or v_old.tiers <> v_tiers;

  if v_used and v_old.category_id is distinct from v_cat then
    raise exception '% is in use, so its category stays %. Add a new plan for the other category.',
      v_old.id, coalesce(v_old.category_id, 'every category');
  end if;

  if not v_used or not v_moves then
    update public.commission_plans x
       set name = v_name, category_id = v_cat, model = v_model, base_rate = v_rate, tiers = v_tiers,
           fees = v_fees, cycle = v_cycle, hold = v_hold, payment_fee_pct = v_fpct, payment_fee_flat = v_fflat
     where x.id = v_old.id;
    perform public.commission_audit('Commission plan changed', v_old.id,
      format('%s · %s · %s · %s%% · %s · %s · %s · %s', v_old.name, coalesce(v_old.category_id, 'every category'),
             v_old.model, v_old.base_rate, v_old.tiers::text, v_old.fees, v_old.cycle, v_old.hold),
      v_summary);
    return jsonb_build_object('id', v_old.id, 'versioned', false, 'proposed', 0);
  end if;

  v_root := regexp_replace(v_old.id, '-v[0-9]+$', '');
  select coalesce(max(case when x.id = v_root then 1
                           else substring(x.id from length(v_root) + 3)::integer end), 1) + 1
    into v_n
    from public.commission_plans x
   where x.id = v_root
      or (left(x.id, length(v_root) + 2) = v_root || '-v'
          and substring(x.id from length(v_root) + 3) ~ '^[0-9]+$');
  v_id := v_root || '-v' || v_n;

  insert into public.commission_plans
    (id, name, category_id, model, base_rate, tiers, fees, cycle, hold, sort_order,
     payment_fee_pct, payment_fee_flat, supersedes)
  values
    (v_id, v_name, v_cat, v_model, v_rate, v_tiers, v_fees, v_cycle, v_hold, v_old.sort_order,
     v_fpct, v_fflat, v_old.id);
  perform public.commission_audit('Commission plan versioned', v_id, v_old.id || ' (in use)', v_summary);

  for v_row in
    select q.partner_id, q.category_id from public.partner_category_plans q
     where q.plan_id = v_old.id and q.state = 'accepted'
       and (v_cat is null or v_cat = q.category_id)
       and not exists (select 1 from public.partner_category_plans w
                        where w.partner_id = q.partner_id and w.category_id = q.category_id
                          and w.state = 'proposed')
     order by q.partner_id, q.category_id
  loop
    perform public.commission_insert_proposal(
      v_row.partner_id, v_row.category_id, v_id,
      case when public.commission_partner_agreed(v_row.partner_id) then current_date end,
      'New version of ' || v_old.id || '.');
    v_proposed := v_proposed + 1;
  end loop;

  return jsonb_build_object('id', v_id, 'versioned', true, 'from', v_old.id, 'proposed', v_proposed);
end $$;

revoke all on function public.save_commission_plan(jsonb) from public, anon;
grant execute on function public.save_commission_plan(jsonb) to authenticated;

/* Retired: never offered again, and anything still waiting on it is
   withdrawn. Sellers who accepted it keep it. */
create or replace function public.retire_commission_plan(p_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rp>>
declare
  v_plan public.commission_plans%rowtype;
  v_row  record;
  v_n    integer := 0;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace retires commission plans.' using errcode = '42501';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception 'Say why the plan is retired.';
  end if;
  select * into v_plan from public.commission_plans x where x.id = p_id for update;
  if not found then
    raise exception 'There is no plan %.', coalesce(p_id, '(no id)');
  end if;
  if v_plan.retired_at is not null then
    raise exception '% is already retired.', v_plan.id;
  end if;

  update public.commission_plans x
     set retired_at = now(), retired_by = public.requirement_actor()
   where x.id = v_plan.id;
  perform public.commission_audit('Commission plan retired', v_plan.id, 'offered', 'retired: ' || btrim(p_note), 'warning');

  for v_row in
    select q.id, q.partner_id, q.category_id from public.partner_category_plans q
     where q.plan_id = v_plan.id and q.state = 'proposed'
  loop
    update public.partner_category_plans q
       set state = 'withdrawn', withdrawn_by = public.requirement_actor(), withdrawn_at = now(),
           withdraw_note = 'The plan was retired: ' || btrim(p_note)
     where q.id = v_row.id;
    perform public.commission_audit('Commission proposal withdrawn', v_row.partner_id || '/' || v_row.category_id,
      v_plan.id || ' proposed', 'withdrawn: the plan was retired');
    v_n := v_n + 1;
  end loop;

  return jsonb_build_object('id', v_plan.id, 'retired', true, 'withdrawn', v_n);
end $$;

revoke all on function public.retire_commission_plan(text, text) from public, anon;
grant execute on function public.retire_commission_plan(text, text) to authenticated;

/* The operator proposes a plan for one of a seller's categories. Before the
   Agreements gate clears it takes effect the day it does; after, from the
   date given (today or later). */
create or replace function public.propose_category_plan(
  p_partner text, p_category text, p_plan text, p_effective date default null, p_note text default null
) returns text language plpgsql security definer set search_path = public as $$
<<pr>>
declare
  v_status text;
  v_plan   public.commission_plans%rowtype;
  v_eff    date;
  v_newer  text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace proposes a commission plan.' using errcode = '42501';
  end if;
  select pt.status into v_status from public.partners pt where pt.id = p_partner;
  if v_status is null then
    raise exception 'There is no seller %.', coalesce(p_partner, '(no id)');
  end if;
  if v_status = 'rejected' then
    raise exception '% was rejected. Nothing is agreed with a rejected seller.', p_partner;
  end if;
  if not exists (select 1 from public.categories c where c.id = p_category) then
    raise exception 'There is no category %.', coalesce(p_category, '(no id)');
  end if;
  select * into v_plan from public.commission_plans x where x.id = p_plan;
  if not found then
    raise exception 'There is no plan %.', coalesce(p_plan, '(no id)');
  end if;
  if v_plan.retired_at is not null then
    raise exception '% is retired and cannot be offered.', v_plan.id;
  end if;
  select x.id into v_newer from public.commission_plans x where x.supersedes = v_plan.id limit 1;
  if v_newer is not null then
    raise exception '% has a newer version, %. Offer the latest one.', v_plan.id, v_newer;
  end if;
  if v_plan.category_id is not null and v_plan.category_id <> p_category then
    raise exception '% is a plan for %, not for %.', v_plan.id, v_plan.category_id, p_category;
  end if;

  if public.commission_partner_agreed(p_partner) then
    v_eff := coalesce(p_effective, current_date);
    if v_eff < current_date then
      raise exception 'A new plan takes effect today or later, not on %.', v_eff;
    end if;
  else
    v_eff := null;
  end if;

  if exists (select 1 from public.partner_category_plans q
              where q.partner_id = p_partner and q.category_id = p_category
                and q.state = 'accepted' and q.plan_id = v_plan.id) then
    raise exception '% is already agreed for this category.', v_plan.id;
  end if;

  return public.commission_insert_proposal(p_partner, p_category, v_plan.id, v_eff, p_note);
end $$;

revoke all on function public.propose_category_plan(text, text, text, date, text) from public, anon;
grant execute on function public.propose_category_plan(text, text, text, date, text) to authenticated;

create or replace function public.withdraw_category_plan(p_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<wd>>
declare
  v_row public.partner_category_plans%rowtype;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace withdraws a proposal.' using errcode = '42501';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception 'Say why the proposal is withdrawn. The seller sees it.';
  end if;
  select * into v_row from public.partner_category_plans q where q.id = p_id for update;
  if not found then
    raise exception 'There is no proposal %.', coalesce(p_id, '(no id)');
  end if;
  if v_row.state <> 'proposed' then
    raise exception 'Only a proposal still waiting can be withdrawn; this one is %.', v_row.state;
  end if;
  update public.partner_category_plans q
     set state = 'withdrawn', withdrawn_by = public.requirement_actor(), withdrawn_at = now(),
         withdraw_note = btrim(p_note)
   where q.id = v_row.id;
  perform public.commission_audit('Commission proposal withdrawn', v_row.partner_id || '/' || v_row.category_id,
    v_row.plan_id || ' proposed', 'withdrawn: ' || btrim(p_note));
  return jsonb_build_object('id', v_row.id, 'state', 'withdrawn');
end $$;

revoke all on function public.withdraw_category_plan(text, text) from public, anon;
grant execute on function public.withdraw_category_plan(text, text) to authenticated;

/* The seller accepts their own proposal; the operator may accept on their
   behalf, with a note saying how it was agreed (offline, on paper). The plan
   it replaces carries on until the day this one takes effect. */
create or replace function public.accept_category_plan(p_id text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ac>>
declare
  v_persona text := public.current_persona();
  v_row     public.partner_category_plans%rowtype;
  v_behalf  boolean;
  v_eff     date;
  v_prev    text;
begin
  if v_persona is distinct from 'operator' and v_persona is distinct from 'partner' then
    raise exception 'Only the seller, or the marketplace on their behalf, accepts a commission plan.' using errcode = '42501';
  end if;
  v_behalf := v_persona = 'operator';
  if v_behalf and coalesce(btrim(p_note), '') = '' then
    raise exception 'Accepting on the seller''s behalf needs a note saying how they agreed.' using errcode = '42501';
  end if;
  select * into v_row from public.partner_category_plans q where q.id = p_id for update;
  if not found then
    raise exception 'There is no proposal %.', coalesce(p_id, '(no id)');
  end if;
  if not v_behalf and v_row.partner_id is distinct from public.current_partner_id() then
    raise exception 'A seller accepts only their own commission plans.' using errcode = '42501';
  end if;
  if v_row.state <> 'proposed' then
    raise exception 'This proposal is %, so there is nothing to accept.', v_row.state;
  end if;
  if not public.commission_plan_offerable(v_row.plan_id) then
    raise exception '% is no longer offered. Ask the marketplace for a new proposal.', v_row.plan_id;
  end if;

  if public.commission_partner_agreed(v_row.partner_id) then
    v_eff := greatest(coalesce(v_row.effective_from, current_date), current_date);
  else
    v_eff := null;
  end if;

  select q.plan_id into v_prev from public.partner_category_plans q
   where q.partner_id = v_row.partner_id and q.category_id = v_row.category_id and q.state = 'accepted';
  update public.partner_category_plans q
     set state = 'superseded',
         ended_at = case when q.effective_from is null then null else coalesce(v_eff, current_date) end
   where q.partner_id = v_row.partner_id and q.category_id = v_row.category_id and q.state = 'accepted';

  update public.partner_category_plans q
     set state = 'accepted', accepted_by = public.requirement_actor(), accepted_at = now(),
         accepted_on_behalf = v_behalf, accept_note = nullif(btrim(coalesce(p_note, '')), ''),
         effective_from = v_eff
   where q.id = v_row.id;

  /* The fallback for any category without a row of its own. */
  update public.partners pt set plan_id = v_row.plan_id
   where pt.id = v_row.partner_id and pt.plan_id is null;

  perform public.commission_audit(
    case when v_behalf then 'Commission plan accepted on the seller''s behalf' else 'Commission plan accepted' end,
    v_row.partner_id || '/' || v_row.category_id, v_prev,
    v_row.plan_id || coalesce(' from ' || v_eff::text, ' from the day Agreements clears')
      || coalesce(': ' || nullif(btrim(coalesce(p_note, '')), ''), ''));

  /* In force today: the open period's unsettled lines are priced on it now,
     so what the seller is shown as accruing is what the run will charge. */
  if v_eff is not null and v_eff <= current_date then
    perform public.apply_category_plan_rates(v_row.partner_id, v_eff, current_date);
  end if;

  return jsonb_build_object('id', v_row.id, 'state', 'accepted', 'effective_from', v_eff);
end $$;

revoke all on function public.accept_category_plan(text, text) from public, anon;
grant execute on function public.accept_category_plan(text, text) to authenticated;

/* The gate rule, waived for one seller with a reason. Dual control, as the
   Agreements gate itself: this asks for the waiver, and it counts only once
   a different operator confirms it (`confirm_commission_waiver`). Asking
   again replaces the reason and needs confirming again. */
create or replace function public.waive_category_plans(p_partner text, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<wv>>
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace waives the commission agreement.' using errcode = '42501';
  end if;
  if coalesce(btrim(p_reason), '') = '' then
    raise exception 'A waiver needs a reason.';
  end if;
  if not exists (select 1 from public.partners pt where pt.id = p_partner) then
    raise exception 'There is no seller %.', coalesce(p_partner, '(no id)');
  end if;
  insert into public.commission_agreement_waivers
    (partner_id, reason, waived_by, waived_uid, waived_at, confirmed_by, confirmed_uid, confirmed_at)
  values (p_partner, btrim(p_reason), public.requirement_actor(), auth.uid(), now(), null, null, null)
  on conflict (partner_id) do update
    set reason = excluded.reason, waived_by = excluded.waived_by, waived_uid = excluded.waived_uid,
        waived_at = excluded.waived_at, confirmed_by = null, confirmed_uid = null, confirmed_at = null;
  perform public.commission_audit('Commission agreement waiver asked for', p_partner, null,
    btrim(p_reason) || ' (waiting for a second operator to confirm)', 'warning');
  return jsonb_build_object('partner_id', p_partner, 'waived', true, 'confirmed', false);
end $$;

revoke all on function public.waive_category_plans(text, text) from public, anon;
grant execute on function public.waive_category_plans(text, text) to authenticated;

/* The second operator's confirmation. Not the one who asked. */
create or replace function public.confirm_commission_waiver(p_partner text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cw>>
declare
  v_w public.commission_agreement_waivers%rowtype;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace confirms a commission waiver.' using errcode = '42501';
  end if;
  select * into v_w from public.commission_agreement_waivers w where w.partner_id = p_partner for update;
  if not found then
    raise exception 'No commission waiver is asked for %.', coalesce(p_partner, '(no id)');
  end if;
  if v_w.confirmed_at is not null then
    raise exception 'The commission waiver for % is already confirmed.', p_partner;
  end if;
  if auth.uid() is null or auth.uid() is not distinct from v_w.waived_uid then
    raise exception 'A waiver is confirmed by a second operator, not the one who asked for it.' using errcode = '42501';
  end if;
  update public.commission_agreement_waivers w
     set confirmed_by = public.requirement_actor(), confirmed_uid = auth.uid(), confirmed_at = now()
   where w.partner_id = p_partner;
  perform public.commission_audit('Commission agreement waiver confirmed', p_partner,
    'asked for by ' || v_w.waived_by, v_w.reason, 'warning');
  return jsonb_build_object('partner_id', p_partner, 'confirmed', true);
end $$;

revoke all on function public.confirm_commission_waiver(text) from public, anon;
grant execute on function public.confirm_commission_waiver(text) to authenticated;

/* Withdrawn: the gate rule applies again. */
create or replace function public.revoke_commission_waiver(p_partner text, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rw>>
declare
  v_w public.commission_agreement_waivers%rowtype;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace revokes a commission waiver.' using errcode = '42501';
  end if;
  if coalesce(btrim(p_reason), '') = '' then
    raise exception 'Say why the waiver is revoked.';
  end if;
  select * into v_w from public.commission_agreement_waivers w where w.partner_id = p_partner for update;
  if not found then
    raise exception 'There is no commission waiver for %.', coalesce(p_partner, '(no id)');
  end if;
  delete from public.commission_agreement_waivers w where w.partner_id = p_partner;
  perform public.commission_audit('Commission agreement waiver revoked', p_partner,
    v_w.reason || case when v_w.confirmed_at is null then ' (unconfirmed)' else ' (confirmed by ' || v_w.confirmed_by || ')' end,
    'revoked: ' || btrim(p_reason), 'warning');
  return jsonb_build_object('partner_id', p_partner, 'revoked', true);
end $$;

revoke all on function public.revoke_commission_waiver(text, text) from public, anon;
grant execute on function public.revoke_commission_waiver(text, text) to authenticated;

/* ============================================= 5. the two gates === */

/* The Agreements gate clears only when every category the seller asked for
   has an accepted plan, or the rule is waived (confirmed by a second
   operator). An answer in the application that names no category keeps it
   shut whatever: the desk corrects the application rather than the category
   quietly dropping out. Clearing it makes the accepted plans effective that
   day. */
create or replace function public.guard_agreements_gate()
returns trigger language plpgsql security definer set search_path = public as $$
<<gg>>
declare
  v_missing   text;
  v_unmatched text;
  v_first     text;
begin
  if new.status is distinct from 'cleared' or old.status = 'cleared' then
    return new;
  end if;
  if not public.commission_is_agreements_gate(new.id, new.partner_id) then
    return new;
  end if;

  select string_agg('"' || u.answer || '"', ', ' order by u.answer) into v_unmatched
    from public.commission_unmatched_requests(new.partner_id) u;
  if v_unmatched is not null then
    raise exception 'Agreements cannot clear: the application asks for %, which is no category on this marketplace. Correct the application''s categories first.', v_unmatched
      using errcode = '23514';
  end if;

  if not exists (select 1 from public.commission_agreement_waivers w
                  where w.partner_id = new.partner_id and w.confirmed_at is not null) then
    select string_agg(coalesce(c.name, r.category_id), ', ' order by c.sort_order, r.category_id)
      into v_missing
      from public.commission_categories_requested(new.partner_id) r
      left join public.categories c on c.id = r.category_id
     where not exists (select 1 from public.partner_category_plans q
                        where q.partner_id = new.partner_id and q.category_id = r.category_id
                          and q.state = 'accepted');
    if v_missing is not null then
      raise exception 'Agreements cannot clear: no commission plan is accepted for %. Propose one for each category and have the seller accept it, or record a waiver with a reason and have a second operator confirm it.', v_missing
        using errcode = '23514';
    end if;
  end if;

  update public.partner_category_plans q
     set effective_from = current_date
   where q.partner_id = new.partner_id and q.state = 'accepted' and q.effective_from is null;

  select q.plan_id into v_first
    from public.partner_category_plans q
    left join public.categories c on c.id = q.category_id
   where q.partner_id = new.partner_id and q.state = 'accepted'
   order by c.sort_order nulls last, q.category_id
   limit 1;
  if v_first is not null then
    update public.partners pt set plan_id = v_first where pt.id = new.partner_id and pt.plan_id is null;
  end if;
  return new;
end $$;

revoke all on function public.guard_agreements_gate() from public, anon, authenticated;

drop trigger if exists z_guard_agreements_gate on public.onboarding_gates;
create trigger z_guard_agreements_gate
  before update of status on public.onboarding_gates
  for each row
  when (new.status = 'cleared' and old.status is distinct from 'cleared')
  execute function public.guard_agreements_gate();

/* A category granted to a trading seller opens once a plan for it is
   accepted (by the seller, or confirmed by the operator with a note). */
create or replace function public.guard_category_needs_plan()
returns trigger language plpgsql security definer set search_path = public as $$
<<gc>>
begin
  if new.approved_at is null then
    return new;
  end if;
  if tg_op = 'UPDATE' then
    if old.approved_at is not null then
      return new;
    end if;
  end if;
  if not exists (select 1 from public.partners pt
                  where pt.id = new.partner_id and pt.status in ('live', 'suspended')) then
    return new;
  end if;
  if exists (select 1 from public.partner_category_plans q
              where q.partner_id = new.partner_id and q.category_id = new.category_id and q.state = 'accepted') then
    return new;
  end if;
  raise exception '% cannot open % yet: no commission plan is agreed for it. Propose one and have the seller accept it, or confirm it on their behalf with a note.',
    new.partner_id, new.category_id using errcode = '23514';
end $$;

revoke all on function public.guard_category_needs_plan() from public, anon, authenticated;

drop trigger if exists z_guard_category_needs_plan on public.partner_categories;
create trigger z_guard_category_needs_plan
  before insert or update of approved_at on public.partner_categories
  for each row execute function public.guard_category_needs_plan();

/* `publish_requirement_version`, copied from 20261201100000 (its latest
   definition). Changed only: a seller version with no gate step keyed
   'agree' is refused, since that step is the Agreements gate commission by
   category is agreed at (`og-<partner>-agree`); without it the gate would
   clear unchecked. */
create or replace function public.publish_requirement_version(
  p_version uuid, p_note text, p_apply_to_existing boolean, p_deadline_days integer default 30
) returns jsonb language plpgsql security definer set search_path = public as $$
<<pub>>
declare
  v       public.onboarding_requirement_versions;
  s       public.onboarding_requirement_sets;
  v_prev  public.onboarding_requirement_versions;
  v_cmp   uuid;
  v_actor text := public.requirement_actor();
  v_n     integer;
  v_keys  jsonb;
  v_follow integer := 0;
  v_scope text[];
  v_unplaced jsonb := '[]'::jsonb;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace publishes onboarding requirements.';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception 'Say what changed and why. The note is what the audit log keeps.';
  end if;
  if p_deadline_days is null or p_deadline_days < 1 or p_deadline_days > 365 then
    raise exception 'A deadline is between 1 and 365 days.';
  end if;

  select * into v from public.onboarding_requirement_versions x where x.id = p_version for update;
  if v.id is null then raise exception 'There is no such version.'; end if;
  if v.state <> 'draft' then
    raise exception 'Version % is already %. Only a draft is published.', v.version, v.state;
  end if;
  select * into s from public.onboarding_requirement_sets x where x.id = v.set_id;

  select count(*) into v_n from public.onboarding_requirement_steps st where st.version_id = v.id;
  if v_n = 0 then
    raise exception 'A version needs at least one step.';
  end if;

  /* Spec 23: the seller's Agreements gate is where commission by category is agreed. */
  if s.audience = 'seller' and not exists (select 1 from public.onboarding_requirement_steps st
                                            where st.version_id = v.id and st.key = 'agree' and st.is_gate) then
    raise exception 'A seller version needs an Agreements step (a gate step with the key agree). Commission by category is agreed at that gate; without it the gate would clear with nothing agreed.';
  end if;

  select * into v_prev from public.onboarding_requirement_versions x
   where x.set_id = v.set_id and x.state = 'published' for update;
  /* What the accounts in scope were asked until now: the version this one
     replaces, or for a market's first version, default's. */
  v_cmp := coalesce(v_prev.id, public.resolve_requirement_version(s.audience, 'default'));

  perform set_config('aventa.requirement_publish', 'on', true);
  if v_prev.id is not null then
    update public.onboarding_requirement_versions
       set state = 'retired', retired_at = now(), retired_by = v_actor
     where id = v_prev.id;
  end if;
  /* Takes effect on publish: scheduled publishing (a future effective date)
     is not supported yet, so whatever the draft held is overwritten. */
  update public.onboarding_requirement_versions
     set state = 'published', published_at = now(), published_by = v_actor,
         effective_from = current_date,
         note = btrim(p_note)
   where id = v.id;
  perform set_config('aventa.requirement_publish', '', true);

  select coalesce(jsonb_agg(jsonb_build_object('key', r.key, 'label', r.label)), '[]'::jsonb)
    into v_keys from public.requirement_repaper_keys(v.id, v_cmp) r;

  if p_apply_to_existing and jsonb_array_length(v_keys) > 0 and s.audience in ('seller', 'business') then
    /* The markets the set speaks for: its own, or every market still on default. */
    if s.market = 'default' then
      select array_agg(m.code) into v_scope from public.markets m
       where not exists (select 1 from public.onboarding_requirement_sets ms
                           join public.onboarding_requirement_versions mv on mv.set_id = ms.id
                          where ms.audience = s.audience and ms.market = m.code and mv.state = 'published');
    else
      v_scope := array[s.market];
    end if;

    /* Accounts whose market cannot be told. A default set speaks for them
       too (they are on default, having no market of their own); a market's
       set cannot place them, and the result names them either way. */
    if s.audience = 'seller' then
      select coalesce(jsonb_agg(p0.id order by p0.id), '[]'::jsonb) into v_unplaced
        from public.partners p0
       where p0.status = 'live' and coalesce(p0.market, public.market_code_of(p0.country)) is null;
    else
      select coalesce(jsonb_agg(a0.id order by a0.id), '[]'::jsonb) into v_unplaced
        from public.enterprise_accounts a0
       where a0.status = 'active' and a0.market is null;
    end if;

    /* One audit line for the publish (below), not one per follow-up. */
    perform set_config('aventa.requirement_quiet', 'on', true);
    if s.audience = 'seller' then
      insert into public.onboarding_followups
        (audience, partner_id, market, version_id, document_key, document_label, reason, due_on, state, created_by)
      select 'seller', p.id, p.mkt, v.id, k ->> 'key', k ->> 'label', 'Document needed',
             current_date + p_deadline_days, 'open', v_actor
        from (select p0.id, coalesce(p0.market, public.market_code_of(p0.country)) as mkt
                from public.partners p0 where p0.status = 'live') p
        cross join jsonb_array_elements(v_keys) k
       where (p.mkt = any (v_scope) or (p.mkt is null and s.market = 'default'))
         and not exists (select 1 from public.onboarding_followups f
                          where f.partner_id = p.id and f.document_key = k ->> 'key' and f.state <> 'done');
    else
      insert into public.onboarding_followups
        (audience, account_id, market, version_id, document_key, document_label, reason, due_on, state, created_by)
      select 'business', a.id, a.market, v.id, k ->> 'key', k ->> 'label', 'Document needed',
             current_date + p_deadline_days, 'open', v_actor
        from public.enterprise_accounts a
        cross join jsonb_array_elements(v_keys) k
       where a.status = 'active'
         and (a.market = any (v_scope) or (a.market is null and s.market = 'default'))
         and not exists (select 1 from public.onboarding_followups f
                          where f.account_id = a.id and f.document_key = k ->> 'key' and f.state <> 'done');
    end if;
    get diagnostics v_follow = row_count;
    perform set_config('aventa.requirement_quiet', '', true);
  end if;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-ONB-' || replace(gen_random_uuid()::text, '-', ''), now(), v_actor, 'Marketplace operations',
     'Onboarding requirements published',
     'onboarding_requirements:' || s.audience || ':' || s.market, 'Onboarding', 'info',
     case when v_prev.id is null then 'none published' else 'version ' || v_prev.version end,
     format('version %s: %s (%s required document(s) new or changed; %s follow-up(s) due in %s days; %s account(s) with no market)',
            v.version, btrim(p_note), jsonb_array_length(v_keys), v_follow, p_deadline_days, jsonb_array_length(v_unplaced)),
     'success');

  return jsonb_build_object('version_id', v.id, 'version', v.version, 'audience', s.audience, 'market', s.market,
                            'retired', v_prev.id, 'repaper', v_keys, 'followups', v_follow,
                            'unplaced', v_unplaced, 'unplaced_included', s.market = 'default');
end $$;

/* ================================ 5b. a seller's own plan, audited === */

/* Any change to a seller's own plan, audited. It is the fallback for every
   category without an agreement of its own, so it is not changed quietly. */
create or replace function public.audit_partner_plan_change()
returns trigger language plpgsql security definer set search_path = public as $$
<<pp>>
begin
  perform public.commission_audit('Seller plan changed', new.id, old.plan_id, coalesce(new.plan_id, 'none'),
    case when old.plan_id is null then 'info' else 'warning' end);
  return new;
end $$;

revoke all on function public.audit_partner_plan_change() from public, anon, authenticated;

drop trigger if exists z_audit_partner_plan_change on public.partners;
create trigger z_audit_partner_plan_change
  after update of plan_id on public.partners
  for each row
  when (old.plan_id is distinct from new.plan_id)
  execute function public.audit_partner_plan_change();

/* ======================================== 6. the settlement run === */

/* Prices the unsettled lines of a seller's period on the plan agreed for each
   line's category on its date. A line is repriced when the row that governs
   it on that date is an agreement made since this migration (not seeded),
   whatever its plan, including one equal to the seller's own `plan_id`.
   A line governed by a seeded row, or by no row (the `plan_id` fallback),
   keeps the rate it was recorded at, so the seed changes nothing. Tiers read
   the seller's trailing twelve-month gross across all categories, to `p_to`.
   Rates and commission are to two decimals. Returns how many lines changed. */
create or replace function public.apply_category_plan_rates(p_partner text, p_from date, p_to date)
returns integer language plpgsql security definer set search_path = public as $$
<<ap>>
declare
  v_volume   numeric;
  v_n        integer := 0;
begin
  select coalesce(sum(l.gross), 0) into v_volume
    from public.settlement_lines l
   where l.partner_id = p_partner
     and l.occurred_on > (p_to - interval '12 months')::date and l.occurred_on <= p_to;

  with priced as (
    select l.id, public.commission_rate_on(g.plan_id, v_volume) as rate
      from public.settlement_lines l
      cross join lateral (
        select q.plan_id, q.seeded
          from public.partner_category_plans q
         where q.partner_id = l.partner_id and q.category_id = l.category_id
           and q.state in ('accepted', 'superseded')
           and q.effective_from is not null and q.effective_from <= l.occurred_on
           and (q.ended_at is null or l.occurred_on < q.ended_at)
         order by q.effective_from desc, q.accepted_at desc nulls last
         limit 1) g
     where l.partner_id = p_partner and l.statement_id is null
       and l.occurred_on between p_from and p_to
       and not g.seeded
  )
  update public.settlement_lines l
     set commission_rate = pr.rate,
         commission = round(l.gross * pr.rate / 100, 2),
         net = l.gross - round(l.gross * pr.rate / 100, 2) - l.fees - l.refunds
    from priced pr
   where l.id = pr.id and pr.rate is not null and l.commission_rate is distinct from pr.rate;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

revoke all on function public.apply_category_plan_rates(text, date, date) from public, anon, authenticated;

/* Every seller with an agreement made since this migration: their open
   period's unsettled lines, priced to date. Run nightly by `settle_to_date`. */
create or replace function public.reprice_open_periods(p_as_of date default current_date)
returns integer language plpgsql security definer set search_path = public as $$
<<ro>>
declare
  v_partner text;
  v_from    date;
  v_n       integer := 0;
begin
  for v_partner in
    select distinct q.partner_id from public.partner_category_plans q
     where not q.seeded and q.state in ('accepted', 'superseded') and q.effective_from is not null
     order by q.partner_id
  loop
    select min(l.occurred_on) into v_from
      from public.settlement_lines l
     where l.partner_id = v_partner and l.statement_id is null;
    if v_from is not null and v_from <= p_as_of then
      v_n := v_n + public.apply_category_plan_rates(v_partner, v_from, p_as_of);
    end if;
  end loop;
  return v_n;
end $$;

revoke all on function public.reprice_open_periods(date) from public, anon, authenticated;

/* `run_settlements_core`, copied from 20261112600000 (its latest definition).
   Changed only: before the period's lines are added up, they are priced on
   the plan agreed for their category (`apply_category_plan_rates`). */
CREATE OR REPLACE FUNCTION public.run_settlements_core(p_as_of date DEFAULT CURRENT_DATE, p_actor text DEFAULT 'Settlement scheduler'::text, p_kind text DEFAULT 'scheduled'::text, p_only text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
<<core>>
declare
  run_id     text;
  t          public.partner_settlement_terms;
  pt         public.partners;
  bank       public.partner_bank;
  per        record;
  agg        record;
  d          record;
  carried    numeric;
  held       numeric;
  payable    numeric;
  wht        numeric;
  wht_detail jsonb;
  res        record;
  after_wht  numeric;
  stmt_id    text;
  v_rate     numeric;
  v_as_of    date;
  v_paid     numeric;
  considered integer := 0;
  settled    integer := 0;
  skips      jsonb := '[]'::jsonb;
  note       text;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the marketplace runs settlement.';
  end if;
  if p_kind not in ('scheduled','manual','catch-up') then
    raise exception 'A run is scheduled, manual or catch-up, not %.', p_kind;
  end if;
  if p_as_of > current_date then
    raise exception
      'A run cannot be dated %. Settlement follows the calendar: a period that has not closed has trade still to come, and a refund next week would change what was paid.',
      p_as_of;
  end if;

  run_id := 'RUN-' || to_char(p_as_of, 'YYYYMMDD')
            || case when p_kind = 'scheduled' then '' else '-' || upper(left(p_kind, 1)) end
            || case when p_only is not null then '-' || right(p_only, 4) else '' end;

  insert into public.settlement_run (id, ran_on, kind, ran_by, status, considered, settled)
  values (run_id, p_as_of, p_kind, p_actor, 'complete', 0, 0)
  on conflict (id) do update set ran_by = excluded.ran_by, started_at = now();

  for t in
    select * from public.partner_settlement_terms
     where p_only is null or partner_id = p_only
     order by partner_id
  loop
    considered := considered + 1;
    select * into pt from public.partners where id = t.partner_id;

    if pt.status <> 'live' then
      skips := skips || jsonb_build_object(
        'partner_id', t.partner_id, 'partner', pt.name, 'reason',
        format('%s is %s, not live. Nothing is settled to a seller who is not trading; the period stays open until they are.',
               pt.name, pt.status));
      continue;
    end if;

    select * into per from public.settlement_period(
      t.frequency, t.align, t.starts_on, t.closes_on_day, p_as_of);

    if per.closed_on is null then
      skips := skips || jsonb_build_object(
        'partner_id', t.partner_id, 'partner', pt.name, 'reason',
        format('No %s period has closed yet. The contract starts %s and the first close is %s.',
               t.frequency, t.starts_on, coalesce(public.next_settlement_close(t.partner_id, p_as_of)::text, 'not yet determined')));
      continue;
    end if;

    select id into stmt_id from public.settlement_statements
     where partner_id = t.partner_id and period_start = per.period_start
       and period_end = per.period_end;
    if stmt_id is not null then
      skips := skips || jsonb_build_object(
        'partner_id', t.partner_id, 'partner', pt.name, 'reason',
        format('%s to %s was already settled as %s.', per.period_start, per.period_end, stmt_id),
        'statement_id', stmt_id, 'already', true);
      continue;
    end if;

    /* Spec 23: each line is priced on the plan agreed for its category on
       its date, where that is not the seller's own plan. */
    perform public.apply_category_plan_rates(t.partner_id, per.period_start, per.period_end);

    select
      coalesce(sum(gross), 0) gross, coalesce(sum(commission), 0) commission,
      coalesce(sum(fees), 0) fees, coalesce(sum(refunds), 0) refunds,
      coalesce(sum(net), 0) net, count(*) lines,
      case when coalesce(sum(gross), 0) > 0
           then round(sum(commission_rate * gross) / sum(gross), 2) else 0 end rate,
      coalesce(sum(net) filter (
        where t.hold_days > 0 and occurred_on > per.closed_on - t.hold_days), 0) held
      into agg
      from public.settlement_lines
     where partner_id = t.partner_id
       and occurred_on between per.period_start and per.period_end
       and statement_id is null;

    select coalesce(carried_out, 0) into carried
      from public.settlement_statements
     where partner_id = t.partner_id and period_end < per.period_start
     order by period_end desc limit 1;
    carried := coalesce(carried, 0);

    if agg.lines = 0 and carried = 0 then
      skips := skips || jsonb_build_object(
        'partner_id', t.partner_id, 'partner', pt.name, 'reason',
        format('Nothing to settle for %s to %s — no unsettled sales in the period and nothing carried forward.',
               per.period_start, per.period_end));
      continue;
    end if;

    /* Tax deducted at source, on the day the period closed rather than today —
       a rate that changed since is not the rate this period was earned under.
       Residence against the paying entity's market decides which rate applies;
       the treaty certificate only ever reduces a non-resident one. */
    select * into bank from public.partner_bank where partner_id = t.partner_id;
    wht := 0;
    wht_detail := '[]'::jsonb;
    for d in
      select * from public.withholding_on(
        pt.market, 'partner-payout',
        coalesce(bank.tax_residence, pt.market), coalesce(bank.treaty_on_file, false),
        agg.gross, agg.commission, agg.gross - agg.commission - agg.fees - agg.refunds,
        per.closed_on)
    loop
      if d.amount > 0 then
        wht := wht + d.amount;
        wht_detail := wht_detail || jsonb_build_object(
          'rule_id', d.rule_id, 'statute', d.statute, 'label', d.label,
          'basis', d.basis, 'rate', d.rate, 'amount', d.amount);
      end if;
    end loop;

    /* The deduction comes out of the stack before anything is held or carried.
       Holding back money that has already gone to the revenue authority would
       carry a figure the marketplace does not have. */
    after_wht := round(agg.net - wht, 2);
    held      := round(agg.held, 2);
    payable   := round(after_wht - held + carried, 2);

    /* The rolling reserve, retained against refunds and chargebacks that land
       after the returns window the holdback covers. A percentage of gross,
       because a refund is against the sale price rather than the seller's
       margin — and bounded by what this period has, because holding more than
       is payable would carry a figure the marketplace is not holding.

       Matured tranches come back in the same movement. Before the minimum is
       tested, so the test is against what is actually going to be paid. */
    select * into res from public.reserve_on(t.partner_id, agg.gross, payable, per.closed_on);
    payable := round(payable + res.released - res.withheld, 2);

    if payable > 0 and payable < t.minimum_payout then
      note := format('Carried forward: %s is below the %s %s minimum payout agreed in %s.',
                     payable, t.minimum_payout, t.payout_currency, coalesce(t.contract_ref, 'the contract'));
      held := round(held + payable, 2);
      payable := 0;
    else
      note := null;
    end if;

    stmt_id := format('ss-%s-%s', right(t.partner_id, 4), to_char(per.period_start, 'YYYYMM'));

    /* The payout leg. Omitted from this insert since the day the columns were
       made NOT NULL, which made every real run fail on the first partner it
       had anything to settle for — and went unseen because the only path the
       suite ever reached was "already settled, skipped".

       The fix in force when the period CLOSED, not today's. A statement is
       reprinted years later and has to show what was actually paid. */
    if t.payout_currency = 'USD' then
      v_rate := 1; v_as_of := per.closed_on;
    else
      select f.rate, f.as_of into v_rate, v_as_of
        from public.fx_rates f
       where f.base = 'USD' and f.quote = t.payout_currency and f.as_of <= per.closed_on
       order by f.as_of desc limit 1;
      if v_rate is null then
        skips := skips || jsonb_build_object(
          'partner_id', t.partner_id, 'partner', pt.name, 'reason',
          format('No USD to %s rate on file on or before %s. Settling would invent a conversion.',
                 t.payout_currency, per.closed_on));
        continue;
      end if;
    end if;

    /* What actually reaches the bank: what the period earned, less what is
       retained against later refunds, plus whatever matured and came back. */
    v_paid := round(after_wht - res.withheld + res.released, 2);

    insert into public.settlement_statements
      (id, partner_id, partner_name, plan_id, period, period_start, period_end,
       frequency, closed_on, due_on,
       gross, commission, commission_rate, fees, refunds,
       withholding, withholding_rate, withholding_detail, net,
       held_back, carried_in, carried_out, reserve_withheld, reserve_released,
       order_count, currency, payout_currency, fx_rate, fx_as_of, payout_net,
       status, run_id, sort_order, note)
    values
      (stmt_id, t.partner_id, pt.name, pt.plan_id,
       case t.frequency
         when 'quarterly'   then 'Q' || to_char(per.period_start, 'Q') || ' ' || to_char(per.period_start, 'YYYY')
         when 'half-yearly' then 'H' || (case when extract(month from per.period_start) <= 6 then '1' else '2' end)
                                 || ' ' || to_char(per.period_start, 'YYYY')
         when 'yearly'      then to_char(per.period_start, 'YYYY')
         else to_char(per.period_start, 'Mon YYYY') end,
       per.period_start, per.period_end, t.frequency, per.closed_on,
       (per.closed_on + (t.pay_within_days || ' days')::interval)::date,
       agg.gross, agg.commission, agg.rate, agg.fees, agg.refunds,
       wht,
       case when agg.gross > 0 then round(wht / agg.gross * 100, 3) else 0 end,
       wht_detail,
       after_wht, held, carried, held, res.withheld, res.released,
       agg.lines, 'USD', t.payout_currency, v_rate, v_as_of, round(v_paid * v_rate, 2),
       'pending', run_id, 0, note);

    /* One tranche per statement, with the date it comes back on it. A seller
       asks when, not how much, and a single balance cannot answer that. */
    if res.withheld > 0 then
      insert into public.partner_reserve_tranche
        (id, partner_id, statement_id, amount, currency, basis, rate, held_on, matures_on)
      select format('RSV-%s-%s', right(t.partner_id, 4), to_char(per.period_start, 'YYYYMM')),
             t.partner_id, stmt_id, res.withheld, 'USD', agg.gross, res.rate,
             per.closed_on, (per.closed_on + (s.reserve_days || ' days')::interval)::date
        from public.partner_security s where s.partner_id = t.partner_id
      on conflict (partner_id, statement_id) do nothing;
    end if;

    if res.released > 0 then
      update public.partner_reserve_tranche
         set released_on = per.closed_on, released_by = stmt_id
       where partner_id = t.partner_id and released_on is null
         and matures_on <= per.closed_on;
    end if;

    update public.settlement_lines
       set statement_id = stmt_id
     where partner_id = t.partner_id
       and occurred_on between per.period_start and per.period_end
       and statement_id is null;

    /* The certificate the seller files with. Accrued against the statutory
       quarter, which is the cadence both authorities issue on whatever cycle
       the partner settles on. A deduction the payee cannot prove is a
       deduction they cannot claim, and the marketplace loses that dispute. */
    for d in select * from jsonb_array_elements(wht_detail) as e(value) loop
      insert into public.withholding_certificate
        (id, partner_id, market, rule_id, form, period_start, period_end,
         amount, currency, status, note)
      values (
        format('WHT-%s-%s-%s', right(t.partner_id, 4),
               to_char(date_trunc('quarter', per.closed_on), 'YYYY"Q"Q'),
               right(d.value ->> 'rule_id', 4)),
        t.partner_id, pt.market, d.value ->> 'rule_id',
        case when pt.market = 'IN' and (d.value ->> 'rule_id') = 'WHT-IN-194O' then 'Form 16A'
             when pt.market = 'IN' then 'GSTR-8 statement'
             when pt.market = 'KE' then 'KRA WHT certificate'
             else 'Statement' end,
        date_trunc('quarter', per.closed_on)::date,
        (date_trunc('quarter', per.closed_on) + interval '3 months' - interval '1 day')::date,
        (d.value ->> 'amount')::numeric, 'USD',
        case when (date_trunc('quarter', per.closed_on) + interval '3 months')::date > current_date
             then 'accruing' else 'filed' end,
        format('Accrued by %s.', run_id))
      on conflict (partner_id, rule_id, period_start, period_end)
      do update set amount = public.withholding_certificate.amount + excluded.amount;
    end loop;

    settled := settled + 1;
  end loop;

  if settled = 0 then
    delete from public.settlement_run where id = run_id;
  else
    update public.settlement_run
       set considered = core.considered, settled = core.settled, skipped = skips,
           finished_at = now(),
           note = format('%s of %s partners settled on %s.', core.settled, core.considered, p_as_of)
     where id = run_id;
  end if;

  return jsonb_build_object(
    'run_id', case when settled > 0 then run_id end,
    'ran_on', p_as_of, 'considered', considered,
    'settled', settled, 'skipped', skips);
end $function$
;

/* `settle_to_date`, the nightly settlement job, copied from 20261112700000
   (its latest definition). Changed only: after the runs, the open period of
   every seller with an agreement is repriced to date (`reprice_open_periods`),
   and the count is returned as `repriced`; the body is labelled `std`. No new
   nightly job. */
create or replace function public.settle_to_date(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<std>>
declare
  first  date;
  me     date;
  r      jsonb;
  closed jsonb;
  caught jsonb := '[]'::jsonb;
  repriced integer;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the marketplace runs settlement.';
  end if;

  closed := public.close_open_statements(p_as_of);

  /* Every month-end since the oldest unsettled sale, oldest first. A month that
     was never run is settled late rather than never. */
  select min(occurred_on) into first
    from public.settlement_lines where statement_id is null and partner_id is not null;
  if first is not null then
    me := (date_trunc('month', first) + interval '1 month' - interval '1 day')::date;
    while me < p_as_of loop
      r := public.run_settlements(me, 'Nightly schedule', 'catch-up', null);
      if coalesce((r ->> 'settled')::int, 0) > 0 then
        caught := caught || jsonb_build_object('as_of', me, 'run_id', r ->> 'run_id',
                                               'settled', (r ->> 'settled')::int);
      end if;
      me := (date_trunc('month', me) + interval '2 month' - interval '1 day')::date;
    end loop;
  end if;

  r := public.run_settlements(p_as_of, 'Nightly schedule', 'scheduled', null);
  repriced := public.reprice_open_periods(p_as_of);
  return jsonb_build_object('closed', closed, 'caught_up', caught, 'today', r, 'repriced', repriced);
end $$;

revoke all on function public.settle_to_date(date) from public, anon, authenticated;

/* ============================================================ 7. seed === */

/* Every approved category of every seller with a plan, on that plan,
   effective from the approval date, marked seeded: nothing is repriced. */
insert into public.partner_category_plans
  (id, partner_id, category_id, plan_id, state, proposed_by, proposed_at,
   accepted_by, accepted_at, effective_from, note, seeded)
select 'PCP-' || pc.partner_id || '-' || pc.category_id || '-SEED',
       pc.partner_id, pc.category_id, pt.plan_id, 'accepted',
       'Agreed before commission by category', pc.approved_at,
       coalesce(pc.approved_by, 'Agreed before commission by category'), pc.approved_at,
       pc.approved_at::date,
       'Carried over from the seller''s plan when commission became per category (20261213100000).',
       true
  from public.partner_categories pc
  join public.partners pt on pt.id = pc.partner_id
 where pc.approved_at is not null and pt.plan_id is not null
   and not exists (select 1 from public.partner_category_plans q
                    where q.partner_id = pc.partner_id and q.category_id = pc.category_id
                      and q.state = 'accepted')
on conflict (id) do nothing;

/* ===================================================== 8. self-check === */

do $$
<<chk>>
declare
  v_n       integer;
  v_before  record;
  v_res     jsonb;
  v_stm     jsonb;
  v_op      uuid;
  v_cons    uuid;
  v_other   uuid;
  v_s       record;
  v_g       record;
  v_l       record;
  v_plan    text;
  v_plan2   text;
  v_prev    text;
  v_prop    text;
  v_fit     text;
  v_cat     text;
  v_rate    numeric;
  v_ry      numeric;
  v_rt      numeric;
  v_vol     numeric;
  v_op2     uuid;
  v_agreed  boolean;
  v_app     text;
  v_draft   uuid;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.partner_category_plans') is null or to_regclass('public.commission_agreement_waivers') is null then
    raise exception 'the commission-by-category tables are missing';
  end if;
  if not (select c.relrowsecurity from pg_class c where c.oid = 'public.partner_category_plans'::regclass) then
    raise exception 'partner_category_plans is not under row level security';
  end if;
  if has_function_privilege('anon', 'public.save_commission_plan(jsonb)', 'execute')
     or has_function_privilege('anon', 'public.retire_commission_plan(text,text)', 'execute')
     or has_function_privilege('anon', 'public.propose_category_plan(text,text,text,date,text)', 'execute')
     or has_function_privilege('anon', 'public.withdraw_category_plan(text,text)', 'execute')
     or has_function_privilege('anon', 'public.accept_category_plan(text,text)', 'execute')
     or has_function_privilege('anon', 'public.waive_category_plans(text,text)', 'execute')
     or has_function_privilege('anon', 'public.confirm_commission_waiver(text)', 'execute')
     or has_function_privilege('anon', 'public.revoke_commission_waiver(text,text)', 'execute')
     or has_function_privilege('anon', 'public.commission_plan_in_use(text)', 'execute')
     or has_function_privilege('anon', 'public.commission_unmatched_requests(text)', 'execute')
     or has_function_privilege('anon', 'public.category_plan_for(text,text,date)', 'execute') then
    raise exception 'an anonymous caller can reach the commission functions';
  end if;
  if not has_function_privilege('authenticated', 'public.save_commission_plan(jsonb)', 'execute')
     or not has_function_privilege('authenticated', 'public.retire_commission_plan(text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.propose_category_plan(text,text,text,date,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.withdraw_category_plan(text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.accept_category_plan(text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.waive_category_plans(text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.category_plan_for(text,text,date)', 'execute')
     or not has_function_privilege('authenticated', 'public.confirm_commission_waiver(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.revoke_commission_waiver(text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.commission_plan_in_use(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.commission_unmatched_requests(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.commission_categories_requested(text)', 'execute') then
    raise exception 'the screens cannot call the commission functions';
  end if;
  if has_function_privilege('authenticated', 'public.apply_category_plan_rates(text,date,date)', 'execute')
     or has_function_privilege('authenticated', 'public.reprice_open_periods(date)', 'execute')
     or has_function_privilege('authenticated', 'public.commission_plan_on(text,text,date)', 'execute')
     or has_function_privilege('authenticated', 'public.commission_plan_used(text)', 'execute')
     or has_function_privilege('authenticated', 'public.commission_answer_category(text)', 'execute')
     or has_function_privilege('authenticated', 'public.commission_insert_proposal(text,text,text,date,text)', 'execute')
     or has_function_privilege('authenticated', 'public.commission_audit(text,text,text,text,text)', 'execute') then
    raise exception 'an internal commission function is callable through the API';
  end if;
  if has_table_privilege('authenticated', 'public.partner_category_plans', 'insert')
     or has_table_privilege('authenticated', 'public.partner_category_plans', 'update')
     or has_table_privilege('authenticated', 'public.partner_category_plans', 'delete')
     or has_table_privilege('authenticated', 'public.commission_plans', 'insert')
     or has_table_privilege('authenticated', 'public.commission_plans', 'update')
     or has_table_privilege('authenticated', 'public.commission_plans', 'delete')
     or has_table_privilege('anon', 'public.partner_category_plans', 'select') then
    raise exception 'commission plans or agreements can be written through the API';
  end if;
  if not has_table_privilege('authenticated', 'public.partner_category_plans', 'select') then
    raise exception 'the screens cannot read the agreements';
  end if;

  /* ---- the seed: every approved category of a seller with a plan ---- */
  select count(*) into v_n
    from public.partner_categories pc
    join public.partners pt on pt.id = pc.partner_id
   where pc.approved_at is not null and pt.plan_id is not null
     and not exists (select 1 from public.partner_category_plans q
                      where q.partner_id = pc.partner_id and q.category_id = pc.category_id
                        and q.state = 'accepted');
  if v_n > 0 then
    raise exception '% approved categories have no accepted plan after the seed', v_n;
  end if;

  if exists (select 1 from public.partner_category_plans q where q.id like '%-SEED' and not q.seeded) then
    raise exception 'a carried-over row is not marked seeded';
  end if;

  /* ---- the Agreements gate can be found: every published seller version
     has a gate step with the key 'agree' (the gate row is og-<partner>-agree).
     A version without one would let Agreements clear unchecked. ---- */
  select string_agg(s.market || ' v' || v.version, ', ') into v_cat
    from public.onboarding_requirement_versions v
    join public.onboarding_requirement_sets s on s.id = v.set_id
   where s.audience = 'seller' and v.state = 'published'
     and not exists (select 1 from public.onboarding_requirement_steps st
                      where st.version_id = v.id and st.key = 'agree' and st.is_gate);
  if v_cat is not null then
    raise exception 'published seller requirements without an Agreements step (key agree): %. Commission by category could not stop that gate clearing.', v_cat;
  end if;
  if not exists (select 1 from public.onboarding_gate_ladder gl where gl.id = 'agree') then
    raise exception 'the gate ladder has no Agreements gate (id agree)';
  end if;

  /* ---- every option of "Categories you want to list in" names a category ---- */
  select string_agg(btrim(o.x), ', ') into v_cat
    from public.application_fields f
    cross join lateral unnest(string_to_array(coalesce(f.options, ''), ',')) as o(x)
   where f.id = 'apply-categories' and btrim(o.x) <> ''
     and public.commission_answer_category(o.x) is null;
  if v_cat is not null then
    raise notice 'COMMISSION SELF-CHECK: the application offers % as a category, which matches none; an applicant who picks it is held at Agreements until the desk corrects it.', v_cat;
  end if;

  /* ---- a seller's own plan changed outside the functions: their carried-over
     rows keep the rate their lines were recorded at, so nothing moves; said,
     not refused. ---- */
  select count(distinct q.partner_id) into v_n
    from public.partner_category_plans q
    join public.partners pt on pt.id = q.partner_id
   where q.seeded and q.state = 'accepted' and q.plan_id is distinct from pt.plan_id;
  if v_n > 0 then
    raise notice 'COMMISSION SELF-CHECK: % sellers have a plan_id other than the one their categories were carried over on (changed outside the functions); skipped, as carried-over rows keep their recorded rates.', v_n;
  end if;

  /* ---- nothing is repriced: over every unsettled line of every seller,
     the repricing changes none (rolled back either way) ---- */
  v_n := 0;
  begin
    select coalesce(sum(public.apply_category_plan_rates(x.partner_id, x.first_on, current_date)), 0) into v_n
      from (select l.partner_id, min(l.occurred_on) as first_on
              from public.settlement_lines l
             where l.statement_id is null and l.partner_id is not null
               and not exists (select 1 from public.partner_category_plans q
                                where q.partner_id = l.partner_id and not q.seeded)
             group by l.partner_id) x;
    raise exception using errcode = 'ZZ999', message = 'rolling the repricing dry run back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  if v_n > 0 then
    raise exception '% unsettled lines of sellers on carried-over plans only would be repriced', v_n;
  end if;
  select count(*) into v_n from (
    select s.id from public.settlement_statements s order by s.period_end desc nulls last, s.id limit 25) x;
  raise notice 'COMMISSION SELF-CHECK: no line of a seller on carried-over plans is repriced (% latest statements sampled by the run below).', v_n;

  /* ---- today's settlement run, before and after, the same ---- */
  select * into v_before from commission_settle_before limit 1;
  if not found then
    raise notice 'COMMISSION SELF-CHECK: no settlement dry run was taken before the copy, so the before/after comparison did not run.';
  elsif exists (select 1 from public.partner_category_plans q
                 where not q.seeded and q.state in ('accepted', 'superseded')
                   and q.effective_from is not null) then
    raise notice 'COMMISSION SELF-CHECK: sellers have agreed plans since the seed, so a changed run is expected; the before/after comparison did not run.';
  else
    begin
      v_res := public.run_settlements_core(current_date, 'Commission self-check', 'manual', null);
      select coalesce(jsonb_agg(jsonb_build_object(
               'id', s.id, 'gross', s.gross, 'commission', s.commission, 'rate', s.commission_rate,
               'fees', s.fees, 'net', s.net, 'payout', s.payout_net) order by s.id), '[]'::jsonb)
        into v_stm
        from public.settlement_statements s
       where s.run_id = v_res ->> 'run_id';
      raise exception using errcode = 'ZZ999', message = 'rolling the settlement dry run back';
    exception
      when sqlstate 'ZZ999' then
        null;
      when others then
        v_res := jsonb_build_object('fault', sqlerrm);
        v_stm := null;
    end;
    if v_res is distinct from v_before.res or v_stm is distinct from v_before.stm then
      raise exception 'today''s settlement run changed: % / % before, % / % now', v_before.res, v_before.stm, v_res, v_stm;
    end if;
  end if;

  /* ---- proposals, acceptance, the gate and the refusals: rolled back ---- */
  begin
    perform set_config('request.jwt.claims', null, true);
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    select pr.id into v_cons from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
    if v_op is null then
      raise notice 'COMMISSION SELF-CHECK SKIPPED: no operator profile, so proposals, acceptance and the gate were not checked.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    /* 1. A new plan, proposed and accepted, prices a line from its date. */
    select pc.partner_id, pc.category_id, pr.id as product_id, pr.name as product_name,
           (select f.id from public.profiles f
             where f.persona = 'partner' and f.partner_id = pc.partner_id order by f.id limit 1) as prof
      into v_s
      from public.partner_categories pc
      join public.partners pt on pt.id = pc.partner_id and pt.status = 'live'
      join public.products pr on pr.partner_id = pc.partner_id and pr.category_id = pc.category_id
     where pc.approved_at is not null
       and public.commission_partner_agreed(pc.partner_id)
       and exists (select 1 from public.partner_category_plans q
                    where q.partner_id = pc.partner_id and q.category_id = pc.category_id
                      and q.state = 'accepted' and q.effective_from <= current_date - 1)
     order by (exists (select 1 from public.profiles f
                        where f.persona = 'partner' and f.partner_id = pc.partner_id)) desc,
              pc.partner_id, pc.category_id, pr.id
     limit 1;

    if v_s.partner_id is null then
      raise notice 'COMMISSION SELF-CHECK: no live seller with a product in an agreed category, so the repricing check did not run.';
    else
      v_prev := public.commission_plan_on(v_s.partner_id, v_s.category_id, current_date);
      insert into public.settlement_lines
        (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
         quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
      values
        ('SL-ZZCOMM-TODAY', null, v_s.partner_id, 'ORD-ZZCOMM-TODAY', v_s.product_id, v_s.product_name,
         v_s.category_id, 1, 100, 0, 1, 1, 0, 0, 99, current_date, 0),
        ('SL-ZZCOMM-YDAY', null, v_s.partner_id, 'ORD-ZZCOMM-YDAY', v_s.product_id, v_s.product_name,
         v_s.category_id, 1, 100, 0, 1, 1, 0, 0, 99, current_date - 1, 0);
      perform public.apply_category_plan_rates(v_s.partner_id, current_date - 1, current_date);
      select l.commission_rate into v_ry from public.settlement_lines l where l.id = 'SL-ZZCOMM-YDAY';
      select l.commission_rate into v_rt from public.settlement_lines l where l.id = 'SL-ZZCOMM-TODAY';
      v_rate := 37.5;
      if v_rt = v_rate then
        v_rate := 38.5;
      end if;

      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_res := public.save_commission_plan(jsonb_build_object(
        'name', 'Self-check plan', 'category_id', v_s.category_id, 'model', 'Commission on sale',
        'base_rate', v_rate, 'tiers', '[]'::jsonb, 'fees', 'None', 'cycle', 'Monthly, net 30', 'hold', 'None'));
      v_plan := v_res ->> 'id';
      if v_plan is null or not exists (select 1 from public.operator_audit_log a
                                        where a.action = 'Commission plan added' and a.object = v_plan) then
        raise exception 'a new plan was not saved, or not audited (%)', v_res;
      end if;
      v_prop := public.propose_category_plan(v_s.partner_id, v_s.category_id, v_plan, current_date, 'Self-check');

      /* Only the seller, or the operator with a note, accepts. */
      begin
        perform public.accept_category_plan(v_prop, null);
        raise exception 'the operator accepted for a seller without a note';
      exception when insufficient_privilege then
        null;
      end;
      if v_cons is null then
        raise notice 'COMMISSION SELF-CHECK: no shopper profile, so the shopper refusals were not checked.';
      else
        perform set_config('request.jwt.claims', json_build_object('sub', v_cons, 'role', 'authenticated')::text, true);
        set local role authenticated;
        begin
          perform public.accept_category_plan(v_prop, null);
          reset role;
          raise exception 'a shopper accepted a commission plan';
        exception when insufficient_privilege then
          reset role;
        end;
        set local role authenticated;
        begin
          perform public.propose_category_plan(v_s.partner_id, v_s.category_id, v_plan, current_date, null);
          reset role;
          raise exception 'a shopper proposed a commission plan';
        exception when insufficient_privilege then
          reset role;
        end;
        set local role authenticated;
        select count(*) into v_n from public.partner_category_plans;
        reset role;
        if v_n <> 0 then
          raise exception 'a shopper read the commission agreements';
        end if;
      end if;
      select f.id into v_other from public.profiles f
       where f.persona = 'partner' and f.partner_id is distinct from v_s.partner_id and f.partner_id is not null
       order by f.id limit 1;
      if v_other is not null then
        perform set_config('request.jwt.claims', json_build_object('sub', v_other, 'role', 'authenticated')::text, true);
        set local role authenticated;
        begin
          perform public.accept_category_plan(v_prop, null);
          reset role;
          raise exception 'a seller accepted another seller''s commission plan';
        exception when insufficient_privilege then
          reset role;
        end;
        set local role authenticated;
        begin
          perform public.propose_category_plan(v_s.partner_id, v_s.category_id, v_plan, current_date, null);
          reset role;
          raise exception 'a seller proposed a commission plan';
        exception when insufficient_privilege then
          reset role;
        end;
        set local role authenticated;
        begin
          perform public.save_commission_plan(jsonb_build_object('name', 'x'));
          reset role;
          raise exception 'a seller saved a commission plan';
        exception when insufficient_privilege then
          reset role;
        end;
      end if;

      if v_s.prof is not null then
        perform set_config('request.jwt.claims', json_build_object('sub', v_s.prof, 'role', 'authenticated')::text, true);
        set local role authenticated;
        perform public.accept_category_plan(v_prop, null);
        reset role;
      else
        perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
        perform public.accept_category_plan(v_prop, 'Self-check: agreed on paper');
      end if;
      perform set_config('request.jwt.claims', null, true);

      if not exists (select 1 from public.partner_category_plans q
                      where q.id = v_prop and q.state = 'accepted' and q.effective_from = current_date) then
        raise exception 'an accepted proposal is not effective from today';
      end if;
      if public.commission_plan_on(v_s.partner_id, v_s.category_id, current_date) is distinct from v_plan
         or public.commission_plan_on(v_s.partner_id, v_s.category_id, current_date - 1) is distinct from v_prev then
        raise exception 'the agreed plan does not apply from its date (% today, % yesterday)',
          public.commission_plan_on(v_s.partner_id, v_s.category_id, current_date),
          public.commission_plan_on(v_s.partner_id, v_s.category_id, current_date - 1);
      end if;
      if not exists (select 1 from public.operator_audit_log a
                      where a.action like 'Commission plan accepted%' and a.object = v_s.partner_id || '/' || v_s.category_id) then
        raise exception 'accepting a plan was not audited';
      end if;
      /* Accepting repriced today's line at once (no explicit call here). */
      if (select l.commission_rate from public.settlement_lines l where l.id = 'SL-ZZCOMM-TODAY') <> v_rate
         or (select l.commission from public.settlement_lines l where l.id = 'SL-ZZCOMM-TODAY') <> v_rate
         or (select l.commission_rate from public.settlement_lines l where l.id = 'SL-ZZCOMM-YDAY') is distinct from v_ry then
        raise exception 'accepting the new plan did not price the line from its effective date only';
      end if;

      /* The nightly job reprices the open period: a line whose rate was
         recorded wrongly is put right by settle_to_date's repricing step. */
      update public.settlement_lines l set commission_rate = 1, commission = 1, net = 99 where l.id = 'SL-ZZCOMM-TODAY';
      perform public.reprice_open_periods(current_date);
      if (select l.commission_rate from public.settlement_lines l where l.id = 'SL-ZZCOMM-TODAY') is distinct from v_rate then
        raise exception 'the nightly repricing left an agreed line at its recorded rate';
      end if;

      /* A rate change to a plan in use is saved as a new version, offered to
         the seller on it. */
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_res := public.save_commission_plan(jsonb_build_object(
        'id', v_plan, 'name', 'Self-check plan', 'category_id', v_s.category_id, 'model', 'Commission on sale',
        'base_rate', v_rate + 1, 'tiers', '[]'::jsonb, 'fees', 'None', 'cycle', 'Monthly, net 30', 'hold', 'None'));
      v_plan2 := v_res ->> 'id';
      if not coalesce((v_res ->> 'versioned')::boolean, false) or v_plan2 is distinct from v_plan || '-v2'
         or not exists (select 1 from public.commission_plans x where x.id = v_plan2 and x.supersedes = v_plan)
         or not exists (select 1 from public.partner_category_plans q
                         where q.partner_id = v_s.partner_id and q.category_id = v_s.category_id
                           and q.plan_id = v_plan2 and q.state = 'proposed') then
        raise exception 'changing a plan in use did not make and offer a new version (%)', v_res;
      end if;
      begin
        perform public.propose_category_plan(v_s.partner_id, v_s.category_id, v_plan, current_date, null);
        raise exception 'an old version was offered';
      exception when raise_exception then
        if sqlerrm not like '%has a newer version%' then raise; end if;
      end;

      /* A change that does not move the rate (the cycle) is made in place:
         no new version, nothing more offered, and it is audited. */
      v_res := public.save_commission_plan(jsonb_build_object(
        'id', v_plan2, 'name', 'Self-check plan', 'category_id', v_s.category_id, 'model', 'Commission on sale',
        'base_rate', v_rate + 1, 'tiers', '[]'::jsonb, 'fees', 'None', 'cycle', 'Quarterly, net 30', 'hold', 'None'));
      if coalesce((v_res ->> 'versioned')::boolean, true) or v_res ->> 'id' is distinct from v_plan2
         or (select x.cycle from public.commission_plans x where x.id = v_plan2) <> 'Quarterly, net 30'
         or (select count(*) from public.partner_category_plans q where q.plan_id = v_plan2 and q.state = 'proposed') <> 1
         or not exists (select 1 from public.operator_audit_log a where a.action = 'Commission plan changed' and a.object = v_plan2) then
        raise exception 'a cycle-only change to a plan in use did not change it in place (%)', v_res;
      end if;
      /* Rates are kept to two decimals. */
      v_res := public.save_commission_plan(jsonb_build_object(
        'name', 'Self-check rounding', 'category_id', v_s.category_id, 'model', 'Commission on sale',
        'base_rate', 7.125, 'tiers', jsonb_build_array(jsonb_build_object('from', 0, 'rate', 7.125)),
        'fees', 'None', 'cycle', 'Monthly, net 30', 'hold', 'None'));
      if (select x.base_rate from public.commission_plans x where x.id = v_res ->> 'id') <> 7.13
         or (select (x.tiers -> 0 ->> 'rate')::numeric from public.commission_plans x where x.id = v_res ->> 'id') <> 7.13 then
        raise exception 'a rate of 7.125 was not kept as 7.13';
      end if;

      perform public.retire_commission_plan(v_plan2, 'Self-check');
      if exists (select 1 from public.partner_category_plans q where q.plan_id = v_plan2 and q.state = 'proposed') then
        raise exception 'retiring a plan left its proposals waiting';
      end if;
      begin
        perform public.propose_category_plan(v_s.partner_id, v_s.category_id, v_plan2, current_date, null);
        raise exception 'a retired plan was offered';
      exception when raise_exception then
        if sqlerrm not like '%is retired%' then raise; end if;
      end;
      perform set_config('request.jwt.claims', null, true);

      /* An agreement on the seller's own plan, with plan_id empty beforehand:
         the plan_id is filled in, and the line is still priced on the
         agreement's ladder rather than kept at its recorded rate. */
      if public.commission_plan_offerable(v_prev)
         and exists (select 1 from public.commission_plans x
                      where x.id = v_prev and (x.category_id is null or x.category_id = v_s.category_id)) then
        update public.partners pt set plan_id = null where pt.id = v_s.partner_id;
        update public.settlement_lines l set commission_rate = 1, commission = 1, net = 99 where l.id = 'SL-ZZCOMM-TODAY';
        perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
        v_prop := public.propose_category_plan(v_s.partner_id, v_s.category_id, v_prev, current_date, 'Self-check');
        perform public.accept_category_plan(v_prop, 'Self-check: agreed on paper');
        perform set_config('request.jwt.claims', null, true);
        if (select pt.plan_id from public.partners pt where pt.id = v_s.partner_id) is distinct from v_prev then
          raise exception 'accepting a plan did not fill in the seller''s empty plan_id';
        end if;
        select coalesce(sum(l.gross), 0) into v_vol from public.settlement_lines l
         where l.partner_id = v_s.partner_id
           and l.occurred_on > (current_date - interval '12 months')::date and l.occurred_on <= current_date;
        if (select l.commission_rate from public.settlement_lines l where l.id = 'SL-ZZCOMM-TODAY')
           is distinct from public.commission_rate_on(v_prev, v_vol) then
          raise exception 'an agreement on the seller''s own plan kept the recorded rate instead of the agreed one';
        end if;
        if (select l.commission_rate from public.settlement_lines l where l.id = 'SL-ZZCOMM-YDAY') is distinct from v_ry then
          raise exception 'yesterday''s line, under the carried-over row, was repriced';
        end if;
        if not exists (select 1 from public.operator_audit_log a
                        where a.action = 'Seller plan changed' and a.object = v_s.partner_id) then
          raise exception 'a change to partners.plan_id was not audited';
        end if;
      else
        raise notice 'COMMISSION SELF-CHECK: the seller''s own plan % is not offered for %, so the own-plan agreement case did not run.', v_prev, v_s.category_id;
      end if;
      perform set_config('request.jwt.claims', null, true);
    end if;

    /* 2. The Agreements gate refuses until every requested category is
       accepted, or the rule is waived. */
    perform set_config('request.jwt.claims', null, true);
    select g.id, g.partner_id into v_g
      from public.onboarding_gates g
      join public.partners pt on pt.id = g.partner_id and pt.status <> 'rejected'
     where public.commission_is_agreements_gate(g.id, g.partner_id)
       and exists (select 1 from public.commission_categories_requested(g.partner_id))
       and not exists (select 1 from public.commission_unmatched_requests(g.partner_id))
     order by (g.status <> 'cleared') desc, g.partner_id
     limit 1;
    if v_g.id is null then
      raise notice 'COMMISSION SELF-CHECK: no seller with an Agreements gate and a requested category, so the gate was not checked.';
    else
      update public.partner_category_plans q
         set state = 'withdrawn', withdrawn_by = 'Self-check', withdrawn_at = now(), withdraw_note = 'Self-check'
       where q.partner_id = v_g.partner_id and q.state in ('accepted', 'proposed');
      delete from public.commission_agreement_waivers w where w.partner_id = v_g.partner_id;
      update public.onboarding_gates g set status = 'current' where g.id = v_g.id;
      /* A seller who trades, or had a plan in force, is past Agreements even
         with the gate reopened: an acceptance takes effect today. */
      v_agreed := public.commission_partner_agreed(v_g.partner_id);
      begin
        update public.onboarding_gates g set status = 'cleared' where g.id = v_g.id;
        raise exception 'the Agreements gate cleared with no accepted plan';
      exception when check_violation then
        if sqlerrm not like 'Agreements cannot clear%' then raise; end if;
      end;

      /* An answer in the application that names no category keeps the gate
         shut, with the answer named. */
      select a.id into v_app from public.applications a
       where a.partner_id = v_g.partner_id
         and exists (select 1 from public.application_answers aa
                      where aa.application_id = a.id and aa.field_id = 'apply-categories')
       order by a.id limit 1;
      if v_app is null then
        raise notice 'COMMISSION SELF-CHECK: % has no application answer for its categories, so the unmatched-answer refusal was not checked.', v_g.partner_id;
      else
        update public.application_answers aa set value = aa.value || ',Self-check nowhere'
         where aa.application_id = v_app and aa.field_id = 'apply-categories';
        begin
          update public.onboarding_gates g set status = 'cleared' where g.id = v_g.id;
          raise exception 'the Agreements gate cleared with an answer that names no category';
        exception when check_violation then
          if sqlerrm not like '%"Self-check nowhere"%' then raise; end if;
        end;
        update public.application_answers aa set value = left(aa.value, length(aa.value) - length(',Self-check nowhere'))
         where aa.application_id = v_app and aa.field_id = 'apply-categories';
      end if;

      /* A waiver needs a second operator: unconfirmed it does nothing, and the
         operator who asked cannot confirm it. Revoked, the rule is back. */
      select pr.id into v_op2 from public.profiles pr
       where pr.persona = 'operator' and pr.id <> v_op order by pr.id limit 1;
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      perform public.waive_category_plans(v_g.partner_id, 'Self-check');
      begin
        perform public.confirm_commission_waiver(v_g.partner_id);
        raise exception 'the operator who asked for a waiver confirmed it';
      exception when insufficient_privilege then
        null;
      end;
      perform set_config('request.jwt.claims', null, true);
      begin
        update public.onboarding_gates g set status = 'cleared' where g.id = v_g.id;
        raise exception 'the Agreements gate cleared on an unconfirmed waiver';
      exception when check_violation then
        if sqlerrm not like 'Agreements cannot clear%' then raise; end if;
      end;
      if v_op2 is null then
        raise notice 'COMMISSION SELF-CHECK: only one operator profile, so a confirmed waiver clearing the gate was not checked.';
      else
        perform set_config('request.jwt.claims', json_build_object('sub', v_op2, 'role', 'authenticated')::text, true);
        perform public.confirm_commission_waiver(v_g.partner_id);
        perform set_config('request.jwt.claims', null, true);
        update public.onboarding_gates g set status = 'cleared' where g.id = v_g.id;
        update public.onboarding_gates g set status = 'current' where g.id = v_g.id;
      end if;
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      perform public.revoke_commission_waiver(v_g.partner_id, 'Self-check');
      if exists (select 1 from public.commission_agreement_waivers w where w.partner_id = v_g.partner_id)
         or not exists (select 1 from public.operator_audit_log a
                         where a.action = 'Commission agreement waiver revoked' and a.object = v_g.partner_id) then
        raise exception 'revoking a waiver did not remove it, or was not audited';
      end if;
      perform set_config('request.jwt.claims', null, true);
      begin
        update public.onboarding_gates g set status = 'cleared' where g.id = v_g.id;
        raise exception 'the Agreements gate cleared after its waiver was revoked';
      exception when check_violation then
        if sqlerrm not like 'Agreements cannot clear%' then raise; end if;
      end;

      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      for v_cat in select r.category_id from public.commission_categories_requested(v_g.partner_id) r loop
        v_fit := null;
        select cp.id into v_fit from public.commission_plans cp
         where public.commission_plan_offerable(cp.id) and (cp.category_id is null or cp.category_id = v_cat)
         order by cp.sort_order, cp.id limit 1;
        if v_fit is null then
          v_fit := public.save_commission_plan(jsonb_build_object(
            'name', 'Self-check gate plan', 'category_id', v_cat, 'model', 'Commission on sale',
            'base_rate', 10, 'tiers', '[]'::jsonb, 'fees', 'None', 'cycle', 'Monthly, net 30', 'hold', 'None')) ->> 'id';
        end if;
        v_prop := public.propose_category_plan(v_g.partner_id, v_cat, v_fit, null, 'Self-check');
        perform public.accept_category_plan(v_prop, 'Self-check: agreed on paper');
      end loop;
      perform set_config('request.jwt.claims', null, true);
      if v_agreed then
        /* Reopened for a seller already past it: effective today, no gap. */
        if exists (select 1 from public.partner_category_plans q
                    where q.partner_id = v_g.partner_id and q.state = 'accepted'
                      and q.effective_from is distinct from current_date) then
          raise exception 'a plan accepted with the gate reopened did not take effect today';
        end if;
      elsif exists (select 1 from public.partner_category_plans q
                     where q.partner_id = v_g.partner_id and q.state = 'accepted' and q.effective_from is not null) then
        raise exception 'a plan accepted at onboarding took effect before the gate cleared';
      end if;
      update public.onboarding_gates g set status = 'cleared' where g.id = v_g.id;
      if exists (select 1 from public.partner_category_plans q
                  where q.partner_id = v_g.partner_id and q.state = 'accepted'
                    and q.effective_from is distinct from current_date) then
        raise exception 'clearing Agreements did not make the accepted plans effective today';
      end if;
    end if;

    /* 3. A trading seller's new category opens only with an agreed plan. */
    perform set_config('request.jwt.claims', null, true);
    select pt.id as partner_id, c.id as category_id into v_l
      from public.partners pt cross join public.categories c
     where pt.status = 'live' and public.commission_partner_agreed(pt.id)
       and not exists (select 1 from public.partner_categories pc where pc.partner_id = pt.id and pc.category_id = c.id)
       and not exists (select 1 from public.partner_category_plans q
                        where q.partner_id = pt.id and q.category_id = c.id and q.state in ('accepted', 'proposed'))
     order by pt.id, c.id
     limit 1;
    if v_l.partner_id is null then
      raise notice 'COMMISSION SELF-CHECK: no live seller missing a category, so the new-category check did not run.';
    else
      insert into public.partner_categories (partner_id, category_id, approved_at, approved_by)
      values (v_l.partner_id, v_l.category_id, null, null);
      begin
        update public.partner_categories pc set approved_at = now(), approved_by = 'Self-check'
         where pc.partner_id = v_l.partner_id and pc.category_id = v_l.category_id;
        raise exception 'a category opened for a trading seller with no agreed plan';
      exception when check_violation then
        if sqlerrm not like '%no commission plan is agreed%' then raise; end if;
      end;
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_fit := null;
      select cp.id into v_fit from public.commission_plans cp
       where public.commission_plan_offerable(cp.id) and (cp.category_id is null or cp.category_id = v_l.category_id)
       order by cp.sort_order, cp.id limit 1;
      if v_fit is null then
        v_fit := public.save_commission_plan(jsonb_build_object(
          'name', 'Self-check category plan', 'category_id', v_l.category_id, 'model', 'Commission on sale',
          'base_rate', 10, 'tiers', '[]'::jsonb, 'fees', 'None', 'cycle', 'Monthly, net 30', 'hold', 'None')) ->> 'id';
      end if;
      v_prop := public.propose_category_plan(v_l.partner_id, v_l.category_id, v_fit, current_date, 'Self-check');
      perform public.accept_category_plan(v_prop, 'Self-check: agreed on paper');
      perform set_config('request.jwt.claims', null, true);
      update public.partner_categories pc set approved_at = now(), approved_by = 'Self-check'
       where pc.partner_id = v_l.partner_id and pc.category_id = v_l.category_id;
    end if;

    /* 4. A seller version without the Agreements step is refused at publish. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_draft := null;
    begin
      v_draft := public.create_requirement_draft('seller', 'default', null, null, 'Commission self-check');
      delete from public.onboarding_requirement_steps st where st.version_id = v_draft and st.key = 'agree';
    exception when others then
      raise notice 'COMMISSION SELF-CHECK: could not stage a seller draft without its Agreements step (%), so the publish refusal was not checked.', sqlerrm;
      v_draft := null;
    end;
    if v_draft is not null then
      begin
        perform public.publish_requirement_version(v_draft, 'Commission self-check', false);
        raise exception 'a seller version without an Agreements step was published';
      exception when raise_exception then
        if sqlerrm not like 'A seller version needs an Agreements step%' then raise; end if;
      end;
    end if;

    perform set_config('request.jwt.claims', null, true);
    raise exception using errcode = 'ZZ999', message = 'rolling the commission check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  reset role;
  perform set_config('request.jwt.claims', null, true);
end $$;

/* So the API sees the new functions, table and columns straight away. */
notify pgrst, 'reload schema';

commit;
