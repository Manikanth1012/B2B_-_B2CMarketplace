/*
 * Risk rules the operator adds, retires and switches.
 *
 * Spec 22 (docs/superpowers/specs/2026-12-05-risk-rules-the-operator-manages-design.md).
 * Applies after 20261201100000.
 *
 * `score_order` and `score_account_on` recognised each rule by its id in a
 * hard-coded chain, so a new row in `risk_rules` could never fire, and
 * nothing on the Rules tab added or removed a rule. Now:
 *
 *   1. `risk_rules` gains `kind` ('built_in' for the 17 seeded rules,
 *      'custom' for the operator's), the custom rule's `signal`,
 *      `comparator`, `value` and `per_each`, and `retired_at` / `retired_by`
 *      / `created_at` / `created_by`. A custom rule has a signal and a
 *      comparator; a built-in rule has neither. A retired rule is off. A
 *      label is unique among the live rules of the same kind of thing.
 *      `risk_rule_changes` gains `note` (why a rule was retired).
 *
 *   2. `risk_signals`: the catalogue a custom rule is built from (18
 *      signals), seeded here. The operator does not edit it: each signal
 *      needs SQL, so a new one arrives by migration.
 *
 *   3. `score_order` (latest copy from 20261127100000) and
 *      `score_account_on` (latest copy from 20261113600000) skip retired
 *      rules, gather the facts into a jsonb and score a custom rule in a new
 *      last branch through `risk_condition_holds`. The built-in branches are
 *      unchanged. A fact that is unknown (null) never fires. The account
 *      facts are gathered only when a live custom account rule is on.
 *
 *   4. `update_risk_rule` (latest copy from 20261113600000) refuses a retired
 *      rule. New: `save_risk_rule(p jsonb)` adds or edits a custom rule,
 *      `retire_risk_rule(id, note)` and `restore_risk_rule(id)`. All four
 *      are the operator's only (42501 otherwise) and audit every field they
 *      change. A restored rule comes back switched off.
 *
 * Who sees what: unchanged. Every risk table is read by the operator only;
 * every write is one of the functions above.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================= 0. the scores before === */

/* What the current scoring gives a sample of orders and accounts, kept for
   the self-check: after the copies below, the built-in rules must score
   them exactly the same. */
do $$
<<snap>>
declare
  v_id   uuid;
  v_acct record;
  v_s    jsonb;
begin
  create temp table if not exists risk_scores_before (what text, key text, score jsonb) on commit drop;
  truncate risk_scores_before;

  if to_regprocedure('public.score_order(uuid)') is not null then
    for v_id in
      select o.id from public.orders o order by o.created_at desc nulls last, o.id limit 25
    loop
      begin
        v_s := public.score_order(v_id);
      exception when others then
        v_s := jsonb_build_object('fault', sqlerrm);
      end;
      insert into risk_scores_before (what, key, score) values ('order', v_id::text, v_s);
    end loop;
  end if;

  if to_regprocedure('public.score_account_on(text,text,date)') is not null
     and to_regclass('public.account_risk') is not null then
    for v_acct in
      select ar.kind as acct_kind, ar.id as acct_id from public.account_risk ar order by ar.kind, ar.id limit 25
    loop
      begin
        v_s := public.score_account_on(v_acct.acct_kind, v_acct.acct_id, current_date);
      exception when others then
        v_s := jsonb_build_object('fault', sqlerrm);
      end;
      insert into risk_scores_before (what, key, score) values ('account', v_acct.acct_kind || ':' || v_acct.acct_id, v_s);
    end loop;
  end if;
end $$;

/* ======================================================= 1. the catalogue === */

create table if not exists public.risk_signals (
  id          text primary key,
  applies     text not null check (applies in ('order', 'account')),
  /* number, boolean (yes or no) or text: what a rule may compare it with. */
  type        text not null check (type in ('number', 'boolean', 'text')),
  /* A count: a rule on it may give its points for each one. */
  counts      boolean not null default false,
  /* The words a rule's sentence uses: "Adds 20 points when <label> is at least 500". */
  label       text not null,
  meaning     text not null,
  /* Example values, for a text signal. */
  hint        text,
  sort_order  integer not null default 0
);

/* False for a signal the marketplace does not record yet (channel): the
   drawer shows it disabled and save_risk_rule refuses a new rule on it. */
alter table public.risk_signals add column if not exists available boolean not null default true;

alter table public.risk_signals enable row level security;

drop policy if exists "operator_read_risk_signals" on public.risk_signals;
create policy "operator_read_risk_signals" on public.risk_signals for select to authenticated
  using (public.current_persona() = 'operator');

/* Read through the API by the operator (RLS above); written by migrations only. */
revoke all on public.risk_signals from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.risk_signals from authenticated;
grant select on public.risk_signals to authenticated;

insert into public.risk_signals (id, applies, type, counts, label, meaning, hint, sort_order) values
  ('order_total_usd',     'order',   'number',  false, 'the order total in USD',
     'The order total in US dollars at the latest rate on or before the order. With no rate it does not fire.', null, 1),
  ('account_age_days',    'order',   'number',  false, 'the buyer''s account age in days',
     'Days since the buyer signed up. A guest checkout does not fire.', null, 2),
  ('earlier_orders',      'order',   'number',  false, 'the buyer''s earlier orders',
     'The buyer''s earlier real orders (not awaiting payment, held, cancelled or failed). A guest checkout does not fire.', null, 3),
  ('failed_payments_24h', 'order',   'number',  false, 'refused payments in the last 24 hours',
     'Payment attempts refused in the last 24 hours, by the buyer or for this order.', null, 4),
  ('orders_last_hour',    'order',   'number',  false, 'the buyer''s checkouts in the last hour',
     'The buyer''s checkouts in the hour up to this order, this one included. A guest checkout does not fire.', null, 5),
  ('has_sim_line',        'order',   'boolean', false, 'the order has a SIM or eSIM line',
     'A line fulfilled as an eSIM, or a product filed or named as a SIM.', null, 6),
  ('guest_checkout',      'order',   'boolean', false, 'the order is a guest checkout',
     'Nobody was signed in when the order was placed.', null, 7),
  ('payment_method',      'order',   'text',    false, 'the payment method',
     'How the order was paid for.', 'card, wallet, carrier_billing, emi', 8),
  ('market',              'order',   'text',    false, 'the market',
     'The market the order was placed in.', 'IN, AE, KE', 9),
  ('currency',            'order',   'text',    false, 'the currency',
     'The currency the order was placed in.', 'INR, AED, KES, USD', 10),
  ('channel',             'order',   'text',    false, 'the channel',
     'The channel the order came through. Orders do not record one yet, so a rule on it does not fire.', null, 11),
  ('account_band',        'order',   'text',    false, 'the buyer''s account band',
     'The buyer''s account risk band from the last rescore. A guest, or a buyer not scored yet, does not fire.', 'low, review, high', 12),
  ('refunds_90d',         'account', 'number',  true,  'refunds requested in 90 days',
     'Refunds requested in the 90 days up to the day scored.', null, 21),
  ('disputes_180d',       'account', 'number',  true,  'disputes raised in 180 days',
     'Disputes raised in the 180 days up to the day scored.', null, 22),
  ('failed_payments_30d', 'account', 'number',  true,  'refused payments in 30 days',
     'Payment attempts refused in the 30 days up to the day scored.', null, 23),
  ('overdue_invoices',    'account', 'number',  true,  'overdue invoices',
     'Business invoices overdue on the day scored. A shopper has none.', null, 24),
  ('over_credit_limit',   'account', 'boolean', false, 'the business is over its credit limit',
     'The business''s exposure is above its credit limit. Never true for a shopper.', null, 25),
  ('orders_30d',          'account', 'number',  true,  'orders in 30 days',
     'Real orders (not awaiting payment, held, cancelled or failed) in the 30 days up to the day scored.', null, 26)
on conflict (id) do nothing;

/* Orders record no channel yet. */
update public.risk_signals s set available = false where s.id = 'channel' and s.available;

/* ===================================================== 2. the rules table === */

alter table public.risk_rules add column if not exists kind       text not null default 'built_in';
alter table public.risk_rules add column if not exists signal     text;
alter table public.risk_rules add column if not exists comparator text;
alter table public.risk_rules add column if not exists value      jsonb;
alter table public.risk_rules add column if not exists per_each   boolean not null default false;
alter table public.risk_rules add column if not exists retired_at timestamptz;
alter table public.risk_rules add column if not exists retired_by text;
alter table public.risk_rules add column if not exists created_at timestamptz not null default now();
alter table public.risk_rules add column if not exists created_by text;

alter table public.risk_rule_changes add column if not exists note text;

alter table public.risk_rules drop constraint if exists risk_rules_kind_check;
alter table public.risk_rules add constraint risk_rules_kind_check
  check (kind in ('built_in', 'custom'));

alter table public.risk_rules drop constraint if exists risk_rules_comparator_check;
alter table public.risk_rules add constraint risk_rules_comparator_check
  check (comparator is null or comparator in ('>=', '>', '<=', '<', '=', 'in', 'true'));

/* A custom rule has a signal and a comparator; a built-in rule has neither
   (its logic is in the scoring functions). */
alter table public.risk_rules drop constraint if exists risk_rules_shape_check;
alter table public.risk_rules add constraint risk_rules_shape_check
  check ((kind = 'custom' and signal is not null and comparator is not null)
         or (kind = 'built_in' and signal is null and comparator is null and value is null and not per_each));

/* A retired rule is switched off. */
alter table public.risk_rules drop constraint if exists risk_rules_retired_off_check;
alter table public.risk_rules add constraint risk_rules_retired_off_check
  check (retired_at is null or not enabled);

alter table public.risk_rules drop constraint if exists risk_rules_signal_fkey;
alter table public.risk_rules add constraint risk_rules_signal_fkey
  foreign key (signal) references public.risk_signals(id);

create unique index if not exists risk_rules_live_label_key
  on public.risk_rules (applies, lower(label)) where retired_at is null;

/* ===================================================== 3. a custom rule === */

/* Whether a custom rule's condition holds for a fact. A fact that is unknown
   (null) never fires; nor does a comparator the signal's type does not take. */
create or replace function public.risk_condition_holds(p_type text, p_cmp text, p_value jsonb, p_fact jsonb)
returns boolean language plpgsql immutable set search_path = public as $$
<<rc>>
declare
  v_n numeric;
  v_t numeric;
  v_s text;
begin
  if p_fact is null or jsonb_typeof(p_fact) = 'null' then
    return false;
  end if;
  if p_type = 'boolean' then
    return p_cmp = 'true' and jsonb_typeof(p_fact) = 'boolean' and p_fact = 'true'::jsonb;
  elsif p_type = 'number' then
    if jsonb_typeof(p_fact) <> 'number' or p_value is null or jsonb_typeof(p_value) <> 'number' then
      return false;
    end if;
    v_n := (p_fact #>> '{}')::numeric;
    v_t := (p_value #>> '{}')::numeric;
    if p_cmp = '>=' then
      return v_n >= v_t;
    elsif p_cmp = '>' then
      return v_n > v_t;
    elsif p_cmp = '<=' then
      return v_n <= v_t;
    elsif p_cmp = '<' then
      return v_n < v_t;
    elsif p_cmp = '=' then
      return v_n = v_t;
    end if;
    return false;
  elsif p_type = 'text' then
    if p_cmp not in ('=', 'in') or p_value is null or jsonb_typeof(p_value) <> 'array' then
      return false;
    end if;
    v_s := lower(btrim(p_fact #>> '{}'));
    return exists (select 1 from jsonb_array_elements_text(p_value) as e(v) where lower(btrim(e.v)) = v_s);
  end if;
  return false;
end $$;

revoke all on function public.risk_condition_holds(text, text, jsonb, jsonb) from public, anon, authenticated;

/* ===================================================== 4. scoring an order === */

/* `score_order`, copied from 20261127100000 (its latest definition). Changed
   only: a retired rule is skipped, each rule is read with its signal's type,
   the facts are gathered into `v_facts`, and a last branch scores a custom
   rule. The built-in branches are as they were. */
create or replace function public.score_order(p_order uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<so>>
declare
  v_o         public.orders%rowtype;
  v_at        timestamptz;
  v_band_acct text;
  v_joined    timestamptz;
  v_earlier   integer := 0;
  v_median    numeric;
  v_sim       boolean := false;
  v_new_addr  boolean := false;
  v_failed    integer := 0;
  v_burst     integer := 0;
  v_rate      numeric;
  v_usd       numeric;
  v_facts     jsonb;
  rr          record;
  v_pts       integer;
  v_score     integer := 0;
  v_reasons   jsonb := '[]'::jsonb;
  v_review    integer;
  v_hold      integer;
  v_band      text;
begin
  select * into v_o from public.orders o where o.id = p_order;
  if not found then
    raise exception 'There is no order % to score.', p_order;
  end if;
  v_at := coalesce(v_o.created_at, now());

  if v_o.user_id is not null then
    select ar.band into v_band_acct
      from public.account_risk ar
     where ar.kind = 'shopper' and ar.id = v_o.user_id::text;

    select u.created_at into v_joined from auth.users u where u.id = v_o.user_id;

    select count(*) into v_earlier
      from public.orders e
     where e.user_id = v_o.user_id and e.id <> v_o.id and e.account_id is null
       and e.created_at < v_at
       and (v_o.payment_ref is null or e.payment_ref is distinct from v_o.payment_ref)
       and e.status not in ('held', 'awaiting_payment', 'cancelled', 'failed');

    select percentile_cont(0.5) within group (order by e.total) into v_median
      from public.orders e
     where e.user_id = v_o.user_id and e.id <> v_o.id and e.account_id is null
       and e.created_at < v_at
       and (v_o.payment_ref is null or e.payment_ref is distinct from v_o.payment_ref)
       and e.status not in ('held', 'awaiting_payment', 'cancelled', 'failed')
       and e.currency = v_o.currency;

    select count(distinct coalesce(e.payment_ref, e.order_ref)) into v_burst
      from public.orders e
     where e.user_id = v_o.user_id and e.account_id is null
       and (e.id = v_o.id
            or (e.created_at > v_at - interval '1 hour' and e.created_at <= v_at
                and e.status not in ('awaiting_payment', 'cancelled', 'failed')));
  end if;

  /* A SIM or eSIM line: one fulfilled as an eSIM, or a product filed or named
     as a SIM (the IoT SIMs ship). */
  select exists (
    select 1
      from public.order_items i
      left join public.products p on p.id = i.product_id
      left join public.categories c on c.id = p.category_id
     where i.order_id = v_o.id
       and (i.fulfil = 'esim' or p.fulfil = 'esim'
            or concat_ws(' ', c.id, c.name, p.sub_category, i.product_name) ~* '\m(e-?)?sims?\M'))
    into v_sim;

  /* To an address none of the buyer's earlier orders went to. */
  if v_sim and v_earlier > 0 and v_o.shipping_address is not null then
    v_new_addr := not exists (
      select 1 from public.orders e
       where e.user_id = v_o.user_id and e.id <> v_o.id and e.account_id is null
         and e.created_at < v_at
         and (v_o.payment_ref is null or e.payment_ref is distinct from v_o.payment_ref)
         and e.status not in ('held', 'awaiting_payment', 'cancelled', 'failed')
         and e.shipping_address = v_o.shipping_address);
  end if;

  /* Refused attempts in the last day, by the buyer or for this order. */
  select count(*) into v_failed
    from public.payment_attempts pa
   where pa.state = 'failed'
     and ((v_o.user_id is not null and pa.user_id = v_o.user_id) or pa.order_ref = v_o.order_ref)
     and coalesce(pa.decided_at, pa.started_at) > now() - interval '24 hours';

  /* The total in dollars, at the latest rate on or before the order. */
  if v_o.currency = 'USD' then
    v_usd := v_o.total;
  else
    select f.rate into v_rate
      from public.fx_rates f
     where f.base = 'USD' and f.quote = v_o.currency and f.as_of <= v_at::date
     order by f.as_of desc limit 1;
    if v_rate > 0 then v_usd := v_o.total / v_rate; end if;
  end if;

  /* The facts a custom rule reads (risk_signals). Unknown is null. Orders
     record no channel yet, so it is read from the row when there is one. */
  v_facts := jsonb_build_object(
    'order_total_usd',     v_usd,
    'account_age_days',    floor(extract(epoch from (v_at - v_joined)) / 86400)::integer,
    'earlier_orders',      case when v_o.user_id is null then null else v_earlier end,
    'failed_payments_24h', v_failed,
    'orders_last_hour',    case when v_o.user_id is null then null else v_burst end,
    'has_sim_line',        v_sim,
    'guest_checkout',      v_o.user_id is null,
    'payment_method',      v_o.payment_method,
    'market',              v_o.market,
    'currency',            v_o.currency,
    'channel',             to_jsonb(v_o) ->> 'channel',
    'account_band',        v_band_acct);

  for rr in
    select r.*, sg.type as signal_type
      from public.risk_rules r
      left join public.risk_signals sg on sg.id = r.signal
     where r.applies = 'order' and r.enabled and r.retired_at is null
     order by r.sort_order, r.id
  loop
    v_pts := 0;
    if rr.id = 'o-account-review' then
      if v_band_acct = 'review' then v_pts := rr.points; end if;
    elsif rr.id = 'o-account-high' then
      if v_band_acct = 'high' then v_pts := rr.points; end if;
    elsif rr.id = 'o-new-account' then
      if v_joined > v_at - rr.threshold * interval '1 day' then v_pts := rr.points; end if;
    elsif rr.id = 'o-first-order' then
      if v_o.user_id is not null and v_earlier = 0 then v_pts := rr.points; end if;
    elsif rr.id = 'o-big-order' then
      if v_median > 0 and v_o.total > rr.threshold * v_median then v_pts := rr.points; end if;
    elsif rr.id = 'o-sim-line' then
      if v_sim then v_pts := rr.points; end if;
    elsif rr.id = 'o-sim-new-address' then
      if v_new_addr then v_pts := rr.points; end if;
    elsif rr.id = 'o-guest' then
      if v_o.user_id is null then v_pts := rr.points; end if;
    elsif rr.id = 'o-failed-payments' then
      if v_failed >= rr.threshold then v_pts := rr.points; end if;
    elsif rr.id = 'o-burst' then
      if v_burst >= rr.threshold then v_pts := rr.points; end if;
    elsif rr.id = 'o-carrier-emi' then
      if v_o.payment_method in ('carrier_billing', 'emi') and v_usd > rr.threshold then v_pts := rr.points; end if;
    elsif rr.kind = 'custom' then
      if public.risk_condition_holds(rr.signal_type, rr.comparator, rr.value, v_facts -> rr.signal) then
        if rr.per_each then
          v_pts := floor((v_facts ->> rr.signal)::numeric)::integer * rr.points;
          if rr.threshold is not null then
            if rr.points >= 0 then
              v_pts := least(v_pts, rr.threshold::integer);
            else
              v_pts := greatest(v_pts, -(rr.threshold::integer));
            end if;
          end if;
        else
          v_pts := rr.points;
        end if;
      end if;
    end if;

    if v_pts <> 0 then
      v_score := v_score + v_pts;
      v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('rule', rr.id, 'label', rr.label, 'points', v_pts));
    end if;
  end loop;

  select s.review_at, s.hold_at into v_review, v_hold from public.risk_settings s where s.kind = 'order';
  v_review := coalesce(v_review, 40);
  v_hold := coalesce(v_hold, 70);
  if v_score >= v_hold then
    v_band := 'hold';
  elsif v_score >= v_review then
    v_band := 'review';
  else
    v_band := 'low';
  end if;

  return jsonb_build_object('score', v_score, 'band', v_band, 'reasons', v_reasons);
end $$;

comment on function public.score_order(uuid) is
  'The risk score of an order: the enabled, live order rules that fired (built-in and custom), the band, and the reasons. Read-only.';

revoke all on function public.score_order(uuid) from public, anon, authenticated;

/* =================================================== 5. scoring an account === */

/* `score_account_on`, copied from 20261113600000 (its latest definition).
   Changed only: a retired rule is skipped, each rule is read with its
   signal's type, the facts are gathered into `v_facts` when a live custom
   account rule is on, and a last branch scores a custom rule. The built-in
   branches are as they were. */
create or replace function public.score_account_on(p_kind text, p_id text, p_as_of date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
<<sa>>
declare
  v_user    uuid;
  rr        record;
  v_n       integer;
  v_pts     integer;
  v_score   integer := 0;
  v_reasons jsonb := '[]'::jsonb;
  v_review  integer;
  v_high    integer;
  v_band    text;
  v_facts   jsonb := '{}'::jsonb;
  f_refunds integer := 0;
  f_disputes integer := 0;
  f_failed  integer := 0;
  f_overdue integer := 0;
  f_over    boolean := false;
  f_orders  integer := 0;
begin
  if p_kind is null or p_kind not in ('shopper', 'business') then
    raise exception 'An account to score is a shopper or a business, not %.', coalesce(p_kind, 'nothing');
  end if;
  if p_as_of is null then
    raise exception 'Say which day to score % as of.', coalesce(p_id, 'the account');
  end if;
  if p_kind = 'shopper' then
    if coalesce(p_id, '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'There is no shopper %.', coalesce(p_id, 'without an id');
    end if;
    v_user := p_id::uuid;
  end if;

  /* The facts a custom rule reads (risk_signals), gathered only when one is on. */
  if exists (select 1 from public.risk_rules c
              where c.applies = 'account' and c.kind = 'custom' and c.enabled and c.retired_at is null) then
    select count(*) into f_refunds
      from public.refunds f
     where f.requested > p_as_of - 90 and f.requested <= p_as_of
       and ((p_kind = 'shopper' and f.user_id = v_user)
            or (p_kind = 'business' and f.account_id = p_id));
    select count(*) into f_disputes
      from public.disputes d
     where d.raised > p_as_of - 180 and d.raised <= p_as_of
       and ((p_kind = 'business' and d.account_id = p_id)
            or (p_kind = 'shopper' and d.kind = 'order'
                and exists (select 1 from public.orders o
                             where o.order_ref = d.order_ref and o.user_id = v_user and o.account_id is null)));
    select count(*) into f_failed
      from public.payment_attempts pa
     where pa.state = 'failed'
       and coalesce(pa.decided_at, pa.started_at)::date > p_as_of - 30
       and coalesce(pa.decided_at, pa.started_at)::date <= p_as_of
       and ((p_kind = 'shopper' and pa.user_id = v_user)
            or (p_kind = 'business'
                and pa.wallet_id in (select w.id from public.wallets w where w.account_id = p_id)));
    if p_kind = 'business' then
      select count(*) into f_overdue
        from public.enterprise_invoices i
       where i.account_id = p_id
         and (i.status = 'overdue' or (i.status = 'open' and i.due < p_as_of));
      f_over := exists (select 1 from public.account_exposure(p_id) x
                          join public.enterprise_billing b on b.account_id = p_id
                         where x.total > b.credit_limit);
    end if;
    select count(*) into f_orders
      from public.orders o
     where o.created_at::date > p_as_of - 30 and o.created_at::date <= p_as_of
       and o.status not in ('held', 'awaiting_payment', 'cancelled', 'failed')
       and ((p_kind = 'shopper' and o.user_id = v_user and o.account_id is null)
            or (p_kind = 'business' and o.account_id = p_id));
    v_facts := jsonb_build_object(
      'refunds_90d',         f_refunds,
      'disputes_180d',       f_disputes,
      'failed_payments_30d', f_failed,
      'overdue_invoices',    f_overdue,
      'over_credit_limit',   f_over,
      'orders_30d',          f_orders);
  end if;

  for rr in
    select r.*, sg.type as signal_type
      from public.risk_rules r
      left join public.risk_signals sg on sg.id = r.signal
     where r.applies = 'account' and r.enabled and r.retired_at is null
     order by r.sort_order, r.id
  loop
    v_pts := 0;
    if rr.id = 'a-refunds' then
      select count(*) into v_n
        from public.refunds f
       where f.requested > p_as_of - 90 and f.requested <= p_as_of
         and ((p_kind = 'shopper' and f.user_id = v_user)
              or (p_kind = 'business' and f.account_id = p_id));
      v_pts := v_n * rr.points;
      if rr.threshold is not null then v_pts := least(v_pts, rr.threshold::integer); end if;
    elsif rr.id = 'a-disputes' then
      select count(*) into v_n
        from public.disputes d
       where d.raised > p_as_of - 180 and d.raised <= p_as_of
         and ((p_kind = 'business' and d.account_id = p_id)
              or (p_kind = 'shopper' and d.kind = 'order'
                  and exists (select 1 from public.orders o
                               where o.order_ref = d.order_ref and o.user_id = v_user and o.account_id is null)));
      v_pts := v_n * rr.points;
    elsif rr.id = 'a-failed-payments' then
      select count(*) into v_n
        from public.payment_attempts pa
       where pa.state = 'failed'
         and coalesce(pa.decided_at, pa.started_at)::date > p_as_of - 30
         and coalesce(pa.decided_at, pa.started_at)::date <= p_as_of
         and ((p_kind = 'shopper' and pa.user_id = v_user)
              or (p_kind = 'business'
                  and pa.wallet_id in (select w.id from public.wallets w where w.account_id = p_id)));
      v_pts := v_n * rr.points;
      if rr.threshold is not null then v_pts := least(v_pts, rr.threshold::integer); end if;
    elsif rr.id = 'a-bursts' then
      select count(*) into v_n
        from (select o.created_at::date as on_day
                from public.orders o
               where o.created_at::date > p_as_of - 30 and o.created_at::date <= p_as_of
                 and o.status not in ('awaiting_payment', 'cancelled', 'failed')
                 and ((p_kind = 'shopper' and o.user_id = v_user and o.account_id is null)
                      or (p_kind = 'business' and o.account_id = p_id))
               group by o.created_at::date
              having count(distinct coalesce(o.payment_ref, o.requisition_id, o.order_ref)) >= rr.threshold) b;
      if v_n > 0 then v_pts := rr.points; end if;
    elsif rr.id = 'a-over-credit' then
      if p_kind = 'business' and exists (select 1 from public.account_exposure(p_id) x
                                           join public.enterprise_billing b on b.account_id = p_id
                                          where x.total > b.credit_limit) then
        v_pts := rr.points;
      end if;
    elsif rr.id = 'a-overdue' then
      if p_kind = 'business' and exists (select 1 from public.enterprise_invoices i
                                          where i.account_id = p_id
                                            and (i.status = 'overdue' or (i.status = 'open' and i.due < p_as_of))) then
        v_pts := rr.points;
      end if;
    elsif rr.kind = 'custom' then
      if public.risk_condition_holds(rr.signal_type, rr.comparator, rr.value, v_facts -> rr.signal) then
        if rr.per_each then
          v_pts := floor((v_facts ->> rr.signal)::numeric)::integer * rr.points;
          if rr.threshold is not null then
            if rr.points >= 0 then
              v_pts := least(v_pts, rr.threshold::integer);
            else
              v_pts := greatest(v_pts, -(rr.threshold::integer));
            end if;
          end if;
        else
          v_pts := rr.points;
        end if;
      end if;
    end if;

    if v_pts <> 0 then
      v_score := v_score + v_pts;
      v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('rule', rr.id, 'label', rr.label, 'points', v_pts));
    end if;
  end loop;

  select s.review_at, s.hold_at into v_review, v_high from public.risk_settings s where s.kind = 'account';
  v_review := coalesce(v_review, 40);
  v_high := coalesce(v_high, 70);
  if v_score >= v_high then
    v_band := 'high';
  elsif v_score >= v_review then
    v_band := 'review';
  else
    v_band := 'low';
  end if;

  return jsonb_build_object('score', v_score, 'band', v_band, 'reasons', v_reasons);
end $$;

revoke all on function public.score_account_on(text, text, date) from public, anon, authenticated;

/* ====================================================== 6. tuning a rule === */

/* `update_risk_rule`, copied from 20261113600000 (its latest definition).
   Changed only: a retired rule is refused, and the persona refusal carries
   42501. */
create or replace function public.update_risk_rule(
  p_id text, p_points integer, p_enabled boolean, p_threshold numeric
) returns jsonb language plpgsql security definer set search_path = public as $$
<<ur>>
declare
  r        public.risk_rules%rowtype;
  v_by     text;
  v_thr    numeric;
  v_n      integer := 0;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace tunes the risk rules.' using errcode = '42501';
  end if;
  select * into r from public.risk_rules x where x.id = p_id for update;
  if not found then
    raise exception 'There is no risk rule %.', coalesce(p_id, '(no id)');
  end if;
  if r.retired_at is not null then
    raise exception '% is retired. Restore it before changing it.', r.label;
  end if;
  if p_points is null then
    raise exception 'Points must be a whole number.';
  end if;
  if p_points < -50 or p_points > 100 then
    raise exception 'Points must be between −50 and 100.';
  end if;
  if p_enabled is null then
    raise exception 'Say whether the rule is on or off.';
  end if;
  /* A rule without a threshold keeps none. */
  if r.threshold is null then
    v_thr := null;
  else
    if p_threshold is null or p_threshold::text in ('NaN', 'Infinity', '-Infinity') or p_threshold <= 0 then
      raise exception 'This rule needs a threshold above zero.';
    end if;
    v_thr := p_threshold;
  end if;

  v_by := public.risk_operator_name();

  if r.points is distinct from p_points then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'points', r.points::text, p_points::text, v_by);
    v_n := v_n + 1;
  end if;
  if r.enabled is distinct from p_enabled then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'enabled', r.enabled::text, p_enabled::text, v_by);
    v_n := v_n + 1;
  end if;
  if r.threshold is distinct from v_thr then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'threshold', r.threshold::text, v_thr::text, v_by);
    v_n := v_n + 1;
  end if;

  if v_n > 0 then
    update public.risk_rules x
       set points = p_points, enabled = p_enabled, threshold = v_thr,
           updated_at = now(), updated_by = v_by
     where x.id = r.id;
  end if;

  return jsonb_build_object('id', r.id, 'changed', v_n);
end $$;

revoke all on function public.update_risk_rule(text, integer, boolean, numeric) from public, anon;
grant execute on function public.update_risk_rule(text, integer, boolean, numeric) to authenticated;

/* ============================================== 7. adding and editing one === */

/* Adds a custom rule (no `id`) or edits one (`id`). The checks
   `ruleDraftProblem` makes on the screen (src/lib/risk.ts), made again here.
   p: {id?, applies, label, signal, comparator, value, points, per_each,
   threshold (the cap, with per_each), enabled}. */
create or replace function public.save_risk_rule(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sv>>
declare
  r          public.risk_rules%rowtype;
  sg         public.risk_signals%rowtype;
  v_by       text;
  v_id       text;
  v_new      boolean;
  v_applies  text;
  v_label    text;
  v_cmp      text;
  v_value    jsonb;
  v_list     jsonb;
  v_num      numeric;
  v_points   integer;
  v_per_each boolean := false;
  v_cap      numeric;
  v_enabled  boolean := true;
  v_slug     text;
  v_try      text;
  v_i        integer := 1;
  v_n        integer := 0;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace adds or edits risk rules.' using errcode = '42501';
  end if;
  if p is null or jsonb_typeof(p) <> 'object' then
    raise exception 'Say what the rule is.';
  end if;

  v_id := nullif(btrim(coalesce(p ->> 'id', '')), '');
  v_new := v_id is null;
  if v_new then
    v_applies := p ->> 'applies';
  else
    select * into r from public.risk_rules x where x.id = v_id for update;
    if not found then
      raise exception 'There is no risk rule %.', v_id;
    end if;
    if r.kind <> 'custom' then
      raise exception '% is a built-in rule. Its points, threshold and switch are set on its row.', r.label;
    end if;
    if r.retired_at is not null then
      raise exception '% is retired. Restore it before changing it.', r.label;
    end if;
    v_applies := r.applies;
  end if;
  if v_applies is null or v_applies not in ('order', 'account') then
    raise exception 'A rule applies to orders or to accounts, not %.', coalesce(v_applies, 'nothing');
  end if;

  /* The label: required, and unique among the live rules of its kind. */
  v_label := btrim(coalesce(p ->> 'label', ''));
  if v_label = '' then
    raise exception 'Give the rule a label.';
  end if;
  if length(v_label) > 80 then
    raise exception 'A label is at most 80 characters.';
  end if;
  if exists (select 1 from public.risk_rules x
              where x.applies = v_applies and x.retired_at is null
                and lower(x.label) = lower(v_label) and x.id is distinct from v_id) then
    raise exception 'Another % rule is already called %.', v_applies, v_label;
  end if;

  /* The signal, and a comparator its type takes. */
  select * into sg from public.risk_signals x where x.id = p ->> 'signal';
  if not found then
    raise exception 'There is no signal %.', coalesce(p ->> 'signal', '(none)');
  end if;
  if sg.applies <> v_applies then
    raise exception '% is read from an %, so it cannot be used in an % rule.', sg.label, sg.applies, v_applies;
  end if;
  if not sg.available and (v_new or r.signal is distinct from sg.id) then
    raise exception '% is not recorded yet, so a rule on it would never fire.', sg.label;
  end if;
  v_cmp := p ->> 'comparator';
  if v_cmp is null
     or not ((sg.type = 'number' and v_cmp in ('>=', '>', '<=', '<', '='))
             or (sg.type = 'boolean' and v_cmp = 'true')
             or (sg.type = 'text' and v_cmp in ('=', 'in'))) then
    raise exception '"%" does not compare %, which is %.', coalesce(v_cmp, 'nothing'), sg.label,
      case sg.type when 'number' then 'a number' when 'boolean' then 'yes or no' else 'text' end;
  end if;

  /* The value: a number; one text value for "is", one or more for "is one
     of"; none for a yes-or-no signal. */
  v_value := p -> 'value';
  if sg.type = 'boolean' then
    v_value := null;
  elsif sg.type = 'number' then
    if v_value is null or jsonb_typeof(v_value) <> 'number' then
      raise exception 'Give a number to compare % with.', sg.label;
    end if;
  else
    if v_value is not null and jsonb_typeof(v_value) = 'string' then
      v_value := jsonb_build_array(v_value);
    end if;
    if v_value is null or jsonb_typeof(v_value) <> 'array' then
      raise exception 'Give the values to compare % with.', sg.label;
    end if;
    select coalesce(jsonb_agg(distinct btrim(e.v)), '[]'::jsonb) into v_list
      from jsonb_array_elements_text(v_value) as e(v)
     where btrim(e.v) <> '';
    if jsonb_array_length(v_list) = 0 then
      raise exception 'Give at least one value to compare % with.', sg.label;
    end if;
    if v_cmp = '=' and jsonb_array_length(v_list) <> 1 then
      raise exception '"is" takes one value. Use "is one of" for several.';
    end if;
    v_value := v_list;
  end if;

  /* Points, as update_risk_rule checks them. */
  if jsonb_typeof(p -> 'points') is distinct from 'number' then
    raise exception 'Points must be a whole number.';
  end if;
  v_num := (p ->> 'points')::numeric;
  if v_num <> trunc(v_num) then
    raise exception 'Points must be a whole number.';
  end if;
  if v_num < -50 or v_num > 100 then
    raise exception 'Points must be between −50 and 100.';
  end if;
  v_points := v_num::integer;

  /* For each one, with an optional cap: count signals only. */
  if jsonb_typeof(p -> 'per_each') = 'boolean' then
    v_per_each := (p ->> 'per_each')::boolean;
  elsif coalesce(jsonb_typeof(p -> 'per_each'), 'null') <> 'null' then
    raise exception 'Say whether the points are given for each one.';
  end if;
  if v_per_each and not sg.counts then
    raise exception '% is not a count, so its points cannot be given for each one.', sg.label;
  end if;
  if jsonb_typeof(p -> 'threshold') = 'number' then
    v_cap := (p ->> 'threshold')::numeric;
  elsif coalesce(jsonb_typeof(p -> 'threshold'), 'null') <> 'null' then
    raise exception 'A cap must be a number.';
  end if;
  if v_cap is not null and not v_per_each then
    raise exception 'A cap is only for a rule that gives its points for each one.';
  end if;
  /* Whole and bounded: scoring reads the cap as an integer. */
  if v_cap is not null and (v_cap <> trunc(v_cap) or v_cap < 1 or v_cap > 10000) then
    raise exception 'A cap must be a whole number from 1 to 10000.';
  end if;

  if jsonb_typeof(p -> 'enabled') = 'boolean' then
    v_enabled := (p ->> 'enabled')::boolean;
  elsif coalesce(jsonb_typeof(p -> 'enabled'), 'null') <> 'null' then
    raise exception 'Say whether the rule is on or off.';
  end if;

  v_by := public.risk_operator_name();

  if v_new then
    /* o-c-<slug> or a-c-<slug>; -2, -3 … when taken (a retired rule keeps its id). */
    v_slug := btrim(left(btrim(regexp_replace(lower(v_label), '[^a-z0-9]+', '-', 'g'), '-'), 40), '-');
    if v_slug = '' then
      v_slug := 'rule';
    end if;
    loop
      v_try := (case when v_applies = 'order' then 'o-c-' else 'a-c-' end) || v_slug
               || (case when v_i > 1 then '-' || v_i::text else '' end);
      exit when not exists (select 1 from public.risk_rules x where x.id = v_try);
      v_i := v_i + 1;
    end loop;
    v_id := v_try;

    /* Two saves racing past the label check above meet the unique index. */
    begin
      insert into public.risk_rules (id, applies, label, points, enabled, threshold, unit, sort_order,
                                     kind, signal, comparator, value, per_each,
                                     updated_at, updated_by, created_at, created_by)
      values (v_id, v_applies, v_label, v_points, v_enabled, v_cap, null,
              coalesce((select max(x.sort_order) from public.risk_rules x where x.applies = v_applies), 0) + 1,
              'custom', sg.id, v_cmp, v_value, v_per_each,
              now(), v_by, now(), v_by);
    exception when unique_violation then
      raise exception 'Another % rule is already called %.', v_applies, v_label;
    end;

    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (v_id, 'created', null, v_label, v_by);
    return jsonb_build_object('id', v_id, 'created', true, 'changed', 1);
  end if;

  if r.label is distinct from v_label then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'label', r.label, v_label, v_by);
    v_n := v_n + 1;
  end if;
  if r.signal is distinct from sg.id then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'signal', r.signal, sg.id, v_by);
    v_n := v_n + 1;
  end if;
  if r.comparator is distinct from v_cmp then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'comparator', r.comparator, v_cmp, v_by);
    v_n := v_n + 1;
  end if;
  if r.value is distinct from v_value then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'value', r.value::text, v_value::text, v_by);
    v_n := v_n + 1;
  end if;
  if r.points is distinct from v_points then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'points', r.points::text, v_points::text, v_by);
    v_n := v_n + 1;
  end if;
  if r.per_each is distinct from v_per_each then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'per_each', r.per_each::text, v_per_each::text, v_by);
    v_n := v_n + 1;
  end if;
  if r.threshold is distinct from v_cap then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'threshold', r.threshold::text, v_cap::text, v_by);
    v_n := v_n + 1;
  end if;
  if r.enabled is distinct from v_enabled then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'enabled', r.enabled::text, v_enabled::text, v_by);
    v_n := v_n + 1;
  end if;

  if v_n > 0 then
    begin
      update public.risk_rules x
         set label = v_label, signal = sg.id, comparator = v_cmp, value = v_value, points = v_points,
             per_each = v_per_each, threshold = v_cap, enabled = v_enabled,
             updated_at = now(), updated_by = v_by
       where x.id = r.id;
    exception when unique_violation then
      raise exception 'Another % rule is already called %.', v_applies, v_label;
    end;
  end if;

  return jsonb_build_object('id', r.id, 'created', false, 'changed', v_n);
end $$;

revoke all on function public.save_risk_rule(jsonb) from public, anon;
grant execute on function public.save_risk_rule(jsonb) to authenticated;

/* ============================================ 8. retiring and restoring === */

/* Retired, never deleted: reasons and the audit name the rule. A retired
   rule is switched off, never scored, and hidden from the rule tables. */
create or replace function public.retire_risk_rule(p_id text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rt>>
declare
  r     public.risk_rules%rowtype;
  v_by  text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace retires risk rules.' using errcode = '42501';
  end if;
  select * into r from public.risk_rules x where x.id = p_id for update;
  if not found then
    raise exception 'There is no risk rule %.', coalesce(p_id, '(no id)');
  end if;
  if r.retired_at is not null then
    raise exception '% is already retired.', r.label;
  end if;

  v_by := public.risk_operator_name();
  insert into public.risk_rule_changes (rule_id, field, was, now, by_name, note)
  values (r.id, 'retired', 'false', 'true', v_by, nullif(btrim(coalesce(p_note, '')), ''));
  if r.enabled then
    insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
    values (r.id, 'enabled', 'true', 'false', v_by);
  end if;

  update public.risk_rules x
     set retired_at = now(), retired_by = v_by, enabled = false, updated_at = now(), updated_by = v_by
   where x.id = r.id;

  return jsonb_build_object('id', r.id, 'retired', true);
end $$;

revoke all on function public.retire_risk_rule(text, text) from public, anon;
grant execute on function public.retire_risk_rule(text, text) to authenticated;

/* Back among the live rules, switched off: the operator switches it on when
   ready. Refused while a live rule of its kind has its label. */
create or replace function public.restore_risk_rule(p_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rs>>
declare
  r     public.risk_rules%rowtype;
  v_by  text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace restores risk rules.' using errcode = '42501';
  end if;
  select * into r from public.risk_rules x where x.id = p_id for update;
  if not found then
    raise exception 'There is no risk rule %.', coalesce(p_id, '(no id)');
  end if;
  if r.retired_at is null then
    raise exception '% is not retired.', r.label;
  end if;
  if exists (select 1 from public.risk_rules x
              where x.applies = r.applies and x.retired_at is null and lower(x.label) = lower(r.label)) then
    raise exception 'Another % rule is already called %. Rename or retire it first.', r.applies, r.label;
  end if;

  v_by := public.risk_operator_name();
  insert into public.risk_rule_changes (rule_id, field, was, now, by_name)
  values (r.id, 'retired', 'true', 'false', v_by);

  begin
    update public.risk_rules x
       set retired_at = null, retired_by = null, updated_at = now(), updated_by = v_by
     where x.id = r.id;
  exception when unique_violation then
    raise exception 'Another % rule is already called %. Rename or retire it first.', r.applies, r.label;
  end;

  return jsonb_build_object('id', r.id, 'retired', false, 'enabled', false);
end $$;

revoke all on function public.restore_risk_rule(text) from public, anon;
grant execute on function public.restore_risk_rule(text) to authenticated;

/* ========================================================= 9. self-check === */

do $$
<<chk>>
declare
  v_n      integer;
  v_op     uuid;
  v_cons   uuid;
  v_ord    uuid;
  v_biz    text;
  v_id     text;
  v_aid    text;
  v_res    jsonb;
  v_s      jsonb;
  v_before jsonb;
  v_row    record;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.risk_signals') is null then
    raise exception 'risk_signals is missing';
  end if;
  select count(*) into v_n from public.risk_signals;
  if v_n < 18 then
    raise exception 'the signal catalogue has % signals, not 18', v_n;
  end if;
  select count(*) into v_n from public.risk_rules r where r.kind = 'built_in';
  if v_n < 17 then
    raise notice 'RISK RULES SELF-CHECK: % built-in rules, not 17 (the seed is missing some).', v_n;
  end if;
  if exists (select 1 from public.risk_rules r where r.kind = 'custom' and r.id !~ '^[oa]-c-') then
    raise exception 'a custom rule has an id outside o-c- / a-c-';
  end if;
  if has_function_privilege('anon', 'public.save_risk_rule(jsonb)', 'execute')
     or has_function_privilege('anon', 'public.retire_risk_rule(text,text)', 'execute')
     or has_function_privilege('anon', 'public.restore_risk_rule(text)', 'execute')
     or has_function_privilege('anon', 'public.update_risk_rule(text,integer,boolean,numeric)', 'execute') then
    raise exception 'an anonymous caller can change the risk rules';
  end if;
  if not has_function_privilege('authenticated', 'public.save_risk_rule(jsonb)', 'execute')
     or not has_function_privilege('authenticated', 'public.retire_risk_rule(text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.restore_risk_rule(text)', 'execute') then
    raise exception 'the Risk screen cannot call the rule functions';
  end if;
  if has_function_privilege('authenticated', 'public.risk_condition_holds(text,text,jsonb,jsonb)', 'execute')
     or has_function_privilege('authenticated', 'public.score_order(uuid)', 'execute')
     or has_function_privilege('authenticated', 'public.score_account_on(text,text,date)', 'execute') then
    raise exception 'the scoring is callable through the API';
  end if;
  if not has_table_privilege('authenticated', 'public.risk_signals', 'select') then
    raise exception 'the Risk screen cannot read the signal catalogue';
  end if;
  if has_table_privilege('anon', 'public.risk_signals', 'select')
     or has_table_privilege('anon', 'public.risk_signals', 'insert')
     or has_table_privilege('authenticated', 'public.risk_signals', 'insert')
     or has_table_privilege('authenticated', 'public.risk_signals', 'update')
     or has_table_privilege('authenticated', 'public.risk_signals', 'delete')
     or has_table_privilege('authenticated', 'public.risk_signals', 'truncate') then
    raise exception 'the signal catalogue can be read anonymously or written through the API';
  end if;
  if exists (select 1 from public.risk_signals s where s.id = 'channel' and s.available) then
    raise exception 'the channel signal is offered although orders do not record one';
  end if;

  /* ---- the built-in scores are unchanged ---- */
  select count(*) into v_n from risk_scores_before;
  if v_n = 0 then
    raise notice 'RISK RULES SELF-CHECK: no order or account to compare, so the unchanged-scores check ran on none.';
  end if;
  for v_row in select b.what, b.key, b.score from risk_scores_before b loop
    begin
      if v_row.what = 'order' then
        v_s := public.score_order(v_row.key::uuid);
      else
        v_s := public.score_account_on(split_part(v_row.key, ':', 1),
                                       substr(v_row.key, strpos(v_row.key, ':') + 1), current_date);
      end if;
    exception when others then
      v_s := jsonb_build_object('fault', sqlerrm);
    end;
    if v_s is distinct from v_row.score then
      raise exception 'the % % scored % before and % now', v_row.what, v_row.key, v_row.score, v_s;
    end if;
  end loop;

  /* ---- a custom rule, retired and restored: rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    select pr.id into v_cons from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
    /* An order score_order can give a dollar total: in USD, or whose latest
       rate on or before it (the lookup score_order makes) is above zero. */
    select o.id into v_ord
      from public.orders o
     where o.total >= 0
       and (o.currency = 'USD'
            or (select f.rate from public.fx_rates f
                 where f.base = 'USD' and f.quote = o.currency
                   and f.as_of <= coalesce(o.created_at, now())::date
                 order by f.as_of desc limit 1) > 0)
     order by o.created_at desc nulls last, o.id
     limit 1;
    select ea.id into v_biz from public.enterprise_accounts ea order by ea.id limit 1;
    if v_op is null or v_cons is null or v_ord is null then
      raise notice 'RISK RULES SELF-CHECK SKIPPED: no operator or shopper profile, or no order with a dollar total, so the custom rule, retire, restore and refusal checks did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    v_before := public.score_order(v_ord);

    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);

    /* A custom order rule: the order total in USD is at least 0, so any
       known dollar total fires it. */
    v_res := public.save_risk_rule(jsonb_build_object(
      'applies', 'order', 'label', 'Self-check order total', 'signal', 'order_total_usd',
      'comparator', '>=', 'value', 0, 'points', 7));
    v_id := v_res ->> 'id';
    if v_id is null or v_id not like 'o-c-%' then
      raise exception 'a custom order rule was given the id %', v_id;
    end if;
    if not exists (select 1 from public.risk_rule_changes c where c.rule_id = v_id and c.field = 'created') then
      raise exception 'adding a rule was not audited';
    end if;
    v_s := public.score_order(v_ord);
    if not exists (select 1 from jsonb_array_elements(v_s -> 'reasons') as e(v)
                    where e.v ->> 'rule' = v_id and (e.v ->> 'points')::integer = 7) then
      raise exception 'the rule order_total_usd >= 0 did not score order % (%)', v_ord, v_s;
    end if;
    if (v_s ->> 'score')::integer <> (v_before ->> 'score')::integer + 7 then
      raise exception 'the custom rule changed the rest of the score (% before, % now)', v_before, v_s;
    end if;

    /* The same label twice is refused. */
    begin
      perform public.save_risk_rule(jsonb_build_object(
        'applies', 'order', 'label', 'self-check ORDER total', 'signal', 'order_total_usd',
        'comparator', '>', 'value', 2, 'points', 1));
      raise exception 'a second order rule took the same label';
    exception when raise_exception then
      if sqlerrm not like 'Another order rule is already called%' then raise; end if;
    end;

    /* A comparator the signal's type does not take is refused. */
    begin
      perform public.save_risk_rule(jsonb_build_object(
        'applies', 'order', 'label', 'Self-check SIM', 'signal', 'has_sim_line',
        'comparator', '>=', 'value', 1, 'points', 5));
      raise exception 'a yes-or-no signal took "at least"';
    exception when raise_exception then
      if sqlerrm not like '%does not compare%' then raise; end if;
    end;

    /* Retired: off, not scored, audited, and update_risk_rule refuses it. */
    perform public.retire_risk_rule(v_id, 'Self-check');
    if not exists (select 1 from public.risk_rules r where r.id = v_id and r.retired_at is not null and not r.enabled) then
      raise exception 'a retired rule is not retired and off';
    end if;
    if not exists (select 1 from public.risk_rule_changes c
                    where c.rule_id = v_id and c.field = 'retired' and c.now = 'true' and c.note = 'Self-check') then
      raise exception 'retiring a rule was not audited with its note';
    end if;
    v_s := public.score_order(v_ord);
    if exists (select 1 from jsonb_array_elements(v_s -> 'reasons') as e(v) where e.v ->> 'rule' = v_id) then
      raise exception 'a retired rule still scored order %', v_ord;
    end if;
    begin
      perform public.update_risk_rule(v_id, 7, true, null);
      raise exception 'a retired rule was switched back on';
    exception when raise_exception then
      if sqlerrm not like '%Restore it before changing it.' then raise; end if;
    end;

    /* Restored: live again, off until switched on, then scoring again. */
    perform public.restore_risk_rule(v_id);
    if not exists (select 1 from public.risk_rules r where r.id = v_id and r.retired_at is null and not r.enabled) then
      raise exception 'a restored rule is still retired, or came back switched on';
    end if;
    if not exists (select 1 from public.risk_rule_changes c where c.rule_id = v_id and c.field = 'retired' and c.now = 'false') then
      raise exception 'restoring a rule was not audited';
    end if;
    perform public.update_risk_rule(v_id, 7, true, null);
    v_s := public.score_order(v_ord);
    if not exists (select 1 from jsonb_array_elements(v_s -> 'reasons') as e(v) where e.v ->> 'rule' = v_id) then
      raise exception 'a restored rule switched on did not score order %', v_ord;
    end if;

    /* A custom account rule, on a business. */
    if v_biz is null then
      raise notice 'RISK RULES SELF-CHECK: no business account, so the custom account rule was not checked.';
    else
      v_res := public.save_risk_rule(jsonb_build_object(
        'applies', 'account', 'label', 'Self-check orders', 'signal', 'orders_30d',
        'comparator', '>=', 'value', 0, 'points', 3));
      v_aid := v_res ->> 'id';
      if v_aid is null or v_aid not like 'a-c-%' then
        raise exception 'a custom account rule was given the id %', v_aid;
      end if;
      v_s := public.score_account_on('business', v_biz, current_date);
      if not exists (select 1 from jsonb_array_elements(v_s -> 'reasons') as e(v)
                      where e.v ->> 'rule' = v_aid and (e.v ->> 'points')::integer = 3) then
        raise exception 'the rule orders_30d >= 0 did not score business % (%)', v_biz, v_s;
      end if;
    end if;

    /* Anybody but the operator is refused, with 42501, before any other
       check: the rule is retired first, so a refusal for being retired
       would not pass for the persona refusal. */
    perform public.retire_risk_rule(v_id, 'Self-check');
    perform set_config('request.jwt.claims', json_build_object('sub', v_cons, 'role', 'authenticated')::text, true);
    set local role authenticated;
    begin
      perform public.save_risk_rule(jsonb_build_object(
        'applies', 'order', 'label', 'Self-check shopper', 'signal', 'guest_checkout',
        'comparator', 'true', 'points', 5));
      reset role;
      raise exception 'a shopper added a risk rule';
    exception when insufficient_privilege then
      reset role;
    end;
    set local role authenticated;
    begin
      perform public.retire_risk_rule(v_id, 'Self-check');
      reset role;
      raise exception 'a shopper retired a risk rule';
    exception when insufficient_privilege then
      reset role;
    end;
    set local role authenticated;
    begin
      perform public.update_risk_rule(v_id, 1, false, null);
      reset role;
      raise exception 'a shopper tuned a risk rule';
    exception when insufficient_privilege then
      reset role;
    end;
    set local role authenticated;
    begin
      perform public.restore_risk_rule(v_id);
      reset role;
      raise exception 'a shopper restored a risk rule';
    exception when insufficient_privilege then
      reset role;
    end;
    /* Granted select (checked above), so this is RLS answering, not a refusal. */
    set local role authenticated;
    select count(*) into v_n from public.risk_signals;
    reset role;
    if v_n <> 0 then
      raise exception 'a shopper read the signal catalogue';
    end if;

    perform set_config('request.jwt.claims', null, true);
    raise exception using errcode = 'ZZ999', message = 'rolling the risk rules check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  reset role;
  perform set_config('request.jwt.claims', null, true);
end $$;

/* So the API sees save_risk_rule, retire_risk_rule, restore_risk_rule and the
   new columns straight away. */
notify pgrst, 'reload schema';

commit;
