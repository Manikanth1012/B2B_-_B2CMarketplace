/*
 * Usage-based and tiered billing for business subscriptions.
 *
 * Spec 32 (docs/superpowers/specs/2026-12-22-usage-billing-design.md).
 * 20261219100000: applies after 20261218100000 (spec 31, business units).
 *
 *   1. The offer and the contract. `product_meters` is a listing's price for a
 *      measured thing (one per product, meter and currency, as `product_prices`
 *      is one per product and currency); `subscription_meters` is what an
 *      account signed, from a month start, and what billing reads. Each meter
 *      is an allowance (`included_per_unit` x the subscription's quantity +
 *      `included_fixed`) and a graduated ladder over what is used beyond it.
 *      One validator, `usage_ladder_problems`, for both calls and the client.
 *
 *   2. Usage. `usage_records` are never changed or removed (an audited operator
 *      purge of a test record aside). `record_usage` takes up to 1000 records,
 *      answers each one (accepted, duplicate or refused, with the reason) and
 *      logs the call in `usage_ingest_log`. An external id is unique per
 *      subscription; a correction replaces the record it names.
 *
 *   3. Rating. The night's thirteenth job, `usage`, between `tax-rules` and
 *      `invoices`, calls `rate_usage`: one `usage` charge per meter and month
 *      (zero included), restated in place while pending, and an `adjustment`
 *      for the difference once the month is invoiced (late usage and
 *      corrections alike).
 *
 *   4. Invoicing. `bill_account_subscriptions` carries every pending charge on
 *      the month's -S invoice (`usage` lines, and `credit` lines applied only
 *      down to a net of 0). A month whose usage is not rated holds the invoice
 *      for two nights; on the third it is raised with the flat charges only
 *      and the usage follows on the next invoice (recorded by the controller).
 *      `close_subscription_invoice` puts subscription lines in `recurring` and
 *      the rest in `oneoff`. A flat subscription bills exactly as before.
 *
 *   5. Settlement. A usage line settles as `SL-U-<line>`, as a flat line does;
 *      a usage credit reduces its month's line through spec 15's refund rule
 *      (`settle_usage_credit`), recorded in `settlement_refund_applied`.
 *
 *   6. Reports (`report_usage`), help articles, and the demo: two meters
 *      (SUB-7783 data, SUB-7784 archive storage) from December 2026, with
 *      December records.
 *
 * Replaced, each from its latest definition, with only the stated changes:
 *   bill_account_subscriptions   20261128100000 (spec 30 changed the due date
 *                                inside open_subscription_invoice, not here)
 *   close_subscription_invoice   20261128100000
 *   subscription_billed_for      20261128100000
 *   write_subscription_settlement_line, settle_subscription_line
 *                                20261216100000
 *   report_totals                20261216200000
 *   run_nightly                  20261214300000
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================ 0. before anything moves === */

/* The pre-migration bodies of the two billing functions this migration
   replaces, kept under other names for the self-check's case 10 (flat
   subscriptions bill exactly as before) and dropped before the commit. */
do $$
<<snap>>
declare
  v_bill  text := pg_get_functiondef('public.bill_account_subscriptions(date)'::regprocedure);
  v_close text := pg_get_functiondef('public.close_subscription_invoice(text,numeric)'::regprocedure);
begin
  create temp table if not exists s32_before (what text primary key, digest text, rerun boolean) on commit drop;
  truncate s32_before;
  insert into s32_before (what, digest, rerun) values
    ('bill_account_subscriptions', md5(v_bill), position('usage_charges' in v_bill) > 0),
    ('close_subscription_invoice', md5(v_close), position('oneoff' in v_close) > 0);
  execute regexp_replace(v_close, 'public\.close_subscription_invoice\(', 'public.zz32_close_before(');
  execute replace(regexp_replace(v_bill, 'public\.bill_account_subscriptions\(', 'public.zz32_bill_before('),
                  'public.close_subscription_invoice(', 'public.zz32_close_before(');
  revoke all on function public.zz32_close_before(text, numeric) from public, anon, authenticated;
  revoke all on function public.zz32_bill_before(date) from public, anon, authenticated;
end snap $$;

/* ============================================== 1. the pure functions === */

/* The first month usage is billed for. A function so the self-check can move
   it back inside its rolled-back savepoint; nothing else changes it. */
create or replace function public.usage_billing_from()
returns date language plpgsql stable set search_path = public as $$
<<ubf>>
begin
  return date '2026-12-01';
end ubf $$;

revoke all on function public.usage_billing_from() from public, anon, authenticated;

/* What is wrong with a ladder, in sentences; empty when nothing is. Takes the
   tiers alone, or an offer {tiers, included_per_unit, included_fixed}.
   Mirrored by src/lib/usage.ts (ladderProblems). */
create or replace function public.usage_ladder_problems(p_offer jsonb)
returns text[] language plpgsql immutable set search_path = public as $$
<<lp>>
declare
  v_tiers jsonb;
  v_out   text[] := array[]::text[];
  v_t     jsonb;
  v_i     integer := 0;
  v_n     integer;
  v_prev  numeric := null;
  v_pi    integer := null;
  v_up    numeric;
  v_key   text;
begin
  if p_offer is null or jsonb_typeof(p_offer) = 'null' then
    return array['There must be at least one tier.'];
  end if;
  if jsonb_typeof(p_offer) = 'object' then
    v_tiers := p_offer -> 'tiers';
    foreach v_key in array array['included_per_unit', 'included_fixed'] loop
      if jsonb_typeof(p_offer -> v_key) = 'number' then
        if (p_offer ->> v_key)::numeric < 0 then
          v_out := v_out || format('The allowance (%s) cannot be negative.', replace(v_key, '_', ' '));
        end if;
      elsif jsonb_typeof(p_offer -> v_key) is not null and jsonb_typeof(p_offer -> v_key) <> 'null' then
        v_out := v_out || format('The allowance (%s) is not a number.', replace(v_key, '_', ' '));
      end if;
    end loop;
  else
    v_tiers := p_offer;
  end if;
  if v_tiers is null or jsonb_typeof(v_tiers) <> 'array' or jsonb_array_length(v_tiers) = 0 then
    return v_out || 'There must be at least one tier.'::text;
  end if;
  v_n := jsonb_array_length(v_tiers);
  for v_t in select e.value from jsonb_array_elements(v_tiers) with ordinality e(value, n) order by e.n loop
    v_i := v_i + 1;
    if jsonb_typeof(v_t) <> 'object' then
      v_out := v_out || format('Tier %s is not a tier.', v_i);
      continue;
    end if;
    if jsonb_typeof(v_t -> 'unit_price') is distinct from 'number' then
      v_out := v_out || format('Tier %s has no price.', v_i);
    elsif (v_t ->> 'unit_price')::numeric < 0 then
      v_out := v_out || format('Tier %s has a negative price.', v_i);
    end if;
    if jsonb_typeof(v_t -> 'up_to') is null or jsonb_typeof(v_t -> 'up_to') = 'null' then
      if v_i < v_n then
        v_out := v_out || format('Only the last tier may be open; tier %s is open.', v_i);
      end if;
    elsif jsonb_typeof(v_t -> 'up_to') <> 'number' then
      v_out := v_out || format('Tier %s ends at something that is not a number.', v_i);
    else
      v_up := (v_t ->> 'up_to')::numeric;
      if v_up <= 0 then
        v_out := v_out || format('Tier %s must end above 0.', v_i);
      elsif v_prev is not null and v_up <= v_prev then
        v_out := v_out || format('Tier %s must end above %s, where tier %s ends.', v_i, v_prev, v_pi);
      end if;
      v_prev := v_up;
      v_pi := v_i;
      if v_i = v_n then
        v_out := v_out || 'The last tier must be open: leave its "up to" empty.'::text;
      end if;
    end if;
  end loop;
  return v_out;
end lp $$;

revoke all on function public.usage_ladder_problems(jsonb) from public, anon;
grant execute on function public.usage_ladder_problems(jsonb) to authenticated;

/* Graduated rating: what is used beyond the allowance, priced tier by tier
   (a tier covers above the previous `up_to` up to and including its own, so
   the boundary unit is priced in the lower tier), rounded once. Mirrored by
   src/lib/usage.ts (rateLadder). */
create or replace function public.rate_ladder(p_used numeric, p_included numeric, p_tiers jsonb)
returns jsonb language plpgsql immutable set search_path = public as $$
<<rl>>
declare
  v_used numeric := greatest(coalesce(p_used, 0), 0);
  v_incl numeric := greatest(coalesce(p_included, 0), 0);
  v_bill numeric;
  v_t    jsonb;
  v_prev numeric := 0;
  v_cap  numeric;
  v_q    numeric;
  v_p    numeric;
  v_sum  numeric := 0;
  v_rows jsonb := '[]'::jsonb;
begin
  v_bill := greatest(v_used - v_incl, 0);
  for v_t in select e.value from jsonb_array_elements(coalesce(p_tiers, '[]'::jsonb)) with ordinality e(value, n) order by e.n loop
    exit when v_prev >= v_bill;
    v_p := coalesce((v_t ->> 'unit_price')::numeric, 0);
    if jsonb_typeof(v_t -> 'up_to') = 'number' then
      v_cap := (v_t ->> 'up_to')::numeric;
    else
      v_cap := null;
    end if;
    v_q := least(v_bill, v_cap) - v_prev;
    if v_q > 0 then
      v_rows := v_rows || jsonb_build_object('from', v_prev, 'up_to', v_cap, 'quantity', v_q,
                                             'unit_price', v_p, 'amount', v_q * v_p);
      v_sum := v_sum + v_q * v_p;
    end if;
    v_prev := coalesce(v_cap, v_bill);
  end loop;
  return jsonb_build_object('used', v_used, 'included', v_incl, 'billable', v_bill,
                            'amount', round(v_sum, 2), 'breakdown', v_rows);
end rl $$;

/* Pure, and called by `usage_to_date`, which runs as its caller. */
revoke all on function public.rate_ladder(numeric, numeric, jsonb) from public, anon;
grant execute on function public.rate_ladder(numeric, numeric, jsonb) to authenticated;

/* A quantity as printed: no trailing zeros. A price: at least two decimals. */
create or replace function public.usage_num(p numeric)
returns text language sql stable set search_path = public as $$
  select case when p is null then '' else regexp_replace(to_char(round(p, 6), 'FM999999999999990.999999'), '\.$', '') end
$$;

create or replace function public.usage_price_text(p numeric)
returns text language sql stable set search_path = public as $$
  select case when p is null then '' else to_char(round(p, 6), 'FM999999999990.009999') end
$$;

/* The invoice line's words. Mirrored by src/lib/usage.ts (chargeText). */
create or replace function public.usage_charge_text(
  p_kind text, p_sub text, p_label text, p_unit text, p_month date, p_quantity numeric,
  p_included numeric, p_billable numeric, p_delta numeric, p_amount numeric, p_breakdown jsonb)
returns text language plpgsql stable set search_path = public as $$
<<uct>>
declare
  v_head  text;
  v_tiers text;
begin
  if p_kind = 'usage' then
    v_head := format('%s — %s, %s: %s %s used', p_sub, p_label, to_char(p_month, 'Mon YYYY'), public.usage_num(p_quantity), p_unit);
    if coalesce(p_billable, 0) <= 0 then
      if coalesce(p_included, 0) > 0 then
        return v_head || format(', within the %s %s included', public.usage_num(p_included), p_unit);
      end if;
      return v_head;
    end if;
    if coalesce(p_included, 0) > 0 then
      v_head := v_head || format(', %s %s included', public.usage_num(p_included), p_unit);
    end if;
    select string_agg(format('%s %s at %s', public.usage_num((x.t ->> 'quantity')::numeric), p_unit,
                             public.usage_price_text((x.t ->> 'unit_price')::numeric)), ', ' order by x.n)
      into v_tiers
      from jsonb_array_elements(coalesce(p_breakdown, '[]'::jsonb)) with ordinality x(t, n);
    return v_head || coalesce(', ' || v_tiers, '');
  end if;
  if coalesce(p_amount, 0) < 0 then
    return format('%s — Correction to %s %s usage: −%s %s', p_sub, to_char(p_month, 'Mon YYYY'), lower(p_label),
                  public.usage_num(abs(coalesce(p_delta, 0))), p_unit);
  end if;
  return format('%s — %s usage added to %s after it was billed: +%s %s', p_sub, p_label, to_char(p_month, 'Mon YYYY'),
                public.usage_num(abs(coalesce(p_delta, 0))), p_unit);
end uct $$;

revoke all on function public.usage_num(numeric) from public, anon, authenticated;
revoke all on function public.usage_price_text(numeric) from public, anon, authenticated;
revoke all on function public.usage_charge_text(text, text, text, text, date, numeric, numeric, numeric, numeric, numeric, jsonb)
  from public, anon, authenticated;

/* ========================================================= 2. the tables === */

create table if not exists public.product_meters (
  id                uuid primary key default gen_random_uuid(),
  product_id        text not null references public.products(id) on delete cascade,
  meter             text not null,
  label             text not null,
  unit              text not null,
  currency          text not null references public.currencies(code),
  included_per_unit numeric not null default 0,
  included_fixed    numeric not null default 0,
  tiers             jsonb not null,
  partner_id        text references public.partners(id) on delete cascade,
  set_by            text,
  set_at            timestamptz not null default now(),
  constraint product_meters_uq unique (product_id, meter, currency),
  constraint product_meters_meter_ck check (meter ~ '^[a-z][a-z0-9_]{0,39}$'),
  constraint product_meters_label_ck check (char_length(btrim(label)) between 1 and 60),
  constraint product_meters_unit_ck check (char_length(btrim(unit)) between 1 and 20),
  constraint product_meters_allowance_ck check (included_per_unit >= 0 and included_fixed >= 0),
  constraint product_meters_tiers_ck check (cardinality(public.usage_ladder_problems(tiers)) = 0)
);

create table if not exists public.subscription_meters (
  id                uuid primary key default gen_random_uuid(),
  subscription_id   text not null references public.enterprise_subscriptions(id) on delete cascade,
  meter             text not null,
  label             text not null,
  unit              text not null,
  included_per_unit numeric not null default 0,
  included_fixed    numeric not null default 0,
  tiers             jsonb not null,
  effective_from    date not null,
  partner_id        text references public.partners(id) on delete set null,
  account_id        text references public.enterprise_accounts(id) on delete cascade,
  product_meter_id  uuid references public.product_meters(id) on delete set null,
  set_by            text,
  set_at            timestamptz not null default now(),
  constraint subscription_meters_uq unique (subscription_id, meter, effective_from),
  constraint subscription_meters_meter_ck check (meter ~ '^[a-z][a-z0-9_]{0,39}$'),
  constraint subscription_meters_month_ck check (effective_from = date_trunc('month', effective_from)::date),
  constraint subscription_meters_allowance_ck check (included_per_unit >= 0 and included_fixed >= 0),
  constraint subscription_meters_tiers_ck check (cardinality(public.usage_ladder_problems(tiers)) = 0)
);
create index if not exists subscription_meters_partner_idx on public.subscription_meters (partner_id);

create table if not exists public.usage_records (
  id              uuid primary key default gen_random_uuid(),
  subscription_id text not null references public.enterprise_subscriptions(id),
  meter           text not null,
  occurred_on     date not null,
  quantity        numeric(18,6) not null,
  external_id     text not null,
  source          text not null,
  recorded_by     text not null,
  recorded_at     timestamptz not null default now(),
  corrects        uuid references public.usage_records(id),
  reason          text,
  partner_id      text,
  account_id      text,
  late            boolean not null default false,
  constraint usage_records_ext_uq unique (subscription_id, external_id),
  constraint usage_records_quantity_ck check (quantity >= 0),
  constraint usage_records_source_ck check (source in ('seller', 'operator', 'integration')),
  constraint usage_records_ext_ck check (char_length(btrim(external_id)) between 1 and 200),
  constraint usage_records_reason_ck check (corrects is null or char_length(btrim(coalesce(reason, ''))) > 0)
);
create unique index if not exists usage_records_corrects_uq on public.usage_records (corrects) where corrects is not null;
create index if not exists usage_records_month_idx on public.usage_records (subscription_id, meter, occurred_on);
create index if not exists usage_records_partner_idx on public.usage_records (partner_id);

comment on column public.usage_records.late is
  'Recorded after its month was invoiced: it is billed next month, as an adjustment.';

create table if not exists public.usage_ingest_log (
  id         uuid primary key default gen_random_uuid(),
  called_by  text not null,
  source     text not null check (source in ('seller', 'operator', 'integration')),
  partner_id text,
  called_at  timestamptz not null default now(),
  received   integer not null,
  accepted   integer not null,
  duplicate  integer not null,
  refused    integer not null,
  refusals   jsonb not null default '[]'::jsonb
);
create index if not exists usage_ingest_log_at_idx on public.usage_ingest_log (called_at desc);

create table if not exists public.usage_charges (
  id                uuid primary key default gen_random_uuid(),
  subscription_id   text not null references public.enterprise_subscriptions(id),
  meter             text not null,
  covers_month      date not null,
  kind              text not null,
  state             text not null default 'pending',
  quantity          numeric not null,
  included          numeric not null,
  billable          numeric not null,
  amount            numeric(12,2) not null,
  quantity_delta    numeric,
  breakdown         jsonb not null default '[]'::jsonb,
  currency          text not null references public.currencies(code),
  label             text not null,
  unit              text not null,
  account_id        text not null,
  partner_id        text,
  subscription_name text,
  seller            text,
  company           text,
  rated_at          timestamptz not null default now(),
  restated_at       timestamptz,
  invoice_id        text,
  invoice_line_id   text,
  split_from        uuid references public.usage_charges(id),
  note              text,
  constraint usage_charges_kind_ck check (kind in ('usage', 'adjustment')),
  constraint usage_charges_state_ck check (state in ('pending', 'invoiced')),
  constraint usage_charges_line_ck check ((state = 'invoiced') = (invoice_line_id is not null)),
  constraint usage_charges_usage_ck check (kind <> 'usage' or amount >= 0),
  constraint usage_charges_month_ck check (covers_month = date_trunc('month', covers_month)::date)
);
create unique index if not exists usage_charges_month_uq
  on public.usage_charges (subscription_id, meter, covers_month) where kind = 'usage';
create index if not exists usage_charges_pending_idx on public.usage_charges (account_id, currency) where state = 'pending';
create index if not exists usage_charges_partner_idx on public.usage_charges (partner_id);

/* The invoice line a charge rode on, and the new kind. */
alter table public.enterprise_invoice_lines add column if not exists usage_charge_id uuid;
alter table public.enterprise_invoice_lines drop constraint if exists enterprise_invoice_lines_usage_charge_id_fkey;
alter table public.enterprise_invoice_lines add constraint enterprise_invoice_lines_usage_charge_id_fkey
  foreign key (usage_charge_id) references public.usage_charges(id);
create unique index if not exists enterprise_invoice_lines_usage_charge_uq
  on public.enterprise_invoice_lines (usage_charge_id) where usage_charge_id is not null;

do $$
<<kc>>
declare
  v_c record;
begin
  for v_c in
    select c.conname from pg_constraint c
     where c.conrelid = 'public.enterprise_invoice_lines'::regclass and c.contype = 'c'
       and pg_get_constraintdef(c.oid) like '%kind%' and pg_get_constraintdef(c.oid) like '%subscription%'
  loop
    execute format('alter table public.enterprise_invoice_lines drop constraint %I', v_c.conname);
  end loop;
end kc $$;
alter table public.enterprise_invoice_lines add constraint enterprise_invoice_lines_kind_check
  check (kind in ('subscription', 'oneoff', 'credit', 'usage'));
alter table public.enterprise_invoice_lines drop constraint if exists enterprise_invoice_lines_usage_ck;
alter table public.enterprise_invoice_lines add constraint enterprise_invoice_lines_usage_ck
  check (kind <> 'usage' or usage_charge_id is not null);

comment on column public.enterprise_invoice_lines.usage_charge_id is
  'The usage charge a usage or credit line carries (spec 32). Quantity and unit price are null on those lines; the description says it all.';

/* A usage credit is applied to a settlement line as a refund is (spec 15),
   and recorded beside them: one of refund_id and invoice_line_id. */
alter table public.settlement_refund_applied alter column refund_id drop not null;
alter table public.settlement_refund_applied add column if not exists invoice_line_id text
  references public.enterprise_invoice_lines(id) on delete cascade;
alter table public.settlement_refund_applied drop constraint if exists settlement_refund_applied_source_ck;
alter table public.settlement_refund_applied add constraint settlement_refund_applied_source_ck
  check (num_nonnulls(refund_id, invoice_line_id) = 1);
create index if not exists settlement_refund_applied_credit_idx
  on public.settlement_refund_applied (invoice_line_id) where invoice_line_id is not null;

/* ===================================================== 3. who reads what === */

alter table public.product_meters enable row level security;
alter table public.subscription_meters enable row level security;
alter table public.usage_records enable row level security;
alter table public.usage_ingest_log enable row level security;
alter table public.usage_charges enable row level security;

/* The offer is a listing's price, read like product_prices. */
drop policy if exists "read_product_meters" on public.product_meters;
create policy "read_product_meters" on public.product_meters
  for select to authenticated using (true);

drop policy if exists "operator_read_subscription_meters" on public.subscription_meters;
create policy "operator_read_subscription_meters" on public.subscription_meters
  for select to authenticated using ((select public.current_persona()) = 'operator');
drop policy if exists "partner_read_subscription_meters" on public.subscription_meters;
create policy "partner_read_subscription_meters" on public.subscription_meters
  for select to authenticated using (partner_id = (select public.current_partner_id()));
drop policy if exists "account_read_subscription_meters" on public.subscription_meters;
create policy "account_read_subscription_meters" on public.subscription_meters
  for select to authenticated using (
    exists (select 1 from public.enterprise_subscriptions s where s.id = subscription_id));

drop policy if exists "operator_read_usage_records" on public.usage_records;
create policy "operator_read_usage_records" on public.usage_records
  for select to authenticated using ((select public.current_persona()) = 'operator');
drop policy if exists "partner_read_usage_records" on public.usage_records;
create policy "partner_read_usage_records" on public.usage_records
  for select to authenticated using (partner_id = (select public.current_partner_id()));
drop policy if exists "account_read_usage_records" on public.usage_records;
create policy "account_read_usage_records" on public.usage_records
  for select to authenticated using (
    exists (select 1 from public.enterprise_subscriptions s where s.id = subscription_id));

drop policy if exists "operator_read_usage_ingest_log" on public.usage_ingest_log;
create policy "operator_read_usage_ingest_log" on public.usage_ingest_log
  for select to authenticated using ((select public.current_persona()) = 'operator');
drop policy if exists "partner_read_usage_ingest_log" on public.usage_ingest_log;
create policy "partner_read_usage_ingest_log" on public.usage_ingest_log
  for select to authenticated using (partner_id = (select public.current_partner_id()));

drop policy if exists "operator_read_usage_charges" on public.usage_charges;
create policy "operator_read_usage_charges" on public.usage_charges
  for select to authenticated using ((select public.current_persona()) = 'operator');
drop policy if exists "partner_read_usage_charges" on public.usage_charges;
create policy "partner_read_usage_charges" on public.usage_charges
  for select to authenticated using (partner_id = (select public.current_partner_id()));
drop policy if exists "account_read_usage_charges" on public.usage_charges;
create policy "account_read_usage_charges" on public.usage_charges
  for select to authenticated using (
    exists (select 1 from public.enterprise_subscriptions s where s.id = subscription_id));

revoke all on public.product_meters, public.subscription_meters, public.usage_records,
              public.usage_ingest_log, public.usage_charges from public, anon;
revoke insert, update, delete, truncate, references, trigger
    on public.product_meters, public.subscription_meters, public.usage_records,
       public.usage_ingest_log, public.usage_charges from authenticated;
grant select on public.product_meters, public.subscription_meters, public.usage_records,
                public.usage_ingest_log, public.usage_charges to authenticated;

/* ====================================================== 4. the guards === */

/* A record is never changed, and removed only by the operator's audited purge
   of a test record (which sets `usage.purge` to its id for the one delete). */
create or replace function public.guard_usage_record()
returns trigger language plpgsql security definer set search_path = public as $$
<<gur>>
begin
  if tg_op = 'UPDATE' then
    raise exception 'Usage records are never changed. Send a correction that names this one.';
  end if;
  if coalesce(current_setting('usage.purge', true), '') = old.id::text then
    return old;
  end if;
  raise exception 'Usage records are never removed. Send a correction with a quantity of 0.';
end gur $$;

revoke all on function public.guard_usage_record() from public, anon, authenticated;

drop trigger if exists guard_usage_record on public.usage_records;
create trigger guard_usage_record
  before update or delete on public.usage_records
  for each row execute function public.guard_usage_record();

/* Whose a record is (for RLS), and whether it is late: its month already
   invoiced, so it is billed next month. */
create or replace function public.stamp_usage_record()
returns trigger language plpgsql security definer set search_path = public as $$
<<sur>>
begin
  select s.partner_id, s.account_id into new.partner_id, new.account_id
    from public.enterprise_subscriptions s where s.id = new.subscription_id;
  new.late := exists (select 1 from public.usage_charges c
                       where c.subscription_id = new.subscription_id and c.meter = new.meter
                         and c.covers_month = date_trunc('month', new.occurred_on)::date
                         and c.kind = 'usage' and c.state = 'invoiced');
  new.recorded_at := coalesce(new.recorded_at, now());
  return new;
end sur $$;

revoke all on function public.stamp_usage_record() from public, anon, authenticated;

drop trigger if exists stamp_usage_record on public.usage_records;
create trigger stamp_usage_record
  before insert on public.usage_records
  for each row execute function public.stamp_usage_record();

/* An invoiced charge is never changed or removed. */
create or replace function public.guard_usage_charge()
returns trigger language plpgsql security definer set search_path = public as $$
<<guc>>
begin
  if old.state = 'invoiced' then
    raise exception 'Usage charge % is on invoice % and is never changed. A re-rate writes an adjustment.',
      old.id, old.invoice_id;
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end guc $$;

revoke all on function public.guard_usage_charge() from public, anon, authenticated;

drop trigger if exists guard_usage_charge on public.usage_charges;
create trigger guard_usage_charge
  before update or delete on public.usage_charges
  for each row execute function public.guard_usage_charge();

/* A new subscription whose product has an offer in its currency gets every
   meter, from the month it starts (not before usage billing starts). It never
   fails the subscription: a fault is a warning, and the operator attaches. */
create or replace function public.copy_product_meters()
returns trigger language plpgsql security definer set search_path = public as $$
<<cpm>>
begin
  begin
    insert into public.subscription_meters
      (subscription_id, meter, label, unit, included_per_unit, included_fixed, tiers, effective_from,
       partner_id, account_id, product_meter_id, set_by)
    select new.id, pm.meter, pm.label, pm.unit, pm.included_per_unit, pm.included_fixed, pm.tiers,
           greatest(date_trunc('month', new.started)::date, public.usage_billing_from()),
           new.partner_id, new.account_id, pm.id, 'Copied from the listing''s offer'
      from public.product_meters pm
      join public.enterprise_accounts ea on ea.id = new.account_id
     where pm.product_id = new.product_id and pm.currency = coalesce(new.currency, ea.currency)
    on conflict (subscription_id, meter, effective_from) do nothing;
  exception when others then
    raise warning 'The meters of % could not be copied onto subscription %: %', new.product_id, new.id, sqlerrm;
  end;
  return null;
end cpm $$;

revoke all on function public.copy_product_meters() from public, anon, authenticated;

drop trigger if exists zz_copy_product_meters on public.enterprise_subscriptions;
create trigger zz_copy_product_meters
  after insert on public.enterprise_subscriptions
  for each row execute function public.copy_product_meters();

/* ===================================================== 5. the helpers === */

/* The effective quantity of a month: every record nobody has corrected. */
create or replace function public.usage_effective_quantity(p_sub text, p_meter text, p_month date)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(r.quantity), 0)
    from public.usage_records r
   where r.subscription_id = p_sub and r.meter = p_meter
     and r.occurred_on >= p_month and r.occurred_on < (p_month + interval '1 month')::date
     and not exists (select 1 from public.usage_records c where c.corrects = r.id)
$$;

/* The meter in force in a month: the latest row from a month start on or before it. */
create or replace function public.usage_meter_on(p_sub text, p_meter text, p_month date)
returns setof public.subscription_meters language sql stable security definer set search_path = public as $$
  select m.* from public.subscription_meters m
   where m.subscription_id = p_sub and m.meter = p_meter and m.effective_from <= p_month
   order by m.effective_from desc limit 1
$$;

/* Meters in force in a month, on a subscription billable in it (active or
   suspended and started by its end, or cancelled with usage in it), with no
   usage charge for it yet. */
create or replace function public.usage_unrated(p_month date)
returns table (subscription_id text, meter text, account_id text, currency text)
language sql stable security definer set search_path = public as $$
  select s.id, m.meter, s.account_id, coalesce(s.currency, ea.currency)
    from (select distinct sm.subscription_id, sm.meter
            from public.subscription_meters sm where sm.effective_from <= p_month) m
    join public.enterprise_subscriptions s on s.id = m.subscription_id
    join public.enterprise_accounts ea on ea.id = s.account_id
   where p_month >= public.usage_billing_from()
     and s.started <= (p_month + interval '1 month' - interval '1 day')::date
     and (s.status in ('active', 'suspended')
          or exists (select 1 from public.usage_records r
                      where r.subscription_id = s.id and r.meter = m.meter
                        and r.occurred_on >= p_month and r.occurred_on < (p_month + interval '1 month')::date))
     and not exists (select 1 from public.usage_charges c
                      where c.subscription_id = s.id and c.meter = m.meter
                        and c.covers_month = p_month and c.kind = 'usage')
$$;

revoke all on function public.usage_effective_quantity(text, text, date) from public, anon, authenticated;
revoke all on function public.usage_meter_on(text, text, date) from public, anon, authenticated;
revoke all on function public.usage_unrated(date) from public, anon, authenticated;

/* The operator's "Not yet rated": every month from usage billing's start to
   last month with a meter that has no charge. */
create or replace function public.usage_not_rated()
returns table (covers_month date, subscription_id text, meter text, account_id text, currency text)
language plpgsql stable security definer set search_path = public as $$
<<unr>>
declare
  v_last date := (date_trunc('month', current_date) - interval '1 month')::date;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace lists what is not rated.';
  end if;
  return query
    select g::date, u.subscription_id, u.meter, u.account_id, u.currency
      from generate_series(public.usage_billing_from()::timestamp, v_last::timestamp, interval '1 month') g
     cross join lateral public.usage_unrated(g::date) u
     order by 1, 2, 3;
end unr $$;

revoke all on function public.usage_not_rated() from public, anon;
grant execute on function public.usage_not_rated() to authenticated;

/* ======================================================= 6. the calls === */

/* The offer on a listing: the seller for their own, the operator for any
   (Aventa's own included). `p_offer` {label, unit, currency, included_per_unit,
   included_fixed, tiers}; {remove: true} takes the offer down (a signed
   contract keeps its own copy). */
create or replace function public.save_product_meter(p_product text, p_meter text, p_offer jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<spm>>
declare
  v_persona  text := public.current_persona();
  v_p        public.products%rowtype;
  v_cur      text;
  v_problems text[];
  v_tiers    jsonb;
  v_row      public.product_meters%rowtype;
  v_n        integer;
begin
  if v_persona is distinct from 'operator' and v_persona is distinct from 'partner' then
    raise exception using errcode = '42501', message = 'Only a listing''s seller, or the marketplace, prices its usage.';
  end if;
  select * into v_p from public.products p where p.id = p_product;
  if v_p.id is null then
    raise exception using errcode = '22023', message = format('There is no listing %s.', coalesce(p_product, '(none)'));
  end if;
  if v_persona = 'partner' and v_p.partner_id is distinct from public.current_partner_id() then
    raise exception using errcode = '42501', message = 'You can price usage only on your own listings.';
  end if;
  if p_meter is null or p_meter !~ '^[a-z][a-z0-9_]{0,39}$' then
    raise exception using errcode = '22023',
      message = 'A meter''s name is lower-case letters, digits and underscores, starting with a letter, such as data_gb.';
  end if;
  v_cur := coalesce(nullif(btrim(coalesce(p_offer ->> 'currency', '')), ''), v_p.currency, 'USD');
  if not exists (select 1 from public.currencies c where c.code = v_cur) then
    raise exception using errcode = '22023', message = format('%s is not a currency the marketplace knows.', v_cur);
  end if;

  if p_offer is null or coalesce((p_offer ->> 'remove')::boolean, false) then
    delete from public.product_meters pm where pm.product_id = p_product and pm.meter = p_meter and pm.currency = v_cur;
    get diagnostics v_n = row_count;
    return jsonb_build_object('removed', v_n > 0, 'product_id', p_product, 'meter', p_meter, 'currency', v_cur);
  end if;

  v_problems := public.usage_ladder_problems(p_offer);
  if cardinality(v_problems) > 0 then
    raise exception using errcode = '22023', message = array_to_string(v_problems, ' ');
  end if;
  if nullif(btrim(coalesce(p_offer ->> 'label', '')), '') is null or nullif(btrim(coalesce(p_offer ->> 'unit', '')), '') is null then
    raise exception using errcode = '22023', message = 'Give the meter a name buyers read (such as Data) and a unit (such as GB).';
  end if;
  if char_length(btrim(p_offer ->> 'label')) > 60 or char_length(btrim(p_offer ->> 'unit')) > 20 then
    raise exception using errcode = '22023', message = 'A meter''s name is at most 60 characters and its unit at most 20.';
  end if;
  select jsonb_agg(jsonb_build_object('up_to', case when jsonb_typeof(x.t -> 'up_to') = 'number' then x.t -> 'up_to' else 'null'::jsonb end,
                                      'unit_price', (x.t ->> 'unit_price')::numeric) order by x.n)
    into v_tiers
    from jsonb_array_elements(p_offer -> 'tiers') with ordinality x(t, n);

  insert into public.product_meters
    (product_id, meter, label, unit, currency, included_per_unit, included_fixed, tiers, partner_id, set_by, set_at)
  values
    (p_product, p_meter, btrim(p_offer ->> 'label'), btrim(p_offer ->> 'unit'), v_cur,
     coalesce((p_offer ->> 'included_per_unit')::numeric, 0), coalesce((p_offer ->> 'included_fixed')::numeric, 0),
     v_tiers, v_p.partner_id,
     case when v_persona = 'operator' then public.requirement_actor()
          else coalesce((select pt.name from public.partners pt where pt.id = v_p.partner_id), 'Seller') end,
     now())
  on conflict (product_id, meter, currency) do update set
    label = excluded.label, unit = excluded.unit, included_per_unit = excluded.included_per_unit,
    included_fixed = excluded.included_fixed, tiers = excluded.tiers, partner_id = excluded.partner_id,
    set_by = excluded.set_by, set_at = now()
  returning * into v_row;
  return to_jsonb(v_row);
end spm $$;

revoke all on function public.save_product_meter(text, text, jsonb) from public, anon;
grant execute on function public.save_product_meter(text, text, jsonb) to authenticated;

/* The contract: the product's offer in the subscription's currency, copied
   onto it from a month start (this month or later), optionally overridden to
   a negotiated ladder. Operator only. */
create or replace function public.attach_subscription_meter(p_subscription text, p_meter text, p_overrides jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<asm>>
declare
  v_sub      public.enterprise_subscriptions%rowtype;
  v_cur      text;
  v_from     date;
  v_offer    public.product_meters%rowtype;
  v_o        jsonb := coalesce(p_overrides, '{}'::jsonb);
  v_label    text;
  v_unit     text;
  v_tiers    jsonb;
  v_ipu      numeric;
  v_fix      numeric;
  v_problems text[];
  v_row      public.subscription_meters%rowtype;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace attaches a meter to a subscription.';
  end if;
  select * into v_sub from public.enterprise_subscriptions s where s.id = p_subscription;
  if v_sub.id is null then
    raise exception using errcode = '22023', message = format('There is no subscription %s.', coalesce(p_subscription, '(none)'));
  end if;
  if v_sub.status = 'cancelled' then
    raise exception using errcode = '22023', message = format('%s is cancelled, so it takes no new meter.', v_sub.id);
  end if;
  select coalesce(v_sub.currency, ea.currency) into v_cur from public.enterprise_accounts ea where ea.id = v_sub.account_id;
  begin
    v_from := coalesce(nullif(v_o ->> 'effective_from', '')::date, date_trunc('month', current_date)::date);
  exception when others then
    raise exception using errcode = '22023', message = 'The month a meter starts is a date such as 2027-01-01.';
  end;
  if v_from <> date_trunc('month', v_from)::date then
    raise exception using errcode = '22023', message = 'A meter starts on the first day of a month.';
  end if;
  if v_from < date_trunc('month', current_date)::date then
    raise exception using errcode = '22023',
      message = 'A meter starts this month or later. A month already used is corrected, not repriced.';
  end if;
  if v_from < public.usage_billing_from() then
    raise exception using errcode = '22023',
      message = format('Usage is billed from %s.', to_char(public.usage_billing_from(), 'FMMonth YYYY'));
  end if;
  select * into v_offer from public.product_meters pm
   where pm.product_id = v_sub.product_id and pm.meter = p_meter and pm.currency = v_cur;
  v_label := coalesce(nullif(btrim(coalesce(v_o ->> 'label', '')), ''), v_offer.label);
  v_unit := coalesce(nullif(btrim(coalesce(v_o ->> 'unit', '')), ''), v_offer.unit);
  v_tiers := coalesce(v_o -> 'tiers', v_offer.tiers);
  v_ipu := coalesce((v_o ->> 'included_per_unit')::numeric, v_offer.included_per_unit, 0);
  v_fix := coalesce((v_o ->> 'included_fixed')::numeric, v_offer.included_fixed, 0);
  if v_tiers is null or v_label is null or v_unit is null then
    raise exception using errcode = '22023',
      message = format('%s has no %s offer in %s, so give the meter''s name, unit and ladder.', coalesce(v_sub.product_id, v_sub.name), p_meter, v_cur);
  end if;
  if char_length(v_label) > 60 or char_length(v_unit) > 20 then
    raise exception using errcode = '22023', message = 'A meter''s name is at most 60 characters and its unit at most 20.';
  end if;
  if jsonb_typeof(v_o -> 'included_per_unit') not in ('number', 'null') or jsonb_typeof(v_o -> 'included_fixed') not in ('number', 'null') then
    raise exception using errcode = '22023', message = 'An allowance is a number.';
  end if;
  v_problems := public.usage_ladder_problems(jsonb_build_object('tiers', v_tiers, 'included_per_unit', v_ipu, 'included_fixed', v_fix));
  if cardinality(v_problems) > 0 then
    raise exception using errcode = '22023', message = array_to_string(v_problems, ' ');
  end if;
  if p_meter is null or p_meter !~ '^[a-z][a-z0-9_]{0,39}$' then
    raise exception using errcode = '22023', message = 'A meter''s name is lower-case letters, digits and underscores.';
  end if;

  insert into public.subscription_meters
    (subscription_id, meter, label, unit, included_per_unit, included_fixed, tiers, effective_from,
     partner_id, account_id, product_meter_id, set_by, set_at)
  values
    (v_sub.id, p_meter, v_label, v_unit, v_ipu, v_fix, v_tiers, v_from,
     v_sub.partner_id, v_sub.account_id, v_offer.id, public.requirement_actor(), now())
  on conflict (subscription_id, meter, effective_from) do update set
    label = excluded.label, unit = excluded.unit, included_per_unit = excluded.included_per_unit,
    included_fixed = excluded.included_fixed, tiers = excluded.tiers, product_meter_id = excluded.product_meter_id,
    set_by = excluded.set_by, set_at = now()
  returning * into v_row;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-S32-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     'Marketplace operations', 'Meter attached to a subscription', v_sub.id, 'Finance', 'info', null,
     format('%s (%s) from %s', p_meter, v_label, to_char(v_from, 'Mon YYYY')), 'success');

  return to_jsonb(v_row) || jsonb_build_object('currency', v_cur);
end asm $$;

revoke all on function public.attach_subscription_meter(text, text, jsonb) from public, anon;
grant execute on function public.attach_subscription_meter(text, text, jsonb) to authenticated;

/* Usage in. Each record is answered on its own (accepted, duplicate or
   refused, with why); a bad record never fails the batch. One log row a call. */
create or replace function public.record_usage(p_records jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rec>>
declare
  v_persona text := public.current_persona();
  v_role    text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  v_source  text;
  v_partner text;
  v_actor   text;
  v_floor   date := public.usage_billing_from();
  v_prev    date := (date_trunc('month', current_date) - interval '1 month')::date;
  v_e       jsonb;
  v_i       integer := 0;
  v_ext     text;
  v_sub_id  text;
  v_meter   text;
  v_on      date;
  v_qty     numeric;
  v_corr    uuid;
  v_reason  text;
  v_sub     public.enterprise_subscriptions%rowtype;
  v_orig    public.usage_records%rowtype;
  v_same    public.usage_records%rowtype;
  v_why     text;
  v_id      uuid;
  v_late    boolean;
  v_out     jsonb := '[]'::jsonb;
  v_refused jsonb := '[]'::jsonb;
  n_acc     integer := 0;
  n_dup     integer := 0;
  n_ref     integer := 0;
  v_log     uuid;
  v_parts   text[] := array[]::text[];
  v_logp    text;
begin
  if v_role = 'service_role' then
    v_source := 'integration';
    v_actor := 'Integration';
  elsif v_persona = 'operator' or public.is_scheduler() then
    v_source := 'operator';
    v_actor := public.requirement_actor();
  elsif v_persona = 'partner' and public.current_partner_id() is not null then
    v_source := 'seller';
    v_partner := public.current_partner_id();
    select pt.name into v_actor from public.partners pt where pt.id = v_partner;
    v_actor := coalesce(v_actor, v_partner);
  else
    raise exception using errcode = '42501',
      message = 'Only a subscription''s seller, the marketplace or its integration records usage.';
  end if;
  if p_records is null or jsonb_typeof(p_records) <> 'array' then
    raise exception using errcode = '22023', message = 'Send the records as a list.';
  end if;
  if jsonb_array_length(p_records) > 1000 then
    raise exception using errcode = '22023', message = 'At most 1000 records can be sent at once. Split the batch.';
  end if;

  for v_e in select x.value from jsonb_array_elements(p_records) with ordinality x(value, n) order by x.n loop
    v_i := v_i + 1;
    v_why := null; v_id := null; v_late := false; v_corr := null; v_on := null; v_qty := null;
    v_ext := null; v_sub_id := null; v_meter := null; v_reason := null;
    if jsonb_typeof(v_e) <> 'object' then
      v_why := 'This is not a record.';
    else
      v_ext := nullif(btrim(coalesce(v_e ->> 'external_id', '')), '');
      v_sub_id := nullif(btrim(coalesce(v_e ->> 'subscription_id', '')), '');
      v_meter := nullif(btrim(coalesce(v_e ->> 'meter', '')), '');
      v_reason := nullif(btrim(coalesce(v_e ->> 'reason', '')), '');
      begin
        v_corr := nullif(v_e ->> 'corrects', '')::uuid;
      exception when others then
        v_why := 'The record to correct is not a record id.';
      end;
      begin
        v_on := nullif(v_e ->> 'occurred_on', '')::date;
      exception when others then
        v_why := coalesce(v_why, 'The date is not a date.');
      end;
      begin
        v_qty := nullif(v_e ->> 'quantity', '')::numeric;
      exception when others then
        v_why := coalesce(v_why, 'The quantity is not a number.');
      end;
    end if;

    if v_why is null and v_ext is null then
      v_why := 'Every record needs an external id, so that sending it twice is harmless.';
    end if;
    if v_why is null and char_length(v_ext) > 200 then
      v_why := 'An external id is at most 200 characters.';
    end if;
    if v_why is null and v_reason is not null and char_length(v_reason) > 500 then
      v_why := 'A reason is at most 500 characters.';
    end if;
    if v_why is null and v_meter is not null and char_length(v_meter) > 40 then
      v_why := 'A meter''s name is at most 40 characters.';
    end if;
    if v_why is null and v_corr is not null then
      select * into v_orig from public.usage_records r where r.id = v_corr;
      if v_orig.id is null then
        v_why := format('There is no record %s to correct.', v_corr);
      elsif v_sub_id is not null and v_sub_id <> v_orig.subscription_id then
        v_why := 'A correction is for the same subscription as the record it corrects.';
      elsif v_meter is not null and v_meter <> v_orig.meter then
        v_why := 'A correction is for the same meter as the record it corrects.';
      elsif v_on is not null and v_on <> v_orig.occurred_on then
        v_why := 'A correction replaces the record for the same day. Send usage for another day as a new record.';
      else
        v_sub_id := v_orig.subscription_id;
        v_meter := v_orig.meter;
        v_on := v_orig.occurred_on;
      end if;
    end if;
    if v_why is null then
      select * into v_sub from public.enterprise_subscriptions s where s.id = v_sub_id;
      if v_sub.id is null then
        v_why := format('There is no subscription %s.', coalesce(v_sub_id, '(none given)'));
      elsif v_source = 'seller' and v_sub.partner_id is distinct from v_partner then
        v_why := format('%s is not one of your subscriptions.', v_sub.id);
      end if;
      if v_sub.id is not null and v_sub.partner_id is not null and not (v_sub.partner_id = any (v_parts)) then
        v_parts := v_parts || v_sub.partner_id;
      end if;
    end if;
    if v_why is null and v_meter is null then
      v_why := 'Name the meter.';
    end if;
    if v_why is null then
      if v_qty is null then
        v_why := 'Give a quantity.';
      elsif v_qty = 'NaN'::numeric or v_qty >= 1e12 or v_qty <= -1e12 then
        v_why := 'A quantity is a number below 1,000,000,000,000.';
      elsif v_qty < 0 then
        v_why := 'A quantity cannot be negative. Send a correction to lower one.';
      end if;
    end if;
    if v_why is null then
      if v_on is null then
        v_why := 'Give the day the usage happened.';
      elsif v_on > current_date then
        v_why := format('%s is in the future.', v_on);
      elsif v_on < v_sub.started then
        v_why := format('%s is before %s started on %s.', v_on, v_sub.id, v_sub.started);
      elsif v_on < v_floor then
        v_why := format('Usage is billed from %s, and %s is before that.', to_char(v_floor, 'FMMonth YYYY'), v_on);
      elsif v_source <> 'operator' and v_on < v_prev then
        v_why := format('Usage for %s is older than last month, so only the marketplace can record it. Ask the operator.',
                        to_char(v_on, 'Mon YYYY'));
      end if;
    end if;
    if v_why is null and not exists (select 1 from public.subscription_meters m
                                      where m.subscription_id = v_sub.id and m.meter = v_meter
                                        and m.effective_from <= date_trunc('month', v_on)::date) then
      v_why := format('%s has no meter %s in %s.', v_sub.id, v_meter, to_char(v_on, 'Mon YYYY'));
    end if;
    if v_why is null then
      select * into v_same from public.usage_records r where r.subscription_id = v_sub.id and r.external_id = v_ext;
      if v_same.id is not null then
        if v_same.meter = v_meter and v_same.occurred_on = v_on and v_same.quantity = round(v_qty, 6)
           and v_same.corrects is not distinct from v_corr then
          n_dup := n_dup + 1;
          v_out := v_out || jsonb_build_object('index', v_i, 'external_id', v_ext, 'status', 'duplicate', 'id', v_same.id);
          continue;
        end if;
        v_why := 'This external id was already recorded with a different quantity. Send a correction.';
      end if;
    end if;
    if v_why is null and v_corr is not null then
      if v_reason is null then
        v_why := 'A correction needs a reason.';
      elsif exists (select 1 from public.usage_records r where r.corrects = v_corr) then
        v_why := 'That record was already corrected. Correct the latest correction instead.';
      end if;
    end if;
    if v_why is null then
      begin
        insert into public.usage_records
          (subscription_id, meter, occurred_on, quantity, external_id, source, recorded_by, corrects, reason)
        values
          (v_sub.id, v_meter, v_on, round(v_qty, 6), v_ext, v_source, v_actor, v_corr, v_reason)
        returning id, late into v_id, v_late;
      exception when unique_violation then
        v_why := 'This record was sent twice at once, or the record it corrects was corrected meanwhile. Send it again.';
      when others then
        /* Never fail the batch: anything else is this record's refusal. */
        v_why := format('This record could not be written: %s', sqlerrm);
      end;
    end if;

    if v_why is null then
      n_acc := n_acc + 1;
      v_out := v_out || jsonb_build_object('index', v_i, 'external_id', v_ext, 'status', 'accepted', 'id', v_id,
                                           'billed_next_month', v_late);
    else
      n_ref := n_ref + 1;
      v_out := v_out || jsonb_build_object('index', v_i, 'external_id', v_ext, 'status', 'refused', 'reason', v_why);
      if jsonb_array_length(v_refused) < 50 then
        v_refused := v_refused || jsonb_build_object('index', v_i, 'external_id', v_ext, 'subscription_id', v_sub_id, 'reason', v_why);
      end if;
    end if;
  end loop;

  /* A relayed batch (the integration) is the seller's when every record in it
     named one seller's subscriptions, so their Ingest log shows it. */
  v_logp := v_partner;
  if v_source = 'integration' and cardinality(v_parts) = 1 then
    v_logp := v_parts[1];
  end if;
  insert into public.usage_ingest_log (called_by, source, partner_id, received, accepted, duplicate, refused, refusals)
  values (v_actor, v_source, v_logp, v_i, n_acc, n_dup, n_ref, v_refused)
  returning id into v_log;

  return jsonb_build_object('accepted', n_acc, 'duplicate', n_dup, 'refused', n_ref, 'results', v_out, 'log_id', v_log);
end rec $$;

revoke all on function public.record_usage(jsonb) from public, anon;
grant execute on function public.record_usage(jsonb) to authenticated, service_role;

/* The one way a record leaves: the operator removing a test record, audited.
   A record that has been corrected goes after its correction; one in a month
   already invoiced is corrected instead. */
create or replace function public.purge_usage_record(p_id uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<pur>>
declare
  v_r public.usage_records%rowtype;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace removes a test record.';
  end if;
  if nullif(btrim(coalesce(p_reason, '')), '') is null then
    raise exception using errcode = '22023', message = 'Say why this record is being removed.';
  end if;
  select * into v_r from public.usage_records r where r.id = p_id;
  if v_r.id is null then
    raise exception using errcode = '22023', message = format('There is no record %s.', p_id);
  end if;
  if exists (select 1 from public.usage_records r where r.corrects = p_id) then
    raise exception using errcode = '22023', message = 'This record has been corrected. Remove its correction first.';
  end if;
  if exists (select 1 from public.usage_charges c
              where c.subscription_id = v_r.subscription_id and c.meter = v_r.meter
                and c.covers_month = date_trunc('month', v_r.occurred_on)::date and c.state = 'invoiced') then
    raise exception using errcode = '22023', message = 'This record''s month is invoiced. Send a correction instead.';
  end if;
  perform set_config('usage.purge', p_id::text, true);
  delete from public.usage_records r where r.id = p_id;
  perform set_config('usage.purge', '', true);
  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-S32-' || replace(gen_random_uuid()::text, '-', ''), now(), public.requirement_actor(),
     'Marketplace operations', 'Test usage record removed', v_r.subscription_id, 'Finance', 'warning',
     format('%s %s %s on %s (%s)', v_r.external_id, v_r.quantity, v_r.meter, v_r.occurred_on, v_r.id),
     btrim(p_reason), 'success');
  return jsonb_build_object('removed', p_id);
end pur $$;

revoke all on function public.purge_usage_record(uuid, text) from public, anon;
grant execute on function public.purge_usage_record(uuid, text) to authenticated;

/* Running usage this month, worked out on read and never stored: an estimate
   written down gets mistaken for a bill. Runs as its caller, so RLS (and spec
   31's unit scope) decides which subscriptions it sees. */
create or replace function public.usage_to_date(p_subscription text)
returns table (meter text, label text, unit text, currency text, used numeric, included numeric,
               billable numeric, estimate numeric, breakdown jsonb, last_received timestamptz, records bigint)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<utd>>
declare
  v_month date := date_trunc('month', current_date)::date;
begin
  return query
    select m.meter, m.label, m.unit, coalesce(s.currency, ea.currency),
           (r.x ->> 'used')::numeric, (r.x ->> 'included')::numeric, (r.x ->> 'billable')::numeric,
           (r.x ->> 'amount')::numeric, r.x -> 'breakdown', q.last_at, q.n
      from public.enterprise_subscriptions s
      join public.enterprise_accounts ea on ea.id = s.account_id
     cross join lateral (
       select distinct on (sm.meter) sm.meter, sm.label, sm.unit, sm.included_per_unit, sm.included_fixed, sm.tiers
         from public.subscription_meters sm
        where sm.subscription_id = s.id and sm.effective_from <= v_month
        order by sm.meter, sm.effective_from desc) m
     cross join lateral (
       select coalesce(sum(u.quantity) filter (where c.id is null), 0) as qty, max(u.recorded_at) as last_at, count(u.id) as n
         from public.usage_records u
         left join public.usage_records c on c.corrects = u.id
        where u.subscription_id = s.id and u.meter = m.meter
          and u.occurred_on >= v_month and u.occurred_on < (v_month + interval '1 month')::date) q
     cross join lateral (
       select public.rate_ladder(q.qty, m.included_per_unit * s.quantity + m.included_fixed, m.tiers) as x) r
     where s.id = p_subscription
     order by m.meter;
end utd $$;

revoke all on function public.usage_to_date(text) from public, anon;
grant execute on function public.usage_to_date(text) to authenticated;

/* ========================================================= 7. rating === */

/* The night's `usage` job. Closing: every month from usage billing's start to
   last month gets one `usage` charge per meter in force on a billable
   subscription (zero included). Re-rating: a pending charge is restated in
   place; an invoiced month gets an `adjustment` for the difference between
   the month re-rated (its ladder, its allowance as rated) and everything
   already charged for it, restating a pending adjustment rather than adding
   a second. Never touches an invoiced charge. Idempotent. A fault on one
   meter is skipped and named; the rest go on. */
create or replace function public.rate_usage(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<ru>>
declare
  v_last    date;
  v_from    date := public.usage_billing_from();
  v_m       date;
  u         record;
  c         record;
  v_r       jsonb;
  v_sub     public.enterprise_subscriptions%rowtype;
  v_meter   public.subscription_meters%rowtype;
  v_pend    public.usage_charges%rowtype;
  v_company text;
  v_used    numeric;
  v_charged numeric;
  v_prevq   numeric;
  v_diff    numeric;
  n_rated   integer := 0;
  n_rest    integer := 0;
  n_adj     integer := 0;
  skips     jsonb := '[]'::jsonb;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the schedule, or the marketplace, rates usage.';
  end if;
  if p_as_of is null or p_as_of > current_date then
    raise exception 'Usage cannot be rated as of %. A month that has not ended has not been used.',
      coalesce(p_as_of::text, 'no date');
  end if;
  v_last := (date_trunc('month', p_as_of) - interval '1 month')::date;

  /* Closing. */
  if v_last >= v_from then
    for v_m in select g::date from generate_series(v_from::timestamp, v_last::timestamp, interval '1 month') g loop
      for u in select x.subscription_id, x.meter, x.account_id, x.currency
                 from public.usage_unrated(v_m) x order by x.subscription_id, x.meter loop
        begin
          select * into v_sub from public.enterprise_subscriptions s where s.id = u.subscription_id;
          select * into v_meter from public.usage_meter_on(u.subscription_id, u.meter, v_m);
          select ea.company into v_company from public.enterprise_accounts ea where ea.id = v_sub.account_id;
          v_used := public.usage_effective_quantity(u.subscription_id, u.meter, v_m);
          v_r := public.rate_ladder(v_used, v_meter.included_per_unit * v_sub.quantity + v_meter.included_fixed, v_meter.tiers);
          insert into public.usage_charges
            (subscription_id, meter, covers_month, kind, state, quantity, included, billable, amount, quantity_delta,
             breakdown, currency, label, unit, account_id, partner_id, subscription_name, seller, company)
          values
            (u.subscription_id, u.meter, v_m, 'usage', 'pending', (v_r ->> 'used')::numeric, (v_r ->> 'included')::numeric,
             (v_r ->> 'billable')::numeric, (v_r ->> 'amount')::numeric, (v_r ->> 'used')::numeric,
             v_r -> 'breakdown', u.currency, v_meter.label, v_meter.unit, v_sub.account_id, v_sub.partner_id,
             v_sub.name, v_sub.seller, v_company);
          n_rated := n_rated + 1;
        exception when others then
          skips := skips || jsonb_build_object('subscription', u.subscription_id, 'meter', u.meter,
                                               'month', to_char(v_m, 'Mon YYYY'), 'reason', sqlerrm);
        end;
      end loop;
    end loop;
  end if;

  /* Re-rating. */
  for c in
    select x.id, x.subscription_id, x.meter, x.covers_month, x.state, x.included, x.quantity, x.amount,
           x.currency, x.label, x.unit, x.account_id, x.partner_id, x.subscription_name, x.seller, x.company
      from public.usage_charges x
     where x.kind = 'usage'
     order by x.subscription_id, x.meter, x.covers_month
  loop
    begin
      select * into v_meter from public.usage_meter_on(c.subscription_id, c.meter, c.covers_month);
      v_used := public.usage_effective_quantity(c.subscription_id, c.meter, c.covers_month);
      v_r := public.rate_ladder(v_used, c.included, v_meter.tiers);
      if c.state = 'pending' then
        if (v_r ->> 'used')::numeric is distinct from c.quantity or (v_r ->> 'amount')::numeric is distinct from c.amount then
          update public.usage_charges x
             set quantity = (ru.v_r ->> 'used')::numeric, billable = (ru.v_r ->> 'billable')::numeric,
                 amount = (ru.v_r ->> 'amount')::numeric, quantity_delta = (ru.v_r ->> 'used')::numeric,
                 breakdown = ru.v_r -> 'breakdown', restated_at = now()
           where x.id = c.id;
          n_rest := n_rest + 1;
        end if;
        continue;
      end if;
      select coalesce(sum(x.amount), 0) into v_charged
        from public.usage_charges x
       where x.subscription_id = c.subscription_id and x.meter = c.meter and x.covers_month = c.covers_month;
      v_diff := (v_r ->> 'amount')::numeric - v_charged;
      continue when v_diff = 0;
      select x.quantity into v_prevq
        from public.usage_charges x
       where x.subscription_id = c.subscription_id and x.meter = c.meter and x.covers_month = c.covers_month
         and x.state = 'invoiced'
       order by x.rated_at desc, x.id desc limit 1;
      select * into v_pend
        from public.usage_charges x
       where x.subscription_id = c.subscription_id and x.meter = c.meter and x.covers_month = c.covers_month
         and x.kind = 'adjustment' and x.state = 'pending'
       order by x.rated_at desc, x.id desc limit 1;
      if v_pend.id is not null then
        if v_pend.amount + v_diff = 0 then
          delete from public.usage_charges x where x.id = v_pend.id;
        else
          update public.usage_charges x
             set amount = x.amount + ru.v_diff, quantity = (ru.v_r ->> 'used')::numeric,
                 billable = (ru.v_r ->> 'billable')::numeric,
                 quantity_delta = (ru.v_r ->> 'used')::numeric - coalesce(ru.v_prevq, 0),
                 breakdown = ru.v_r -> 'breakdown', restated_at = now()
           where x.id = v_pend.id;
        end if;
        n_rest := n_rest + 1;
      else
        insert into public.usage_charges
          (subscription_id, meter, covers_month, kind, state, quantity, included, billable, amount, quantity_delta,
           breakdown, currency, label, unit, account_id, partner_id, subscription_name, seller, company)
        values
          (c.subscription_id, c.meter, c.covers_month, 'adjustment', 'pending', (v_r ->> 'used')::numeric, c.included,
           (v_r ->> 'billable')::numeric, v_diff, (v_r ->> 'used')::numeric - coalesce(v_prevq, 0),
           v_r -> 'breakdown', c.currency, c.label, c.unit, c.account_id, c.partner_id,
           c.subscription_name, c.seller, c.company);
        n_adj := n_adj + 1;
      end if;
    exception when others then
      skips := skips || jsonb_build_object('subscription', c.subscription_id, 'meter', c.meter,
                                           'month', to_char(c.covers_month, 'Mon YYYY'), 'reason', sqlerrm);
    end;
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'month', to_char(v_last, 'Mon YYYY'), 'rated', n_rated,
                            'restated', n_rest, 'adjustments', n_adj, 'skipped', skips);
end ru $$;

comment on function public.rate_usage(date) is
  'The night''s "usage" job (before "invoices"): one usage charge per meter for each month ended, restated while pending, and an adjustment for the difference once invoiced. Spec 32.';

revoke all on function public.rate_usage(date) from public, anon, authenticated;

/* ====================================================== 8. invoicing === */

/* `subscription_billed_for`, copied from 20261128100000 (its latest
   definition). Changed only: a usage or credit line (spec 32, it carries a
   usage charge) does not count as the subscription's month being billed, so
   a usage line never stops a flat month being billed. */
create or replace function public.subscription_billed_for(p_sub text, p_month date)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1
      from public.enterprise_invoice_lines l
      join public.enterprise_invoices i on i.id = l.invoice_id
     where l.subscription_id = p_sub
       and ((l.covers_month = p_month and l.usage_charge_id is null)
            or (l.covers_month is null and i.kind = 'recurring' and i.period = to_char(p_month, 'Mon YYYY'))))
$$;

revoke all on function public.subscription_billed_for(text, date) from public, anon, authenticated;

/* `close_subscription_invoice`, copied from 20261128100000 (its latest
   definition). Changed only: `subscription` lines go in `recurring` and the
   rest (usage and credit lines, spec 32) in `oneoff`. An invoice with no usage
   has only subscription lines, so it reads exactly as before (oneoff 0). */
create or replace function public.close_subscription_invoice(p_id text, p_rate numeric)
returns void language plpgsql security definer set search_path = public as $$
<<ci>>
declare
  v_net numeric;
  v_rec numeric;
begin
  select coalesce(sum(l.amount), 0), coalesce(sum(l.amount) filter (where l.kind = 'subscription'), 0)
    into v_net, v_rec
    from public.enterprise_invoice_lines l where l.invoice_id = p_id;
  update public.enterprise_invoices i
     set recurring = ci.v_rec, oneoff = ci.v_net - ci.v_rec,
         tax = round(ci.v_net * p_rate / 100, 2), total = ci.v_net + round(ci.v_net * p_rate / 100, 2)
   where i.id = p_id;
end $$;

revoke all on function public.close_subscription_invoice(text, numeric) from public, anon, authenticated;

/* `bill_account_subscriptions`, copied from 20261128100000 (its latest
   definition; spec 30's due-date change is inside open_subscription_invoice,
   20261217100000). Changed in four places only (spec 32 decision 6):
     1. the loop also takes account-currencies with pending usage charges;
     2. "already billed" counts pending charges, and a month whose usage is
        not rated yet is skipped ("Usage for <Mon YYYY> is not rated yet")
        on the first two nights and raised flat on the third (`usage_held`);
     3. after the part-month lines, every pending charge up to the billed
        month: usage and positive adjustments as `usage` lines, negative
        adjustments as `credit` lines applied only down to a net of 0;
     4. the result gains `usage_lines`, `credit_lines` and `usage_held`.
   And (fix round 1): an invoice that carries usage or credit lines and comes
   to 0.00 is marked paid on issue, so nothing chases it. -S2 invoices carry
   flat lines only, and a flat invoice is left as before. */
create or replace function public.bill_account_subscriptions(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<bs>>
declare
  v_period date := (date_trunc('month', p_as_of) - interval '1 month')::date;
  v_last   date := (date_trunc('month', p_as_of) - interval '1 day')::date;
  g        record;
  k        record;
  c        record;
  v_id     text;
  v_h      jsonb;
  v_rate   numeric;
  v_n      integer;
  n_inv    integer := 0;
  n_subs   integer := 0;
  n_s2     integer := 0;
  n_part   integer := 0;
  skips    jsonb := '[]'::jsonb;
  v_unrated boolean;
  v_sort   integer;
  v_k      integer;
  v_lid    text;
  v_net    numeric;
  v_apply  numeric;
  v_desc   text;
  n_usage  integer := 0;
  n_credit integer := 0;
  v_held   jsonb := '[]'::jsonb;
  v_nuc    integer := 0;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the schedule, or the marketplace, bills subscriptions.';
  end if;
  if p_as_of is null or p_as_of > current_date then
    raise exception 'A subscription invoice cannot be raised on %. A month that has not ended has not been used.',
      coalesce(p_as_of::text, 'no date');
  end if;

  /* Months before August 2026 are on file already. */
  if v_period < date '2026-08-01' then
    return jsonb_build_object('ran_on', p_as_of, 'period', to_char(v_period, 'Mon YYYY'),
                              'invoices', 0, 'subscriptions', 0, 'supplementary', 0, 'part_months', 0,
                              'skipped', skips);
  end if;

  for g in
    select x.account_id, x.currency from (
      select s.account_id, coalesce(s.currency, ea.currency) as currency
        from public.enterprise_subscriptions s
        join public.enterprise_accounts ea on ea.id = s.account_id
       where s.status in ('active', 'suspended') and s.started <= bs.v_last
      /* Spec 32 (1): pending usage charges, so a cancelled subscription's last
         month still reaches an invoice. */
      union
      select uc.account_id, uc.currency
        from public.usage_charges uc
       where uc.state = 'pending' and uc.covers_month <= bs.v_period
    ) x
     group by x.account_id, x.currency
     order by x.account_id, x.currency
  loop
    v_id := format('INV-%s-%s-%s-S', replace(g.account_id, 'ENT-', ''), to_char(v_period, 'YYYYMM'), g.currency);
    if exists (select 1 from public.enterprise_invoices i where i.id = v_id) then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('%s is already raised for %s.', v_id, to_char(v_period, 'Mon YYYY')));
      continue;
    end if;
    /* A back-dated run: the month already has its supplementary invoice. */
    if exists (select 1 from public.enterprise_invoices i where i.id = v_id || '2') then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('%s2 is already raised for %s.', v_id, to_char(v_period, 'Mon YYYY')));
      continue;
    end if;
    /* Spec 32 (2): pending usage charges count too. */
    if not exists (select 1 from public.enterprise_subscriptions s
                     join public.enterprise_accounts ea on ea.id = s.account_id
                    where s.account_id = g.account_id and coalesce(s.currency, ea.currency) = g.currency
                      and s.status in ('active', 'suspended') and s.started <= bs.v_last
                      and not public.subscription_billed_for(s.id, bs.v_period))
       and not exists (select 1 from public.usage_charges uc
                        where uc.account_id = g.account_id and uc.currency = g.currency
                          and uc.state = 'pending' and uc.covers_month <= bs.v_period) then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('Every subscription is already billed for %s.', to_char(v_period, 'Mon YYYY')));
      continue;
    end if;
    /* Spec 32 (2): usage not rated yet holds the invoice for two nights; on
       the third it is raised with the flat charges only, and the usage follows
       on the next invoice once it is rated. */
    v_unrated := exists (select 1 from public.usage_unrated(bs.v_period) ur
                          where ur.account_id = g.account_id and ur.currency = g.currency);
    if v_unrated and p_as_of < (bs.v_period + interval '1 month' + interval '2 days')::date then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'reason', format('Usage for %s is not rated yet.', to_char(v_period, 'Mon YYYY')));
      continue;
    end if;
    if v_unrated then
      v_held := v_held || jsonb_build_object('account', g.account_id, 'currency', g.currency,
        'month', to_char(v_period, 'Mon YYYY'),
        'note', 'Raised with the flat charges only on the third night; the usage follows on the next invoice once it is rated.');
    end if;

    v_h := public.open_subscription_invoice(g.account_id, g.currency, v_period, p_as_of, v_id, false);
    if v_h ? 'skip' then
      skips := skips || jsonb_build_object('account', g.account_id, 'currency', g.currency, 'reason', v_h ->> 'skip');
      continue;
    end if;
    v_rate := (v_h ->> 'rate')::numeric;

    /* One line per subscription, its monthly amount net. */
    insert into public.enterprise_invoice_lines
      (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
       requisition_id, quantity, unit_price, amount, sort_order, vertical, covers_month)
    select format('%s-L%s', v_id, x.n), v_id, 'subscription', x.name, x.seller, x.partner_id,
           x.cost_centre, x.id, null, x.quantity, x.unit_price, x.monthly, x.n, x.vertical, bs.v_period
      from (
        select s.id, s.name, s.seller, s.partner_id, s.cost_centre, s.quantity, s.unit_price, s.monthly, s.vertical,
               row_number() over (order by s.sort_order, s.started, s.id) as n
          from public.enterprise_subscriptions s
          join public.enterprise_accounts ea on ea.id = s.account_id
         where s.account_id = g.account_id and coalesce(s.currency, ea.currency) = g.currency
           and s.status in ('active', 'suspended') and s.started <= bs.v_last
           and not public.subscription_billed_for(s.id, bs.v_period)
      ) x;
    get diagnostics v_n = row_count;
    n_subs := n_subs + v_n;

    /* Part months (4): the month before, when its subscription invoice (-S
       or -S2) was raised without this subscription. Pro rata by days from
       the day it started (the unit price rounded, times the quantity, so the
       line is exact); a whole month missed is the whole month. An older
       missed month is not billed automatically. */
    insert into public.enterprise_invoice_lines
      (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
       requisition_id, quantity, unit_price, amount, sort_order, vertical, covers_month)
    select format('%s-P%s', v_id, y.n), v_id, 'subscription',
           case when y.days = y.dim
                then format('%s — Month not billed at the time: %s', y.name, to_char(y.month, 'Mon YYYY'))
                else format('%s — Part month %s–%s %s', y.name, to_char(y.first_day, 'FMDD'),
                            to_char(y.last_day, 'FMDD'), to_char(y.month, 'Mon YYYY')) end,
           y.seller, y.partner_id, y.cost_centre, y.id, null, y.quantity,
           round(y.unit_price * y.days / y.dim, 2), round(y.unit_price * y.days / y.dim, 2) * y.quantity,
           v_n + y.n, y.vertical, y.month
      from (
        select z.*, (z.last_day - z.first_day + 1) as days,
               extract(day from z.last_day)::integer as dim,
               row_number() over (order by z.month, z.sort_order, z.started, z.id) as n
          from (
            select s.id, s.name, s.seller, s.partner_id, s.cost_centre, s.quantity, s.unit_price, s.monthly,
                   s.vertical, s.sort_order, s.started, mo.m::date as month,
                   greatest(s.started, mo.m::date) as first_day,
                   (mo.m + interval '1 month' - interval '1 day')::date as last_day
              from public.enterprise_subscriptions s
              join public.enterprise_accounts ea on ea.id = s.account_id
             cross join lateral generate_series(
                     greatest(date_trunc('month', s.started)::date, date '2026-08-01',
                              (bs.v_period - interval '1 month')::date)::timestamp,
                     (bs.v_period - interval '1 month')::timestamp,
                     interval '1 month') mo(m)
             where s.account_id = g.account_id and coalesce(s.currency, ea.currency) = g.currency
               and s.status in ('active', 'suspended')
          ) z
         where exists (select 1 from public.enterprise_invoices i
                        where i.id in (format('INV-%s-%s-%s-S', replace(g.account_id, 'ENT-', ''), to_char(z.month, 'YYYYMM'), g.currency),
                                       format('INV-%s-%s-%s-S2', replace(g.account_id, 'ENT-', ''), to_char(z.month, 'YYYYMM'), g.currency)))
           and not public.subscription_billed_for(z.id, z.month)
      ) y;
    get diagnostics v_n = row_count;
    n_part := n_part + v_n;

    /* Spec 32 (3): the pending usage charges, up to the billed month. */
    select coalesce(max(l.sort_order), 0) into v_sort from public.enterprise_invoice_lines l where l.invoice_id = v_id;
    v_k := 0;
    for c in
      select uc.id, uc.kind, uc.subscription_id, uc.covers_month, uc.quantity, uc.included, uc.billable,
             uc.quantity_delta, uc.amount, uc.breakdown, uc.label, uc.unit, uc.partner_id,
             coalesce(uc.subscription_name, s.name) as sub_name, coalesce(uc.seller, s.seller) as seller,
             s.cost_centre, s.vertical, uc.split_from
        from public.usage_charges uc
        join public.enterprise_subscriptions s on s.id = uc.subscription_id
       where uc.account_id = g.account_id and uc.currency = g.currency
         and uc.state = 'pending' and uc.covers_month <= bs.v_period and uc.amount >= 0
       order by uc.covers_month, s.sort_order, s.started, uc.subscription_id, uc.meter, uc.kind desc, uc.rated_at, uc.id
    loop
      v_k := v_k + 1;
      v_lid := format('%s-U%s', v_id, v_k);
      insert into public.enterprise_invoice_lines
        (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
         requisition_id, quantity, unit_price, amount, sort_order, vertical, covers_month, usage_charge_id)
      values
        (v_lid, v_id, 'usage',
         public.usage_charge_text(c.kind, c.sub_name, c.label, c.unit, c.covers_month, c.quantity, c.included,
                                  c.billable, c.quantity_delta, c.amount, c.breakdown),
         c.seller, c.partner_id, c.cost_centre, c.subscription_id, null, null, null, c.amount, v_sort + v_k,
         c.vertical, c.covers_month, c.id);
      update public.usage_charges x set state = 'invoiced', invoice_id = bs.v_id, invoice_line_id = bs.v_lid
       where x.id = c.id;
      n_usage := n_usage + 1;
    end loop;

    /* Credits, never below a net of 0: the rest is split off and waits. */
    select coalesce(sum(l.amount), 0) into v_net from public.enterprise_invoice_lines l where l.invoice_id = v_id;
    v_sort := v_sort + v_k;
    v_k := 0;
    for c in
      select uc.id, uc.kind, uc.subscription_id, uc.meter, uc.covers_month, uc.quantity, uc.included, uc.billable,
             uc.quantity_delta, uc.amount, uc.breakdown, uc.currency, uc.label, uc.unit, uc.account_id, uc.partner_id,
             uc.subscription_name, uc.seller as charge_seller, uc.company,
             coalesce(uc.subscription_name, s.name) as sub_name, coalesce(uc.seller, s.seller) as seller,
             s.cost_centre, s.vertical, uc.split_from
        from public.usage_charges uc
        join public.enterprise_subscriptions s on s.id = uc.subscription_id
       where uc.account_id = g.account_id and uc.currency = g.currency
         and uc.state = 'pending' and uc.covers_month <= bs.v_period and uc.amount < 0
       order by uc.covers_month, uc.subscription_id, uc.meter, uc.rated_at, uc.id
    loop
      exit when v_net <= 0;
      v_apply := least(-c.amount, v_net);
      v_k := v_k + 1;
      v_lid := format('%s-C%s', v_id, v_k);
      v_desc := public.usage_charge_text(c.kind, c.sub_name, c.label, c.unit, c.covers_month, c.quantity, c.included,
                                         c.billable, c.quantity_delta, c.amount, c.breakdown);
      if c.split_from is not null then
        v_desc := v_desc || ' (the rest of a credit carried from an earlier invoice)';
      end if;
      if v_apply < -c.amount then
        v_desc := v_desc || format(' (%s of %s applied; the rest follows on the next invoice)',
                                   to_char(v_apply, 'FM999999999990.00'), to_char(-c.amount, 'FM999999999990.00'));
        insert into public.usage_charges
          (subscription_id, meter, covers_month, kind, state, quantity, included, billable, amount, quantity_delta,
           breakdown, currency, label, unit, account_id, partner_id, subscription_name, seller, company, split_from, note)
        values
          (c.subscription_id, c.meter, c.covers_month, 'adjustment', 'pending', c.quantity, c.included, c.billable,
           c.amount + v_apply, c.quantity_delta, c.breakdown, c.currency, c.label, c.unit, c.account_id, c.partner_id,
           c.subscription_name, c.charge_seller, c.company, c.id,
           format('The rest of a credit; %s was applied on %s.', to_char(v_apply, 'FM999999999990.00'), v_id));
      end if;
      insert into public.enterprise_invoice_lines
        (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
         requisition_id, quantity, unit_price, amount, sort_order, vertical, covers_month, usage_charge_id)
      values
        (v_lid, v_id, 'credit', v_desc, c.seller, c.partner_id, c.cost_centre, c.subscription_id,
         null, null, null, -v_apply, v_sort + v_k, c.vertical, c.covers_month, c.id);
      update public.usage_charges x
         set amount = -bs.v_apply, state = 'invoiced', invoice_id = bs.v_id, invoice_line_id = bs.v_lid
       where x.id = c.id;
      v_net := v_net - v_apply;
      n_credit := n_credit + 1;
    end loop;

    perform public.close_subscription_invoice(v_id, v_rate);
    if n_usage + n_credit > v_nuc then
      update public.enterprise_invoices i set status = 'paid', paid_on = i.issued
       where i.id = bs.v_id and i.total = 0 and i.status = 'open';
    end if;
    v_nuc := n_usage + n_credit;
    n_inv := n_inv + 1;
  end loop;

  /* Supplementary invoices (5): the month before, from August 2026, with a
     subscription billable in it and no subscription invoice for the account
     and currency at all. Raised once: its id is the month's. */
  for k in
    select s.account_id, coalesce(s.currency, ea.currency) as currency, mo.m::date as month
      from public.enterprise_subscriptions s
      join public.enterprise_accounts ea on ea.id = s.account_id
     cross join lateral generate_series(
             greatest(date_trunc('month', s.started)::date, date '2026-08-01',
                      (bs.v_period - interval '1 month')::date)::timestamp,
             (bs.v_period - interval '1 month')::timestamp,
             interval '1 month') mo(m)
     where s.status in ('active', 'suspended')
       and not public.subscription_billed_for(s.id, mo.m::date)
     group by s.account_id, coalesce(s.currency, ea.currency), mo.m::date
     order by s.account_id, coalesce(s.currency, ea.currency), mo.m::date
  loop
    continue when exists (
      select 1 from public.enterprise_invoices i
       where i.id in (format('INV-%s-%s-%s-S', replace(k.account_id, 'ENT-', ''), to_char(k.month, 'YYYYMM'), k.currency),
                      format('INV-%s-%s-%s-S2', replace(k.account_id, 'ENT-', ''), to_char(k.month, 'YYYYMM'), k.currency)));

    v_id := format('INV-%s-%s-%s-S2', replace(k.account_id, 'ENT-', ''), to_char(k.month, 'YYYYMM'), k.currency);
    v_h := public.open_subscription_invoice(k.account_id, k.currency, k.month, p_as_of, v_id, true);
    if v_h ? 'skip' then
      skips := skips || jsonb_build_object('account', k.account_id, 'currency', k.currency,
        'month', to_char(k.month, 'Mon YYYY'), 'reason', v_h ->> 'skip');
      continue;
    end if;
    v_rate := (v_h ->> 'rate')::numeric;

    /* As the month's regular invoice would have read. */
    insert into public.enterprise_invoice_lines
      (id, invoice_id, kind, description, seller, partner_id, cost_centre, subscription_id,
       requisition_id, quantity, unit_price, amount, sort_order, vertical, covers_month)
    select format('%s-L%s', v_id, x.n), v_id, 'subscription', x.name, x.seller, x.partner_id,
           x.cost_centre, x.id, null, x.quantity, x.unit_price, x.monthly, x.n, x.vertical, k.month
      from (
        select s.id, s.name, s.seller, s.partner_id, s.cost_centre, s.quantity, s.unit_price, s.monthly, s.vertical,
               row_number() over (order by s.sort_order, s.started, s.id) as n
          from public.enterprise_subscriptions s
          join public.enterprise_accounts ea on ea.id = s.account_id
         where s.account_id = k.account_id and coalesce(s.currency, ea.currency) = k.currency
           and s.status in ('active', 'suspended')
           and s.started <= (k.month + interval '1 month' - interval '1 day')::date
           and not public.subscription_billed_for(s.id, k.month)
      ) x;
    get diagnostics v_n = row_count;
    n_subs := n_subs + v_n;

    perform public.close_subscription_invoice(v_id, v_rate);
    n_s2 := n_s2 + 1;
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'period', to_char(v_period, 'Mon YYYY'),
                            'invoices', n_inv, 'subscriptions', n_subs,
                            'supplementary', n_s2, 'part_months', n_part, 'skipped', skips,
                            'usage_lines', n_usage, 'credit_lines', n_credit, 'usage_held', v_held);
end $$;

comment on function public.bill_account_subscriptions(date) is
  'Raises last month''s recurring invoice for each business account and currency from its active and suspended subscriptions and its pending usage charges, with part-month lines for earlier months raised without a subscription, and a supplementary -S2 invoice for an earlier month that has none. Run by the night (job "invoices") or the operator.';

revoke all on function public.bill_account_subscriptions(date) from public, anon, authenticated;

/* ===================================================== 9. settlement === */

/* A usage credit (a `credit` line carrying a usage charge) reduces the
   seller's lines for the month it corrects, by spec 15's refund rule. It is
   spread over that month's unsettled usage lines (`SL-U-`), newest first, each
   taking no more than it has left, so no line's net goes below zero; whatever
   remains (all of it, once the month is settled) is an `SL-RF-` line in the
   seller's open period. Converted at the corrected line's rate, as a refund
   is. Once per credit line; each application is a row in
   `settlement_refund_applied` (`CR-<line>-<n>`). A held line, or no line at
   all, raises, which `settlement_try` records as a fault to retry. */
create or replace function public.settle_usage_credit(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<suc>>
declare
  v_il     public.enterprise_invoice_lines%rowtype;
  v_inv    public.enterprise_invoices%rowtype;
  v_c      public.usage_charges%rowtype;
  v_line   record;
  v_last   public.settlement_lines%rowtype;
  v_fx     numeric;
  v_orig   numeric;
  v_usd    numeric;
  v_left   numeric;
  v_room   numeric;
  v_take   numeric;
  v_n      integer := 0;
  v_date   record;
  v_id     text;
begin
  select * into v_il from public.enterprise_invoice_lines l where l.id = p_line;
  if v_il.id is null or v_il.kind <> 'credit' or v_il.usage_charge_id is null or v_il.partner_id is null then
    return 0;
  end if;
  if exists (select 1 from public.settlement_refund_applied a where a.invoice_line_id = p_line) then
    return 0;
  end if;
  select * into v_c from public.usage_charges c where c.id = v_il.usage_charge_id;
  select * into v_inv from public.enterprise_invoices i where i.id = v_il.invoice_id;

  if exists (select 1
               from public.settlement_lines l
               join public.enterprise_invoice_lines ul on ul.id = l.invoice_line_id
               join public.usage_charges uc on uc.id = ul.usage_charge_id
              where uc.subscription_id = v_c.subscription_id and uc.meter = v_c.meter
                and uc.covers_month = v_c.covers_month and ul.kind = 'usage' and l.held_reason is not null) then
    raise exception 'A settlement line for % usage on % is held, so credit line % waits for it.',
      to_char(v_c.covers_month, 'Mon YYYY'), v_c.subscription_id, p_line;
  end if;
  /* The newest of the month's lines: its rate converts the credit, and an
     SL-RF- line refers to it. */
  select l.* into v_last
    from public.settlement_lines l
    join public.enterprise_invoice_lines ul on ul.id = l.invoice_line_id
    join public.usage_charges uc on uc.id = ul.usage_charge_id
   where uc.subscription_id = v_c.subscription_id and uc.meter = v_c.meter and uc.covers_month = v_c.covers_month
     and ul.kind = 'usage' and l.source = 'subscription'
   order by l.written_at desc nulls last, l.id desc
   limit 1;
  if v_last.id is null then
    raise exception 'Credit line % corrects % usage on %, which has no settlement line to reduce yet.',
      p_line, to_char(v_c.covers_month, 'Mon YYYY'), v_c.subscription_id;
  end if;
  if v_inv.currency is distinct from v_last.orig_currency then
    raise exception 'Credit line % is in % but the usage it corrects settled from %.', p_line, v_inv.currency, v_last.orig_currency;
  end if;

  v_fx := coalesce(nullif(v_last.fx_rate, 0), 1);
  v_orig := abs(v_il.amount) + round(abs(v_il.amount) * coalesce(v_inv.tax_rate, 0) / 100, 2);
  v_usd := round(v_orig / v_fx, 2);
  if v_usd = 0 then
    return 0;
  end if;
  v_left := v_usd;

  for v_line in
    select l.id, l.net
      from public.settlement_lines l
      join public.enterprise_invoice_lines ul on ul.id = l.invoice_line_id
      join public.usage_charges uc on uc.id = ul.usage_charge_id
     where uc.subscription_id = v_c.subscription_id and uc.meter = v_c.meter and uc.covers_month = v_c.covers_month
       and ul.kind = 'usage' and l.source = 'subscription' and l.statement_id is null
     order by l.written_at desc nulls last, l.id desc
  loop
    exit when v_left <= 0;
    v_room := greatest(v_line.net, 0);
    v_take := least(v_room, v_left);
    continue when v_take <= 0;
    update public.settlement_lines l
       set refunds = l.refunds + suc.v_take, net = l.net - suc.v_take
     where l.id = v_line.id;
    v_n := v_n + 1;
    insert into public.settlement_refund_applied (id, refund_id, invoice_line_id, line_id, orig_amount, amount_usd)
    values ('CR-' || p_line || '-' || v_n, null, p_line, v_line.id,
            case when v_take = v_usd then v_orig else round(v_take * v_fx, 2) end, v_take);
    v_left := v_left - v_take;
  end loop;

  if v_left > 0 then
    select * into v_date from public.settlement_line_date(v_il.partner_id,
      least(coalesce(v_inv.issued, current_date), current_date));
    v_id := 'SL-RF-' || p_line;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
       gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order,
       source, part_id, refund_of, orig_currency, orig_gross, fx_rate, fx_as_of, late_from, written_at)
    values
      (v_id, null, v_il.partner_id, v_last.order_ref, v_last.product_id, v_last.product_name,
       v_last.category_id, 1, 0, 0, 0, 0, 0, v_left, -v_left, v_date.o_occurred_on, 0,
       'refund', null, v_last.id, v_last.orig_currency, 0, v_last.fx_rate, v_last.fx_as_of,
       v_date.o_late_from, now());
    perform public.post_settlement_line(v_id);
    v_n := v_n + 1;
    insert into public.settlement_refund_applied (id, refund_id, invoice_line_id, line_id, orig_amount, amount_usd)
    values ('CR-' || p_line || '-' || v_n, null, p_line, v_id,
            case when v_left = v_usd then v_orig else round(v_left * v_fx, 2) end, v_left);
  end if;
  return 1;
end suc $$;

revoke all on function public.settle_usage_credit(text) from public, anon, authenticated;

/* `write_subscription_settlement_line`, copied from 20261216100000 (its
   latest definition; spec 30 did not change it). Changed only: a `usage` line
   settles too, as `SL-U-<line>` named "Usage · <meter> · <month>", and a
   usage `credit` line goes to `settle_usage_credit`. */
create or replace function public.write_subscription_settlement_line(p_line text)
returns integer language plpgsql security definer set search_path = public as $$
<<wss>>
declare
  v_il     public.enterprise_invoice_lines%rowtype;
  v_inv    public.enterprise_invoices%rowtype;
  v_sub    public.enterprise_subscriptions%rowtype;
  v_prod   public.products%rowtype;
  v_exist  public.settlement_lines%rowtype;
  v_on     date;
  v_fx     numeric;
  v_fx_at  date;
  v_hold   text;
  v_orig   numeric;
  v_gross  numeric;
  v_vol    numeric;
  v_plan   text;
  v_crate  numeric;
  v_comm   numeric;
  v_pct    numeric := 0;
  v_flat   numeric := 0;
  v_first  boolean;
  v_fees   numeric := 0;
  v_fflat  numeric := 0;
  v_money  record;
  v_date   record;
  v_id     text := 'SL-S-' || p_line;
  v_pname  text;
begin
  select * into v_money from public.settlement_line_money(0, 0, 0, 0, 0);
  select null::date as o_occurred_on, null::date as o_late_from into v_date;

  select * into v_il from public.enterprise_invoice_lines l where l.id = p_line;
  if not found or v_il.kind not in ('subscription', 'usage', 'credit') or v_il.partner_id is null then return 0; end if;
  if v_il.invoice_id !~ '-S2?$' then return 0; end if;
  if v_il.kind = 'credit' then
    if v_il.usage_charge_id is null then return 0; end if;
    return public.settle_usage_credit(p_line);
  end if;
  if v_il.kind = 'usage' then
    v_id := 'SL-U-' || p_line;
  end if;
  select * into v_exist from public.settlement_lines l where l.invoice_line_id = p_line;
  if found and v_exist.held_reason is null then return 0; end if;

  select * into v_inv from public.enterprise_invoices i where i.id = v_il.invoice_id;
  v_orig := v_il.amount + round(v_il.amount * coalesce(v_inv.tax_rate, 0) / 100, 2);
  if v_orig = 0 and v_exist.id is null then
    return 0;
  end if;
  if v_orig < 0 then
    raise exception 'Invoice line % is negative, so it is not a sale.', p_line;
  end if;

  select * into v_sub from public.enterprise_subscriptions s where s.id = v_il.subscription_id;
  select * into v_prod from public.products p where p.id = v_sub.product_id;
  if v_prod.id is null then
    raise exception 'Subscription % on % names no product, so there is nothing to settle it against.',
      coalesce(v_il.subscription_id, 'unknown'), v_il.invoice_id;
  end if;
  v_pname := coalesce(v_sub.name, v_il.description);
  if v_il.kind = 'usage' then
    select format('Usage · %s · %s', uc.label, to_char(uc.covers_month, 'Mon YYYY')) into v_pname
      from public.usage_charges uc where uc.id = v_il.usage_charge_id;
    v_pname := coalesce(v_pname, v_il.description);
  end if;

  v_on := least(coalesce(v_il.covers_month,
                         to_date(v_inv.period, 'Mon YYYY'),
                         date_trunc('month', v_inv.issued)::date), current_date);
  v_on := date_trunc('month', v_on)::date;

  /* The rate the invoice recorded, so the settlement and the bill agree. */
  if v_inv.currency = 'USD' then
    v_fx := 1; v_fx_at := coalesce(v_inv.fx_as_of, v_inv.issued, v_on);
  else
    v_fx := v_inv.fx_rate; v_fx_at := v_inv.fx_as_of;
  end if;

  if not exists (select 1 from public.partner_settlement_terms t where t.partner_id = v_il.partner_id) then
    v_hold := 'No settlement terms are agreed with this seller, so nothing could pay them.';
  elsif v_fx is null or v_fx <= 0 then
    v_hold := format('Invoice %s records no USD rate for %s. Settling would invent a conversion.', v_inv.id, v_inv.currency);
  else
    v_plan := public.commission_plan_on(v_il.partner_id, v_prod.category_id, v_on);
    if public.commission_rate_on(v_plan, 0) is null then
      v_hold := format('No commission plan is agreed for %s.', coalesce(v_prod.category_id, 'no category'));
    end if;
  end if;

  if v_hold is null then
    v_gross := round(v_orig / v_fx, 2);
    select coalesce(sum(l.gross), 0) into v_vol
      from public.settlement_lines l
     where l.partner_id = v_il.partner_id
       and l.occurred_on > (wss.v_on - interval '12 months')::date and l.occurred_on <= wss.v_on;
    v_crate := public.commission_rate_on(v_plan, v_vol);
    v_comm := round(v_gross * v_crate / 100, 2);
    select coalesce(cp.payment_fee_pct, 0), coalesce(cp.payment_fee_flat, 0) into v_pct, v_flat
      from public.commission_plans cp where cp.id = wss.v_plan;
    v_first := not exists (select 1 from public.settlement_lines l
                            where l.order_ref = v_inv.id and l.source = 'subscription'
                              and l.partner_id = v_il.partner_id and l.held_reason is null
                              and l.fee_flat > 0);
    v_fflat := case when v_first and v_gross > 0 then coalesce(v_flat, 0) else 0 end;
    v_fees := least(round(v_gross * coalesce(v_pct, 0) / 100 + v_fflat, 2), greatest(v_gross - v_comm, 0));
    v_fflat := least(v_fflat, v_fees);
    select * into v_money from public.settlement_line_money(v_gross, v_inv.tax_rate, v_crate, v_fees, 0);
    select * into v_date from public.settlement_line_date(v_il.partner_id, v_on);
  end if;

  if v_exist.id is not null then
    update public.settlement_lines l set
      partner_id = case when wss.v_hold is null then v_il.partner_id end,
      held_for = case when wss.v_hold is null then null else v_il.partner_id end,
      held_reason = wss.v_hold,
      gross = case when wss.v_hold is null then wss.v_gross else 0 end,
      tax = case when wss.v_hold is null then wss.v_money.o_tax else 0 end,
      commission_rate = case when wss.v_hold is null then wss.v_crate else 0 end,
      commission = case when wss.v_hold is null then wss.v_money.o_commission else 0 end,
      fees = case when wss.v_hold is null then wss.v_fees else 0 end,
      fee_flat = case when wss.v_hold is null then wss.v_fflat else 0 end,
      refunds = 0,
      net = case when wss.v_hold is null then wss.v_money.o_net else 0 end,
      occurred_on = case when wss.v_hold is null then wss.v_date.o_occurred_on else wss.v_on end,
      late_from = case when wss.v_hold is null then wss.v_date.o_late_from end,
      orig_currency = v_inv.currency, orig_gross = wss.v_orig,
      fx_rate = case when wss.v_hold is null then wss.v_fx end,
      fx_as_of = case when wss.v_hold is null then wss.v_fx_at end,
      written_at = now()
     where l.id = v_exist.id and l.held_reason is not null;
  else
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
       gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
       source, invoice_line_id, orig_currency, orig_gross, fx_rate, fx_as_of,
       held_reason, held_for, late_from, written_at)
    values
      (v_id, null, case when v_hold is null then v_il.partner_id end, v_inv.id,
       v_prod.id, v_pname, v_prod.category_id,
       greatest(coalesce(v_il.quantity, 1), 1),
       case when v_hold is null then v_gross else 0 end,
       case when v_hold is null then v_money.o_tax else 0 end,
       case when v_hold is null then v_crate else 0 end,
       case when v_hold is null then v_money.o_commission else 0 end,
       case when v_hold is null then v_fees else 0 end,
       case when v_hold is null then v_fflat else 0 end,
       0,
       case when v_hold is null then v_money.o_net else 0 end,
       case when v_hold is null then v_date.o_occurred_on else v_on end,
       coalesce(v_il.sort_order, 0), 'subscription', p_line, v_inv.currency, v_orig,
       case when v_hold is null then v_fx end, case when v_hold is null then v_fx_at end,
       v_hold, case when v_hold is null then null else v_il.partner_id end,
       case when v_hold is null then v_date.o_late_from end, now());
  end if;

  if v_hold is null then
    perform public.post_settlement_line(coalesce(v_exist.id, v_id));
  end if;
  /* Inserted or released; a held line still held is not news. */
  if v_exist.id is not null and v_hold is not null then
    return 0;
  end if;
  return 1;
end $$;

revoke all on function public.write_subscription_settlement_line(text) from public, anon, authenticated;

/* `settle_subscription_line`, copied from 20261216100000 (its latest
   definition). Changed only: `usage` lines, and `credit` lines carrying a
   usage charge, are settled too. */
create or replace function public.settle_subscription_line()
returns trigger language plpgsql security definer set search_path = public as $$
<<ssl>>
begin
  if (new.kind in ('subscription', 'usage') or (new.kind = 'credit' and new.usage_charge_id is not null))
     and new.partner_id is not null and new.invoice_id ~ '-S2?$' then
    perform public.settlement_try('invoice_line', new.id);
  end if;
  return null;
end $$;

revoke all on function public.settle_subscription_line() from public, anon, authenticated;

drop trigger if exists zz_settle_subscription_line on public.enterprise_invoice_lines;
create trigger zz_settle_subscription_line
  after insert on public.enterprise_invoice_lines
  for each row execute function public.settle_subscription_line();

/* ===================================================== 10. the night === */

/* `run_nightly`, copied from 20261214300000 (its latest definition). Changed
   only: the `usage` job, after `tax-rules` and before `invoices`, so
   thirteen. The month's usage is rated before the invoice that carries it is
   raised, and a fault in rating is logged on its own line. The other twelve
   keep their order. */
create or replace function public.run_nightly(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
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

  foreach j in array array['reminders', 'agreements', 'enterprise subscriptions', 'subscriptions', 'documents', 'payments', 'bundle selections', 'baskets', 'tax-rules', 'usage', 'invoices', 'risk', 'settlements'] loop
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
        when 'settlements'              then public.settle_to_date(p_as_of)
      end;
    exception when others then
      err := format('%s (%s)', sqlerrm, sqlstate);
    end;
    insert into public.scheduled_job_log (job, ran_on, started_at, finished_at, ok, result, error)
    values (j, p_as_of, t0, clock_timestamp(), err is null, res, err);
    outs := outs || jsonb_build_object('job', j, 'ok', err is null, 'error', err);
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'jobs', outs);
end $$;

revoke all on function public.run_nightly(date) from public, anon, authenticated;

/* ===================================================== 11. the report === */

/* Usage by month, account, subscription, meter, seller and currency: the
   month's quantity as last rated, its allowance, what was billable, every
   amount charged for it, and whether all of it is invoiced. Runs as its
   caller: the operator reads all, a seller their own, a business account the
   subscriptions its unit scope reads. */
drop function if exists public.report_usage(jsonb);
create function public.report_usage(filters jsonb default '{}'::jsonb)
returns table (month date, account text, subscription_id text, subscription text, meter text, seller text,
               currency text, quantity numeric, included numeric, billable numeric, amount numeric, invoiced boolean)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<rus>>
declare
  v_from     date;
  v_to       date;
  v_currency text := public.report_filter(filters, 'currency');
  v_seller   text := public.report_filter(filters, 'seller');
  v_status   text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select c.covers_month, max(c.company), c.subscription_id, max(c.subscription_name), max(c.label), max(c.seller),
           max(c.currency),
           (array_agg(c.quantity order by c.rated_at desc, c.id desc))[1],
           max(c.included) filter (where c.kind = 'usage'),
           (array_agg(c.billable order by c.rated_at desc, c.id desc))[1],
           sum(c.amount),
           bool_and(c.state = 'invoiced')
      from public.usage_charges c
     where c.covers_month between date_trunc('month', v_from)::date and v_to
       and (v_currency is null or c.currency = v_currency)
       and (v_seller is null or c.partner_id = v_seller or c.seller = v_seller)
     group by c.covers_month, c.subscription_id, c.meter
    having v_status is null or (v_status = 'invoiced') = bool_and(c.state = 'invoiced')
     order by 1, 2, 3, 5;
end rus $$;

revoke all on function public.report_usage(jsonb) from public, anon;
grant execute on function public.report_usage(jsonb) to authenticated;

/* `report_totals`, copied from 20261216200000 (its latest definition, fix
   round 2 of 20261215200000 with the console reports). Changed only: `usage`
   joins the list of reports it may total. */
create or replace function public.report_totals(p_report text, filters jsonb, p_spec jsonb)
returns table (id text, currency text, total numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<rt>>
declare
  v_item  jsonb;
  v_id    text;
  v_key   text;
  v_cur   text;
  v_ex    text;
  v_only  text;
  v_exv   text[];
  v_onv   text[];
  v_part  text;
  v_parts text[] := array[]::text[];
  v_name  constant text := '^[a-z][a-z0-9_]{0,62}$';
begin
  if p_report is null or not (p_report = any (array['revenue_by_market', 'commission_by_seller', 'settlements',
                                                    'receivables_ageing', 'refunds_disputes', 'einvoice_clearance',
                                                    'orders_by_status', 'ticket_sla', 'onboarding_funnel', 'risk',
                                                    'sales_by_category', 'fulfilment_times',
                                                    'spend_against_budget', 'requisition_approvals', 'usage'])) then
    raise exception using errcode = '22023', message = format('There is no report %s to total.', coalesce(p_report, 'null'));
  end if;
  if jsonb_typeof(coalesce(p_spec, 'null'::jsonb)) is distinct from 'array' then
    raise exception using errcode = '22023', message = 'The totals asked for are not a list.';
  end if;
  if jsonb_array_length(p_spec) > 20 then
    raise exception using errcode = '22023', message = 'At most 20 totals can be asked for at once.';
  end if;
  for v_item in select e.value from jsonb_array_elements(p_spec) e loop
    v_id   := v_item ->> 'id';
    v_key  := v_item ->> 'key';
    v_cur  := nullif(v_item ->> 'currency_key', '');
    v_ex   := v_item #>> '{exclude,key}';
    v_only := v_item #>> '{only,key}';
    if v_id is null or v_key is null or v_key !~ v_name
       or (v_cur is not null and v_cur !~ v_name)
       or (v_ex is not null and v_ex !~ v_name)
       or (v_only is not null and v_only !~ v_name) then
      raise exception using errcode = '22023', message = format('A total asked for is not well formed: %s', v_item);
    end if;
    v_exv := array(select jsonb_array_elements_text(coalesce(v_item #> '{exclude,values}', '[]'::jsonb)));
    v_onv := array(select jsonb_array_elements_text(coalesce(v_item #> '{only,values}', '[]'::jsonb)));
    v_part := format('(select %L::text, %s, sum(t.%I)::numeric from t where true',
                     v_id, coalesce(format('t.%I::text', v_cur), 'null::text'), v_key);
    if v_ex is not null then v_part := v_part || format(' and coalesce(t.%I::text, '''') <> all (%L::text[])', v_ex, v_exv); end if;
    if v_only is not null then v_part := v_part || format(' and t.%I::text = any (%L::text[])', v_only, v_onv); end if;
    if v_cur is not null then v_part := v_part || ' group by 2'; end if;
    v_parts := v_parts || (v_part || ')');
  end loop;
  if cardinality(v_parts) = 0 then
    return;
  end if;
  return query execute
    format('with t as materialized (select * from public.%I($1)) ', 'report_' || p_report)
    || array_to_string(v_parts, ' union all ')
    using filters;
end rt $$;

revoke all on function public.report_totals(text, jsonb, jsonb) from public, anon;
grant execute on function public.report_totals(text, jsonb, jsonb) to authenticated;

/* ================================================= 12. help articles === */

/* The Scheduled jobs article: thirteen jobs, and the new one before Invoices. */
update public.kb_articles
   set body = replace(replace(replace(body::text,
                'runs twelve jobs, one after the other',
                'runs thirteen jobs, one after the other'),
                '"The twelve jobs"',
                '"The thirteen jobs"'),
                'Invoices: on the 1st',
                'Usage, before Invoices: last month''s metered usage is rated, one charge per meter, and any change to a month already invoiced becomes an adjustment for the next invoice. Invoices: on the 1st')::jsonb,
       updated = to_char(current_date, 'DD Mon YYYY')
 where view = 'op-jobs'
   and jsonb_typeof(body) = 'array'
   and body::text not like '%Usage, before Invoices%';

do $$
<<kb>>
declare
  v_id   text;
  n      int;
  v_para jsonb;
  v_head text := 'Usage this month';
  v_text text := 'A metered subscription (data, storage, messages) shows what has been used this month against what is included, and an estimate of the charge so far. It is an estimate: the month is rated on the 1st and billed on that month''s invoice, with each tier''s quantity and price on the line. Usage the seller sends after a month was billed is shown as "billed next month" and arrives as an adjustment on the next invoice; a correction downwards arrives as a credit. To question a figure, use "Dispute this usage" on the line: it opens a query on the invoice with the meter, month and quantity filled in.';
begin
  if to_regclass('public.kb_articles') is null then
    raise notice 'SPEC 32: no kb_articles table, so the Usage help articles were not added.';
    return;
  end if;
  if not exists (select 1 from public.kb_articles where view = 'op-usage') then
    select coalesce(max(substring(id from '^KB-O(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-O\d+$';
    v_id := 'KB-O' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'operator', 'howto', 'Usage billing', 5, to_char(current_date, 'DD Mon YYYY'), 'op-usage',
      array['OR-ADMIN', 'OR-FIN'], array['usage', 'metering', 'billing', 'subscriptions', 'invoices'],
      'Meters on business subscriptions, how usage is rated each night, and what is waiting to be invoiced.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Meters, offers and contracts',
          'text', 'A listing''s offer says how a measured thing is priced: an allowance per unit of the subscription (and a fixed one), then graduated tiers over what is used beyond it. A subscription holds its own copy from a month start, so a change to the offer never reprices a signed contract. Attach or change a meter on Subscriptions with meters, from this month or later.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Rating, before Invoices',
          'text', 'Each night the Usage job rates every month that has ended: one charge per meter, zero included, so "rated" is a fact. A charge still pending is restated in place when records change. Once a month is invoiced, a late record or a correction becomes an adjustment on the next invoice: a positive one as a usage line, a negative one as a credit, never taking an invoice below zero (the rest waits for the next).'),
        jsonb_build_object('kind', 'prose', 'heading', 'Not yet rated or invoiced',
          'text', 'An account whose usage cannot be rated is held for two nights and named there. On the third night its invoice goes out with the flat charges only, and the usage follows once it is rated. Records and corrections can be made on behalf of a seller or for Aventa''s own services; each batch an integration sends is in the ingest log with what it refused and why.')
      ),
      'published', n, array['operator'], '', array[]::text[]);
  end if;
  if not exists (select 1 from public.kb_articles where view = 'pt-usage') then
    select coalesce(max(substring(id from '^KB-P(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-P\d+$';
    v_id := 'KB-P' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'partner', 'howto', 'Usage and metered pricing', 4, to_char(current_date, 'DD Mon YYYY'), 'pt-usage',
      array['PR-OWNER'], array['usage', 'metering', 'pricing', 'integrations'],
      'Price usage on your listings, send what your buyers used, and correct a figure.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Meters',
          'text', 'A meter prices something measured on a listing: an allowance, then tiers that ascend, each with a price, the last one open. Graduated, not volume: each tier prices only the units inside it, so one more unit never lowers the bill.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Records',
          'text', 'Send usage by day with an external id of your own; sending the same record twice is harmless. Usage for this month and last month is yours to send; an older month is the marketplace''s. A record that arrives after its month was billed is billed next month, as an adjustment.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Corrections',
          'text', 'A correction replaces the record it names, with a reason, and the latest correction is the one that counts. A quantity of 0 cancels a record. Each batch you send is in the ingest log, with anything refused and why.')
      ),
      'published', n, array['partner'], '', array[]::text[]);
  end if;

  /* A paragraph in the business billing article, in the shape its body uses. */
  select case when jsonb_typeof(a.body -> 0) = 'array' then jsonb_build_array(v_head, v_text)
              else jsonb_build_object('kind', 'prose', 'heading', v_head, 'text', v_text) end
    into v_para
    from public.kb_articles a
   where a.view = 'en-billing' and jsonb_typeof(a.body) = 'array'
   order by a.id limit 1;
  if v_para is null then
    raise notice 'SPEC 32: no business Billing article, so the usage paragraph was not added.';
  else
    update public.kb_articles a
       set body = a.body || jsonb_build_array(v_para), updated = to_char(current_date, 'DD Mon YYYY')
     where a.view = 'en-billing' and jsonb_typeof(a.body) = 'array'
       and a.body::text not like '%Usage this month%';
  end if;
end kb $$;

/* ========================================================== 13. the demo === */

/* Two meters, from December 2026, and December's records so the screens have
   running usage. Nothing is rated until 1 January 2027. Prices are the stated
   figures in USD, and in the subscription's own currency converted at its
   latest USD rate (as 20260802160000 priced holdings in what they are billed
   in). */
do $$
<<demo>>
declare
  s      record;
  v_fx   numeric;
  v_d    date;
  v_end  date := least(current_date, date '2026-12-31');
  v_n    integer := 0;
  v_meter text;
  v_label text;
  v_ipu  numeric;
  v_t1   numeric;
  v_t2   numeric;
  v_tiers_usd jsonb;
  v_tiers jsonb;
begin
  for s in
    select es.id, es.product_id, es.status, es.partner_id, es.account_id, es.seller, coalesce(es.currency, ea.currency) as cur
      from public.enterprise_subscriptions es
      join public.enterprise_accounts ea on ea.id = es.account_id
     where es.id in ('SUB-7783', 'SUB-7784')
     order by es.id
  loop
    if s.status = 'cancelled' or s.product_id is null then
      raise notice 'SPEC 32 DEMO: % is cancelled or names no product, so it was not given a meter.', s.id;
      continue;
    end if;
    if s.id = 'SUB-7783' then
      v_meter := 'data'; v_label := 'Data'; v_ipu := 2;
      v_tiers_usd := '[{"up_to": 500, "unit_price": 0.80}, {"up_to": null, "unit_price": 0.50}]';
    else
      v_meter := 'archive'; v_label := 'Archive storage'; v_ipu := 10;
      v_tiers_usd := '[{"up_to": null, "unit_price": 0.05}]';
    end if;
    if s.cur = 'USD' then
      v_fx := 1;
    else
      select f.rate into v_fx from public.fx_rates f
       where f.base = 'USD' and f.quote = s.cur and f.as_of <= current_date and f.rate > 0
       order by f.as_of desc limit 1;
    end if;
    if v_fx is null then
      raise notice 'SPEC 32 DEMO: no USD rate for %, so %''s ladder uses the stated figures as they are.', s.cur, s.id;
      v_fx := 1;
    end if;
    select jsonb_agg(jsonb_build_object('up_to', x.t -> 'up_to',
                                        'unit_price', round((x.t ->> 'unit_price')::numeric * v_fx, 4)) order by x.n)
      into v_tiers
      from jsonb_array_elements(v_tiers_usd) with ordinality x(t, n);

    insert into public.product_meters (product_id, meter, label, unit, currency, included_per_unit, included_fixed, tiers, partner_id, set_by)
    values (s.product_id, v_meter, v_label, 'GB', 'USD', v_ipu, 0, v_tiers_usd, s.partner_id, 'Migration 20261219100000')
    on conflict (product_id, meter, currency) do nothing;
    if s.cur <> 'USD' then
      insert into public.product_meters (product_id, meter, label, unit, currency, included_per_unit, included_fixed, tiers, partner_id, set_by)
      values (s.product_id, v_meter, v_label, 'GB', s.cur, v_ipu, 0, v_tiers, s.partner_id, 'Migration 20261219100000')
      on conflict (product_id, meter, currency) do nothing;
    end if;
    insert into public.subscription_meters
      (subscription_id, meter, label, unit, included_per_unit, included_fixed, tiers, effective_from,
       partner_id, account_id, product_meter_id, set_by)
    select s.id, v_meter, v_label, 'GB', v_ipu, 0, v_tiers, date '2026-12-01', s.partner_id, s.account_id, pm.id,
           'Migration 20261219100000'
      from public.product_meters pm
     where pm.product_id = s.product_id and pm.meter = v_meter and pm.currency = s.cur
    on conflict (subscription_id, meter, effective_from) do nothing;

    v_d := date '2026-12-01';
    while v_d <= v_end loop
      insert into public.usage_records (subscription_id, meter, occurred_on, quantity, external_id, source, recorded_by)
      values (s.id, v_meter, v_d,
              case when s.id = 'SUB-7783' then round(26 + (extract(day from v_d)::int % 7) * 1.3, 1)
                   else round(100 + (extract(day from v_d)::int % 5) * 4.5, 1) end,
              format('DEMO-%s-%s', replace(s.id, 'SUB-', ''), to_char(v_d, 'YYYYMMDD')),
              case when s.id = 'SUB-7783' then 'integration' else 'seller' end,
              case when s.id = 'SUB-7783' then 'Aventa network feed' else coalesce(s.seller, 'Seller') end)
      on conflict (subscription_id, external_id) do nothing;
      v_n := v_n + 1;
      v_d := v_d + 1;
    end loop;
  end loop;
  raise notice 'SPEC 32 DEMO: % daily records on file for December.', v_n;
end demo $$;

/* ===================================================== 14. self-check === */

do $$
<<chk>>
declare
  v_n       integer;
  v_m       integer;
  v_x       numeric;
  v_y       numeric;
  v_res     jsonb;
  v_res2    jsonb;
  v_txt     text;
  v_err     text;
  v_def     text;
  v_fn      text;
  v_t       text;
  v_rerun   boolean;
  v_ran     boolean := false;
  v_m0      date := date_trunc('month', current_date)::date;
  v_a       date := (date_trunc('month', current_date) - interval '2 months')::date;
  v_b       date := (date_trunc('month', current_date) - interval '1 month')::date;
  v_tpl     text;
  v_cur     text;
  v_root    text;
  v_rootf   text;
  v_ua      text;
  v_ub      text;
  v_cat     text;
  v_p       text;
  v_pname   text;
  v_q       text;
  v_settle  boolean := false;
  v_stmt    boolean := false;
  v_oldok   boolean := false;
  v_uop     uuid := gen_random_uuid();
  v_usp     uuid := gen_random_uuid();
  v_usq     uuid := gen_random_uuid();
  v_uba     uuid := gen_random_uuid();
  v_ubb     uuid := gen_random_uuid();
  v_r1      uuid;
  v_r2      uuid;
  v_r3      uuid;
  v_ra1     uuid;
  v_ra2     uuid;
  v_inv_a   text;
  v_inv_b   text;
  v_inv_f   text;
  v_lid     text;
  v_sl      text;
  v_rate    numeric;
  v_c       public.usage_charges%rowtype;
  v_i       public.enterprise_invoices%rowtype;
  v_line    public.settlement_lines%rowtype;
  v_old     jsonb;
  v_new     jsonb;
  v_tiers   jsonb := '[{"up_to": 100, "unit_price": 0.5}, {"up_to": null, "unit_price": 0.25}]';
  v_sms     jsonb := '[{"up_to": null, "unit_price": 0.0045}]';
  v_iot     jsonb := '[{"up_to": 500, "unit_price": 0.8}, {"up_to": null, "unit_price": 0.5}]';
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;
  select bool_or(b.rerun) into v_rerun from s32_before b;

  /* ---- the shape ---- */
  foreach v_t in array array['product_meters', 'subscription_meters', 'usage_records', 'usage_ingest_log', 'usage_charges'] loop
    if to_regclass('public.' || v_t) is null then
      raise exception 'the table % is missing', v_t;
    end if;
    if not exists (select 1 from pg_class where oid = ('public.' || v_t)::regclass and relrowsecurity) then
      raise exception '% has no row-level security', v_t;
    end if;
    if has_table_privilege('anon', 'public.' || v_t, 'select')
       or has_table_privilege('authenticated', 'public.' || v_t, 'insert')
       or has_table_privilege('authenticated', 'public.' || v_t, 'update')
       or has_table_privilege('authenticated', 'public.' || v_t, 'delete') then
      raise exception '% is open to anonymous reads or to direct writes', v_t;
    end if;
  end loop;
  foreach v_fn in array array['usage_billing_from()', 'usage_ladder_problems(jsonb)', 'rate_ladder(numeric,numeric,jsonb)',
                              'save_product_meter(text,text,jsonb)', 'attach_subscription_meter(text,text,jsonb)',
                              'record_usage(jsonb)', 'purge_usage_record(uuid,text)', 'usage_to_date(text)',
                              'rate_usage(date)', 'report_usage(jsonb)', 'usage_not_rated()', 'settle_usage_credit(text)',
                              'usage_unrated(date)', 'usage_effective_quantity(text,text,date)', 'usage_meter_on(text,text,date)',
                              'copy_product_meters()', 'stamp_usage_record()', 'guard_usage_record()', 'guard_usage_charge()',
                              'usage_num(numeric)', 'usage_price_text(numeric)'] loop
    if to_regprocedure('public.' || v_fn) is null then
      raise exception 'the function % is missing', v_fn;
    end if;
    if has_function_privilege('anon', 'public.' || v_fn, 'execute') then
      raise exception 'an anonymous caller can run %', v_fn;
    end if;
  end loop;
  foreach v_fn in array array['usage_billing_from()', 'rate_usage(date)', 'settle_usage_credit(text)', 'usage_unrated(date)',
                              'usage_effective_quantity(text,text,date)', 'usage_meter_on(text,text,date)',
                              'copy_product_meters()', 'stamp_usage_record()', 'guard_usage_record()', 'guard_usage_charge()',
                              'bill_account_subscriptions(date)', 'close_subscription_invoice(text,numeric)',
                              'write_subscription_settlement_line(text)', 'settle_subscription_line()', 'run_nightly(date)'] loop
    if has_function_privilege('authenticated', 'public.' || v_fn, 'execute') then
      raise exception 'a signed-in caller can run the internal function %', v_fn;
    end if;
  end loop;
  foreach v_fn in array array['record_usage(jsonb)', 'save_product_meter(text,text,jsonb)', 'attach_subscription_meter(text,text,jsonb)',
                              'usage_to_date(text)', 'usage_ladder_problems(jsonb)', 'report_usage(jsonb)'] loop
    if not has_function_privilege('authenticated', 'public.' || v_fn, 'execute') then
      raise exception 'a signed-in caller cannot run %', v_fn;
    end if;
  end loop;
  if not has_function_privilege('service_role', 'public.record_usage(jsonb)', 'execute') then
    raise exception 'the integration service cannot send usage';
  end if;
  if exists (select 1 from pg_proc p where p.oid in ('public.usage_to_date(text)'::regprocedure, 'public.report_usage(jsonb)'::regprocedure)
              and p.prosecdef) then
    raise exception 'usage_to_date or report_usage runs as its owner; they must run as the caller so RLS applies';
  end if;
  if exists (select 1 from pg_proc p
              where p.oid in ('public.record_usage(jsonb)'::regprocedure, 'public.rate_usage(date)'::regprocedure,
                              'public.save_product_meter(text,text,jsonb)'::regprocedure,
                              'public.attach_subscription_meter(text,text,jsonb)'::regprocedure)
                and not (p.prosecdef and coalesce(array_to_string(p.proconfig, ','), '') like '%search_path=public%')) then
    raise exception 'a usage call is not a definer with search_path = public';
  end if;
  select string_agg(x.proname || ' x' || x.n, ', ') into v_txt from (
    select p.proname, count(*) as n
      from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
     where ns.nspname = 'public'
       and p.proname in ('record_usage', 'rate_usage', 'rate_ladder', 'usage_ladder_problems', 'save_product_meter',
                         'attach_subscription_meter', 'usage_to_date', 'report_usage', 'settle_usage_credit',
                         'bill_account_subscriptions', 'close_subscription_invoice', 'write_subscription_settlement_line',
                         'run_nightly', 'report_totals', 'subscription_billed_for')
     group by p.proname having count(*) > 1) x;
  if v_txt is not null then raise exception 'these functions have more than one signature: %', v_txt; end if;

  /* ---- 12. the night ---- */
  v_def := pg_get_functiondef('public.run_nightly(date)'::regprocedure);
  v_txt := substring(v_def from 'foreach j in array array\[([^]]*)\]');
  v_n := coalesce(array_length(string_to_array(v_txt, ','), 1), 0);
  if v_n <> 13 or position('''tax-rules'', ''usage'', ''invoices''' in v_def) = 0
     or position('public.rate_usage(p_as_of)' in v_def) = 0
     or position('''reminders''' in v_txt) <> 1 then
    raise exception 'the night does not run thirteen jobs, reminders first, with usage between tax-rules and invoices (% jobs)', v_n;
  end if;
  if position('''usage''' in pg_get_functiondef('public.report_totals(text,jsonb,jsonb)'::regprocedure)) = 0 then
    raise exception 'report_totals does not total the usage report';
  end if;

  /* ---- live data, reported ---- */
  select count(*) into v_n from public.enterprise_subscriptions s
   where s.unit_price = 0 and s.status <> 'cancelled'
     and not exists (select 1 from public.subscription_meters m where m.subscription_id = s.id);
  if v_n > 0 then
    raise notice 'SPEC 32 SELF-CHECK: % live subscriptions charge 0 a month and have no meter; they bill 0.00 as before.', v_n;
  end if;
  select string_agg(p.id, ', ' order by p.id) into v_txt from public.products p
   where coalesce(p.unit, '') ~* 'per *(gb|mb|sms|message|minute|call|request)'
     and not exists (select 1 from public.product_meters pm where pm.product_id = p.id);
  if v_txt is not null then
    raise notice 'SPEC 32 SELF-CHECK: these listings are priced per measured unit but have no usage offer: %', v_txt;
  end if;
  select count(*) into v_n from public.enterprise_invoice_lines l where l.kind = 'credit' and l.usage_charge_id is null;
  if v_n > 0 then
    raise notice 'SPEC 32 SELF-CHECK: % existing credit lines carry no usage charge; they now print under "Credits and adjustments".', v_n;
  end if;

  /* ---- 1. the ladder (the same cases as src/lib/usageFixtures.ts) ---- */
  v_res := public.rate_ladder(130, 10, v_tiers);
  if (v_res ->> 'amount')::numeric <> 55.00 or (v_res ->> 'billable')::numeric <> 120
     or jsonb_array_length(v_res -> 'breakdown') <> 2 then
    raise exception 'rate_ladder(130, 10) gave % where 55.00 over 120 billable in two tiers was worked by hand', v_res;
  end if;
  v_res := public.rate_ladder(110, 10, v_tiers);
  if (v_res ->> 'amount')::numeric <> 50.00 or jsonb_array_length(v_res -> 'breakdown') <> 1
     or (v_res #>> '{breakdown,0,quantity}')::numeric <> 100 then
    raise exception 'the boundary unit was not priced in the lower tier: %', v_res;
  end if;
  if (public.rate_ladder(912.4, 800, v_iot) ->> 'amount')::numeric <> 89.92
     or (public.rate_ladder(1500, 800, v_iot) ->> 'amount')::numeric <> 500.00
     or (public.rate_ladder(12345, 0, v_sms) ->> 'amount')::numeric <> 55.55
     or (public.rate_ladder(5, 10, v_tiers) ->> 'amount')::numeric <> 0.00 then
    raise exception 'rate_ladder disagrees with the shared fixtures';
  end if;
  v_y := -1;
  for v_n in 0..400 loop
    v_x := (public.rate_ladder(v_n * 0.5, 10, v_tiers) ->> 'amount')::numeric;
    if v_x < v_y then
      raise exception 'one more unit lowered the amount at % (% after %)', v_n * 0.5, v_x, v_y;
    end if;
    v_y := v_x;
  end loop;
  v_txt := array_to_string(public.usage_ladder_problems(
    '[{"up_to": 100, "unit_price": 1}, {"up_to": 50, "unit_price": 1}, {"up_to": null, "unit_price": 1}]'::jsonb), ' ');
  if position('Tier 2 must end above 100' in coalesce(v_txt, '')) = 0 then
    raise exception 'a descending ladder was not named: %', v_txt;
  end if;
  v_txt := array_to_string(public.usage_ladder_problems(
    '[{"up_to": null, "unit_price": 1}, {"up_to": null, "unit_price": 1}]'::jsonb), ' ');
  if position('Only the last tier may be open; tier 1 is open.' in coalesce(v_txt, '')) = 0 then
    raise exception 'a second open tier was not named: %', v_txt;
  end if;
  v_txt := array_to_string(public.usage_ladder_problems('[{"up_to": null, "unit_price": -1}]'::jsonb), ' ');
  if position('Tier 1 has a negative price.' in coalesce(v_txt, '')) = 0 then
    raise exception 'a negative price was not named: %', v_txt;
  end if;
  if cardinality(public.usage_ladder_problems(v_tiers)) <> 0
     or cardinality(public.usage_ladder_problems(jsonb_build_object('tiers', v_tiers, 'included_per_unit', -1))) <> 1 then
    raise exception 'a good ladder was refused, or a negative allowance was not';
  end if;
  if public.usage_charge_text('usage', 'IoT Connect 2 GB', 'Data', 'GB', date '2026-12-01', 912.4, 800, 112.4, 912.4, 89.92,
                              (public.rate_ladder(912.4, 800, v_iot) -> 'breakdown'))
     is distinct from 'IoT Connect 2 GB — Data, Dec 2026: 912.4 GB used, 800 GB included, 112.4 GB at 0.80' then
    raise exception 'the usage line does not read as the spec words it';
  end if;

  /* ---- the fixtures ---- */
  select a.id, a.currency into v_tpl, v_cur
    from public.enterprise_accounts a
   where a.id !~ '^ENT-ZZ' and a.market is not null and a.currency is not null
     and exists (select 1 from public.market_currencies mc where mc.market_code = a.market and mc.currency = a.currency)
     and (a.currency = 'USD' or exists (select 1 from public.fx_rates f
                                         where f.base = 'USD' and f.quote = a.currency and f.as_of <= v_b and f.rate > 0))
   order by (coalesce(a.reverse_charge, false) or coalesce(a.tax_exempt, false)), a.id
   limit 1;
  if v_tpl is null then
    raise notice 'SPEC 32 SELF-CHECK: no account has a market that invoices its currency with a USD rate on or before %, so checks 2 to 11 did not run.', v_b;
    raise notice 'SPEC 32 SELF-CHECK: passed (shape and ladder only).';
    return;
  end if;
  select t.partner_id, c.id into v_p, v_cat
    from public.partner_settlement_terms t
   cross join public.categories c
   where public.commission_rate_on(public.commission_plan_on(t.partner_id, c.id, v_a), 0) is not null
   order by t.partner_id, c.id
   limit 1;
  if v_p is null then
    raise notice 'SPEC 32 SELF-CHECK: no seller has settlement terms and a commission plan, so check 9 (settlement) is skipped.';
    select pt.id into v_p from public.partners pt order by pt.id limit 1;
    select c.id into v_cat from public.categories c order by c.id limit 1;
  else
    v_settle := true;
  end if;
  select pt.id into v_q from public.partners pt where pt.id is distinct from v_p order by pt.id limit 1;
  if v_p is null or v_q is null or v_cat is null then
    raise notice 'SPEC 32 SELF-CHECK: fewer than two sellers or no category on file, so checks 2 to 11 did not run.';
    raise notice 'SPEC 32 SELF-CHECK: passed (shape and ladder only).';
    return;
  end if;
  select pt.name into v_pname from public.partners pt where pt.id = v_p;
  v_inv_a := format('INV-ZZ32-%s-%s-S', to_char(v_a, 'YYYYMM'), v_cur);
  v_inv_b := format('INV-ZZ32-%s-%s-S', to_char(v_b, 'YYYYMM'), v_cur);
  v_inv_f := format('INV-ZZ32F-%s-%s-S', to_char(v_a, 'YYYYMM'), v_cur);

  <<fx>>
  begin
    perform set_config('request.jwt.claims', null, true);
    /* The case months are before usage billing starts on live data, so the
       start moves back to them inside this savepoint only. */
    execute format($f$create or replace function public.usage_billing_from()
      returns date language plpgsql stable set search_path = public as $b$ begin return %L::date; end $b$ $f$, v_a);

    <<setup>>
    begin
      insert into public.enterprise_accounts
      select (jsonb_populate_record(null::public.enterprise_accounts,
                to_jsonb(a) || jsonb_build_object('id', x.id, 'company', x.company))).*
        from public.enterprise_accounts a
       cross join (values ('ENT-ZZ32', 'ZZ32 Metered account'), ('ENT-ZZ32F', 'ZZ32 Flat account')) as x(id, company)
       where a.id = v_tpl;
    exception when others then
      /* The copy of a live account: what live data allows. */
      raise notice 'SPEC 32 SELF-CHECK: the template account % could not be copied on live data (% SQLSTATE %), so checks 2 to 11 did not run.',
        v_tpl, sqlerrm, sqlstate;
      raise exception using errcode = 'ZZ999', message = 'setup fault';
    end setup;

    /* The self-check's own fixtures: nothing on live data shapes them, so a
       failure here is this migration's defect and raises. */
    <<own>>
    begin
      v_root := public.unit_root('ENT-ZZ32');
      v_rootf := public.unit_root('ENT-ZZ32F');
      insert into public.enterprise_units (account_id, parent_id, name) values ('ENT-ZZ32', v_root, 'ZZ32 Unit A') returning id into v_ua;
      insert into public.enterprise_units (account_id, parent_id, name) values ('ENT-ZZ32', v_root, 'ZZ32 Unit B') returning id into v_ub;
      insert into public.enterprise_cost_centres (id, account_id, name, owner, quarter, cap_quarter, unit_id) values
        ('CC-ZZ32-A', 'ENT-ZZ32', 'ZZ32 A', 'Self-check', '2026-Q4', 100000, v_ua),
        ('CC-ZZ32-B', 'ENT-ZZ32', 'ZZ32 B', 'Self-check', '2026-Q4', 100000, v_ub),
        ('CC-ZZ32-F', 'ENT-ZZ32F', 'ZZ32 F', 'Self-check', '2026-Q4', 100000, v_rootf);
      insert into public.enterprise_roles (id, account_id, name, description, system, can_raise, approves_finance, approves_it,
                                           approve_limit, can_view_billing, can_reveal_bank, can_manage_users, can_set_policy,
                                           mfa_required, sort_order)
      values ('ZZ32-ROLE', 'ENT-ZZ32', 'ZZ32 buyer', 'Spec 32 self-check', false, true, false, false, null, true, false, false, false, false, 9932);
      insert into auth.users (instance_id, id, aud, role, email, encrypted_password,
                              email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
                              confirmation_token, recovery_token, email_change, email_change_token_new)
      select '00000000-0000-0000-0000-000000000000', x.uid, 'authenticated', 'authenticated', x.mail, '',
             now(), now(), now(), jsonb_build_object('persona', x.persona, 'provider', 'email', 'providers', array['email']),
             '{}'::jsonb, '', '', '', ''
        from (values (v_uop, 'ub-op@selfcheck.invalid', 'operator'), (v_usp, 'ub-sp@selfcheck.invalid', 'partner'),
                     (v_usq, 'ub-sq@selfcheck.invalid', 'partner'), (v_uba, 'ub-ba@selfcheck.invalid', 'enterprise'),
                     (v_ubb, 'ub-bb@selfcheck.invalid', 'enterprise')) as x(uid, mail, persona);
      insert into public.profiles (id, persona, partner_id, account_id)
      values (v_uop, 'operator', null, null), (v_usp, 'partner', v_p, null), (v_usq, 'partner', v_q, null),
             (v_uba, 'enterprise', null, 'ENT-ZZ32'), (v_ubb, 'enterprise', null, 'ENT-ZZ32')
      on conflict (id) do update set persona = excluded.persona, partner_id = excluded.partner_id, account_id = excluded.account_id;
      insert into public.enterprise_users (id, account_id, user_id, name, email, title, role, can_raise, approves_finance,
                                           approves_it, approve_limit, status, unit_id, sort_order)
      values ('EU-ZZ32-A', 'ENT-ZZ32', v_uba, 'ZZ32 Buyer A', 'eu-zz32-a@selfcheck.invalid', 'Self-check', 'ZZ32-ROLE',
              true, false, false, null, 'active', v_ua, 9932),
             ('EU-ZZ32-B', 'ENT-ZZ32', v_ubb, 'ZZ32 Buyer B', 'eu-zz32-b@selfcheck.invalid', 'Self-check', 'ZZ32-ROLE',
              true, false, false, null, 'active', v_ub, 9933);
      insert into public.products (id, category_id, name, partner_id, seller, price, floor_price, list_price, model,
                                   billing_period, status, retired_on, retired_reason, currency)
      values ('ZZ32-P', v_cat, 'ZZ32 Metered', v_p, coalesce(v_pname, 'ZZ32 seller'), 0, 0, 0, 'monthly',
              'monthly', 'retired', v_a, 'Spec 32 self-check', v_cur),
             ('ZZ32-Q', v_cat, 'ZZ32 Flat', v_q, 'ZZ32 other seller', 0, 0, 0, 'monthly',
              'monthly', 'retired', v_a, 'Spec 32 self-check', v_cur);
      insert into public.product_meters (product_id, meter, label, unit, currency, included_per_unit, included_fixed, tiers, partner_id, set_by)
      values ('ZZ32-P', 'data', 'Data', 'GB', v_cur, 1, 0, v_tiers, v_p, 'Spec 32 self-check'),
             ('ZZ32-P', 'sms', 'SMS', 'SMS', v_cur, 0, 0, v_sms, v_p, 'Spec 32 self-check');
      insert into public.enterprise_subscriptions (id, account_id, product_id, name, seller, partner_id, vertical,
                                                   quantity, seats_used, unit_price, unit, monthly, cost_centre,
                                                   started, renews, status, auto_renew, contract_ref, why_suspended, sort_order, currency)
      values ('ZZ32-S1', 'ENT-ZZ32', 'ZZ32-P', 'ZZ32 Metered', coalesce(v_pname, 'ZZ32 seller'), v_p, 'iot',
              10, 0, 1.00, 'per SIM/mo', 10.00, 'CC-ZZ32-A', v_a, (v_a + interval '1 year')::date, 'active', true, null, null, 9932, v_cur),
             ('ZZ32-SQ', 'ENT-ZZ32', 'ZZ32-Q', 'ZZ32 Flat other', 'ZZ32 other seller', v_q, 'iot',
              1, 0, 1.00, 'per site/mo', 1.00, 'CC-ZZ32-A', v_a, (v_a + interval '1 year')::date, 'active', true, null, null, 9933, v_cur),
             ('ZZ32-F1', 'ENT-ZZ32F', 'ZZ32-Q', 'ZZ32 Flat one', 'ZZ32 other seller', v_q, 'security',
              3, 0, 7.25, 'per seat/mo', 21.75, 'CC-ZZ32-F', v_a, (v_a + interval '1 year')::date, 'active', true, null, null, 9934, v_cur),
             ('ZZ32-F2', 'ENT-ZZ32F', 'ZZ32-Q', 'ZZ32 Flat two', 'ZZ32 other seller', v_q, 'security',
              2, 0, 4.10, 'per seat/mo', 8.20, 'CC-ZZ32-F', v_a + 13, (v_a + interval '1 year')::date, 'active', true, null, null, 9935, v_cur);
    exception when others then
      raise exception 'SPEC 32 SELF-CHECK: the self-check''s own fixtures could not be inserted: % (SQLSTATE %)', sqlerrm, sqlstate;
    end own;

    /* The copy trigger gave the metered subscription both meters from its first month. */
    select count(*) into v_n from public.subscription_meters m where m.subscription_id = 'ZZ32-S1' and m.effective_from = v_a;
    select count(*) into v_m from public.subscription_meters m where m.subscription_id in ('ZZ32-SQ', 'ZZ32-F1', 'ZZ32-F2');
    if v_n <> 2 or v_m <> 0 then
      raise exception 'a new subscription was given % meters from its listing''s offer (and % went where there is none)', v_n, v_m;
    end if;

    /* ---- 2. idempotency, as the seller, last month ---- */
    select count(*) into v_m from public.usage_ingest_log;
    perform set_config('request.jwt.claims', json_build_object('sub', v_usp, 'role', 'authenticated')::text, true);
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_b + 4, 'quantity', 30, 'external_id', 'ZZ32-1'),
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_b + 4, 'quantity', 30, 'external_id', 'ZZ32-1'),
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_b + 4, 'quantity', 31, 'external_id', 'ZZ32-1'),
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', current_date + 1, 'quantity', 1, 'external_id', 'ZZ32-2'),
      jsonb_build_object('subscription_id', 'ZZ32-SQ', 'meter', 'data', 'occurred_on', v_b + 4, 'quantity', 1, 'external_id', 'ZZ32-3')));
    perform set_config('request.jwt.claims', null, true);
    select string_agg(x.value ->> 'status', ',' order by (x.value ->> 'index')::int) into v_txt
      from jsonb_array_elements(v_res -> 'results') x;
    select count(*) into v_n from public.usage_records r where r.subscription_id in ('ZZ32-S1', 'ZZ32-SQ');
    if v_txt is distinct from 'accepted,duplicate,refused,refused,refused' or v_n <> 1
       or (select count(*) from public.usage_ingest_log) <> v_m + 1 then
      raise exception 'a batch came back % with % rows written: %', v_txt, v_n, v_res;
    end if;
    if (v_res #>> '{results,2,reason}') is distinct from 'This external id was already recorded with a different quantity. Send a correction.' then
      raise exception 'the same external id with another quantity was refused for the wrong reason: %', v_res #>> '{results,2,reason}';
    end if;
    v_r1 := (v_res #>> '{results,0,id}')::uuid;

    /* A bad record never fails the batch: each is refused on its own, and the call is logged. */
    select count(*) into v_m from public.usage_ingest_log;
    perform set_config('request.jwt.claims', json_build_object('sub', v_usp, 'role', 'authenticated')::text, true);
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_b + 5, 'quantity', 1, 'external_id', repeat('x', 201)),
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_b + 5, 'quantity', 'NaN', 'external_id', 'ZZ32-nan'),
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_b + 5, 'quantity', 'Infinity', 'external_id', 'ZZ32-inf'),
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_b + 5, 'quantity', 1e13, 'external_id', 'ZZ32-big')));
    perform set_config('request.jwt.claims', null, true);
    select string_agg(x.value ->> 'status', ',' order by (x.value ->> 'index')::int) into v_txt
      from jsonb_array_elements(v_res -> 'results') x;
    if v_txt is distinct from 'refused,refused,refused,refused'
       or (select count(*) from public.usage_ingest_log) <> v_m + 1
       or exists (select 1 from public.usage_records r where r.subscription_id = 'ZZ32-S1' and r.external_id in ('ZZ32-nan', 'ZZ32-inf', 'ZZ32-big')) then
      raise exception 'bad records were not refused one at a time with the batch logged: %', v_res;
    end if;

    /* ---- 3. corrections ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_usp, 'role', 'authenticated')::text, true);
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('corrects', v_r1, 'quantity', 25, 'external_id', 'ZZ32-1c', 'reason', 'Meter reset')));
    v_r2 := (v_res #>> '{results,0,id}')::uuid;
    perform set_config('request.jwt.claims', null, true);
    v_x := public.usage_effective_quantity('ZZ32-S1', 'data', v_b);
    if v_r2 is null or v_x <> 25 then
      raise exception 'a correction added to the record rather than replacing it (% effective): %', v_x, v_res;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_usp, 'role', 'authenticated')::text, true);
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('corrects', v_r1, 'quantity', 20, 'external_id', 'ZZ32-1d', 'reason', 'Again')));
    v_txt := v_res #>> '{results,0,status}';
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('corrects', v_r2, 'quantity', 28, 'external_id', 'ZZ32-1e', 'reason', 'Final reading')));
    v_r3 := (v_res #>> '{results,0,id}')::uuid;
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_a + 3, 'quantity', 5, 'external_id', 'ZZ32-old')));
    v_err := v_res #>> '{results,0,status}';
    perform set_config('request.jwt.claims', null, true);
    v_x := public.usage_effective_quantity('ZZ32-S1', 'data', v_b);
    if v_txt <> 'refused' or v_r3 is null or v_x <> 28 then
      raise exception 'a second correction of one record was not refused (%), or correcting the correction did not work (% effective)', v_txt, v_x;
    end if;
    if v_err <> 'refused' then
      raise exception 'a seller recorded usage older than last month';
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_usq, 'role', 'authenticated')::text, true);
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('corrects', v_r3, 'quantity', 1, 'external_id', 'ZZ32-1f', 'reason', 'Not mine')));
    perform set_config('request.jwt.claims', null, true);
    if (v_res #>> '{results,0,status}') <> 'refused' then
      raise exception 'a seller corrected a record on another seller''s subscription';
    end if;

    /* The operator records any month from usage billing's start. */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uop, 'role', 'authenticated')::text, true);
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_a + 2, 'quantity', 400, 'external_id', 'ZZ32-A1'),
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'data', 'occurred_on', v_a + 9, 'quantity', 50, 'external_id', 'ZZ32-A2')));
    perform set_config('request.jwt.claims', null, true);
    v_ra1 := (v_res #>> '{results,0,id}')::uuid;
    v_ra2 := (v_res #>> '{results,1,id}')::uuid;
    if v_ra1 is null or v_ra2 is null then
      raise exception 'the operator could not record an earlier month: %', v_res;
    end if;

    /* ---- 4. rating ---- */
    v_res := public.rate_usage(v_b);
    select count(*) into v_n from public.usage_charges c where c.subscription_id = 'ZZ32-S1' and c.covers_month = v_a and c.kind = 'usage';
    select * into v_c from public.usage_charges c where c.subscription_id = 'ZZ32-S1' and c.meter = 'data' and c.covers_month = v_a;
    if v_n <> 2 or v_c.quantity <> 450 or v_c.included <> 10 or v_c.billable <> 440 or v_c.amount <> 135.00
       or jsonb_array_length(v_c.breakdown) <> 2 or v_c.state <> 'pending' then
      raise exception 'rating wrote % charges; data reads % used, % included, % billable, %', v_n, v_c.quantity, v_c.included, v_c.billable, v_c.amount;
    end if;
    select count(*) into v_n from public.usage_charges c
     where c.subscription_id = 'ZZ32-S1' and c.meter = 'sms' and c.covers_month = v_a and c.amount = 0 and c.quantity = 0;
    if v_n <> 1 then raise exception 'a meter with no usage was not rated at zero'; end if;
    v_res := public.rate_usage(v_b);
    select count(*) into v_n from public.usage_charges c where c.subscription_id = 'ZZ32-S1';
    if v_n <> 2 then raise exception 'a second run wrote charges again (% on file)', v_n; end if;

    /* ---- 5. restating ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uop, 'role', 'authenticated')::text, true);
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('corrects', v_ra2, 'quantity', 40, 'external_id', 'ZZ32-A2c', 'reason', 'Double-counted day')));
    perform set_config('request.jwt.claims', null, true);
    v_res := public.rate_usage(v_b);
    select * into v_c from public.usage_charges c where c.subscription_id = 'ZZ32-S1' and c.meter = 'data' and c.covers_month = v_a;
    select count(*) into v_n from public.usage_charges c where c.subscription_id = 'ZZ32-S1' and c.kind = 'adjustment';
    if v_c.quantity <> 440 or v_c.amount <> 132.50 or v_c.restated_at is null or v_n <> 0 then
      raise exception 'a correction before invoicing was not restated in place (%, %, % adjustments)', v_c.quantity, v_c.amount, v_n;
    end if;

    /* ---- 10. flat subscriptions bill exactly as before ---- */
    if v_rerun then
      raise notice 'SPEC 32 SELF-CHECK: this migration ran before, so the pre-migration billing body is not on file and check 10 compared nothing.';
    else
      <<t_old>>
      begin
        v_res := public.zz32_bill_before(v_b);
        v_oldok := true;
        select jsonb_agg(to_jsonb(i) || jsonb_build_object('lines',
                 (select jsonb_agg(to_jsonb(l) order by l.id) from public.enterprise_invoice_lines l where l.invoice_id = i.id))
                 order by i.id)
          into v_old from public.enterprise_invoices i where i.account_id = 'ENT-ZZ32F';
        raise exception using errcode = 'ZZ998', message = 'rolling the old run back';
      exception when sqlstate 'ZZ998' then
        null;
      when others then
        v_oldok := false;
        v_err := sqlerrm;
      end t_old;
      if not v_oldok then
        raise notice 'SPEC 32 SELF-CHECK: the pre-migration billing raised on live data (%), so check 10 did not run.', v_err;
      else
        <<t_new>>
        begin
          v_res := public.bill_account_subscriptions(v_b);
          select jsonb_agg(to_jsonb(i) || jsonb_build_object('lines',
                   (select jsonb_agg(to_jsonb(l) order by l.id) from public.enterprise_invoice_lines l where l.invoice_id = i.id))
                   order by i.id)
            into v_new from public.enterprise_invoices i where i.account_id = 'ENT-ZZ32F';
          raise exception using errcode = 'ZZ998', message = 'rolling the new run back';
        exception when sqlstate 'ZZ998' then
          null;
        end t_new;
        if v_old is null then
          raise notice 'SPEC 32 SELF-CHECK: the pre-migration billing raised nothing for the flat account on live data, so check 10 compared nothing.';
        elsif v_new is distinct from v_old then
          raise exception 'a flat account''s invoice differs from the pre-migration body''s: before % after %', v_old, v_new;
        elsif jsonb_array_length(v_old #> '{0,lines}') <> 2 then
          raise exception 'the flat account was billed % lines, where its two subscriptions were expected', jsonb_array_length(v_old #> '{0,lines}');
        end if;
      end if;
    end if;

    /* ---- 6. invoicing: flat and usage on one -S ---- */
    <<t_bill_a>>
    begin
      v_res := public.bill_account_subscriptions(v_b);
    exception when others then
      if v_oldok then
        raise exception 'billing raised (%) where the pre-migration body did not', sqlerrm;
      end if;
      raise notice 'SPEC 32 SELF-CHECK: billing raised on live data (%), so checks 6 to 9 and 11 did not run.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'billing fault';
    end t_bill_a;
    select * into v_i from public.enterprise_invoices i where i.id = v_inv_a;
    if v_i.id is null then
      select x.value ->> 'reason' into v_txt from jsonb_array_elements(v_res -> 'skipped') x where x.value ->> 'account' = 'ENT-ZZ32';
      if coalesce(v_txt, '') like '%not rated%' or v_txt is null then
        raise exception 'the metered account was not invoiced for % (%)', to_char(v_a, 'Mon YYYY'), coalesce(v_txt, 'no reason');
      end if;
      raise notice 'SPEC 32 SELF-CHECK: the metered account could not be invoiced on live data (%), so checks 6 to 9 and 11 did not run.', v_txt;
      raise exception using errcode = 'ZZ999', message = 'not invoiced';
    end if;
    v_rate := v_i.tax_rate;
    select count(*) into v_n from public.enterprise_invoice_lines l where l.invoice_id = v_inv_a and l.kind = 'usage';
    if v_n <> 2 or v_i.recurring <> 11.00 or v_i.oneoff <> 132.50
       or v_i.tax <> round(143.50 * v_rate / 100, 2) or v_i.total <> 143.50 + round(143.50 * v_rate / 100, 2) then
      raise exception '% has % usage lines, recurring %, oneoff %, tax %, total %', v_inv_a, v_n, v_i.recurring, v_i.oneoff, v_i.tax, v_i.total;
    end if;
    select * into v_c from public.usage_charges c where c.subscription_id = 'ZZ32-S1' and c.meter = 'data' and c.covers_month = v_a;
    select l.id into v_lid from public.enterprise_invoice_lines l where l.usage_charge_id = v_c.id;
    if v_c.state <> 'invoiced' or v_c.invoice_line_id is distinct from v_lid or v_lid is null
       or (select l.description from public.enterprise_invoice_lines l where l.id = v_lid)
          is distinct from format('ZZ32 Metered — Data, %s: 440 GB used, 10 GB included, 100 GB at 0.50, 330 GB at 0.25', to_char(v_a, 'Mon YYYY'))
       or (select l.quantity from public.enterprise_invoice_lines l where l.id = v_lid) is not null then
      raise exception 'the usage charge did not become an invoiced usage line that says it all (%)', v_lid;
    end if;

    /* ---- 9a. the usage line settles as SL-U ---- */
    if v_settle then
      v_sl := 'SL-U-' || v_lid;
      select * into v_line from public.settlement_lines l where l.id = v_sl;
      select f.fault into v_err from public.settlement_line_faults f
       where f.resolved_at is null and f.ref in (v_lid, v_sl) order by f.last_at desc limit 1;
      if v_line.id is null and v_err is not null then
        /* The writer faulted for the chosen seller's live set-up (its GL or plan). */
        raise notice 'SPEC 32 SELF-CHECK: settling % faulted on live data (%), so the rest of check 9 did not run.', v_lid, v_err;
        v_settle := false;
      elsif v_line.id is null then
        raise exception 'the usage line wrote no settlement line % and recorded no fault', v_sl;
      elsif v_line.held_reason is not null then
        raise notice 'SPEC 32 SELF-CHECK: % is held on live data (%), so the rest of check 9 did not run.', v_sl, v_line.held_reason;
        v_settle := false;
      elsif v_line.fx_rate is distinct from (case when v_i.currency = 'USD' then 1 else v_i.fx_rate end)
            or v_line.gross <> round((132.50 + round(132.50 * v_rate / 100, 2)) / v_line.fx_rate, 2) then
        raise exception '% converted at % (gross %), not at the invoice''s rate', v_sl, v_line.fx_rate, v_line.gross;
      elsif public.settlement_line_unbalanced(v_sl) is not null then
        raise exception '% does not balance: %', v_sl, public.settlement_line_unbalanced(v_sl);
      end if;
    end if;

    /* ---- 7. not rated yet ---- */
    v_res := public.bill_account_subscriptions(v_m0);
    select x.value ->> 'reason' into v_txt from jsonb_array_elements(v_res -> 'skipped') x where x.value ->> 'account' = 'ENT-ZZ32';
    if exists (select 1 from public.enterprise_invoices i where i.id = v_inv_b)
       or v_txt is distinct from format('Usage for %s is not rated yet.', to_char(v_b, 'Mon YYYY')) then
      raise exception 'an account with unrated usage was invoiced on the first night, or skipped for another reason (%)', v_txt;
    end if;
    if v_m0 + 2 <= current_date then
      <<t_third>>
      begin
        v_res := public.bill_account_subscriptions(v_m0 + 2);
        select count(*) into v_n from public.enterprise_invoice_lines l where l.invoice_id = v_inv_b and l.kind = 'subscription';
        select count(*) into v_m from public.enterprise_invoice_lines l where l.invoice_id = v_inv_b and l.kind in ('usage', 'credit');
        if v_n <> 2 or v_m <> 0 or not exists (select 1 from jsonb_array_elements(v_res -> 'usage_held') x where x.value ->> 'account' = 'ENT-ZZ32') then
          raise exception 'on the third night the invoice was not raised with the flat charges only (% flat, % usage)', v_n, v_m;
        end if;
        raise exception using errcode = 'ZZ998', message = 'rolling the third night back';
      exception when sqlstate 'ZZ998' then
        null;
      end t_third;
    else
      raise notice 'SPEC 32 SELF-CHECK: today is the 1st or 2nd, so the third-night case of check 7 did not run.';
    end if;

    /* ---- 8. late usage and corrections after invoicing ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uop, 'role', 'authenticated')::text, true);
    v_res := public.record_usage(jsonb_build_array(
      jsonb_build_object('subscription_id', 'ZZ32-S1', 'meter', 'sms', 'occurred_on', v_a + 20, 'quantity', 1000, 'external_id', 'ZZ32-A3')));
    v_res2 := public.record_usage(jsonb_build_array(
      jsonb_build_object('corrects', v_ra1, 'quantity', 10, 'external_id', 'ZZ32-A1c', 'reason', 'Wrong meter read')));
    perform set_config('request.jwt.claims', null, true);
    if (v_res #>> '{results,0,billed_next_month}') is distinct from 'true'
       or (v_res2 #>> '{results,0,billed_next_month}') is distinct from 'true'
       or not exists (select 1 from public.usage_records r where r.external_id = 'ZZ32-A3' and r.subscription_id = 'ZZ32-S1' and r.late) then
      raise exception 'late usage was not marked billed next month: % %', v_res, v_res2;
    end if;
    v_res := public.rate_usage(v_m0);
    select * into v_c from public.usage_charges c where c.subscription_id = 'ZZ32-S1' and c.meter = 'data' and c.covers_month = v_b and c.kind = 'usage';
    if v_c.quantity <> 28 or v_c.billable <> 18 or v_c.amount <> 9.00 then
      raise exception 'last month rated % used, % billable, %', v_c.quantity, v_c.billable, v_c.amount;
    end if;
    select * into v_c from public.usage_charges c where c.subscription_id = 'ZZ32-S1' and c.meter = 'sms' and c.covers_month = v_a and c.kind = 'adjustment';
    if v_c.id is null or v_c.amount <> 4.50 or v_c.state <> 'pending' or v_c.quantity_delta <> 1000 then
      raise exception 'late usage did not write a positive adjustment (% %)', v_c.amount, v_c.quantity_delta;
    end if;
    select * into v_c from public.usage_charges c where c.subscription_id = 'ZZ32-S1' and c.meter = 'data' and c.covers_month = v_a and c.kind = 'adjustment';
    if v_c.id is null or v_c.amount <> -112.50 or v_c.quantity_delta <> -390 then
      raise exception 'a downward correction after invoicing did not write a credit adjustment (% %)', v_c.amount, v_c.quantity_delta;
    end if;

    /* The unsettled path, in a savepoint of its own. */
    if v_settle then
      <<t_unsettled>>
      begin
        v_res := public.bill_account_subscriptions(v_m0);
        select l.id into v_lid from public.enterprise_invoice_lines l where l.invoice_id = v_inv_b and l.kind = 'credit';
        select * into v_line from public.settlement_lines l where l.id = v_sl;
        v_x := round((24.50 + round(24.50 * v_rate / 100, 2)) / v_line.fx_rate, 2);
        if v_lid is null or v_line.refunds <> v_x
           or not exists (select 1 from public.settlement_refund_applied a where a.invoice_line_id = v_lid and a.line_id = v_sl)
           or exists (select 1 from public.settlement_lines l where l.refund_of = v_sl) then
          raise exception 'the credit did not reduce the unsettled usage line through its refunds (% against %)', v_line.refunds, v_x;
        end if;
        raise exception using errcode = 'ZZ998', message = 'rolling the unsettled path back';
      exception when sqlstate 'ZZ998' then
        null;
      end t_unsettled;
      <<t_stmt>>
      begin
        insert into public.settlement_statements
        select (jsonb_populate_record(null::public.settlement_statements,
                  to_jsonb(s) || jsonb_build_object('id', 'ST-ZZ32', 'partner_id', v_p))).*
          from public.settlement_statements s order by s.id limit 1;
        update public.settlement_lines l set statement_id = 'ST-ZZ32' where l.id = v_sl;
        v_stmt := found;
      exception when others then
        v_stmt := false;
        raise notice 'SPEC 32 SELF-CHECK: a statement could not be made on live data (%), so the settled path of check 9 did not run.', sqlerrm;
      end t_stmt;
    end if;

    v_res := public.bill_account_subscriptions(v_m0);
    select * into v_i from public.enterprise_invoices i where i.id = v_inv_b;
    select count(*) into v_n from public.enterprise_invoice_lines l where l.invoice_id = v_inv_b and l.kind = 'usage';
    select count(*) into v_m from public.enterprise_invoice_lines l where l.invoice_id = v_inv_b and l.kind = 'credit' and l.amount = -24.50;
    if v_i.id is null or v_n <> 3 or v_m <> 1 or v_i.recurring <> 11.00 or v_i.oneoff <> -11.00
       or v_i.tax <> 0 or v_i.total <> 0 or v_i.status <> 'paid' or v_i.paid_on is distinct from v_i.issued then
      raise exception '% has % usage and % credit lines, recurring %, oneoff %, total %', v_inv_b, v_n, v_m, v_i.recurring, v_i.oneoff, v_i.total;
    end if;
    if not exists (select 1 from public.enterprise_invoice_lines l
                    where l.invoice_id = v_inv_b and l.kind = 'usage' and l.amount = 4.50
                      and l.description = format('ZZ32 Metered — SMS usage added to %s after it was billed: +1000 SMS', to_char(v_a, 'Mon YYYY'))) then
      raise exception 'the late usage did not become a usage line on the next invoice';
    end if;
    select * into v_c from public.usage_charges c
     where c.subscription_id = 'ZZ32-S1' and c.meter = 'data' and c.covers_month = v_a and c.state = 'pending';
    if v_c.id is null or v_c.amount <> -88.00 or v_c.split_from is null
       or (select x.amount from public.usage_charges x where x.id = v_c.split_from) <> -24.50 then
      raise exception 'a credit larger than the invoice was not applied only to 0 with the rest pending (% pending)', v_c.amount;
    end if;

    /* ---- 9b. the credit's settlement ---- */
    if v_settle then
      select l.id into v_lid from public.enterprise_invoice_lines l where l.invoice_id = v_inv_b and l.kind = 'credit';
      if v_stmt then
        select * into v_line from public.settlement_lines l where l.id = 'SL-RF-' || v_lid;
        if v_line.id is null or v_line.refund_of is distinct from v_sl or v_line.gross <> 0 or v_line.refunds <= 0
           or not exists (select 1 from public.settlement_refund_applied a where a.invoice_line_id = v_lid and a.line_id = v_line.id) then
          raise exception 'the credit on a settled usage line did not write an SL-RF- line';
        end if;
      end if;
      /* Only this seller's usage and credit lines: the other seller's terms are live data. */
      if exists (select 1 from public.settlement_lines l
                  where (l.invoice_line_id in (select il.id from public.enterprise_invoice_lines il
                                                where il.invoice_id in (v_inv_a, v_inv_b) and il.kind in ('usage', 'credit')
                                                  and il.partner_id = v_p)
                         or l.refund_of = v_sl)
                    and (l.gross < 0 or l.refunds < 0 or (l.source = 'subscription' and l.net < 0))) then
        raise exception 'a negative settlement line was written';
      end if;
      select string_agg(f.fault, '; ') into v_err
        from public.settlement_line_faults f
        join public.enterprise_invoice_lines il
          on f.ref in (il.id, 'SL-U-' || il.id, 'SL-RF-' || il.id)
       where f.resolved_at is null and il.invoice_id in (v_inv_a, v_inv_b)
         and il.kind in ('usage', 'credit') and il.partner_id = v_p;
      if v_err is not null then
        raise exception 'settling the usage lines recorded a fault: %', v_err;
      end if;
    end if;

    /* ---- 11. who reads what ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_uba, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select count(*) into v_n from public.usage_records r where r.subscription_id = 'ZZ32-S1';
    select count(*) into v_m from public.usage_to_date('ZZ32-S1');
    reset role;
    if v_n = 0 or v_m <> 2 then
      raise exception 'a buyer in the subscription''s unit reads % records and % running meters', v_n, v_m;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_ubb, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select count(*) into v_n from public.usage_records r where r.subscription_id = 'ZZ32-S1';
    select count(*) into v_m from public.usage_charges c where c.subscription_id = 'ZZ32-S1';
    select v_m + count(*) into v_m from public.subscription_meters m where m.subscription_id = 'ZZ32-S1';
    reset role;
    if v_n <> 0 or v_m <> 0 then
      raise exception 'a buyer outside the subscription''s unit reads % records and % charges or meters', v_n, v_m;
    end if;
    set local role authenticated;
    <<t_rate>>
    begin
      perform public.rate_usage(current_date);
      reset role;
      raise exception 'a buyer rated usage';
    exception when insufficient_privilege then
      reset role;
    end t_rate;
    set local role authenticated;
    <<t_write>>
    begin
      insert into public.usage_records (subscription_id, meter, occurred_on, quantity, external_id, source, recorded_by)
      values ('ZZ32-S1', 'data', v_b, 1, 'ZZ32-direct', 'seller', 'x');
      reset role;
      raise exception 'a buyer wrote a usage record directly';
    exception when insufficient_privilege then
      reset role;
    end t_write;
    set local role authenticated;
    <<t_write2>>
    begin
      update public.usage_charges c set amount = 0 where c.subscription_id = 'ZZ32-S1';
      reset role;
      raise exception 'a buyer changed a usage charge directly';
    exception when insufficient_privilege then
      reset role;
    end t_write2;
    perform set_config('request.jwt.claims', json_build_object('sub', v_usp, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select count(*) into v_n from public.usage_records r where r.partner_id is distinct from v_p;
    select count(*) into v_m from public.usage_records r where r.subscription_id = 'ZZ32-S1';
    reset role;
    if v_n <> 0 or v_m = 0 then
      raise exception 'a seller reads % records that are not theirs (and % of their own)', v_n, v_m;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_usq, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select count(*) into v_n from public.usage_records r where r.subscription_id = 'ZZ32-S1';
    select v_n + count(*) into v_n from public.usage_charges c where c.subscription_id = 'ZZ32-S1';
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if v_n <> 0 then
      raise exception 'another seller reads the subscription''s usage';
    end if;

    /* Records are never changed. */
    <<t_guard>>
    begin
      update public.usage_records r set quantity = 0 where r.id = v_r1;
      raise exception 'a usage record was changed in place';
    exception when raise_exception then
      if sqlerrm not like 'Usage records are never changed%' then raise; end if;
    end t_guard;

    v_ran := true;
    raise exception using errcode = 'ZZ999', message = 'rolling the usage billing checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end fx;
  perform set_config('request.jwt.claims', null, true);

  select count(*) into v_n from public.subscription_meters;
  select count(*) into v_m from public.usage_records;
  if v_ran then
    raise notice 'SPEC 32 SELF-CHECK: passed. % subscription meters and % usage records on file.', v_n, v_m;
  else
    raise notice 'SPEC 32 SELF-CHECK: passed as far as live data allowed (see above). % subscription meters and % usage records on file.', v_n, v_m;
  end if;
end chk $$;

drop function if exists public.zz32_bill_before(date);
drop function if exists public.zz32_close_before(text, numeric);

notify pgrst, 'reload schema';

commit;
