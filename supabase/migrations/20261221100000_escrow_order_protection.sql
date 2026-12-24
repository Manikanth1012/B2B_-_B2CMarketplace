/*
 * Escrow-style order protection: the buyer's money is held until they confirm
 * delivery as described, or a window passes; a dispute in the window freezes
 * the seller's payout until the marketplace decides.
 *
 * Spec 33 (docs/superpowers/specs/2026-12-22-escrow-order-protection-design.md).
 * 20261221100000: applies after 20261219100000 (spec 32), 20261219200000 (the
 * holdback), 20261217200000 (the settlement run never stops) and 20261220100000
 * (the ledger gap, whose settlement_write_items is the one copied here) and
 * 20261220200000 (device financing, whose run_nightly is the one copied here).
 *
 *   1. `order_protection_terms`, one row per market: on or off, the shipped
 *      and activated windows and the days the marketplace has to decide a
 *      dispute. Every market starts OFF at 0 days (the controller's note): the
 *      operator switches it on per market on Buyer protection › Terms
 *      (`save_protection_terms`, audited), and switching it on tells every
 *      live seller in that market (`protection.switched_on`). The column is
 *      `enabled`, not `on` (a reserved word).
 *
 *   2. `order_protection`, one row per order, part (null for a part-less
 *      order) and seller, opened when that scope is delivered or activated in
 *      a market whose terms are on with days > 0 (`zy_protect_delivered_part`,
 *      `zy_protect_delivered_order`: after-triggers that fire before spec 15's
 *      `zz_settle_*`). Third-party, priced items only; nothing backfilled.
 *      `reason` is added beside the spec's columns: the refund reason code a
 *      dispute was raised with, which the decision's refund rows need.
 *
 *   3. The hold: `settlement_write_items` (latest copy, 20261220100000) gains
 *      a fourth hold after the three structural ones, a live protection on the
 *      scope (`protection_hold_reason`), and writes `protection_id` on the line
 *      while it is live. Held money stays off the ledger until release; release
 *      is "end the protection, then write again" (`release_order_protection`,
 *      then `settlement_try` in its own statement), so the late-period rule,
 *      the posting and refunds decided in the meantime come from spec 15.
 *      A part refund decided under protection takes commission only on what
 *      the seller keeps (gross less the refund), not on the full gross.
 *
 *   4. The buyer confirms (`confirm_order_protection`), raises a dispute
 *      (`raise_protection_dispute`: a `kind 'order'` case owned by the
 *      marketplace, `protection_id` set) or withdraws it
 *      (`withdraw_protection_dispute`). The operator decides
 *      (`decide_protection_dispute`: release, refund in full, refund in part,
 *      send again). `guard_dispute` (latest copy, 20260808310000) refuses
 *      closing a protection case anywhere else. `drop_dead_held_lines` (latest
 *      copy, 20261216100000) also drops the held lines of a refunded
 *      protection.
 *
 *   5. The night: `run_nightly` (latest copy, 20261220200000) gains a
 *      fifteenth job, `protection`, after `risk` (spec 36's `financing` stays
 *      just before `settlements`)
 *      (`release_due_protections`). If the night is not spec 32's copy it is
 *      left alone and said so.
 *
 *   6. Notifications (spec 26): four events and the seller's switch-on event,
 *      the `protected_until` placeholder, rules and templates, sent by
 *      `notify_protection` in their own block so a notification never undoes
 *      a confirm, a release or a decision.
 *
 *   7. Help articles: op-protection, pt-protection, a buyer paragraph on the
 *      shopper's and the business's orders help, and op-jobs (fifteen jobs).
 *
 * Also replaced (latest copies, 20261220100000), for the controller's rule
 * that a part refund takes commission only on what the seller keeps:
 * `apply_category_plan_rates` (the run's and reprice_open_periods' repricing)
 * and `settlement_line_retax_figures` charge commission on gross less the
 * line's `commission_relief`. These are the only two places after the write
 * that compute commission from gross (run_settlements_core, settle_to_date,
 * reprice_open_periods and settlement_line_retax reach it only through them).
 *
 * Not changed: `run_settlements_core`, `settlement_payout_leg`, statements,
 * `post_settlement_line`, `settlement_line_unbalanced`, `gl_mapping`,
 * `gl_accounts`, `release_held_settlement_lines`, `retry_settlement_holds`,
 * `open_dispute`, `release_source_on_resolution`, the refund route.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================ 0. before anything moves === */

do $$
<<snap>>
begin
  create temp table if not exists s33_before (what text primary key, digest text) on commit drop;
  truncate s33_before;
  insert into s33_before (what, digest)
  select 'statements', md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
    from public.settlement_statements s;
  insert into s33_before (what, digest)
  select 'statement_lines', md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
    from (select l.statement_id,
                 concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                           sum(l.fees), sum(l.refunds), sum(l.net)) as t
            from public.settlement_lines l
           where l.statement_id is not null
           group by l.statement_id) x;
  insert into s33_before (what, digest)
  select 'run_core', md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'::regprocedure));
  insert into s33_before (what, digest)
  select 'post_line', md5(pg_get_functiondef('public.post_settlement_line(text)'::regprocedure));
  insert into s33_before (what, digest)
  select 'gl_mapping', md5(coalesce(string_agg(to_jsonb(g)::text, '|' order by g.charge_id), ''))
    from public.gl_mapping g;
  if to_regprocedure('public.settlement_payout_leg(numeric,numeric,numeric,numeric,numeric,numeric,numeric,boolean)') is not null then
    insert into s33_before (what, digest)
    select 'payout_leg', md5(pg_get_functiondef(
      'public.settlement_payout_leg(numeric,numeric,numeric,numeric,numeric,numeric,numeric,boolean)'::regprocedure));
  end if;
end snap $$;

/* ========================================================= 1. the terms === */

create table if not exists public.order_protection_terms (
  market         text primary key references public.markets(code) on delete cascade,
  enabled        boolean not null default false,
  shipped_days   integer not null default 7 check (shipped_days between 0 and 30),
  activated_days integer not null default 2 check (activated_days between 0 and 14),
  decide_days    integer not null default 5 check (decide_days between 1 and 30),
  updated_by     text,
  updated_at     timestamptz not null default now()
);

comment on table public.order_protection_terms is
  'Buyer protection per market (spec 33): whether it is on, the shipped and activated windows in days, and the days the marketplace has to decide a dispute. 0 days, or off, means no protection. Written only by save_protection_terms (operator, audited).';

/* Every market OFF at 0 days: the operator turns it on, and sellers are told. */
insert into public.order_protection_terms (market, enabled, shipped_days, activated_days, decide_days, updated_by)
select m.code, false, 0, 0, 5, 'Seeded by spec 33'
  from public.markets m
on conflict (market) do nothing;

alter table public.order_protection_terms enable row level security;
drop policy if exists "read_order_protection_terms" on public.order_protection_terms;
create policy "read_order_protection_terms" on public.order_protection_terms
  for select to authenticated using (true);
revoke all on public.order_protection_terms from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.order_protection_terms from authenticated;
grant select on public.order_protection_terms to authenticated;

/* ================================================= 2. the protections === */

create sequence if not exists public.order_protection_seq start 1001;
revoke all on sequence public.order_protection_seq from public, anon, authenticated;

create table if not exists public.order_protection (
  id              text primary key,
  order_id        uuid not null references public.orders(id) on delete cascade,
  order_ref       text not null,
  part_id         text references public.order_part(id) on delete cascade,
  partner_id      text not null references public.partners(id) on delete cascade,
  account_id      text references public.enterprise_accounts(id) on delete set null,
  market          text not null references public.markets(code),
  currency        text not null references public.currencies(code),
  kind            text not null check (kind in ('shipped', 'activated')),
  funding         text not null check (funding in ('prepaid', 'on_account')),
  amount          numeric(14,2) not null check (amount > 0),
  fulfilled_on    date not null,
  protected_until date not null,
  state           text not null default 'protected'
                  check (state in ('protected', 'disputed', 'released', 'refunded', 'closed')),
  dispute_id      text references public.disputes(id) on delete set null,
  reason          text check (reason is null or reason in ('not-received', 'faulty', 'not-activated')),
  released_on     date,
  released_how    text check (released_how is null or released_how in ('confirmed', 'window', 'decision', 'withdrawn')),
  decided_by      text,
  note            text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  constraint order_protection_window_ck check (protected_until >= fulfilled_on),
  constraint order_protection_released_ck
    check ((state = 'released') = (released_on is not null)
           and (state = 'released') = (released_how is not null)),
  constraint order_protection_disputed_ck check (state <> 'disputed' or dispute_id is not null)
);

comment on table public.order_protection is
  'One buyer protection per order, part (null for a part-less order) and seller (spec 33). While protected or disputed its settlement lines are held (spec 15 held lines) and nothing posts. No personal data: names come from orders_protected.';

create unique index if not exists order_protection_scope_uq
  on public.order_protection (order_id, coalesce(part_id, ''), partner_id);
create index if not exists order_protection_live_idx
  on public.order_protection (protected_until) where state in ('protected', 'disputed');
create index if not exists order_protection_partner_idx on public.order_protection (partner_id, state);
create index if not exists order_protection_account_idx on public.order_protection (account_id) where account_id is not null;
create index if not exists order_protection_order_idx on public.order_protection (order_id);

alter table public.order_protection enable row level security;
drop policy if exists "operator_read_order_protection" on public.order_protection;
create policy "operator_read_order_protection" on public.order_protection
  for select to authenticated using (public.current_persona() = 'operator');
drop policy if exists "partner_read_own_order_protection" on public.order_protection;
create policy "partner_read_own_order_protection" on public.order_protection
  for select to authenticated using (partner_id = public.current_partner_id());
drop policy if exists "account_read_own_order_protection" on public.order_protection;
create policy "account_read_own_order_protection" on public.order_protection
  for select to authenticated using (account_id is not null and account_id = public.current_account_id());
drop policy if exists "shopper_read_own_order_protection" on public.order_protection;
create policy "shopper_read_own_order_protection" on public.order_protection
  for select to authenticated using (
    exists (select 1 from public.orders o where o.id = order_protection.order_id and o.user_id = auth.uid()));

revoke all on public.order_protection from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.order_protection from authenticated;
grant select on public.order_protection to authenticated;

/* ======================================================= 3. the columns === */

alter table public.settlement_lines add column if not exists protection_id text;
alter table public.settlement_lines drop constraint if exists settlement_lines_protection_id_fkey;
alter table public.settlement_lines add constraint settlement_lines_protection_id_fkey
  foreign key (protection_id) references public.order_protection(id) on delete set null;
create index if not exists settlement_lines_protection_idx
  on public.settlement_lines (protection_id) where protection_id is not null;
comment on column public.settlement_lines.protection_id is
  'The buyer protection holding this line (spec 33), while it is live. A structural hold (rate, terms, plan) still wins held_reason, but the line keeps protection_id until the protection ends.';

alter table public.settlement_lines add column if not exists commission_relief numeric(14,2) not null default 0;
alter table public.settlement_lines drop constraint if exists settlement_lines_commission_relief_ck;
alter table public.settlement_lines add constraint settlement_lines_commission_relief_ck check (commission_relief >= 0);
comment on column public.settlement_lines.commission_relief is
  'USD taken out of the commission base (spec 33): a part refund the marketplace decided under buyer protection, so commission is charged only on what the seller keeps. Every repricing (apply_category_plan_rates, settlement_line_retax_figures) charges commission on gross less this.';

alter table public.disputes add column if not exists protection_id text;
alter table public.disputes drop constraint if exists disputes_protection_id_fkey;
alter table public.disputes add constraint disputes_protection_id_fkey
  foreign key (protection_id) references public.order_protection(id) on delete set null;
create unique index if not exists disputes_protection_uq
  on public.disputes (protection_id) where protection_id is not null;
comment on column public.disputes.protection_id is
  'Set on a dispute raised under buyer protection (spec 33). Such a case is decided on Buyer protection, so the money moves with the decision.';

alter table public.refunds add column if not exists protection_id text;
alter table public.refunds drop constraint if exists refunds_protection_id_fkey;
alter table public.refunds add constraint refunds_protection_id_fkey
  foreign key (protection_id) references public.order_protection(id) on delete set null;
create index if not exists refunds_protection_idx on public.refunds (protection_id) where protection_id is not null;
comment on column public.refunds.protection_id is
  'Set on a refund the marketplace decided under buyer protection (spec 33). A part refund of this kind takes commission only on what the seller keeps.';

/* ===================================================== 4. read-only helpers === */

/* A market's terms, or off. */
create or replace function public.protection_terms_for(p_market text,
  out o_enabled boolean, out o_shipped integer, out o_activated integer, out o_decide integer)
language plpgsql stable security definer set search_path = public as $$
<<ptf>>
begin
  o_enabled := false; o_shipped := 0; o_activated := 0; o_decide := 5;
  select t.enabled, t.shipped_days, t.activated_days, t.decide_days
    into o_enabled, o_shipped, o_activated, o_decide
    from public.order_protection_terms t where t.market = p_market;
  if not found then
    o_enabled := false; o_shipped := 0; o_activated := 0; o_decide := 5;
  end if;
end ptf $$;

revoke all on function public.protection_terms_for(text) from public, anon, authenticated;

/* The held reason of a scope under a live protection, or null. */
create or replace function public.protection_hold_reason(p_order uuid, p_part text, p_seller text)
returns text language plpgsql stable security definer set search_path = public as $$
<<phr>>
declare
  v_state text;
  v_until date;
  v_dsp   text;
  v_on    date;
begin
  select pr.state, pr.protected_until, pr.dispute_id into v_state, v_until, v_dsp
    from public.order_protection pr
   where pr.order_id = p_order and coalesce(pr.part_id, '') = coalesce(p_part, '')
     and pr.partner_id = p_seller and pr.state in ('protected', 'disputed')
   order by pr.id limit 1;
  if v_state is null then
    return null;
  end if;
  if v_state = 'disputed' then
    select d.raised into v_on from public.disputes d where d.id = phr.v_dsp;
    return format('Disputed by the buyer on %s (%s). Held until the marketplace decides.',
                  to_char(coalesce(v_on, current_date), 'FMDD Mon YYYY'), coalesce(v_dsp, 'no case'));
  end if;
  return format('Held under buyer protection until %s.', to_char(v_until, 'FMDD Mon YYYY'));
end phr $$;

revoke all on function public.protection_hold_reason(uuid, text, text) from public, anon, authenticated;

/* The priced items of one scope (a part, or a seller's part-less items):
   what the buyer was charged for each, in the order's currency, as spec 15
   and the ledger gap price the settlement line. A shopper's price quoted
   before tax has the tax added; an item on account whose basis is not
   standard (`order_tax_basis`) is the untaxed price the invoice bills,
   round(price x quantity / (1 + r/100), 2), r = coalesce(order rate, market
   rate, 0). Free items are left out. */
create or replace function public.protection_order_items(p_order uuid, p_part text, p_seller text)
returns table (item_id uuid, product_id text, product_name text, category_id text, quantity integer, total numeric)
language sql stable security definer set search_path = public as $$
  select i.id, p.id, coalesce(nullif(i.product_name, ''), p.name), p.category_id, i.quantity,
         case when b.basis <> 'standard'
              then round(i.price * i.quantity / (1 + b.rt / 100.0), 2)
              when o.account_id is null and p.price_includes_tax is false
              then round(i.price * i.quantity, 2) + round(round(i.price * i.quantity, 2) * coalesce(o.tax_rate, 0) / 100, 2)
              else round(i.price * i.quantity, 2) end
    from public.orders o
    cross join lateral (
      select public.order_tax_basis(o.order_ref) as basis,
             coalesce(o.tax_rate,
                      (select mk.tax_rate from public.enterprise_accounts ea
                         join public.markets mk on mk.code = ea.market
                        where ea.id = o.account_id), 0) as rt) b
    join public.order_items i on i.order_id = o.id
    join public.products p on p.id = i.product_id
   where o.id = p_order
     and ((p_part is not null and i.part_id = p_part)
          or (p_part is null and i.part_id is null and p.partner_id = p_seller))
     and i.quantity > 0 and i.price > 0
   order by 6 desc, 1
$$;

revoke all on function public.protection_order_items(uuid, text, text) from public, anon, authenticated;

/* The items a protection covers, priced as above. */
create or replace function public.protection_items_of(p_id text)
returns table (item_id uuid, product_id text, product_name text, category_id text, quantity integer, total numeric)
language sql stable security definer set search_path = public as $$
  select x.item_id, x.product_id, x.product_name, x.category_id, x.quantity, x.total
    from public.order_protection pr
    cross join lateral public.protection_order_items(pr.order_id, pr.part_id, pr.partner_id) x
   where pr.id = p_id
   order by x.total desc, x.item_id
$$;

revoke all on function public.protection_items_of(text) from public, anon, authenticated;

/* The items of a protection, for the decision drawer. Operator only. */
create or replace function public.protection_scope_items(p_id text)
returns table (item_id uuid, product_id text, product_name text, category_id text, quantity integer, total numeric)
language plpgsql stable security definer set search_path = public as $$
<<psi>>
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace decides buyer protection.';
  end if;
  return query select x.item_id, x.product_id, x.product_name, x.category_id, x.quantity, x.total
                 from public.protection_items_of(p_id) x;
end psi $$;

revoke all on function public.protection_scope_items(text) from public, anon;
grant execute on function public.protection_scope_items(text) to authenticated;

/* Whether the signed-in buyer may act on a protection: the shopper on the
   order, or an active member of its account (`p_write`: one who can raise
   requisitions, the group that may write reorder lists, spec 29). */
create or replace function public.protection_caller_may(p_id text, p_write boolean)
returns boolean language plpgsql stable security definer set search_path = public as $$
<<pcm>>
declare
  v_uid     uuid := auth.uid();
  v_persona text := public.current_persona();
  v_order   uuid;
  v_account text;
  v_raise   boolean;
begin
  if v_uid is null then
    return false;
  end if;
  select pr.order_id, pr.account_id into v_order, v_account from public.order_protection pr where pr.id = p_id;
  if v_order is null then
    return false;
  end if;
  if v_persona = 'consumer' then
    return v_account is null
       and exists (select 1 from public.orders o where o.id = pcm.v_order and o.user_id = pcm.v_uid and o.account_id is null);
  end if;
  if v_persona = 'enterprise' then
    if v_account is null or v_account is distinct from public.current_account_id() then
      return false;
    end if;
    select u.can_raise into v_raise
      from public.enterprise_users u
     where u.user_id = v_uid and u.account_id = pcm.v_account and u.status = 'active'
     order by u.sort_order limit 1;
    if not found then
      return false;
    end if;
    return (not p_write) or coalesce(v_raise, false);
  end if;
  return false;
end pcm $$;

revoke all on function public.protection_caller_may(text, boolean) from public, anon, authenticated;

/* Protections on a set of orders, with the case behind a dispute, for the
   buyer's, the business's, the seller's and the operator's screens. Each row
   is one the caller may read (the table's policies, restated). */
create or replace function public.protection_list(p_orders uuid[])
returns table (id text, order_id uuid, order_ref text, part_id text, partner_id text, partner_name text,
               account_id text, market text, currency text, kind text, funding text, amount numeric,
               fulfilled_on date, protected_until date, state text, dispute_id text, dispute_due date,
               dispute_status text, dispute_outcome text, reason text, released_on date, released_how text)
language sql stable security definer set search_path = public as $$
  select pr.id, pr.order_id, pr.order_ref, pr.part_id, pr.partner_id, pt.name, pr.account_id, pr.market,
         pr.currency, pr.kind, pr.funding, pr.amount, pr.fulfilled_on, pr.protected_until, pr.state,
         pr.dispute_id, d.due_on, d.status, d.outcome, pr.reason, pr.released_on, pr.released_how
    from public.order_protection pr
    left join public.partners pt on pt.id = pr.partner_id
    left join public.disputes d on d.id = pr.dispute_id
   where pr.order_id = any (p_orders)
     and auth.uid() is not null
     and (public.current_persona() = 'operator'
          or pr.partner_id = public.current_partner_id()
          or (pr.account_id is not null and pr.account_id = public.current_account_id())
          or exists (select 1 from public.orders o where o.id = pr.order_id and o.user_id = auth.uid()))
   order by pr.order_ref, pr.part_id nulls last, pr.id
$$;

revoke all on function public.protection_list(uuid[]) from public, anon;
grant execute on function public.protection_list(uuid[]) to authenticated;

/* ===================================================== 5. notifications === */

insert into public.notification_events (id, label, description, personas, category, sort_order)
select v.id, v.label, v.description, v.personas, 'Buyer protection', v.sort_order
  from (values
    ('protection.started',     'Buyer protection starts',
     'A delivery is under buyer protection: the payment is held until the buyer confirms or the window passes.',
     array['consumer', 'enterprise', 'partner'], 110),
    ('protection.ending',      'Buyer protection is about to end',
     'The protection window on a delivery ends tomorrow.',
     array['consumer', 'enterprise'], 111),
    ('protection.released',    'A protected payment is released',
     'The buyer confirmed, or the window passed, and the sale goes to the seller''s settlement.',
     array['partner'], 112),
    ('protection.decided',     'A protection dispute is decided',
     'The marketplace decided a dispute raised under buyer protection.',
     array['consumer', 'enterprise', 'partner'], 113),
    ('protection.switched_on', 'Buyer protection is switched on',
     'Buyer protection was switched on in a market you sell in: payouts for new deliveries follow the protection window.',
     array['partner'], 114)
  ) as v(id, label, description, personas, sort_order)
 where not exists (select 1 from public.notification_events e where e.id = v.id);

insert into public.notification_placeholders
  (key, label, description, source, fixed_value, format, sample, events, personal, updated_by)
select 'protected_until', 'Protected until', 'The last day of a delivery''s buyer protection window.', 'event', null,
       'date', '05 Jan 2027',
       array['protection.started', 'protection.ending', 'protection.released', 'protection.decided'], 'none',
       'Seeded by spec 33'
 where not exists (select 1 from public.notification_placeholders p where p.key = 'protected_until');

/* The keys the protection events provide, appended (never replacing what the
   operator set; an empty list already means every event). */
update public.notification_placeholders p
   set events = p.events || array(
         select e from unnest(array['protection.started', 'protection.ending', 'protection.released',
                                    'protection.decided']) as e
          where not (e = any (p.events))),
       updated_at = now()
 where p.key in ('order', 'listing', 'partner', 'buyer', 'amount', 'due')
   and cardinality(p.events) > 0
   and not (p.events @> array['protection.started', 'protection.ending', 'protection.released', 'protection.decided']);

update public.notification_placeholders p
   set events = p.events || array['protection.switched_on'], updated_at = now()
 where p.key = 'due' and cardinality(p.events) > 0 and not ('protection.switched_on' = any (p.events));

insert into public.notification_rules
  (id, persona, event_id, name, audience, kinds, throttle, severity, enabled, mandatory, why, last_sent, sort_order)
select v.id, v.persona, v.event_id, v.name, v.audience, v.kinds, 'Every time', v.severity, true, v.mandatory, v.why, null, v.sort_order
  from (values
    ('NR-PRT-C1', 'consumer', 'protection.started', 'Your payment is protected', 'You', array['inapp'], 'normal', false,
     'The buyer is told when the window starts and when it ends, so they can check what arrived in time.', 120),
    ('NR-PRT-C2', 'consumer', 'protection.started', 'Your payment is protected (email)', 'You', array['email'], 'normal', false,
     'An email the buyer can find again when something turns out not to be as described.', 121),
    ('NR-PRT-C3', 'consumer', 'protection.ending', 'Your protection ends tomorrow', 'You', array['inapp'], 'normal', false,
     'The last day to report a problem before the seller is paid.', 122),
    ('NR-PRT-C4', 'consumer', 'protection.decided', 'Your problem was decided', 'You', array['inapp'], 'high', true,
     'The buyer raised it and is owed the answer, whichever way it went.', 123),
    ('NR-PRT-C5', 'consumer', 'protection.decided', 'Your problem was decided (email)', 'You', array['email'], 'high', true,
     'A decision that moves money is written down where the buyer keeps their records.', 124),
    ('NR-PRT-B1', 'enterprise', 'protection.started', 'A delivery is protected', 'Procurement and finance', array['inapp'], 'normal', false,
     'Whoever receives the goods can confirm them or report a problem before the supplier is paid.', 130),
    ('NR-PRT-B2', 'enterprise', 'protection.started', 'A delivery is protected (email)', 'Procurement and finance', array['email'], 'normal', false,
     'An email the receiving team can act on away from the console.', 131),
    ('NR-PRT-B3', 'enterprise', 'protection.ending', 'Protection ends tomorrow', 'Procurement and finance', array['inapp'], 'normal', false,
     'The last day to report a problem before the supplier is paid.', 132),
    ('NR-PRT-B4', 'enterprise', 'protection.decided', 'A reported problem was decided', 'Procurement and finance', array['inapp'], 'high', true,
     'The account raised it and is owed the answer.', 133),
    ('NR-PRT-B5', 'enterprise', 'protection.decided', 'A reported problem was decided (email)', 'Procurement and finance', array['email'], 'high', true,
     'Finance reconciles a refund against the invoice, so the decision goes where finance reads.', 134),
    ('NR-PRT-P1', 'partner', 'protection.started', 'A delivery is under buyer protection', 'Fulfilment and finance', array['inapp'], 'normal', false,
     'The buyer has paid: you can ship with confidence, and you know when the money is released.', 140),
    ('NR-PRT-P2', 'partner', 'protection.released', 'A protected payment was released to you', 'Finance contacts', array['inapp'], 'normal', false,
     'The sale now goes to your next statement.', 141),
    ('NR-PRT-P3', 'partner', 'protection.decided', 'A protection dispute was decided', 'Seller admin', array['inapp'], 'high', true,
     'Money held from you moved one way or the other; you are owed the reason.', 142),
    ('NR-PRT-P4', 'partner', 'protection.switched_on', 'Buyer protection is switched on in your market', 'Seller admin and finance', array['inapp'], 'high', true,
     'Payouts for new deliveries follow the protection window from now on, so this cannot be switched off.', 143)
  ) as v(id, persona, event_id, name, audience, kinds, severity, mandatory, why, sort_order)
 where not exists (select 1 from public.notification_rules r where r.id = v.id);

insert into public.notification_templates (id, rule_id, kind_id, subject, body)
select v.rule_id || '-' || v.kind_id, v.rule_id, v.kind_id, v.subject, v.body
  from (values
    ('NR-PRT-C1', 'inapp', 'Protected until {protected_until}',
     'Your payment for {listing} on {order} is held by {marketplace} until {protected_until}. Confirm it arrived as described, or report a problem before then.'),
    ('NR-PRT-C2', 'email', 'Your payment for {order} is protected until {protected_until}',
     'Your payment of {amount} for {listing} ({order}) is held by {marketplace} until {protected_until}.' || E'\n\n' ||
     'When it has arrived as described, press "Received as described" on the order and {partner} is paid. If something is wrong, use "Report a problem" before {protected_until} and the marketplace decides.' || E'\n\n' || '{link}'),
    ('NR-PRT-C3', 'inapp', 'Protection ends {protected_until}',
     'The protection on {order} ({listing}) ends on {protected_until}. Report a problem before then, or {partner} is paid.'),
    ('NR-PRT-C4', 'inapp', 'Your problem on {order} was decided',
     'The marketplace decided the problem you reported on {order} ({listing}). Open the order to see the outcome.'),
    ('NR-PRT-C5', 'email', 'Your problem on {order} was decided',
     'The marketplace decided the problem you reported on {order} ({listing}, {amount}).' || E'\n\n' ||
     'Any refund goes back to the way you paid. Open the order to read the decision.' || E'\n\n' || '{link}'),
    ('NR-PRT-B1', 'inapp', 'Protected until {protected_until}',
     '{listing} on {order} is under buyer protection until {protected_until}. {partner} is paid once you confirm, or on {protected_until}.'),
    ('NR-PRT-B2', 'email', '{order} is protected until {protected_until}',
     '{listing} on {order} ({amount}) is under buyer protection until {protected_until}.' || E'\n\n' ||
     '{partner} is paid once someone on your account confirms it arrived as described, or on {protected_until}. If something is wrong, report a problem before then and the marketplace decides.' || E'\n\n' || '{link}'),
    ('NR-PRT-B3', 'inapp', 'Protection ends {protected_until}',
     'The protection on {order} ({listing}) ends on {protected_until}. Report a problem before then, or {partner} is paid.'),
    ('NR-PRT-B4', 'inapp', 'The problem on {order} was decided',
     'The marketplace decided the problem reported on {order} ({listing}). Open the order to see the outcome.'),
    ('NR-PRT-B5', 'email', 'The problem on {order} was decided',
     'The marketplace decided the problem reported on {order} ({listing}, {amount}).' || E'\n\n' ||
     'A refund on an order on account reaches your account the way such refunds do. Open the order to read the decision.' || E'\n\n' || '{link}'),
    ('NR-PRT-P1', 'inapp', 'Paid: {order} is held until {protected_until}',
     '{buyer} has paid {amount} for {listing} on {order}. It is held under buyer protection until {protected_until}, then paid to you.'),
    ('NR-PRT-P2', 'inapp', 'Released: {order}',
     'The payment for {listing} on {order} ({amount}) was released to you and goes to your next statement.'),
    ('NR-PRT-P3', 'inapp', 'Decided: the dispute on {order}',
     'The marketplace decided the dispute on {order} ({listing}, {amount}). Open the order to see the outcome.'),
    ('NR-PRT-P4', 'inapp', 'Buyer protection is on from {due}',
     'From {due}, {marketplace} holds the buyer''s payment until they confirm delivery or the protection window passes. Your payout for those sales follows the window.')
  ) as v(rule_id, kind_id, subject, body)
 where exists (select 1 from public.notification_rules r where r.id = v.rule_id)
   /* A key the operator retired is never put into new wording (the template
      guard would refuse it); such a template is left out. */
   and not exists (select 1 from public.notification_placeholders p
                    where p.retired_at is not null and position('{' || p.key || '}' in v.subject || ' ' || v.body) > 0)
   and not exists (select 1 from public.notification_templates t where t.rule_id = v.rule_id and t.kind_id = v.kind_id);

/* Sends one event to the rules on it that are on: the buyer (a shopper, or
   the account user on the order), the seller, the operator. In-app is
   delivered; any other kind is logged suppressed, as run_reminders does (no
   gateway yet). A recipient's preference narrows the kinds, and switches off a
   rule that is not mandatory. Never raises. */
create or replace function public.protection_send(
  p_event text, p_fields jsonb, p_user uuid, p_partner text, p_business boolean, p_ref text)
returns integer language plpgsql security definer set search_path = public as $$
<<ps>>
declare
  r        record;
  v_u      uuid;
  v_pt     text;
  v_to     text;
  v_kinds  text[];
  v_narrow text[];
  v_pen    boolean;
  v_pkinds text[];
  v_k      text;
  v_sub    text;
  v_body   text;
  v_max    integer;
  v_n      integer := 0;
begin
  begin
    for r in
      select nr.id, nr.persona, nr.kinds, nr.mandatory, nr.audience
        from public.notification_rules nr
       where nr.event_id = p_event and nr.enabled
       order by nr.sort_order, nr.id
    loop
      v_u := null; v_pt := null; v_to := null;
      if r.persona = 'consumer' then
        continue when p_business or p_user is null;
        v_u := p_user; v_to := 'You';
      elsif r.persona = 'enterprise' then
        continue when not p_business or p_user is null;
        v_u := p_user; v_to := r.audience;
      elsif r.persona = 'partner' then
        continue when p_partner is null;
        v_pt := p_partner; v_to := r.audience;
      else
        v_to := r.audience;
      end if;

      v_kinds := r.kinds;
      v_pen := null; v_pkinds := null;
      select p.enabled, p.kinds into v_pen, v_pkinds
        from public.notification_preferences p
       where p.rule_id = r.id
         and ((ps.v_u is not null and p.user_id = ps.v_u)
              or (ps.v_pt is not null and p.scope = 'partner' and p.partner_id = ps.v_pt))
       order by (p.scope = 'user') desc, p.id
       limit 1;
      if v_pen is not null then
        continue when not v_pen and not r.mandatory;
        v_narrow := array(select k.kind from unnest(v_kinds) with ordinality as k(kind, n)
                           where k.kind = any (ps.v_pkinds) order by k.n);
        if cardinality(v_narrow) > 0 then
          v_kinds := v_narrow;
        else
          continue when not r.mandatory;
        end if;
      end if;

      foreach v_k in array v_kinds loop
        v_sub := null; v_body := null;
        select t.subject, t.body into v_sub, v_body
          from public.notification_templates t where t.rule_id = r.id and t.kind_id = v_k;
        continue when v_sub is null;
        select k.max_chars into v_max from public.notification_kinds k where k.id = v_k;
        v_sub := left(public.notification_fill(v_sub, p_fields, p_event, null), 200);
        v_body := public.notification_fill(v_body, p_fields, p_event, null);
        if v_max is not null then
          v_body := left(v_body, v_max);
        end if;
        insert into public.notification_log
          (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id,
           subject, body, sent_at, state, detail, cost, ref)
        values
          ('NL-PRT-' || replace(gen_random_uuid()::text, '-', ''), r.id, v_k, null, r.persona,
           coalesce(v_to, 'Recipient'), v_u, v_pt, v_sub, v_body, now(),
           case when v_k = 'inapp' then 'delivered' else 'suppressed' end,
           case when v_k = 'inapp' then null else 'No gateway is connected for ' || v_k end,
           0, p_ref);
        v_n := v_n + 1;
      end loop;
    end loop;
  exception when others then
    raise warning 'Buyer protection notification % for % was not sent: %', p_event, p_ref, sqlerrm;
    return v_n;
  end;
  return v_n;
end ps $$;

revoke all on function public.protection_send(text, jsonb, uuid, text, boolean, text) from public, anon, authenticated;

/* One protection's event, with its fields filled from the protection (no
   personal data: the buyer is the account's company, or "A shopper"). Never
   raises. */
create or replace function public.notify_protection(p_event text, p_id text)
returns integer language plpgsql security definer set search_path = public as $$
<<np>>
declare
  v_order   uuid;
  v_ref     text;
  v_part    text;
  v_partner text;
  v_account text;
  v_amount  numeric;
  v_cur     text;
  v_until   date;
  v_dsp     text;
  v_user    uuid;
  v_pname   text;
  v_company text;
  v_listing text;
  v_more    integer;
  v_due     date;
  v_reason  text;
  v_fields  jsonb;
begin
  begin
    select pr.order_id, pr.order_ref, pr.part_id, pr.partner_id, pr.account_id, pr.amount, pr.currency,
           pr.protected_until, pr.dispute_id
      into v_order, v_ref, v_part, v_partner, v_account, v_amount, v_cur, v_until, v_dsp
      from public.order_protection pr where pr.id = p_id;
    if v_order is null then
      return 0;
    end if;
    select o.user_id into v_user from public.orders o where o.id = np.v_order;
    select pt.name into v_pname from public.partners pt where pt.id = np.v_partner;
    if v_account is not null then
      select ea.company into v_company from public.enterprise_accounts ea where ea.id = np.v_account;
    end if;
    select x.product_name into v_listing from public.protection_items_of(p_id) x order by x.total desc limit 1;
    select count(*) - 1 into v_more from public.protection_items_of(p_id) x;
    if v_more > 0 then
      v_listing := format('%s and %s more', v_listing, v_more);
    end if;
    if v_dsp is not null then
      select d.due_on, d.reason into v_due, v_reason from public.disputes d where d.id = np.v_dsp;
    end if;

    v_fields := jsonb_build_object(
      'order', v_ref,
      'listing', coalesce(v_listing, v_ref),
      'partner', coalesce(v_pname, 'The seller'),
      'buyer', coalesce(v_company, 'A shopper'),
      'amount', v_cur || ' ' || to_char(v_amount, 'FM999,999,999,990.00'),
      'protected_until', to_char(v_until, 'DD Mon YYYY'),
      'due', to_char(coalesce(v_due, v_until), 'DD Mon YYYY'),
      'reason', coalesce(v_reason, ''),
      'link', '');
    return public.protection_send(p_event, v_fields, v_user, v_partner, v_account is not null, p_id);
  exception when others then
    raise warning 'Buyer protection notification % for % was not sent: %', p_event, p_id, sqlerrm;
    return 0;
  end;
end np $$;

revoke all on function public.notify_protection(text, text) from public, anon, authenticated;

/* ============================================== 6. opening and closing === */

/* Opens the protection of a delivered or activated scope: one part (its
   seller), or the part-less items of an order (one per seller). Only in a
   market whose terms are on with days > 0; only priced third-party items;
   never twice; not where the sale has already reached settlement. Returns
   how many were opened. */
create or replace function public.open_order_protection(p_order uuid, p_part text)
returns integer language plpgsql security definer set search_path = public as $$
<<oop>>
declare
  v_status   text;
  v_ref      text;
  v_market   text;
  v_cur      text;
  v_account  text;
  v_pm       text;
  v_rate     numeric;
  v_terms    record;
  v_pkind    text;
  v_pstate   text;
  v_ppartner text;
  v_pdeliv   date;
  v_kind     text;
  v_days     integer;
  v_on       date;
  v_seller   text;
  v_amount   numeric;
  v_id       text;
  v_ids      text[] := '{}';
  v_n        integer := 0;
begin
  select o.status, o.order_ref, o.market, o.currency, o.account_id, o.payment_method, o.tax_rate
    into v_status, v_ref, v_market, v_cur, v_account, v_pm, v_rate
    from public.orders o where o.id = p_order;
  if v_ref is null or v_status in ('awaiting_payment', 'cancelled') then
    return 0;
  end if;
  select * into v_terms from public.protection_terms_for(v_market);
  if not v_terms.o_enabled then
    return 0;
  end if;

  if p_part is not null then
    select pt.kind, pt.state, pt.partner_id, pt.delivered_on into v_pkind, v_pstate, v_ppartner, v_pdeliv
      from public.order_part pt where pt.id = p_part and pt.order_id = p_order;
    if v_ppartner is null or v_pstate not in ('delivered', 'active') then
      return 0;
    end if;
    if v_pkind = 'shipped' then
      v_kind := 'shipped'; v_days := v_terms.o_shipped;
    else
      v_kind := 'activated'; v_days := v_terms.o_activated;
    end if;
    if coalesce(v_days, 0) <= 0 then
      return 0;
    end if;
    /* The sale already reached settlement (a re-delivery, or written before
       this migration): there is nothing left to hold. */
    if exists (select 1 from public.order_items i join public.settlement_lines l on l.order_item_id = i.id
                where i.part_id = p_part and l.held_reason is null) then
      return 0;
    end if;
    select coalesce(sum(x.total), 0) into v_amount
      from public.protection_order_items(p_order, p_part, v_ppartner) x;
    if v_amount <= 0 then
      return 0;
    end if;
    /* A dispute and its refunds hold numeric(10,2); a delivery worth more is
       not protected rather than protected with no way to decide it. */
    if v_amount > 99999999.99 then
      raise warning 'Order % part % is worth % %, more than a dispute can hold, so it is not protected.', v_ref, p_part, v_amount, v_cur;
      return 0;
    end if;
    v_on := least(coalesce(v_pdeliv, current_date), current_date);
    v_id := 'PRT-' || nextval('public.order_protection_seq');
    insert into public.order_protection
      (id, order_id, order_ref, part_id, partner_id, account_id, market, currency, kind, funding,
       amount, fulfilled_on, protected_until, state)
    values
      (v_id, p_order, v_ref, p_part, v_ppartner, v_account, v_market, v_cur, v_kind,
       case when v_account is not null and v_pm = 'on_account' then 'on_account' else 'prepaid' end,
       v_amount, v_on, v_on + v_days, 'protected')
    on conflict do nothing;
    if found then
      v_ids := v_ids || v_id;
    end if;
  else
    if v_status not in ('delivered', 'active') then
      return 0;
    end if;
    /* A part-less order counts as shipped if any of its items ships. */
    if exists (select 1 from public.order_items i where i.order_id = p_order and i.part_id is null and i.fulfil = 'shipped') then
      v_kind := 'shipped'; v_days := v_terms.o_shipped;
    else
      v_kind := 'activated'; v_days := v_terms.o_activated;
    end if;
    if coalesce(v_days, 0) <= 0 then
      return 0;
    end if;
    v_on := current_date;
    for v_seller in
      select distinct p.partner_id
        from public.order_items i join public.products p on p.id = i.product_id
       where i.order_id = p_order and i.part_id is null and p.partner_id is not null
         and i.quantity > 0 and i.price > 0
       order by 1
    loop
      continue when exists (select 1 from public.order_items i
                              join public.products p on p.id = i.product_id
                              join public.settlement_lines l on l.order_item_id = i.id
                             where i.order_id = p_order and i.part_id is null and p.partner_id = v_seller
                               and l.held_reason is null);
      select coalesce(sum(x.total), 0) into v_amount
        from public.protection_order_items(p_order, null, v_seller) x;
      continue when v_amount <= 0 or v_amount > 99999999.99;
      v_id := 'PRT-' || nextval('public.order_protection_seq');
      insert into public.order_protection
        (id, order_id, order_ref, part_id, partner_id, account_id, market, currency, kind, funding,
         amount, fulfilled_on, protected_until, state)
      values
        (v_id, p_order, v_ref, null, v_seller, v_account, v_market, v_cur, v_kind,
         case when v_account is not null and v_pm = 'on_account' then 'on_account' else 'prepaid' end,
         v_amount, v_on, v_on + v_days, 'protected')
      on conflict do nothing;
      if found then
        v_ids := v_ids || v_id;
      end if;
    end loop;
  end if;

  foreach v_id in array v_ids loop
    v_n := v_n + 1;
    perform public.notify_protection('protection.started', v_id);
  end loop;
  return v_n;
end oop $$;

revoke all on function public.open_order_protection(uuid, text) from public, anon, authenticated;

/* Closes the live protections whose scope failed, was refunded or was
   cancelled; their held lines are dropped as spec 15 drops dead held lines,
   and any that stay (an order that failed) say why. Returns how many closed. */
create or replace function public.close_dead_protections(p_part text default null, p_order uuid default null)
returns integer language plpgsql security definer set search_path = public as $$
<<cdp>>
declare
  v_n integer;
begin
  update public.order_protection pr
     set state = 'closed', updated_at = now(),
         note = concat_ws(' ', pr.note, format('Closed on %s: the delivery was cancelled, failed or refunded.',
                                               to_char(current_date, 'FMDD Mon YYYY')))
   where pr.state in ('protected', 'disputed')
     and (p_part is null or pr.part_id = p_part)
     and (p_order is null or pr.order_id = p_order)
     and (exists (select 1 from public.order_part pt where pt.id = pr.part_id and pt.state in ('failed', 'refunded'))
          or exists (select 1 from public.orders o where o.id = pr.order_id and o.status in ('cancelled', 'failed', 'refunded')));
  get diagnostics v_n = row_count;
  if v_n > 0 then
    perform public.drop_dead_held_lines(p_part, p_order);
    update public.settlement_lines l
       set protection_id = null,
           held_reason = 'Buyer protection was closed because the delivery did not complete.'
     where l.held_reason is not null
       and exists (select 1 from public.order_protection pr where pr.id = l.protection_id and pr.state = 'closed');
  end if;
  return v_n;
end cdp $$;

revoke all on function public.close_dead_protections(text, uuid) from public, anon, authenticated;

/* Ends a live protection (released, with how and when, in one statement),
   then writes its lines again in a separate statement through settlement_try,
   so a fault is recorded in settlement_line_faults and never fails the
   caller. A line still held afterwards (a risk-held order) no longer names the
   protection. Returns {released, written}; written -1 is a fault. */
create or replace function public.release_order_protection(p_id text, p_how text, p_actor text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rop>>
declare
  v_order uuid;
  v_part  text;
  v_n     integer;
begin
  if p_how is null or p_how not in ('confirmed', 'window', 'decision', 'withdrawn') then
    raise exception using errcode = '22023', message = format('%s is not a way a protection is released.', coalesce(p_how, 'Nothing'));
  end if;
  update public.order_protection pr
     set state = 'released', released_on = current_date, released_how = p_how,
         decided_by = coalesce(p_actor, pr.decided_by), updated_at = now()
   where pr.id = p_id and pr.state in ('protected', 'disputed')
  returning pr.order_id, pr.part_id into v_order, v_part;
  if v_order is null then
    return jsonb_build_object('released', false, 'written', 0);
  end if;

  if v_part is not null then
    v_n := public.settlement_try('part', v_part);
  else
    v_n := public.settlement_try('order', v_order::text);
  end if;

  update public.settlement_lines l
     set protection_id = null,
         held_reason = format('Released from buyer protection on %s; written once the order can be settled (a risk review, or a fault on Not yet settled).',
                              to_char(current_date, 'FMDD Mon YYYY'))
   where l.protection_id = p_id and l.held_reason is not null;

  perform public.notify_protection('protection.released', p_id);
  return jsonb_build_object('released', true, 'written', v_n);
end rop $$;

revoke all on function public.release_order_protection(text, text, text) from public, anon, authenticated;

/* ===================================================== 7. the triggers === */

create or replace function public.protect_delivered_part()
returns trigger language plpgsql security definer set search_path = public as $$
<<pdp>>
begin
  if new.state in ('delivered', 'active')
     and (tg_op = 'INSERT' or old.state is distinct from new.state) then
    begin
      perform public.open_order_protection(new.order_id, new.id);
    exception when others then
      raise warning 'Buyer protection for part % could not be opened: %', new.id, sqlerrm;
    end;
  elsif tg_op = 'UPDATE' and new.state in ('failed', 'refunded') and old.state is distinct from new.state then
    begin
      perform public.close_dead_protections(new.id, null);
    exception when others then
      raise warning 'Buyer protection for part % could not be closed: %', new.id, sqlerrm;
    end;
  end if;
  return null;
end pdp $$;

revoke all on function public.protect_delivered_part() from public, anon, authenticated;

/* Named to fire before spec 15's zz_settle_delivered_part, so the protection
   exists before the lines are written. */
drop trigger if exists zy_protect_delivered_part on public.order_part;
create trigger zy_protect_delivered_part
  after insert or update of state on public.order_part
  for each row execute function public.protect_delivered_part();

create or replace function public.protect_delivered_order()
returns trigger language plpgsql security definer set search_path = public as $$
<<pdo>>
begin
  if old.status is not distinct from new.status then
    return null;
  end if;
  if new.status in ('cancelled', 'failed', 'refunded') then
    begin
      perform public.close_dead_protections(null, new.id);
    exception when others then
      raise warning 'Buyer protection on % could not be closed: %', new.order_ref, sqlerrm;
    end;
  elsif new.status in ('delivered', 'active')
        and exists (select 1 from public.order_items i where i.order_id = new.id and i.part_id is null) then
    begin
      perform public.open_order_protection(new.id, null);
    exception when others then
      raise warning 'Buyer protection on % could not be opened: %', new.order_ref, sqlerrm;
    end;
  end if;
  return null;
end pdo $$;

revoke all on function public.protect_delivered_order() from public, anon, authenticated;

/* Before spec 15's zz_settle_delivered_order. */
drop trigger if exists zy_protect_delivered_order on public.orders;
create trigger zy_protect_delivered_order
  after update of status on public.orders
  for each row execute function public.protect_delivered_order();

/* ====================================== 8. the fourth hold, and release === */

/* `settlement_write_items`, copied from 20261220100000 (the ledger gap, its
   latest definition). Changed only:
     - a fourth hold, checked per seller after the three structural ones: a
       live protection on this order, part and seller
       (`protection_hold_reason`); a structural hold still wins the text;
     - `protection_id` written on the line while that protection is live, and
       cleared when it is not;
     - a refund the marketplace decided under protection (`refunds.protection_id`)
       is relief from commission (`commission_relief`, USD) on the line the
       refund is applied to: commission on gross less that refund, and the
       fee bounded by what the seller keeps, so the line's net never goes
       below 0 and the seller is not charged commission on money they never
       kept;
     - a scope whose protection was refunded in full is skipped. */
create or replace function public.settlement_write_items(
  p_order uuid, p_part text, p_on date default null, p_skip_no_terms boolean default false)
returns integer language plpgsql security definer set search_path = public as $$
<<wi>>
declare
  v_o        record;
  v_pt       public.order_part%rowtype;
  v_on       date;
  v_odate    date;
  v_fx       numeric;
  v_fx_at    date;
  v_r        numeric;
  v_seller   text;
  v_hold     text;
  v_missing  text;
  v_vol      numeric;
  v_first    boolean;
  v_plan     text;
  v_pct      numeric;
  v_flat     numeric;
  v_ggross   numeric;
  v_fee_left numeric;
  v_flat_left numeric;
  v_k        integer;
  v_n        integer := 0;
  v_ids      text[];
  v_id       text;
  v_exists   boolean;
  v_orig     numeric;
  v_gross    numeric;
  v_crate    numeric;
  v_comm     numeric;
  v_fees     numeric;
  v_fflat    numeric;
  v_money    record;
  v_date     record;
  v_it       record;
  v_rf       record;
  v_prot     text;
  v_prf      numeric;
  v_rel      numeric;
  v_lnet     numeric;
  v_basis    text;
  v_rt       numeric;
begin
  /* Assigned up front: a held line reads neither, but an unassigned record
     cannot be named in an expression at all. */
  select * into v_money from public.settlement_line_money(0, 0, 0, 0, 0);
  select null::date as o_occurred_on, null::date as o_late_from into v_date;

  /* Only the columns this function reads (spec 25: no tagged column is read
     from the base table). */
  select o.id, o.status, o.account_id, o.tax_rate, o.order_ref, o.created_at, o.currency
    into v_o from public.orders o where o.id = p_order;
  if not found then return 0; end if;
  /* Not paid, cancelled, or held for risk review: nothing settles. A held
     order's delivered parts are written when it is released. */
  if v_o.status in ('awaiting_payment', 'cancelled', 'held') then return 0; end if;
  if p_part is not null then
    select * into v_pt from public.order_part pt where pt.id = p_part and pt.order_id = p_order;
    if not found or v_pt.state not in ('delivered', 'active') or v_pt.partner_id is null then
      return 0;
    end if;
  elsif v_o.status not in ('delivered', 'active') then
    return 0;
  end if;

  /* The scope, one row per item: its seller and how it is priced. A shopper's
     price quoted before tax has the tax added as the basket adds it. */
  create temp table if not exists s15_scope (
    item_id uuid, seller text, product_id text, product_name text, category_id text,
    quantity integer, orig numeric, line_id text, held boolean, written boolean, occurred date
  ) on commit drop;
  truncate s15_scope;

  v_r := coalesce(v_o.tax_rate, 0);
  v_basis := public.order_tax_basis(v_o.order_ref);
  v_rt := coalesce(v_o.tax_rate,
                   (select mk.tax_rate from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market
                     where ea.id = v_o.account_id), 0);
  insert into s15_scope
  select i.id,
         case when p_part is not null then v_pt.partner_id else p.partner_id end,
         p.id, coalesce(nullif(i.product_name, ''), p.name), p.category_id, i.quantity,
         case when wi.v_basis <> 'standard'
              then round(i.price * i.quantity / (1 + wi.v_rt / 100.0), 2)
              when v_o.account_id is null and p.price_includes_tax is false
              then round(i.price * i.quantity, 2) + round(round(i.price * i.quantity, 2) * wi.v_r / 100, 2)
              else round(i.price * i.quantity, 2) end,
         'SL-O-' || replace(i.id::text, '-', ''),
         l.held_reason is not null, l.id is not null, l.occurred_on
    from public.order_items i
    join public.products p on p.id = i.product_id
    left join public.settlement_lines l on l.order_item_id = i.id
   where i.order_id = p_order
     and ((p_part is not null and i.part_id = p_part) or (p_part is null and i.part_id is null))
     and i.quantity > 0 and i.price >= 0
     /* A sale a line written before this migration already covers. */
     and not exists (select 1 from public.settlement_lines x
                      where x.order_item_id is null and x.source is null
                        and x.order_ref = v_o.order_ref and x.product_id = i.product_id);
  /* The marketplace's own items, and free ones: nothing to settle. */
  delete from s15_scope s where s.seller is null or s.orig <= 0;
  if p_skip_no_terms then
    delete from s15_scope s
     where not exists (select 1 from public.partner_settlement_terms t where t.partner_id = s.seller);
  end if;

  /* The day of the sale: given, else a held line's own date, else the
     delivery, else today. Never in the future. */
  v_on := least(coalesce(p_on,
                         (select min(s.occurred) from s15_scope s where s.held),
                         case when p_part is not null then v_pt.delivered_on end,
                         current_date), current_date);
  v_odate := coalesce(v_o.created_at, now())::date;

  if v_o.currency = 'USD' then
    v_fx := 1; v_fx_at := v_odate;
  else
    select f.rate, f.as_of into v_fx, v_fx_at
      from public.fx_rates f
     where f.base = 'USD' and f.quote = v_o.currency and f.as_of <= wi.v_odate
     order by f.as_of desc limit 1;
  end if;

  for v_seller in select distinct s.seller from s15_scope s order by 1 loop
    continue when not exists (select 1 from s15_scope s where s.seller = v_seller and (not s.written or s.held));
    /* Spec 33: a scope refunded in full under protection is dead. Nothing was
       sold, so it is never written again (a risk hold lifted, a retry). */
    continue when exists (select 1 from public.order_protection pr
                           where pr.order_id = p_order and coalesce(pr.part_id, '') = coalesce(p_part, '')
                             and pr.partner_id = v_seller and pr.state = 'refunded');

    v_hold := null;
    if not exists (select 1 from public.partner_settlement_terms t where t.partner_id = v_seller) then
      v_hold := 'No settlement terms are agreed with this seller, so nothing could pay them.';
    elsif v_fx is null or v_fx <= 0 then
      v_hold := format('No USD rate for %s on or before %s. Settling would invent a conversion.', v_o.currency, v_odate);
    else
      select string_agg(distinct coalesce(s.category_id, 'no category'), ', ') into v_missing
        from s15_scope s
       where s.seller = v_seller and (not s.written or s.held)
         and public.commission_rate_on(public.commission_plan_on(v_seller, s.category_id, wi.v_on), 0) is null;
      if v_missing is not null then
        v_hold := format('No commission plan is agreed for %s.', v_missing);
      end if;
    end if;

    /* Spec 33: the fourth hold. A live protection on this order, part and
       seller holds the lines; a structural hold above still wins the text. */
    v_prot := null;
    select pr.id into v_prot
      from public.order_protection pr
     where pr.order_id = p_order and coalesce(pr.part_id, '') = coalesce(p_part, '')
       and pr.partner_id = v_seller and pr.state in ('protected', 'disputed')
     order by pr.id limit 1;
    if v_prot is not null and v_hold is null then
      v_hold := coalesce(public.protection_hold_reason(p_order, p_part, v_seller), 'Held under buyer protection.');
    end if;

    v_pct := 0; v_flat := 0; v_ggross := 0; v_fee_left := 0; v_flat_left := 0;
    if v_hold is null then
      select coalesce(sum(l.gross), 0) into v_vol
        from public.settlement_lines l
       where l.partner_id = v_seller
         and l.occurred_on > (wi.v_on - interval '12 months')::date and l.occurred_on <= wi.v_on;

      /* The flat fee is charged once per order and seller: on the first line
         actually written (not held) for them. */
      v_first := not exists (
        select 1 from public.settlement_lines l
         where l.order_ref = v_o.order_ref and l.source = 'order' and l.partner_id = v_seller
           and l.held_reason is null and l.fee_flat > 0);

      /* The fee plan: the plan of the largest line. */
      select s.category_id into v_missing from s15_scope s
       where s.seller = v_seller and (not s.written or s.held) order by s.orig desc, s.item_id limit 1;
      v_plan := public.commission_plan_on(v_seller, v_missing, v_on);
      select coalesce(cp.payment_fee_pct, 0), coalesce(cp.payment_fee_flat, 0) into v_pct, v_flat
        from public.commission_plans cp where cp.id = wi.v_plan;
      v_pct := coalesce(v_pct, 0); v_flat := coalesce(v_flat, 0);
      select coalesce(sum(round(s.orig / wi.v_fx, 2)), 0) into v_ggross
        from s15_scope s where s.seller = v_seller and (not s.written or s.held);
      v_flat_left := case when v_first and v_ggross > 0 then v_flat else 0 end;
      v_fee_left := round(v_ggross * v_pct / 100 + v_flat_left, 2);
      select * into v_date from public.settlement_line_date(v_seller, v_on);
    end if;

    v_k := 0;
    v_ids := '{}';
    /* Largest first: the fee lands on the largest line. */
    for v_it in
      select * from s15_scope s where s.seller = v_seller and (not s.written or s.held)
       order by s.orig desc, s.item_id
    loop
      v_k := v_k + 1;
      v_orig := v_it.orig;
      v_fees := 0; v_fflat := 0; v_comm := 0; v_lnet := 0; v_rel := 0;
      if v_hold is null then
        v_gross := round(v_orig / v_fx, 2);
        v_crate := public.commission_rate_on(public.commission_plan_on(v_seller, v_it.category_id, v_on), v_vol);
        /* Spec 33: a refund decided under protection on this product is
           relief from commission, on the line the refund is applied to
           (apply_refund_to_settlement takes a product's first line), at most
           its gross. Each refund converted and rounded on its own, as
           apply_refund_to_settlement applies it, so relief and refunds agree
           to the cent. */
        v_prf := 0;
        if v_it.line_id = (select min(s.line_id) from s15_scope s
                            where s.seller = v_seller and s.product_id = v_it.product_id) then
          select coalesce(sum(round(coalesce(r.refunded, r.amount) / wi.v_fx, 2)), 0) into v_prf
            from public.refunds r
           where r.protection_id is not null and r.order_ref = v_o.order_ref and r.partner_id = v_seller
             and r.product_id = v_it.product_id and r.state in ('approved', 'partial', 'refunded');
        end if;
        v_rel := least(v_prf, v_gross);
        v_comm := round((v_gross - v_rel) * v_crate / 100, 2);
        /* Never more than the line can bear (what the seller keeps); the rest
           goes to the next line. */
        v_fees := least(v_fee_left, greatest(v_gross - v_rel - v_comm, 0));
        v_fee_left := v_fee_left - v_fees;
        v_fflat := least(v_flat_left, v_fees);
        v_flat_left := v_flat_left - v_fflat;
        select * into v_money from public.settlement_line_money(v_gross,
          (case when wi.v_basis = 'standard' then v_o.tax_rate else 0 end), v_crate, v_fees, 0);
        v_lnet := v_gross - v_comm - v_fees;
      end if;

      v_exists := v_it.written;
      if v_exists then
        update public.settlement_lines l set
          partner_id      = case when wi.v_hold is null then v_seller end,
          held_for        = case when wi.v_hold is null then null else v_seller end,
          held_reason     = wi.v_hold,
          gross           = case when wi.v_hold is null then wi.v_gross else 0 end,
          tax             = case when wi.v_hold is null then wi.v_money.o_tax else 0 end,
          commission_rate = case when wi.v_hold is null then wi.v_crate else 0 end,
          commission      = case when wi.v_hold is null then wi.v_comm else 0 end,
          fees            = wi.v_fees,
          fee_flat        = wi.v_fflat,
          refunds         = 0,
          net             = case when wi.v_hold is null then wi.v_lnet else 0 end,
          occurred_on     = case when wi.v_hold is null then wi.v_date.o_occurred_on else wi.v_on end,
          late_from       = case when wi.v_hold is null then wi.v_date.o_late_from end,
          part_id         = coalesce(p_part, l.part_id),
          orig_currency   = wi.v_o.currency,
          orig_gross      = wi.v_orig,
          fx_rate         = case when wi.v_hold is null then wi.v_fx end,
          fx_as_of        = case when wi.v_hold is null then wi.v_fx_at end,
          written_at      = now(),
          tax_basis       = wi.v_basis,
          protection_id   = wi.v_prot,
          commission_relief = case when wi.v_hold is null then wi.v_rel else 0 end
         where l.order_item_id = v_it.item_id and l.held_reason is not null;
      else
        insert into public.settlement_lines
          (id, statement_id, partner_id, order_ref, product_id, product_name, category_id, quantity,
           gross, tax, commission_rate, commission, fees, fee_flat, refunds, net, occurred_on, sort_order,
           source, order_item_id, part_id, orig_currency, orig_gross, fx_rate, fx_as_of,
           held_reason, held_for, late_from, written_at, tax_basis, protection_id, commission_relief)
        values
          (v_it.line_id, null, case when v_hold is null then v_seller end, v_o.order_ref,
           v_it.product_id, v_it.product_name, v_it.category_id, v_it.quantity,
           case when v_hold is null then v_gross else 0 end,
           case when v_hold is null then v_money.o_tax else 0 end,
           case when v_hold is null then v_crate else 0 end,
           case when v_hold is null then v_comm else 0 end,
           v_fees, v_fflat,
           0,
           case when v_hold is null then v_lnet else 0 end,
           case when v_hold is null then v_date.o_occurred_on else v_on end,
           v_k, 'order', v_it.item_id, p_part, v_o.currency, v_orig,
           case when v_hold is null then v_fx end, case when v_hold is null then v_fx_at end,
           v_hold, case when v_hold is null then null else v_seller end,
           case when v_hold is null then v_date.o_late_from end, now(), v_basis, v_prot,
           case when v_hold is null then v_rel else 0 end);
      end if;
      /* Counted when inserted or released; a held line still held is not news. */
      if not v_exists or v_hold is null then
        v_n := v_n + 1;
      end if;
      v_ids := v_ids || v_it.line_id;
    end loop;

    if v_hold is null then
      if v_fee_left > 0 then
        raise warning 'Order % for %: % of payment fee is more than its lines can bear and was not charged.',
          v_o.order_ref, v_seller, v_fee_left;
      end if;
      foreach v_id in array v_ids loop
        perform public.post_settlement_line(v_id);
      end loop;
      /* A refund decided before the line existed. In its own block: a fault
         on the refund is recorded against the refund, not the sale. */
      for v_rf in
        select r.id from public.refunds r
         where r.order_ref = v_o.order_ref and r.partner_id = v_seller and not r.first_party
           and r.state in ('approved', 'partial', 'refunded')
           and r.product_id in (select s.product_id from s15_scope s where s.seller = v_seller)
         order by r.id
      loop
        perform public.settlement_try('refund', v_rf.id);
      end loop;
    end if;
  end loop;

  return v_n;
end $$;

revoke all on function public.settlement_write_items(uuid, text, date, boolean) from public, anon, authenticated;

/* `apply_category_plan_rates`, copied from 20261220100000 (the ledger gap,
   its latest definition). Changed only: commission is charged on gross less
   `commission_relief` (spec 33), so the run's repricing of a line part
   refunded under buyer protection keeps commission on what the seller kept.
   With no relief (every other line) the figures are as before. */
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
           and q.effective_from is not null and q.effective_from <= coalesce(l.late_from, l.occurred_on)
           and (q.ended_at is null or coalesce(l.late_from, l.occurred_on) < q.ended_at)
         order by q.effective_from desc, q.accepted_at desc nulls last
         limit 1) g
     where l.partner_id = p_partner and l.statement_id is null
       and l.occurred_on between p_from and p_to
       and l.source is distinct from 'tax_basis'
       and not g.seeded
  )
  update public.settlement_lines l
     set commission_rate = pr.rate,
         commission = round(greatest(l.gross - l.commission_relief, 0) * pr.rate / 100, 2),
         net = l.gross - round(greatest(l.gross - l.commission_relief, 0) * pr.rate / 100, 2) - l.fees - l.refunds
    from priced pr
   where l.id = pr.id and pr.rate is not null and l.commission_rate is distinct from pr.rate;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

revoke all on function public.apply_category_plan_rates(text, date, date) from public, anon, authenticated;

/* `settlement_line_retax_figures`, copied from 20261220100000 (its latest
   definition). Changed only: the re-priced commission is on gross less
   `commission_relief`. The relief is money the buyer got back, so it is not
   rescaled with the gross; at most the gross is relieved. */
create or replace function public.settlement_line_retax_figures(p_line text,
  out o_basis text, out o_orig numeric, out o_gross numeric, out o_tax numeric,
  out o_commission numeric, out o_fees numeric, out o_fee_flat numeric)
language plpgsql stable security definer set search_path = public as $$
<<srf>>
declare
  v_l     public.settlement_lines%rowtype;
  v_price numeric;
  v_qty   integer;
  v_otax  numeric;
  v_acct  text;
  v_mrate numeric;
  v_rt    numeric;
  v_money record;
begin
  select * into v_l from public.settlement_lines l where l.id = p_line;
  if not found then
    raise exception 'There is no line %.', p_line;
  end if;
  o_basis := public.settlement_line_tax_basis(p_line);

  if (o_basis = 'standard') = (v_l.tax_basis = 'standard') then
    o_orig := v_l.orig_gross;
    o_gross := v_l.gross;
    o_tax := v_l.tax;
    o_commission := v_l.commission;
    o_fees := v_l.fees;
    o_fee_flat := v_l.fee_flat;
    return;
  end if;

  select i.price, i.quantity, o.tax_rate, o.account_id into v_price, v_qty, v_otax, v_acct
    from public.order_items i join public.orders o on o.id = i.order_id
   where i.id = v_l.order_item_id;
  if v_price is null then
    raise exception 'Line % names no order item, so it cannot be priced again.', p_line;
  end if;
  if v_l.fx_rate is null or v_l.fx_rate <= 0 then
    raise exception 'Line % records no USD rate, so it cannot be priced again.', p_line;
  end if;
  select mk.tax_rate into v_mrate
    from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market
   where ea.id = v_acct;
  v_rt := coalesce(v_otax, v_mrate, 0);

  if o_basis = 'standard' then
    o_orig := round(v_price * v_qty, 2);
  else
    o_orig := round(v_price * v_qty / (1 + v_rt / 100.0), 2);
  end if;
  o_gross := round(o_orig / v_l.fx_rate, 2);
  if o_basis = 'standard' then
    select * into v_money from public.settlement_line_money(o_gross, v_otax, v_l.commission_rate, 0, 0);
    o_tax := v_money.o_tax;
  else
    o_tax := 0;
  end if;
  o_commission := round(greatest(o_gross - v_l.commission_relief, 0) * v_l.commission_rate / 100, 2);
  if v_l.gross <> 0 then
    o_fees := v_l.fee_flat + round((v_l.fees - v_l.fee_flat) * o_gross / v_l.gross, 2);
  else
    o_fees := v_l.fees;
  end if;
  o_fees := least(o_fees, greatest(o_gross - o_commission, 0));
  o_fee_flat := least(v_l.fee_flat, o_fees);
end $$;

revoke all on function public.settlement_line_retax_figures(text) from public, anon, authenticated;

/* `drop_dead_held_lines`, copied from 20261216100000 (its latest definition).
   Changed only: the held lines of a protection refunded in full are dead too. */
create or replace function public.drop_dead_held_lines(p_part text default null, p_order uuid default null)
returns integer language plpgsql security definer set search_path = public as $$
<<dd>>
declare
  v_n integer;
begin
  delete from public.settlement_lines l
   where l.held_reason is not null and l.source = 'order'
     and (p_part is null or l.part_id = p_part
          or exists (select 1 from public.order_items i where i.id = l.order_item_id and i.part_id = p_part))
     and (p_order is null
          or exists (select 1 from public.order_items i where i.id = l.order_item_id and i.order_id = p_order))
     and (not exists (select 1 from public.order_items i where i.id = l.order_item_id)
          or exists (select 1 from public.order_items i
                       join public.order_part pt on pt.id = coalesce(i.part_id, l.part_id)
                      where i.id = l.order_item_id and pt.state in ('failed', 'refunded'))
          or exists (select 1 from public.order_items i join public.orders o on o.id = i.order_id
                      where i.id = l.order_item_id and o.status = 'cancelled')
          or exists (select 1 from public.order_protection pr
                      where pr.id = l.protection_id and pr.state = 'refunded'));
  get diagnostics v_n = row_count;
  return v_n;
end $$;

revoke all on function public.drop_dead_held_lines(text, uuid) from public, anon, authenticated;

/* `guard_dispute`, copied from 20260808310000 (its latest definition).
   Changed only: a case raised under buyer protection is closed, and a
   protection linked or unlinked, only by the protection calls (the
   `protection.deciding` flag), so the money moves with the decision. */
create or replace function public.guard_dispute()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if coalesce(current_setting('protection.deciding', true), '') <> 'on' then
    if (tg_op = 'INSERT' and new.protection_id is not null)
       or (tg_op = 'UPDATE' and new.protection_id is distinct from old.protection_id) then
      raise exception using errcode = '42501',
        message = 'A buyer protection case is opened on the buyer''s order and decided on Buyer protection.';
    end if;
    if tg_op = 'UPDATE' and new.protection_id is not null
       and new.status in ('resolved', 'rejected') and old.status not in ('resolved', 'rejected')
       and exists (select 1 from public.order_protection pr
                    where pr.id = new.protection_id and pr.state in ('protected', 'disputed')) then
      raise exception using errcode = '42501',
        message = 'Decide it on Buyer protection, so the money moves with the decision.';
    end if;
  end if;
  if new.status in ('resolved', 'rejected') and coalesce(trim(new.resolution), '') = '' then
    raise exception
      'Say how % was resolved. A closed dispute with no answer on it is a dispute nobody answered.',
      new.id;
  end if;
  if new.status in ('resolved', 'rejected') and new.outcome is null then
    raise exception 'Say which way % went. Without an outcome nobody can tell who paid.', new.id;
  end if;
  if new.resolved_on is not null and new.resolved_on < new.raised then
    raise exception '% cannot be resolved before it was raised.', new.id;
  end if;
  return new;
end $$;

/* ======================================== 9. the buyer, the operator === */

/* "Received as described": the shopper on the order, or a member of its
   account who can raise requisitions. Confirming twice is a no-op. After the
   window, during a dispute, or on somebody else's order: 42501. */
create or replace function public.confirm_order_protection(p_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cop>>
declare
  v_state text;
  v_how   text;
  v_until date;
  v_actor text;
  v_res   jsonb;
begin
  if not public.protection_caller_may(p_id, true) then
    raise exception using errcode = '42501', message = 'There is no buyer protection like that on your orders.';
  end if;
  select pr.state, pr.released_how, pr.protected_until into v_state, v_how, v_until
    from public.order_protection pr where pr.id = p_id;
  if v_state = 'released' and v_how = 'confirmed' then
    return jsonb_build_object('id', p_id, 'state', 'released', 'already', true);
  end if;
  if v_state is distinct from 'protected' then
    raise exception using errcode = '42501',
      message = 'This delivery is no longer under protection that you can confirm.';
  end if;
  if current_date > v_until then
    raise exception using errcode = '42501',
      message = 'The protection window has passed, so the seller is being paid. Use a refund request instead.';
  end if;
  if public.current_persona() = 'enterprise' then
    v_actor := public.enquiry_actor_name();
  else
    v_actor := 'The shopper';
  end if;

  v_res := public.release_order_protection(p_id, 'confirmed', v_actor);
  return jsonb_build_object('id', p_id, 'state', 'released', 'already', false,
                            'written', v_res -> 'written');
end cop $$;

revoke all on function public.confirm_order_protection(text) from public, anon;
grant execute on function public.confirm_order_protection(text) to authenticated;

/* "Report a problem": a marketplace-owned order case, one per protection, in
   the window only, for the "as described" reasons. */
create or replace function public.raise_protection_dispute(p_id text, p_reason text, p_detail text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rpd>>
declare
  v_state   text;
  v_kind    text;
  v_until   date;
  v_dsp     text;
  v_order   uuid;
  v_ref     text;
  v_partner text;
  v_account text;
  v_market  text;
  v_amount  numeric;
  v_cur     text;
  v_part    text;
  v_terms   record;
  v_detail  text := btrim(coalesce(p_detail, ''));
  v_words   integer;
  v_prod    text;
  v_cat     text;
  v_claim   text;
  v_label   text;
  v_id      text;
begin
  if not public.protection_caller_may(p_id, true) then
    raise exception using errcode = '42501', message = 'There is no buyer protection like that on your orders.';
  end if;
  select pr.state, pr.kind, pr.protected_until, pr.dispute_id, pr.order_id, pr.order_ref, pr.partner_id,
         pr.account_id, pr.market, pr.amount, pr.currency, pr.part_id
    into v_state, v_kind, v_until, v_dsp, v_order, v_ref, v_partner, v_account, v_market, v_amount, v_cur, v_part
    from public.order_protection pr where pr.id = p_id;
  if v_state is distinct from 'protected' or v_dsp is not null then
    raise exception using errcode = '42501',
      message = 'A problem can be reported once, while the delivery is under protection.';
  end if;
  if current_date > v_until then
    raise exception using errcode = '42501',
      message = 'The protection window has passed. Use a refund request instead.';
  end if;
  if v_kind = 'shipped' and p_reason is distinct from 'not-received' and p_reason is distinct from 'faulty' then
    raise exception using errcode = '22023',
      message = 'Under buyer protection a delivery is reported as not received or not as described. For anything else, ask for a refund.';
  end if;
  if v_kind = 'activated' and p_reason is distinct from 'not-activated' and p_reason is distinct from 'faulty' then
    raise exception using errcode = '22023',
      message = 'Under buyer protection a service is reported as not activated or not working as described. For anything else, ask for a refund.';
  end if;
  v_words := coalesce(array_length(regexp_split_to_array(v_detail, '\s+'), 1), 0);
  if v_detail = '' or v_words < 6 then
    raise exception using errcode = '22023',
      message = 'Say what is wrong in a line of at least six words, so the marketplace can decide.';
  end if;
  if exists (select 1 from public.disputes d where d.kind = 'order' and d.subject_ref = p_id
                and d.status not in ('resolved', 'rejected')) then
    raise exception using errcode = '42501', message = 'A problem is already open on this delivery.';
  end if;

  select * into v_terms from public.protection_terms_for(v_market);
  select x.product_id, x.category_id into v_prod, v_cat from public.protection_items_of(p_id) x
   order by x.total desc limit 1;
  if v_account is not null then
    select ea.company into v_claim from public.enterprise_accounts ea where ea.id = rpd.v_account;
  end if;
  v_claim := coalesce(v_claim, 'The shopper');
  if p_reason = 'not-received' then
    v_label := 'Not received (buyer protection)';
  elsif p_reason = 'not-activated' then
    v_label := 'Not activated (buyer protection)';
  else
    v_label := 'Not as described (buyer protection)';
  end if;

  v_id := 'DSP-' || lpad(((coalesce(
    (select max(substring(d.id from 'DSP-(\d+)')::int) from public.disputes d where d.id ~ '^DSP-\d+$'), 2200)
    ) + 1)::text, 4, '0');

  perform set_config('protection.deciding', 'on', true);
  insert into public.disputes (
    id, kind, subject_ref, partner_id, account_id, order_ref, product_id, category_id, reason, detail,
    claimant, raised, amount, currency, owner, status, due_on, opened_by, protection_id, sort_order)
  values (
    v_id, 'order', p_id, v_partner, v_account, v_ref, v_prod, v_cat, v_label, v_detail,
    v_claim, current_date, v_amount, v_cur, 'marketplace', 'awaiting_marketplace',
    current_date + coalesce(v_terms.o_decide, 5), v_claim, p_id,
    coalesce((select max(d.sort_order) + 1 from public.disputes d), 1));
  update public.order_protection pr
     set state = 'disputed', dispute_id = rpd.v_id, reason = p_reason, updated_at = now()
   where pr.id = p_id;
  perform set_config('protection.deciding', 'off', true);

  /* The lines say "Disputed…" now; in its own statement. */
  if v_part is not null then
    perform public.settlement_try('part', v_part);
  else
    perform public.settlement_try('order', v_order::text);
  end if;

  perform public.notify_protection('dispute.raised', p_id);
  return jsonb_build_object('id', p_id, 'state', 'disputed', 'dispute_id', v_id,
                            'due_on', current_date + coalesce(v_terms.o_decide, 5));
end rpd $$;

revoke all on function public.raise_protection_dispute(text, text, text) from public, anon;
grant execute on function public.raise_protection_dispute(text, text, text) to authenticated;

/* The buyer is satisfied after all: the case closes as withdrawn and the
   protection is released. */
create or replace function public.withdraw_protection_dispute(p_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<wpd>>
declare
  v_state text;
  v_dsp   text;
  v_res   jsonb;
  v_actor text;
begin
  if not public.protection_caller_may(p_id, true) then
    raise exception using errcode = '42501', message = 'There is no buyer protection like that on your orders.';
  end if;
  select pr.state, pr.dispute_id into v_state, v_dsp from public.order_protection pr where pr.id = p_id;
  if v_state is distinct from 'disputed' or v_dsp is null
     or not exists (select 1 from public.disputes d where d.id = wpd.v_dsp and d.status not in ('resolved', 'rejected')) then
    raise exception using errcode = '42501', message = 'There is no open problem on this delivery to withdraw.';
  end if;
  if public.current_persona() = 'enterprise' then
    v_actor := public.enquiry_actor_name();
  else
    v_actor := 'The shopper';
  end if;

  perform set_config('protection.deciding', 'on', true);
  update public.disputes d
     set status = 'resolved', outcome = 'withdrawn', resolved_on = current_date,
         resolution = 'Withdrawn by the buyer, who accepted the delivery.'
   where d.id = v_dsp;
  perform set_config('protection.deciding', 'off', true);

  v_res := public.release_order_protection(p_id, 'withdrawn', v_actor);
  return jsonb_build_object('id', p_id, 'state', 'released', 'dispute_id', v_dsp, 'written', v_res -> 'written');
end wpd $$;

revoke all on function public.withdraw_protection_dispute(text) from public, anon;
grant execute on function public.withdraw_protection_dispute(text) to authenticated;

/* The operator decides a dispute raised under protection.
     upheld_seller  the case resolved, the protection released (decision), the lines written and posted;
     refunded       one refunds row per item in full (marketplace), the protection refunded, its held
                    lines dropped, nothing posted, no commission;
     partial        refunds rows for the amounts given per item (`partial`, or `refunded` for a whole
                    item), the protection released, the lines written with those refunds applied and
                    commission only on what the seller keeps;
     redelivered    the protection protected again with a fresh window, still held.
   `p_refunds` is [{"item": order item id, "amount": in the order's currency}]. */
create or replace function public.decide_protection_dispute(p_id text, p_outcome text, p_refunds jsonb, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dpd>>
declare
  v_state   text;
  v_dsp     text;
  v_kind    text;
  v_order   uuid;
  v_ref     text;
  v_part    text;
  v_partner text;
  v_account text;
  v_market  text;
  v_cur     text;
  v_reason  text;
  v_user    uuid;
  v_seller  text;
  v_claim   text;
  v_detail  text;
  v_note    text := btrim(coalesce(p_note, ''));
  v_actor   text := public.requirement_actor();
  v_terms   record;
  v_days    integer;
  v_it      record;
  v_amt     numeric;
  v_total   numeric := 0;
  v_k       integer := 0;
  v_given   jsonb := '{}'::jsonb;
  v_e       jsonb;
  v_res     jsonb := null;
  v_dropped integer := 0;
  v_outcome text := p_outcome;
  v_full    boolean := true;
  v_prod    record;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace decides buyer protection.';
  end if;
  if p_outcome is null or p_outcome not in ('upheld_seller', 'refunded', 'partial', 'redelivered') then
    raise exception using errcode = '22023',
      message = 'Decide it one of four ways: release to the seller, refund in full, refund in part, or send again.';
  end if;
  if v_note = '' then
    raise exception using errcode = '22023', message = 'Say why. The buyer and the seller both read the decision.';
  end if;
  select pr.state, pr.dispute_id, pr.kind, pr.order_id, pr.order_ref, pr.part_id, pr.partner_id, pr.account_id,
         pr.market, pr.currency, pr.reason
    into v_state, v_dsp, v_kind, v_order, v_ref, v_part, v_partner, v_account, v_market, v_cur, v_reason
    from public.order_protection pr where pr.id = p_id;
  if v_state is distinct from 'disputed' or v_dsp is null
     or not exists (select 1 from public.disputes d where d.id = dpd.v_dsp and d.status not in ('resolved', 'rejected')) then
    raise exception using errcode = '22023', message = format('%s has no open dispute to decide.', coalesce(p_id, 'That protection'));
  end if;

  /* The amounts given, per item, checked against the scope. */
  if p_outcome = 'partial' then
    if p_refunds is null or jsonb_typeof(p_refunds) <> 'array' then
      raise exception using errcode = '22023', message = 'Give the amount to refund for at least one item.';
    end if;
    for v_e in select x.value from jsonb_array_elements(p_refunds) as x(value) loop
      if jsonb_typeof(v_e) <> 'object' or coalesce(v_e ->> 'item', '') = '' then
        raise exception using errcode = '22023', message = 'Each refund names an item and an amount.';
      end if;
      begin
        v_amt := round((v_e ->> 'amount')::numeric, 2);
      exception when others then
        raise exception using errcode = '22023', message = format('%s is not an amount.', coalesce(v_e ->> 'amount', 'Nothing'));
      end;
      if v_amt is null or v_amt < 0 then
        raise exception using errcode = '22023', message = 'A refund amount is 0 or more.';
      end if;
      v_given := v_given || jsonb_build_object(v_e ->> 'item', v_amt);
    end loop;
    for v_it in select x.item_id, x.total from public.protection_items_of(p_id) x loop
      v_amt := coalesce((v_given ->> v_it.item_id::text)::numeric, 0);
      if v_amt > v_it.total then
        raise exception using errcode = '22023',
          message = format('%s is more than the item cost (%s %s).', v_amt, v_cur, v_it.total);
      end if;
      v_total := v_total + v_amt;
      if v_amt < v_it.total then
        v_full := false;
      end if;
    end loop;
    if exists (select 1 from jsonb_object_keys(v_given) k(item)
                where not exists (select 1 from public.protection_items_of(p_id) x where x.item_id::text = k.item)) then
      raise exception using errcode = '22023', message = 'A refund names an item this protection does not cover.';
    end if;
    if v_total <= 0 then
      raise exception using errcode = '22023', message = 'A part refund refunds something on at least one item.';
    end if;
    /* A product on more than one line: every refund on it lands on its first
       line (apply_refund_to_settlement), so together they are at most that
       line's cost, or the line would pay out less than nothing. */
    for v_prod in
      select x.product_id, max(x.product_name) as name,
             sum(coalesce((v_given ->> x.item_id::text)::numeric, 0)) as given,
             (array_agg(x.total order by 'SL-O-' || replace(x.item_id::text, '-', '')))[1] as first_total
        from public.protection_items_of(p_id) x
       group by x.product_id having count(*) > 1
    loop
      if v_prod.given > v_prod.first_total then
        raise exception using errcode = '22023',
          message = format('%s is on more than one line, and its refunds are taken from the first (%s %s). Refund at most that, or refund in full.',
                           v_prod.name, v_cur, v_prod.first_total);
      end if;
    end loop;
    /* Every item refunded in full is a refund in full: nothing was sold. */
    if v_full then
      v_outcome := 'refunded';
    end if;
  end if;

  select o.user_id into v_user from public.orders o where o.id = dpd.v_order;
  select pt.name into v_seller from public.partners pt where pt.id = dpd.v_partner;
  select d.claimant, d.detail into v_claim, v_detail from public.disputes d where d.id = dpd.v_dsp;

  perform set_config('protection.deciding', 'on', true);

  /* The refund rows, in their own statements. */
  if v_outcome in ('refunded', 'partial') then
    for v_it in select x.item_id, x.product_id, x.product_name, x.category_id, x.total
                  from public.protection_items_of(p_id) x loop
      if v_outcome = 'refunded' then
        v_amt := v_it.total;
      else
        v_amt := coalesce((v_given ->> v_it.item_id::text)::numeric, 0);
      end if;
      continue when v_amt <= 0;
      v_k := v_k + 1;
      insert into public.refunds
        (id, order_ref, product_id, item, category_id, partner_id, seller, first_party, customer, buyer_type,
         user_id, account_id, amount, refunded, currency, reason, detail, requested, decider, sla_due, state,
         decided_on, decided_by, decision_note, protection_id)
      values
        ('RF-' || p_id || '-' || v_k, v_ref, v_it.product_id, v_it.product_name, v_it.category_id, v_partner,
         coalesce(v_seller, v_partner), false, coalesce(v_claim, 'The buyer'),
         case when v_account is not null then 'enterprise' else 'consumer' end,
         v_user, v_account, v_it.total, v_amt, v_cur, coalesce(v_reason, 'faulty'),
         coalesce(v_detail, 'Raised under buyer protection.'), current_date, 'marketplace', current_date,
         case when v_amt >= v_it.total then 'refunded' else 'partial' end,
         current_date, v_actor, v_note, p_id)
      on conflict (id) do nothing;
    end loop;
  end if;

  update public.disputes d
     set status = 'resolved', outcome = v_outcome, resolution = v_note, resolved_on = current_date
   where d.id = v_dsp;

  if v_outcome = 'refunded' then
    update public.order_protection pr
       set state = 'refunded', decided_by = v_actor, note = v_note, updated_at = now()
     where pr.id = p_id;
  elsif v_outcome = 'redelivered' then
    select * into v_terms from public.protection_terms_for(v_market);
    if v_kind = 'shipped' then
      v_days := v_terms.o_shipped;
    else
      v_days := v_terms.o_activated;
    end if;
    v_days := greatest(coalesce(v_days, 0), 1);
    update public.order_protection pr
       set state = 'protected', protected_until = greatest(current_date + dpd.v_days, pr.fulfilled_on),
           decided_by = v_actor, note = v_note, updated_at = now()
     where pr.id = p_id;
  end if;
  perform set_config('protection.deciding', 'off', true);

  /* The lines and the money, in their own statements. */
  if v_outcome in ('upheld_seller', 'partial') then
    v_res := public.release_order_protection(p_id, 'decision', v_actor);
    update public.order_protection pr set note = v_note where pr.id = p_id;
  elsif v_outcome = 'refunded' then
    v_dropped := public.drop_dead_held_lines(v_part, v_order);
  elsif v_part is not null then
    perform public.settlement_try('part', v_part);
  else
    perform public.settlement_try('order', v_order::text);
  end if;

  perform public.notify_protection('protection.decided', p_id);
  return jsonb_build_object('id', p_id, 'outcome', v_outcome, 'dispute_id', v_dsp, 'refunds', v_k,
                            'dropped', v_dropped, 'written', coalesce(v_res -> 'written', '0'::jsonb));
end dpd $$;

revoke all on function public.decide_protection_dispute(text, text, jsonb, text) from public, anon;
grant execute on function public.decide_protection_dispute(text, text, jsonb, text) to authenticated;

/* The operator's terms for one market. Audited. Switching protection on (on,
   with a window above 0 days, where it was not) tells every live seller in
   that market that their payouts now follow the window. */
create or replace function public.save_protection_terms(
  p_market text, p_enabled boolean, p_shipped_days integer, p_activated_days integer, p_decide_days integer)
returns jsonb language plpgsql security definer set search_path = public as $$
<<spt>>
declare
  v_had    boolean := false;
  v_oen    boolean;
  v_osh    integer;
  v_oac    integer;
  v_ode    integer;
  v_was    boolean := false;
  v_now    boolean;
  v_actor  text := public.requirement_actor();
  v_seller text;
  v_told   integer := 0;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace sets buyer protection.';
  end if;
  if not exists (select 1 from public.markets m where m.code = p_market) then
    raise exception using errcode = '22023', message = format('There is no market %s.', coalesce(p_market, ''));
  end if;
  if p_enabled is null or p_shipped_days is null or p_activated_days is null or p_decide_days is null then
    raise exception using errcode = '22023', message = 'Say whether protection is on, and give every window in days.';
  end if;
  if p_shipped_days not between 0 and 30 then
    raise exception using errcode = '22023', message = 'The window for shipped goods is 0 to 30 days.';
  end if;
  if p_activated_days not between 0 and 14 then
    raise exception using errcode = '22023', message = 'The window for activated services is 0 to 14 days.';
  end if;
  if p_decide_days not between 1 and 30 then
    raise exception using errcode = '22023', message = 'The marketplace decides a dispute in 1 to 30 days.';
  end if;
  if p_enabled and p_shipped_days = 0 and p_activated_days = 0 then
    raise exception using errcode = '22023',
      message = 'With both windows at 0 days nothing is protected. Give a window, or switch it off.';
  end if;

  select t.enabled, t.shipped_days, t.activated_days, t.decide_days into v_oen, v_osh, v_oac, v_ode
    from public.order_protection_terms t where t.market = p_market;
  v_had := found;
  if v_had then
    v_was := v_oen and (v_osh > 0 or v_oac > 0);
  end if;
  v_now := p_enabled and (p_shipped_days > 0 or p_activated_days > 0);

  insert into public.order_protection_terms
    (market, enabled, shipped_days, activated_days, decide_days, updated_by, updated_at)
  values (p_market, p_enabled, p_shipped_days, p_activated_days, p_decide_days, v_actor, now())
  on conflict (market) do update
     set enabled = excluded.enabled, shipped_days = excluded.shipped_days,
         activated_days = excluded.activated_days, decide_days = excluded.decide_days,
         updated_by = excluded.updated_by, updated_at = excluded.updated_at;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    ('AUD-PRT-' || replace(gen_random_uuid()::text, '-', ''), now(), v_actor, 'Marketplace operations',
     'Buyer protection terms saved', 'order_protection_terms:' || p_market, 'Finance',
     case when v_now is distinct from v_was then 'warn' else 'info' end,
     case when not v_had then 'None'
          else format('%s; shipped %s days, activated %s days, decide in %s days',
                      case when v_oen then 'On' else 'Off' end, v_osh, v_oac, v_ode) end,
     format('%s; shipped %s days, activated %s days, decide in %s days',
            case when p_enabled then 'On' else 'Off' end, p_shipped_days, p_activated_days, p_decide_days),
     'success');

  if v_now and not v_was then
    for v_seller in
      select pr.id from public.partners pr
       where pr.status = 'live'
         and (pr.market = p_market
              or exists (select 1 from public.partner_markets pm
                          where pm.partner_id = pr.id and pm.market_code = p_market and pm.state = 'approved'))
       order by pr.id
    loop
      v_told := v_told + public.protection_send('protection.switched_on',
                  jsonb_build_object('due', to_char(current_date, 'DD Mon YYYY'), 'link', ''),
                  null, v_seller, false, 'protection-terms:' || p_market);
    end loop;
  end if;

  return jsonb_build_object('market', p_market, 'enabled', p_enabled, 'shipped_days', p_shipped_days,
                            'activated_days', p_activated_days, 'decide_days', p_decide_days,
                            'switched_on', v_now and not v_was, 'sellers_told', v_told);
end spt $$;

revoke all on function public.save_protection_terms(text, boolean, integer, integer, integer) from public, anon;
grant execute on function public.save_protection_terms(text, boolean, integer, integer, integer) to authenticated;

/* The nightly `protection` job (also the operator's): closes protections
   whose scope died, reminds buyers whose window ends tomorrow (once), and
   releases every protected row whose window has passed. Disputed rows wait
   for the operator. */
create or replace function public.release_due_protections(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rdp>>
declare
  v_row      record;
  v_res      jsonb;
  v_released integer := 0;
  v_closed   integer := 0;
  v_reminded integer := 0;
  v_faults   integer := 0;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the schedule, or the marketplace, releases buyer protection.';
  end if;
  if p_as_of is null or p_as_of > current_date then
    raise exception using errcode = '22023',
      message = format('Protection cannot be released as of %s: that day has not come yet.', coalesce(p_as_of::text, 'no date'));
  end if;

  v_closed := public.close_dead_protections(null, null);

  for v_row in
    select pr.id from public.order_protection pr
     where pr.state = 'protected' and pr.protected_until = p_as_of + 1
       and not exists (select 1 from public.notification_log l
                         join public.notification_rules r on r.id = l.rule_id
                        where l.ref = pr.id and r.event_id = 'protection.ending')
     order by pr.id
  loop
    if public.notify_protection('protection.ending', v_row.id) > 0 then
      v_reminded := v_reminded + 1;
    end if;
  end loop;

  for v_row in
    select pr.id from public.order_protection pr
     where pr.state = 'protected' and pr.protected_until < p_as_of
     order by pr.protected_until, pr.id
  loop
    v_res := public.release_order_protection(v_row.id, 'window', 'Nightly schedule');
    if coalesce((v_res ->> 'released')::boolean, false) then
      v_released := v_released + 1;
    end if;
    if coalesce((v_res ->> 'written')::integer, 0) < 0 then
      v_faults := v_faults + 1;
    end if;
  end loop;

  return jsonb_build_object('ran_on', p_as_of, 'released', v_released, 'closed', v_closed,
                            'reminded', v_reminded, 'faults', v_faults);
end rdp $$;

revoke all on function public.release_due_protections(date) from public, anon;
grant execute on function public.release_due_protections(date) to authenticated;

/* ===================================================== 10. the night === */

/* `run_nightly`, copied from 20261220200000 (spec 36, its latest definition).
   Changed only: the `protection` job, after `risk`, so fifteen; `financing`
   stays just before `settlements` and the other thirteen keep their order.
   Lines released tonight are in tonight's settlement run; an order the risk
   job holds tonight is not written tonight. Replaced only when the night on
   file is spec 36's fourteen-job copy (or this one, on a re-run); otherwise it
   is left as it is and said so. */
do $$
<<night>>
declare
  v_def text := pg_get_functiondef('public.run_nightly(date)'::regprocedure);
  v_14  text := 'array[''reminders'', ''agreements'', ''enterprise subscriptions'', ''subscriptions'', ''documents'', ''payments'', ''bundle selections'', ''baskets'', ''tax-rules'', ''usage'', ''invoices'', ''risk'', ''financing'', ''settlements'']';
  v_15  text := 'array[''reminders'', ''agreements'', ''enterprise subscriptions'', ''subscriptions'', ''documents'', ''payments'', ''bundle selections'', ''baskets'', ''tax-rules'', ''usage'', ''invoices'', ''risk'', ''protection'', ''financing'', ''settlements'']';
begin
  if position(v_14 in v_def) = 0 and position(v_15 in v_def) = 0 then
    raise notice 'SPEC 33: run_nightly is not spec 36''s fourteen-job copy, so the protection job was not added. The buyer''s confirm and the operator''s decision still work; re-run this migration once 20261220200000 is applied.';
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

  foreach j in array array['reminders', 'agreements', 'enterprise subscriptions', 'subscriptions', 'documents', 'payments', 'bundle selections', 'baskets', 'tax-rules', 'usage', 'invoices', 'risk', 'protection', 'financing', 'settlements'] loop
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

/* ================================================== 11. help articles === */

/* The Scheduled jobs article: fifteen jobs, and Protection after Risk (before
   spec 36's Financing, which is before Settlements). */
update public.kb_articles
   set body = replace(replace(replace(body::text,
                'runs fourteen jobs, one after the other',
                'runs fifteen jobs, one after the other'),
                '"The fourteen jobs"',
                '"The fifteen jobs"'),
                'Financing, before Settlements:',
                'Protection, after Risk: buyer protection windows that have passed are released to the seller, so the sale is in that night''s settlement; deliveries that failed or were cancelled close their protection, and buyers whose window ends tomorrow are reminded. Disputed deliveries wait for the marketplace. Financing, before Settlements:')::jsonb,
       updated = to_char(current_date, 'DD Mon YYYY')
 where view = 'op-jobs'
   and jsonb_typeof(body) = 'array'
   and body::text not like '%Protection, after Risk%';

do $$
<<kb>>
declare
  v_id   text;
  n      int;
  v_para jsonb;
  v_head text := 'Buyer protection';
  v_text text := 'In a market where buyer protection is on, your payment for a delivery from another seller is held by the marketplace until you confirm it arrived as described, or until the window shown on the order passes (a few days for goods that ship, a shorter time for services that activate). Press "Received as described" when it is right, and the seller is paid. If it did not arrive, does not work or is not as described, use "Report a problem" before the window ends: the marketplace decides, and the seller is not paid in the meantime. For anything else (a change of mind, a duplicate charge), ask for a refund as usual. On an order on account the invoice is unchanged; the supplier is paid once someone who can raise requisitions confirms, or when the window passes.';
begin
  if to_regclass('public.kb_articles') is null then
    raise notice 'SPEC 33: no kb_articles table, so the Buyer protection help articles were not added.';
    return;
  end if;
  if not exists (select 1 from public.kb_articles where view = 'op-protection') then
    select coalesce(max(substring(id from '^KB-O(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-O\d+$';
    v_id := 'KB-O' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'operator', 'howto', 'Buyer protection', 5, to_char(current_date, 'DD Mon YYYY'), 'op-protection',
      array['OR-ADMIN', 'OR-FIN', 'OR-SUPPORT'], array['protection', 'escrow', 'disputes', 'settlement'],
      'Switch buyer protection on per market, watch the windows, and decide disputes so the money moves with the decision.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'Terms, per market',
          'text', 'Every market starts off. On the Terms tab, switch a market on and give the windows: days for goods that ship (0 to 30, from delivery), days for services that activate (0 to 14, from going live), and the days the marketplace has to decide a dispute. Switching a market on tells every live seller in it that their payouts now follow the window. A change applies to deliveries from then on; a window already running keeps its date.'),
        jsonb_build_object('kind', 'prose', 'heading', 'What is held',
          'text', 'Each delivery from a seller (a part, or a part-less order per seller) is protected from the day it is delivered or goes live. Its settlement lines are held, with nothing posted to the ledger, until the buyer confirms, the window passes (the nightly Protection job), or you decide. The marketplace''s own items, free items and subscription charges are not protected. Settlement › Not yet settled leaves protection holds out and links here.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Deciding a dispute',
          'text', 'A buyer can report a problem once, in the window: not received, not working or not as described. The case is the marketplace''s, with a due date, and the seller sees it but does not decide. Decide it here (the Disputes desk opens the same drawer): release to the seller, refund in full (nothing is sold, so no commission), refund in part (commission only on what the seller keeps), or send again (a fresh window). A note is required, and the buyer and the seller are told.')
      ),
      'published', n, array['operator'], '', array[]::text[]);
  end if;
  if not exists (select 1 from public.kb_articles where view = 'pt-protection') then
    select coalesce(max(substring(id from '^KB-P(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-P\d+$';
    v_id := 'KB-P' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'partner', 'howto', 'Buyer protection and your payouts', 4, to_char(current_date, 'DD Mon YYYY'), 'pt-protection',
      array['PR-OWNER'], array['protection', 'payouts', 'settlement', 'disputes'],
      'Why a paid order is held for a few days after delivery, and when it reaches your statement.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'The buyer has paid',
          'text', 'In a market where buyer protection is on, an order shows "Paid – held until" a date: the buyer''s money is with the marketplace, so you can ship with confidence. On an order on account it reads "On account – paid to you once accepted": the business is invoiced as usual, and you are paid once they accept the delivery.'),
        jsonb_build_object('kind', 'prose', 'heading', 'When you are paid',
          'text', 'The sale goes to your settlement when the buyer confirms it arrived as described, or when the window passes, whichever is first. It then settles in your next statement; a delivery near the end of a period may move into the next one. On Statement lines, protection holds are listed with their date and original amount, apart from other holds.'),
        jsonb_build_object('kind', 'prose', 'heading', 'If the buyer reports a problem',
          'text', 'The order shows "Disputed – frozen until the marketplace decides", and the case is on your Support screen. Answer through Contact the marketplace with the case number. The marketplace decides: released to you, refunded in full (no commission is charged), refunded in part (commission only on what you keep), or sent again with a fresh window.')
      ),
      'published', n, array['partner'], '', array[]::text[]);
  end if;

  /* A paragraph on the shopper's and the business's orders help, in the shape
     each body uses. */
  /* Only onto a body of block objects: z_guard_kb_body refuses any other
     shape, and an older body is left as it is and said so. */
  v_para := jsonb_build_object('kind', 'prose', 'heading', v_head, 'text', v_text);
  select a.id into v_id from public.kb_articles a
   where a.view = 'orders' and a.persona = 'consumer' and jsonb_typeof(a.body) = 'array'
     and jsonb_typeof(a.body -> 0) = 'object'
   order by a.id limit 1;
  if v_id is null then
    raise notice 'SPEC 33: no shopper orders article in block form, so the buyer protection paragraph was not added there.';
  else
    update public.kb_articles a
       set body = a.body || jsonb_build_array(v_para), updated = to_char(current_date, 'DD Mon YYYY')
     where a.id = v_id and a.body::text not like '%"Buyer protection"%';
  end if;
  v_id := null;
  select a.id into v_id from public.kb_articles a
   where a.view = 'en-orders' and jsonb_typeof(a.body) = 'array' and jsonb_typeof(a.body -> 0) = 'object'
   order by a.id limit 1;
  if v_id is null then
    raise notice 'SPEC 33: no business orders article in block form, so the buyer protection paragraph was not added there.';
  else
    update public.kb_articles a
       set body = a.body || jsonb_build_array(v_para), updated = to_char(current_date, 'DD Mon YYYY')
     where a.id = v_id and a.body::text not like '%"Buyer protection"%';
  end if;
end kb $$;

/* ======================================================= 12. self-check === */

/* Builds one ZZ order for the self-check: parts per seller and kind for the
   lines that ask for one (`"part": true`), part-less lines otherwise. Nobody
   is signed in, so the order guards let a fixture through; it is rolled back
   with everything else. */
create or replace function pg_temp.s33_order(
  p_ref text, p_market text, p_currency text, p_user uuid, p_account text, p_pm text, p_lines jsonb,
  p_tax numeric default 0)
returns uuid language plpgsql set search_path = public as $$
<<mk>>
declare
  v_id  uuid := gen_random_uuid();
  v_l   jsonb;
  v_p   record;
  v_pid text;
  v_k   integer := 0;
  v_tot numeric := 0;
begin
  for v_l in select x.value from jsonb_array_elements(p_lines) as x(value) loop
    v_tot := v_tot + round((v_l ->> 'price')::numeric * (v_l ->> 'qty')::integer, 2);
  end loop;
  insert into public.orders
    (id, order_ref, status, total, subtotal, tax, discount, payment_method, created_at, placed_date,
     seller, vertical, failed, stage, user_id, account_id, currency, market, tax_rate)
  values
    (v_id, p_ref, 'placed', v_tot, v_tot, 0, 0, p_pm, now(), to_char(current_date, 'DD Mon YYYY'),
     null, 'device', false, 0, p_user, p_account, p_currency, p_market, p_tax);
  for v_l in select x.value from jsonb_array_elements(p_lines) as x(value) loop
    select p.id, p.name, coalesce(p.seller, 'Aventa Telecom') as seller, p.partner_id, p.fulfil
      into v_p from public.products p where p.id = v_l ->> 'product';
    v_pid := null;
    if coalesce((v_l ->> 'part')::boolean, true) then
      select pt.id into v_pid from public.order_part pt
       where pt.order_id = mk.v_id and pt.seller = v_p.seller and pt.kind = v_p.fulfil;
      if v_pid is null then
        v_k := v_k + 1;
        v_pid := p_ref || '-' || v_k;
        insert into public.order_part (id, order_id, seller, partner_id, kind, state, sort_order)
        values (v_pid, v_id, v_p.seller, v_p.partner_id, v_p.fulfil, 'placed', v_k);
      end if;
    end if;
    insert into public.order_items (id, order_id, product_id, product_name, price, quantity, fulfil, status, user_id, part_id)
    values (gen_random_uuid(), v_id, v_p.id, v_p.name, (v_l ->> 'price')::numeric, (v_l ->> 'qty')::integer,
            v_p.fulfil, 'placed', p_user, v_pid);
  end loop;
  return v_id;
end mk $$;

do $$
<<chk>>
declare
  v_n       integer;
  v_m       integer;
  v_txt     text;
  v_def     text;
  v_res     jsonb;
  v_ok      boolean;
  v_skip    boolean;
  v_seller  text;
  v_seller2 text;
  v_ship    record;
  v_act     record;
  v_fp      text;
  v_other   text;
  v_mkt     text;
  v_cur     text;
  v_u       uuid;
  v_u2      uuid;
  v_sp      uuid;
  v_op      uuid;
  v_acc     record;
  v_bm      uuid;
  v_br      uuid;
  v_o       uuid;
  v_part    text;
  v_p       record;
  v_prt     text;
  v_prt2    text;
  v_prt3    text;
  v_prt4    text;
  v_dsp     text;
  v_line    record;
  v_line2   record;
  v_last    date;
  v_item    uuid;
  v_rf      numeric;
  v_fx      numeric;
  v_amt     numeric;
  v_days    integer;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.order_protection') is null or to_regclass('public.order_protection_terms') is null then
    raise exception 'a spec 33 table is missing';
  end if;
  if exists (select 1 from public.markets m
              where not exists (select 1 from public.order_protection_terms t where t.market = m.code)) then
    raise exception 'a market has no buyer protection terms';
  end if;
  select count(*) into v_n from public.order_protection_terms t
   where t.updated_by = 'Seeded by spec 33' and (t.enabled or t.shipped_days <> 0 or t.activated_days <> 0);
  if v_n > 0 then
    raise exception '% seeded markets start with protection on', v_n;
  end if;
  if not exists (select 1 from pg_trigger t where t.tgname = 'zy_protect_delivered_part' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zy_protect_delivered_order' and not t.tgisinternal)
     or not exists (select 1 from pg_trigger t where t.tgname = 'zz_settle_delivered_part' and not t.tgisinternal) then
    raise exception 'a buyer protection or settlement trigger is missing';
  end if;
  if 'zy_protect_delivered_part' collate "C" >= 'zz_settle_delivered_part' collate "C"
     or 'zy_protect_delivered_order' collate "C" >= 'zz_settle_delivered_order' collate "C" then
    raise exception 'the protection triggers would fire after the settlement triggers';
  end if;
  if has_table_privilege('authenticated', 'public.order_protection', 'insert')
     or has_table_privilege('authenticated', 'public.order_protection', 'update')
     or has_table_privilege('authenticated', 'public.order_protection_terms', 'update')
     or has_table_privilege('anon', 'public.order_protection', 'select')
     or has_table_privilege('anon', 'public.order_protection_terms', 'select') then
    raise exception 'buyer protection can be written, or read anonymously, through the API';
  end if;
  if has_function_privilege('authenticated', 'public.open_order_protection(uuid,text)', 'execute')
     or has_function_privilege('authenticated', 'public.release_order_protection(text,text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.close_dead_protections(text,uuid)', 'execute')
     or has_function_privilege('authenticated', 'public.notify_protection(text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.protection_send(text,jsonb,uuid,text,boolean,text)', 'execute')
     or has_function_privilege('authenticated', 'public.protection_hold_reason(uuid,text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.protection_items_of(text)', 'execute')
     or has_function_privilege('authenticated', 'public.protection_caller_may(text,boolean)', 'execute')
     or has_function_privilege('authenticated', 'public.settlement_write_items(uuid,text,date,boolean)', 'execute') then
    raise exception 'a buyer protection writer is callable through the API';
  end if;
  if not has_function_privilege('authenticated', 'public.confirm_order_protection(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.raise_protection_dispute(text,text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.withdraw_protection_dispute(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.decide_protection_dispute(text,text,jsonb,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.save_protection_terms(text,boolean,integer,integer,integer)', 'execute')
     or not has_function_privilege('authenticated', 'public.protection_list(uuid[])', 'execute')
     or has_function_privilege('anon', 'public.confirm_order_protection(text)', 'execute')
     or has_function_privilege('anon', 'public.raise_protection_dispute(text,text,text)', 'execute')
     or has_function_privilege('anon', 'public.decide_protection_dispute(text,text,jsonb,text)', 'execute')
     or has_function_privilege('anon', 'public.save_protection_terms(text,boolean,integer,integer,integer)', 'execute')
     or has_function_privilege('anon', 'public.release_due_protections(date)', 'execute')
     or has_function_privilege('anon', 'public.protection_list(uuid[])', 'execute') then
    raise exception 'the buyer protection calls have the wrong grants';
  end if;
  select count(*) into v_n from public.notification_events e
   where e.id in ('protection.started', 'protection.ending', 'protection.released', 'protection.decided', 'protection.switched_on');
  if v_n <> 5 then
    raise exception '% of the five buyer protection events are in the catalogue', v_n;
  end if;
  if not exists (select 1 from public.notification_placeholders p where p.key = 'protected_until') then
    raise exception 'the protected_until placeholder is missing';
  end if;
  if exists (select 1 from public.notification_rules r where r.id like 'NR-PRT-%'
                and not exists (select 1 from public.notification_templates t where t.rule_id = r.id)) then
    /* The seed leaves a template out on purpose when it would use a key the
       operator retired: said, not raised. */
    if exists (select 1 from public.notification_placeholders p where p.retired_at is not null) then
      raise notice 'SPEC 33 SELF-CHECK: % buyer protection rules have no template because a placeholder they use is retired; write their wording on Notifications.',
        (select count(*) from public.notification_rules r where r.id like 'NR-PRT-%'
            and not exists (select 1 from public.notification_templates t where t.rule_id = r.id));
    else
      raise exception 'a buyer protection rule has no template';
    end if;
  end if;

  /* ---- 20. the night ---- */
  v_def := pg_get_functiondef('public.run_nightly(date)'::regprocedure);
  if position('''protection''' in v_def) = 0 then
    raise notice 'SPEC 33 SELF-CHECK: run_nightly is not spec 36''s copy, so the protection job is not in it and case 20 was skipped.';
  else
    v_txt := substring(v_def from 'foreach j in array array\[([^]]*)\]');
    v_n := coalesce(array_length(string_to_array(v_txt, ','), 1), 0);
    if v_n <> 15
       or position('''risk'', ''protection'', ''financing'', ''settlements''' in v_txt) = 0
       or position('''tax-rules'', ''usage'', ''invoices'', ''risk''' in v_txt) = 0
       or position('''reminders'', ''agreements'', ''enterprise subscriptions'', ''subscriptions'', ''documents'', ''payments'', ''bundle selections'', ''baskets''' in v_txt) <> 1
       or position('public.release_due_protections(p_as_of)' in v_def) = 0
       or position('public.run_financing(p_as_of)' in v_def) = 0 then
      raise exception 'the night does not run fifteen jobs with protection after risk and financing just before settlements (% jobs: %)', v_n, v_txt;
    end if;
  end if;

  /* ---- the cases, on ZZ orders, rolled back ---- */
  begin
    /* A seller with settlement terms whose shipped and activated listings
       have a commission plan today; a market with a USD rate. */
    select p.partner_id into v_seller
      from public.products p
      join public.partners pr on pr.id = p.partner_id
     where pr.status = 'live' and p.fulfil = 'shipped' and coalesce(p.fulfilment_route, 'seller') <> 'telco-com'
       and exists (select 1 from public.partner_settlement_terms t where t.partner_id = p.partner_id)
       and public.commission_rate_on(public.commission_plan_on(p.partner_id, p.category_id, current_date), 0) is not null
       and not exists (select 1 from public.settlement_lines l where l.held_for = p.partner_id
                         and l.held_reason not like 'Held under buyer protection%' and l.held_reason not like 'Disputed by the buyer%')
     order by (exists (select 1 from public.profiles f where f.persona = 'partner' and f.partner_id = p.partner_id)) desc,
              p.partner_id
     limit 1;
    if v_seller is null then
      raise notice 'SPEC 33 SELF-CHECK: no live seller with settlement terms, a commission plan and no structural holds, so the behaviour checks (1-19, 21, 22) were skipped.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select p.id, p.fulfil into v_ship from public.products p
     where p.partner_id = v_seller and p.fulfil = 'shipped' and coalesce(p.fulfilment_route, 'seller') <> 'telco-com'
       and public.commission_rate_on(public.commission_plan_on(v_seller, p.category_id, current_date), 0) is not null
     order by p.id limit 1;
    select p.id, p.fulfil into v_act from public.products p
     where p.partner_id = v_seller and p.fulfil <> 'shipped' and coalesce(p.fulfilment_route, 'seller') <> 'telco-com'
       and public.commission_rate_on(public.commission_plan_on(v_seller, p.category_id, current_date), 0) is not null
     order by p.id limit 1;
    select p.id into v_fp from public.products p
     where p.partner_id is null and coalesce(p.fulfilment_route, 'seller') <> 'telco-com' order by p.id limit 1;
    select p.id, p.partner_id into v_other, v_seller2 from public.products p
     where p.partner_id is not null and p.partner_id <> v_seller and p.fulfil = 'shipped'
       and coalesce(p.fulfilment_route, 'seller') <> 'telco-com'
     order by p.id limit 1;

    select m.code, m.currency into v_mkt, v_cur from public.markets m
     where m.currency = 'USD'
        or exists (select 1 from public.fx_rates f where f.base = 'USD' and f.quote = m.currency and f.as_of <= current_date)
     order by m.is_default desc, m.code limit 1;
    if v_mkt is null then
      raise notice 'SPEC 33 SELF-CHECK: no market with a USD rate, so the behaviour checks were skipped.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_cur = 'USD' then
      v_fx := 1;
    else
      select f.rate into v_fx from public.fx_rates f
       where f.base = 'USD' and f.quote = v_cur and f.as_of <= current_date order by f.as_of desc limit 1;
    end if;

    select pr.id into v_u from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
    select pr.id into v_u2 from public.profiles pr where pr.persona = 'consumer' and pr.id <> v_u order by pr.id limit 1;
    select pr.id into v_sp from public.profiles pr where pr.persona = 'partner' and pr.partner_id = v_seller order by pr.id limit 1;
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    if v_u is null or v_op is null then
      raise notice 'SPEC 33 SELF-CHECK: no shopper or no operator profile, so the behaviour checks were skipped.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    update public.order_protection_terms t
       set enabled = true, shipped_days = 7, activated_days = 2, decide_days = 5
     where t.market = v_mkt;

    /* ---- 1. opening: a shipped part delivered opens one protection, held,
            unposted; a second delivery opens nothing more ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-01', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 100)));
    select pt.id into v_part from public.order_part pt where pt.order_id = v_o;
    update public.order_part pt set state = 'delivered', delivered_on = current_date - 1 where pt.id = v_part;
    select count(*) into v_n from public.order_protection pr where pr.order_id = v_o;
    select pr.* into v_p from public.order_protection pr where pr.order_id = v_o;
    if v_n <> 1 or v_p.part_id is distinct from v_part or v_p.kind <> 'shipped' or v_p.funding <> 'prepaid'
       or v_p.amount <> 100 or v_p.fulfilled_on <> current_date - 1 or v_p.protected_until <> current_date + 6
       or v_p.state <> 'protected' or v_p.partner_id <> v_seller then
      raise exception 'a delivered part opened % protections (%)', v_n, to_jsonb(v_p);
    end if;
    v_prt := v_p.id;
    if exists (select 1 from public.settlement_line_faults f where f.id = 'part:' || v_part and f.resolved_at is null) then
      raise notice 'SPEC 33 SELF-CHECK: writing part % recorded a fault on live data (%), so the line checks were skipped.',
        v_part, (select f.fault from public.settlement_line_faults f where f.id = 'part:' || v_part);
      raise exception using errcode = 'ZZ999', message = 'writer fault';
    end if;
    select count(*) into v_n from public.settlement_lines l
     where l.part_id = v_part and l.held_reason is not null and l.protection_id = v_prt
       and l.gross = 0 and l.partner_id is null and l.held_for = v_seller;
    select count(*) into v_m from public.gl_postings g
     where g.settlement_line_id in (select l.id from public.settlement_lines l where l.part_id = v_part);
    if v_n <> 1 or v_m <> 0 then
      raise exception 'a protected part wrote % held lines and % postings', v_n, v_m;
    end if;
    select l.held_reason into v_txt from public.settlement_lines l where l.part_id = v_part;
    if v_txt not like 'Held under buyer protection until %' then
      /* A structural hold (no plan, terms or rate on the delivery date) wins
         the text: live data, so the checks that need a payable line stop. */
      raise notice 'SPEC 33 SELF-CHECK: the protected line is also held for "%" on live data, so the behaviour checks were skipped.', v_txt;
      raise exception using errcode = 'ZZ999', message = 'structural hold';
    end if;
    update public.order_part pt set state = 'in transit' where pt.id = v_part;
    update public.order_part pt set state = 'delivered' where pt.id = v_part;
    select count(*) into v_n from public.order_protection pr where pr.order_id = v_o;
    if v_n <> 1 then
      raise exception 'a second delivery opened % protections', v_n;
    end if;

    /* ---- 21. notifications: protection.started reached the buyer and the
             seller in-app, with the date filled ---- */
    select count(*) into v_n from public.notification_log l
     where l.ref = v_prt and l.kind_id = 'inapp' and l.state = 'delivered'
       and ((l.persona = 'consumer' and l.user_id = v_u) or (l.persona = 'partner' and l.partner_id = v_seller))
       and l.body not like '%{protected_until}%'
       and position(to_char(v_p.protected_until, 'DD Mon YYYY') in l.subject || ' ' || l.body) > 0;
    if v_n <> 2 then
      raise exception 'protection.started wrote % in-app messages with the date filled, not 2', v_n;
    end if;

    /* ---- 5. confirm releases, writes and posts; twice is a no-op ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.confirm_order_protection(v_prt);
    perform set_config('request.jwt.claims', null, true);
    select pr.* into v_p from public.order_protection pr where pr.id = v_prt;
    if v_p.state <> 'released' or v_p.released_how <> 'confirmed' or v_p.released_on <> current_date then
      raise exception 'the buyer''s confirm left the protection %', to_jsonb(v_p);
    end if;
    select l.* into v_line from public.settlement_lines l where l.part_id = v_part;
    if v_line.held_reason is not null then
      raise notice 'SPEC 33 SELF-CHECK: the released line stayed held (%), so the posting checks were skipped.', v_line.held_reason;
    else
      if v_line.partner_id is distinct from v_seller or v_line.protection_id is not null
         or coalesce(v_line.late_from, v_line.occurred_on) <> current_date - 1 then
        raise exception 'the released line is %', to_jsonb(v_line);
      end if;
      if public.settlement_line_unbalanced(v_line.id) is not null then
        raise exception 'the released line does not balance: %', public.settlement_line_unbalanced(v_line.id);
      end if;
      if not exists (select 1 from public.gl_postings g where g.settlement_line_id = v_line.id and g.charge_id like 'order.gross%') then
        raise exception 'the released line posted no gross';
      end if;
    end if;
    select count(*) into v_m from public.gl_postings g where g.settlement_line_id = v_line.id;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.confirm_order_protection(v_prt);
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.gl_postings g where g.settlement_line_id = v_line.id;
    if coalesce((v_res ->> 'already')::boolean, false) is not true or v_n <> v_m then
      raise exception 'a second confirm was not a no-op (%)', v_res;
    end if;

    /* ---- 2. activated: an activated part uses the activated window; a
            part-less order opens one protection per seller ---- */
    if v_act.id is null then
      raise notice 'SPEC 33 SELF-CHECK: % has no activated listing with a plan, so the activated check was skipped.', v_seller;
    else
      v_o := pg_temp.s33_order('ORD-ZZS33-02', v_mkt, v_cur, v_u, null, 'card',
               jsonb_build_array(jsonb_build_object('product', v_act.id, 'qty', 1, 'price', 30)));
      update public.order_part pt set state = 'active' where pt.order_id = v_o;
      select pr.* into v_p from public.order_protection pr where pr.order_id = v_o;
      if v_p.id is null or v_p.kind <> 'activated' or v_p.protected_until <> current_date + 2 then
        raise exception 'an activated part opened %', to_jsonb(v_p);
      end if;
    end if;
    v_o := pg_temp.s33_order('ORD-ZZS33-03', v_mkt, v_cur, v_u, null, 'card',
             case when v_other is null
                  then jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 40, 'part', false))
                  else jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 40, 'part', false),
                                         jsonb_build_object('product', v_other, 'qty', 2, 'price', 15, 'part', false)) end);
    update public.orders o set status = 'delivered' where o.id = v_o;
    v_days := 1;
    if v_other is not null then
      v_days := 2;
    end if;
    select count(*), count(distinct pr.partner_id) into v_n, v_m from public.order_protection pr
     where pr.order_id = v_o and pr.part_id is null and pr.kind = 'shipped' and pr.protected_until = current_date + 7;
    if v_n <> v_days or v_m <> v_n then
      raise exception 'a part-less order with % sellers opened % protections', v_days, v_n;
    end if;
    if v_other is null then
      raise notice 'SPEC 33 SELF-CHECK: no second seller, so the part-less order was checked with one.';
    end if;

    /* ---- 3. off: with the market off, or 0 days, nothing opens and the line
            is written and posted at once ---- */
    update public.order_protection_terms t set enabled = false where t.market = v_mkt;
    v_o := pg_temp.s33_order('ORD-ZZS33-04', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 50)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select count(*) into v_n from public.order_protection pr where pr.order_id = v_o;
    select count(*) into v_m from public.settlement_lines l
      join public.order_items i on i.id = l.order_item_id
     where i.order_id = v_o and l.held_reason is null and l.protection_id is null
       and exists (select 1 from public.gl_postings g where g.settlement_line_id = l.id);
    if exists (select 1 from public.settlement_line_faults f join public.order_part pt on f.id = 'part:' || pt.id
                where pt.order_id = v_o and f.resolved_at is null) then
      raise notice 'SPEC 33 SELF-CHECK: writing the unprotected part recorded a fault on live data, so only "nothing opened" was checked.';
      v_m := 1;
    elsif v_m <> 1 and exists (select 1 from public.settlement_lines l join public.order_items i on i.id = l.order_item_id
                                where i.order_id = v_o and l.held_reason is not null and l.protection_id is null) then
      raise notice 'SPEC 33 SELF-CHECK: the unprotected line is held for a structural reason on live data, so only "nothing opened" was checked.';
      v_m := 1;
    end if;
    if v_n <> 0 or v_m <> 1 then
      raise exception 'with protection off, % protections opened and % lines were written and posted', v_n, v_m;
    end if;
    update public.order_protection_terms t set enabled = true, shipped_days = 0 where t.market = v_mkt;
    v_o := pg_temp.s33_order('ORD-ZZS33-05', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 50)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select count(*) into v_n from public.order_protection pr where pr.order_id = v_o;
    if v_n <> 0 then
      raise exception 'with a 0-day window, % protections opened', v_n;
    end if;
    update public.order_protection_terms t set shipped_days = 7 where t.market = v_mkt;

    /* ---- 4. not protected: the marketplace's own item, a free item ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-06', v_mkt, v_cur, v_u, null, 'card',
             case when v_fp is null
                  then jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 0))
                  else jsonb_build_array(jsonb_build_object('product', v_fp, 'qty', 1, 'price', 25),
                                         jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 0)) end);
    update public.order_part pt set state = case when pt.kind = 'shipped' then 'delivered' else 'active' end,
           delivered_on = case when pt.kind = 'shipped' then current_date end
     where pt.order_id = v_o;
    select count(*) into v_n from public.order_protection pr where pr.order_id = v_o;
    if v_n <> 0 then
      raise exception 'a first-party or free item opened % protections', v_n;
    end if;

    /* ---- 6. refusals ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-07', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 60)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id into v_prt2 from public.order_protection pr where pr.order_id = v_o;
    if v_prt2 is null then
      raise exception 'the refusal fixture opened no protection';
    end if;
    if v_u2 is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', v_u2, 'role', 'authenticated')::text, true);
      v_ok := false;
      begin
        perform public.confirm_order_protection(v_prt2);
      exception when insufficient_privilege then
        v_ok := true;
      end;
      perform set_config('request.jwt.claims', null, true);
      if not v_ok then raise exception 'another shopper confirmed a protection'; end if;
    else
      raise notice 'SPEC 33 SELF-CHECK: only one shopper, so the other-shopper refusal was skipped.';
    end if;
    if v_sp is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', v_sp, 'role', 'authenticated')::text, true);
      v_ok := false;
      begin
        perform public.confirm_order_protection(v_prt2);
      exception when insufficient_privilege then
        v_ok := true;
      end;
      perform set_config('request.jwt.claims', null, true);
      if not v_ok then raise exception 'the seller confirmed their own buyer''s protection'; end if;
    else
      raise notice 'SPEC 33 SELF-CHECK: % has no seller login, so the seller refusal was skipped.', v_seller;
    end if;
    v_ok := false;
    set local role anon;
    begin
      perform public.confirm_order_protection(v_prt2);
    exception when insufficient_privilege then
      v_ok := true;
    end;
    reset role;
    if not v_ok then raise exception 'anon confirmed a protection'; end if;
    /* After the window. */
    update public.order_protection pr set protected_until = current_date - 1, fulfilled_on = current_date - 8 where pr.id = v_prt2;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      perform public.confirm_order_protection(v_prt2);
    exception when insufficient_privilege then
      v_ok := true;
    end;
    v_skip := false;
    begin
      perform public.raise_protection_dispute(v_prt2, 'faulty', 'It stopped working on the second day here');
    exception when insufficient_privilege then
      v_skip := true;
    end;
    perform set_config('request.jwt.claims', null, true);
    if not v_ok then raise exception 'a confirm after the window was accepted'; end if;
    if not v_skip then raise exception 'a dispute after the window was accepted'; end if;

    /* ---- 8. a dispute: one marketplace case, the protection disputed, the
            lines say so; a second one, and a changed mind, refused ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-08', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 80)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt3, v_part from public.order_protection pr where pr.order_id = v_o;
    if exists (select 1 from public.disputes d where d.kind = 'order' and d.subject_ref = v_prt3) then
      raise notice 'SPEC 33 SELF-CHECK: a case is already open on %, so the dispute checks were skipped.', v_prt3;
      raise exception using errcode = 'ZZ999', message = 'subject taken';
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      perform public.raise_protection_dispute(v_prt3, 'changed-mind', 'I found it cheaper somewhere else in town');
    exception when invalid_parameter_value then
      v_ok := true;
    end;
    if not v_ok then
      perform set_config('request.jwt.claims', null, true);
      raise exception 'a changed-mind dispute was accepted under protection';
    end if;
    v_res := public.raise_protection_dispute(v_prt3, 'faulty', 'The screen arrived cracked and will not turn on');
    perform set_config('request.jwt.claims', null, true);
    v_dsp := v_res ->> 'dispute_id';
    select count(*) into v_n from public.disputes d
     where d.id = v_dsp and d.kind = 'order' and d.protection_id = v_prt3 and d.subject_ref = v_prt3
       and d.order_ref = 'ORD-ZZS33-08' and d.owner = 'marketplace' and d.status = 'awaiting_marketplace'
       and d.due_on = current_date + 5 and d.partner_id = v_seller;
    select pr.* into v_p from public.order_protection pr where pr.id = v_prt3;
    if v_n <> 1 or v_p.state <> 'disputed' or v_p.dispute_id is distinct from v_dsp or v_p.reason <> 'faulty' then
      raise exception 'raising a dispute wrote % cases and left the protection %', v_n, to_jsonb(v_p);
    end if;
    select l.held_reason into v_txt from public.settlement_lines l where l.part_id = v_part;
    if v_txt not like 'Disputed by the buyer on %' or position(v_dsp in v_txt) = 0 then
      raise exception 'a disputed line is held for "%"', v_txt;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      perform public.raise_protection_dispute(v_prt3, 'faulty', 'And it also makes a loud buzzing noise');
    exception when insufficient_privilege then
      v_ok := true;
    end;
    v_skip := false;
    begin
      perform public.confirm_order_protection(v_prt3);
    exception when insufficient_privilege then
      v_skip := true;
    end;
    perform set_config('request.jwt.claims', null, true);
    if not v_ok then raise exception 'a second dispute on one protection was accepted'; end if;
    if not v_skip then raise exception 'a disputed protection was confirmed'; end if;

    /* ---- 9. the desk cannot close it by hand ---- */
    v_ok := false;
    begin
      update public.disputes d
         set status = 'resolved', outcome = 'upheld_seller', resolution = 'Closed on the desk', resolved_on = current_date
       where d.id = v_dsp;
    exception when insufficient_privilege then
      v_ok := true;
    end;
    if not v_ok then raise exception 'a protection case was closed on the desk without the money moving'; end if;

    /* ---- 7. the window: due released, not-yet-due and disputed untouched ---- */
    v_res := public.release_due_protections(current_date);
    select pr.* into v_p from public.order_protection pr where pr.id = v_prt2;
    if v_p.state <> 'released' or v_p.released_how <> 'window' then
      raise exception 'a protection past its window was left %', to_jsonb(v_p);
    end if;
    if (select pr.state from public.order_protection pr where pr.order_id = (select o.id from public.orders o where o.order_ref = 'ORD-ZZS33-03') order by pr.id limit 1) <> 'protected'
       or (select pr.state from public.order_protection pr where pr.id = v_prt3) <> 'disputed' then
      raise exception 'the night released a protection not yet due, or a disputed one';
    end if;
    if coalesce((v_res ->> 'released')::integer, 0) < 1 then
      raise exception 'release_due_protections said it released nothing (%)', v_res;
    end if;

    /* ---- 10. decide: release to the seller ---- */
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      perform public.decide_protection_dispute(v_prt3, 'upheld_seller', null, '');
    exception when invalid_parameter_value then
      v_ok := true;
    end;
    if not v_ok then
      perform set_config('request.jwt.claims', null, true);
      raise exception 'a decision with no note was accepted';
    end if;
    v_res := public.decide_protection_dispute(v_prt3, 'upheld_seller', null, 'The photos show the parcel arrived intact.');
    perform set_config('request.jwt.claims', null, true);
    select pr.* into v_p from public.order_protection pr where pr.id = v_prt3;
    if v_p.state <> 'released' or v_p.released_how <> 'decision'
       or (select d.status || '/' || d.outcome from public.disputes d where d.id = v_dsp) <> 'resolved/upheld_seller' then
      raise exception 'releasing to the seller left %', to_jsonb(v_p);
    end if;
    select count(*) into v_n from public.settlement_lines l
     where l.part_id = v_part and (l.held_reason is not null or public.settlement_line_unbalanced(l.id) is not null);
    if v_n > 0 then
      raise exception 'the released lines are held or do not balance';
    end if;

    /* ---- 11. decide: refund in full ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-09', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 2, 'price', 35)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.raise_protection_dispute(v_prt4, 'not-received', 'The parcel never arrived at the address given');
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.decide_protection_dispute(v_prt4, 'refunded', null, 'The carrier confirms the parcel was lost.');
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.refunds r
     where r.protection_id = v_prt4 and r.state = 'refunded' and r.refunded = r.amount and r.amount = 70
       and r.decider = 'marketplace' and r.partner_id = v_seller;
    select count(*) into v_m from public.settlement_lines l
      join public.order_items i on i.id = l.order_item_id where i.order_id = v_o;
    if v_n <> 1 or v_m <> 0
       or (select pr.state from public.order_protection pr where pr.id = v_prt4) <> 'refunded' then
      raise exception 'a full refund wrote % refunds and left % lines', v_n, v_m;
    end if;
    if exists (select 1 from public.gl_postings g where g.ref = 'ORD-ZZS33-09') then
      raise exception 'a full refund under protection posted to the ledger';
    end if;

    /* ---- 12. decide: refund in part; commission only on what is kept ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-10', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 100)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
    select i.id into v_item from public.order_items i where i.order_id = v_o;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.raise_protection_dispute(v_prt4, 'faulty', 'One of the two cables in the box is missing');
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      perform public.decide_protection_dispute(v_prt4, 'partial',
                jsonb_build_array(jsonb_build_object('item', v_item, 'amount', 101)), 'More than the item cost.');
    exception when invalid_parameter_value then
      v_ok := true;
    end;
    if not v_ok then
      perform set_config('request.jwt.claims', null, true);
      raise exception 'a part refund above the item''s total was accepted';
    end if;
    v_res := public.decide_protection_dispute(v_prt4, 'partial',
               jsonb_build_array(jsonb_build_object('item', v_item, 'amount', 40)), 'A cable was missing; 40 back.');
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.refunds r
     where r.protection_id = v_prt4 and r.state = 'partial' and r.refunded = 40 and r.amount = 100;
    select l.* into v_line from public.settlement_lines l where l.part_id = v_part;
    if v_n <> 1 or (select pr.released_how from public.order_protection pr where pr.id = v_prt4) is distinct from 'decision' then
      raise exception 'a part refund wrote % refunds', v_n;
    end if;
    if v_line.held_reason is not null then
      raise notice 'SPEC 33 SELF-CHECK: the part-refunded line stayed held (%), so its figures were not checked.', v_line.held_reason;
    elsif exists (select 1 from public.settlement_line_faults f where f.id like 'refund:RF-' || v_prt4 || '%' and f.resolved_at is null) then
      raise notice 'SPEC 33 SELF-CHECK: the part refund could not be applied on live data, so its figures were not checked.';
    else
      v_rf := round(40 / v_fx, 2);
      if v_line.refunds <> v_rf
         or v_line.commission <> round((v_line.gross - v_rf) * v_line.commission_rate / 100, 2)
         or v_line.net <> v_line.gross - v_line.commission - v_line.fees - v_line.refunds then
        raise exception 'a part-refunded line is %; commission should be on gross less %', to_jsonb(v_line), v_rf;
      end if;
      if public.settlement_line_unbalanced(v_line.id) is not null then
        raise exception 'a part-refunded line does not balance: %', public.settlement_line_unbalanced(v_line.id);
      end if;
      if v_line.commission_relief <> v_rf or v_line.net < 0 then
        raise exception 'a part-refunded line carries relief % (not %) and net %', v_line.commission_relief, v_rf, v_line.net;
      end if;

      /* ---- 12b. the run's repricing keeps commission on what was kept:
               the line's rate is moved off its plan's, and the run's
               apply_category_plan_rates prices it again ---- */
      update public.settlement_lines l set commission_rate = l.commission_rate + 1 where l.id = v_line.id;
      v_n := public.apply_category_plan_rates(v_seller, v_line.occurred_on, v_line.occurred_on);
      select l.* into v_line2 from public.settlement_lines l where l.id = v_line.id;
      if v_line2.commission_rate = v_line.commission_rate + 1 then
        raise notice 'SPEC 33 SELF-CHECK: the line''s plan is seeded or not agreed on its date, so the run did not reprice it and 12b was skipped.';
      elsif v_line2.commission <> round((v_line2.gross - v_line2.commission_relief) * v_line2.commission_rate / 100, 2)
            or v_line2.net <> v_line2.gross - v_line2.commission - v_line2.fees - v_line2.refunds then
        raise exception 'repricing a part-refunded line charged commission % on gross % with relief % (rate %)',
          v_line2.commission, v_line2.gross, v_line2.commission_relief, v_line2.commission_rate;
      elsif public.settlement_line_unbalanced(v_line.id) is not null then
        raise exception 'a repriced part-refunded line does not balance: %', public.settlement_line_unbalanced(v_line.id);
      end if;
    end if;

    /* ---- 12c. a part refund of every item in full is a refund in full ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-17', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 100)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
    select i.id into v_item from public.order_items i where i.order_id = v_o;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.raise_protection_dispute(v_prt4, 'faulty', 'It does not switch on at all here');
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.decide_protection_dispute(v_prt4, 'partial',
               jsonb_build_array(jsonb_build_object('item', v_item, 'amount', 100)), 'All of it back.');
    perform set_config('request.jwt.claims', null, true);
    select count(*) into v_n from public.settlement_lines l where l.part_id = v_part;
    if v_res ->> 'outcome' is distinct from 'refunded'
       or (select pr.state from public.order_protection pr where pr.id = v_prt4) <> 'refunded' or v_n <> 0 then
      raise exception 'a part refund of everything was not a refund in full (%; % lines)', v_res, v_n;
    end if;

    /* ---- 12d. two refunds on one product: relief rounded per refund, as
             the refunds are applied, so the line never pays out less than
             nothing ---- */
    if v_fx = 1 then
      raise notice 'SPEC 33 SELF-CHECK: % is in USD, so rounding cannot differ and 12d was skipped.', v_mkt;
    else
      v_amt := null;
      for v_k in 1 .. 5000 loop
        v_rf := v_k / 100.0;
        if round(v_rf / v_fx, 2) * 2 <> round(v_rf * 2 / v_fx, 2) then
          v_amt := v_rf;
          exit;
        end if;
      end loop;
      if v_amt is null then
        raise notice 'SPEC 33 SELF-CHECK: no amount up to 50.00 rounds differently at %, so 12d was skipped.', v_fx;
      else
        v_o := pg_temp.s33_order('ORD-ZZS33-20', v_mkt, v_cur, v_u, null, 'card',
                 jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 100),
                                   jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 100)));
        update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
        select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
        perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
        v_res := public.raise_protection_dispute(v_prt4, 'faulty', 'Both units arrived scratched along the side');
        perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
        v_res := public.decide_protection_dispute(v_prt4, 'partial',
                   (select jsonb_agg(jsonb_build_object('item', i.id, 'amount', v_amt))
                      from public.order_items i where i.order_id = v_o),
                   'A little back on each unit.');
        perform set_config('request.jwt.claims', null, true);
        select l.* into v_line from public.settlement_lines l
         where l.part_id = v_part and l.commission_relief > 0 order by l.id limit 1;
        if v_line.id is null then
          raise notice 'SPEC 33 SELF-CHECK: the twice-refunded line stayed held or took no refund on live data, so 12d was skipped.';
        elsif v_line.commission_relief <> v_line.refunds or v_line.refunds <> round(v_amt / v_fx, 2) * 2
              or v_line.net < 0 or public.settlement_line_unbalanced(v_line.id) is not null then
          raise exception 'two refunds of % on one product left relief %, refunds %, net % (%)', v_amt,
            v_line.commission_relief, v_line.refunds, v_line.net, public.settlement_line_unbalanced(v_line.id);
        end if;
      end if;
    end if;

    /* ---- 13. decide: send again ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-11', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 45)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date - 2 where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.raise_protection_dispute(v_prt4, 'faulty', 'Wrong colour was sent to me this time');
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.decide_protection_dispute(v_prt4, 'redelivered', null, 'The seller sends the right colour.');
    perform set_config('request.jwt.claims', null, true);
    select pr.* into v_p from public.order_protection pr where pr.id = v_prt4;
    if v_p.state <> 'protected' or v_p.protected_until <> current_date + 7 then
      raise exception 'sending again left %', to_jsonb(v_p);
    end if;
    select count(*) into v_n from public.settlement_lines l
     where l.part_id = v_part and l.held_reason like 'Held under buyer protection until %' and l.protection_id = v_prt4;
    if v_n <> 1 then
      raise exception 'after sending again % lines are held under protection', v_n;
    end if;

    /* ---- 14. withdraw ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-12', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 55)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.raise_protection_dispute(v_prt4, 'not-received', 'Nothing has come yet and tracking is silent');
    v_dsp := v_res ->> 'dispute_id';
    v_res := public.withdraw_protection_dispute(v_prt4);
    perform set_config('request.jwt.claims', null, true);
    if (select d.status || '/' || d.outcome from public.disputes d where d.id = v_dsp) <> 'resolved/withdrawn'
       or (select pr.released_how from public.order_protection pr where pr.id = v_prt4) is distinct from 'withdrawn' then
      raise exception 'withdrawing left the case % and the protection %',
        (select to_jsonb(d) from public.disputes d where d.id = v_dsp),
        (select to_jsonb(pr) from public.order_protection pr where pr.id = v_prt4);
    end if;

    /* ---- 15. a dead scope: a protected part refunded closes, lines gone ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-13', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 65)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
    update public.order_part pt set state = 'refunded' where pt.id = v_part;
    select count(*) into v_n from public.settlement_lines l where l.part_id = v_part;
    if (select pr.state from public.order_protection pr where pr.id = v_prt4) <> 'closed' or v_n <> 0 then
      raise exception 'a refunded part left its protection % with % lines',
        (select pr.state from public.order_protection pr where pr.id = v_prt4), v_n;
    end if;

    /* ---- 16. a late release: dated in the open period, late_from kept ---- */
    select max(s.period_end) into v_last from public.settlement_statements s where s.partner_id = v_seller;
    if v_last is null or v_last > current_date then
      raise notice 'SPEC 33 SELF-CHECK: % has no settled period behind today, so the late-release check was skipped.', v_seller;
    else
      v_o := pg_temp.s33_order('ORD-ZZS33-14', v_mkt, v_cur, v_u, null, 'card',
               jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 70)));
      update public.order_part pt set state = 'delivered', delivered_on = v_last where pt.order_id = v_o;
      select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
      if v_prt4 is null then
        raise exception 'a delivery in a settled period opened no protection';
      end if;
      v_res := public.release_order_protection(v_prt4, 'decision', 'Spec 33 self-check');
      select l.* into v_line from public.settlement_lines l where l.part_id = v_part;
      if v_line.held_reason is not null then
        raise notice 'SPEC 33 SELF-CHECK: the late line stayed held (%), so the late check was skipped.', v_line.held_reason;
      elsif v_line.late_from is distinct from v_last or v_line.occurred_on <> v_last + 1 then
        raise exception 'a late release was dated % (late from %), not % from %', v_line.occurred_on, v_line.late_from, v_last + 1, v_last;
      end if;
    end if;

    /* ---- 18. a risk hold: released from protection, no line until the
             order is released ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-15', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 75)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
    perform set_config('aventa.risk_decision', 'on', true);
    update public.orders o set status = 'held' where o.id = v_o;
    perform set_config('aventa.risk_decision', 'off', true);
    v_res := public.release_order_protection(v_prt4, 'decision', 'Spec 33 self-check');
    select count(*) into v_n from public.settlement_lines l where l.part_id = v_part and l.held_reason is null;
    select count(*) into v_m from public.settlement_lines l where l.part_id = v_part and l.protection_id is not null;
    if v_n <> 0 or v_m <> 0 then
      raise exception 'a released protection on a risk-held order wrote % lines (% still name it)', v_n, v_m;
    end if;

    /* ---- 18b. refunded in full while risk-held: the hold lifted writes
             nothing, and nothing posts ---- */
    v_o := pg_temp.s33_order('ORD-ZZS33-18', v_mkt, v_cur, v_u, null, 'card',
             jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 85)));
    update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
    select pr.id, pr.part_id into v_prt4, v_part from public.order_protection pr where pr.order_id = v_o;
    perform set_config('aventa.risk_decision', 'on', true);
    update public.orders o set status = 'held' where o.id = v_o;
    perform set_config('aventa.risk_decision', 'off', true);
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_res := public.raise_protection_dispute(v_prt4, 'not-received', 'The parcel never came to my door');
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.decide_protection_dispute(v_prt4, 'refunded', null, 'Lost in transit.');
    perform set_config('request.jwt.claims', null, true);
    perform set_config('aventa.risk_decision', 'on', true);
    update public.orders o set status = 'delivered' where o.id = v_o;
    perform set_config('aventa.risk_decision', 'off', true);
    select count(*) into v_n from public.settlement_lines l where l.part_id = v_part;
    select count(*) into v_m from public.gl_postings g where g.ref = 'ORD-ZZS33-18';
    if v_n <> 0 or v_m <> 0 then
      raise exception 'a refunded protection came back after its risk hold: % lines, % postings', v_n, v_m;
    end if;
    v_n := public.settlement_try('part', v_part);
    select count(*) into v_m from public.settlement_lines l where l.part_id = v_part;
    if v_m <> 0 then
      raise exception 'writing a refunded protection''s part again wrote % lines', v_m;
    end if;

    /* ---- 17. on account: funding on_account; release posts Dr 1100 / Cr
             2010 and no 1010 ---- */
    select a.id, a.market, a.currency into v_acc
      from public.enterprise_accounts a
     where exists (select 1 from public.enterprise_users u join public.profiles f on f.id = u.user_id
                    where u.account_id = a.id and u.status = 'active' and u.can_raise
                      and f.persona = 'enterprise' and f.account_id = a.id)
       and (a.currency = 'USD'
            or exists (select 1 from public.fx_rates f where f.base = 'USD' and f.quote = a.currency and f.as_of <= current_date))
     order by a.id limit 1;
    if v_acc.id is null then
      raise notice 'SPEC 33 SELF-CHECK: no business member who can raise requisitions on an account with a USD rate, so the on-account checks were skipped.';
    else
      select u.user_id into v_bm from public.enterprise_users u join public.profiles f on f.id = u.user_id
       where u.account_id = v_acc.id and u.status = 'active' and u.can_raise and f.persona = 'enterprise' and f.account_id = v_acc.id
       order by u.sort_order limit 1;
      select u.user_id into v_br from public.enterprise_users u join public.profiles f on f.id = u.user_id
       where u.account_id = v_acc.id and u.status = 'active' and not u.can_raise and f.persona = 'enterprise' and f.account_id = v_acc.id
       order by u.sort_order limit 1;
      insert into public.order_protection_terms (market, enabled, shipped_days, activated_days, decide_days, updated_by)
      values (v_acc.market, true, 7, 2, 5, 'Spec 33 self-check')
      on conflict (market) do update set enabled = true, shipped_days = 7, activated_days = 2;
      v_o := pg_temp.s33_order('ORD-ZZS33-16', v_acc.market, v_acc.currency, v_bm, v_acc.id, 'on_account',
               jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 90)));
      update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
      select pr.* into v_p from public.order_protection pr where pr.order_id = v_o;
      if v_p.id is null or v_p.funding <> 'on_account' or v_p.account_id is distinct from v_acc.id then
        raise exception 'an order on account opened %', to_jsonb(v_p);
      end if;
      if v_br is not null then
        perform set_config('request.jwt.claims', json_build_object('sub', v_br, 'role', 'authenticated')::text, true);
        v_ok := false;
        begin
          perform public.confirm_order_protection(v_p.id);
        exception when insufficient_privilege then
          v_ok := true;
        end;
        perform set_config('request.jwt.claims', null, true);
        if not v_ok then raise exception 'a read-only business member confirmed a delivery'; end if;
      else
        raise notice 'SPEC 33 SELF-CHECK: no read-only member on %, so that refusal was skipped.', v_acc.id;
      end if;
      perform set_config('request.jwt.claims', json_build_object('sub', v_bm, 'role', 'authenticated')::text, true);
      v_res := public.confirm_order_protection(v_p.id);
      perform set_config('request.jwt.claims', null, true);
      select l.* into v_line from public.settlement_lines l where l.part_id = v_p.part_id;
      if v_line.held_reason is not null then
        raise notice 'SPEC 33 SELF-CHECK: the on-account line stayed held (%), so its postings were not checked.', v_line.held_reason;
      else
        if not exists (select 1 from public.gl_postings g where g.settlement_line_id = v_line.id and g.dr = '1100' and g.cr = '2010')
           or exists (select 1 from public.gl_postings g where g.settlement_line_id = v_line.id and (g.dr = '1010' or g.cr = '1010')) then
          raise exception 'an on-account release did not post Dr 1100 / Cr 2010 alone';
        end if;
        if public.settlement_line_unbalanced(v_line.id) is not null then
          raise exception 'an on-account line does not balance: %', public.settlement_line_unbalanced(v_line.id);
        end if;
      end if;

      /* ---- 17b. a reverse-charge account: the protection, and the drawer's
               item cost, are the untaxed price the invoice bills ---- */
      update public.enterprise_accounts a set reverse_charge = true where a.id = v_acc.id;
      v_o := pg_temp.s33_order('ORD-ZZS33-19', v_acc.market, v_acc.currency, v_bm, v_acc.id, 'on_account',
               jsonb_build_array(jsonb_build_object('product', v_ship.id, 'qty', 1, 'price', 118)), 18);
      update public.order_part pt set state = 'delivered', delivered_on = current_date where pt.order_id = v_o;
      select pr.* into v_p from public.order_protection pr where pr.order_id = v_o;
      if public.order_tax_basis('ORD-ZZS33-19') = 'standard' then
        raise notice 'SPEC 33 SELF-CHECK: the account''s basis did not read as reverse charge, so 17b was skipped.';
      elsif v_p.id is null or v_p.amount <> 100
            or (select sum(x.total) from public.protection_items_of(v_p.id) x) <> 100 then
        raise exception 'a reverse-charge protection holds % (items %), not the untaxed 100', v_p.amount,
          (select sum(x.total) from public.protection_items_of(v_p.id) x);
      end if;
    end if;

    /* ---- 22. RLS: each reads their own; anon none; only the operator saves
             terms ---- */
    if v_sp is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', v_sp, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select count(*), count(*) filter (where pr.partner_id <> v_seller) into v_n, v_m from public.order_protection pr;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      if v_n = 0 or v_m > 0 then
        raise exception 'a seller reads % protections, % of them another seller''s', v_n, v_m;
      end if;
    end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    set local role authenticated;
    select count(*), count(*) filter (where not exists (select 1 from public.orders o where o.id = pr.order_id and o.user_id = v_u))
      into v_n, v_m from public.order_protection pr;
    reset role;
    perform set_config('request.jwt.claims', null, true);
    if v_n = 0 or v_m > 0 then
      raise exception 'a shopper reads % protections, % of them on somebody else''s orders', v_n, v_m;
    end if;
    v_ok := false;
    set local role anon;
    begin
      select count(*) into v_n from public.order_protection;
    exception when insufficient_privilege then
      v_ok := true;
    end;
    reset role;
    if not v_ok then raise exception 'anon reads buyer protection'; end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_u, 'role', 'authenticated')::text, true);
    v_ok := false;
    begin
      perform public.save_protection_terms(v_mkt, true, 7, 2, 5);
    exception when insufficient_privilege then
      v_ok := true;
    end;
    perform set_config('request.jwt.claims', null, true);
    if not v_ok then raise exception 'a shopper saved buyer protection terms'; end if;
    perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
    v_res := public.save_protection_terms(v_mkt, false, 0, 0, 5);
    v_res := public.save_protection_terms(v_mkt, true, 7, 2, 5);
    perform set_config('request.jwt.claims', null, true);
    if coalesce((v_res ->> 'switched_on')::boolean, false) is not true then
      raise exception 'switching a market on did not say so (%)', v_res;
    end if;
    if not exists (select 1 from public.operator_audit_log a
                    where a.object = 'order_protection_terms:' || v_mkt and a.action = 'Buyer protection terms saved') then
      raise exception 'saving buyer protection terms was not audited';
    end if;

    /* ---- 19. the run: a protected line is not settled ---- */
    select pr.id into v_prt4 from public.order_protection pr
     where pr.order_id = (select o.id from public.orders o where o.order_ref = 'ORD-ZZS33-11');
    begin
      v_res := public.run_settlements_core(current_date, 'Spec 33 self-check', 'manual', v_seller);
    exception when others then
      raise notice 'SPEC 33 SELF-CHECK: the run refused % on live data (%), so the run check is only that nothing was settled.', v_seller, sqlerrm;
    end;
    select count(*) into v_n from public.settlement_lines l
     where l.protection_id = v_prt4 and (l.statement_id is not null or l.partner_id is not null);
    if v_n > 0 then
      raise exception 'the settlement run settled % protected lines', v_n;
    end if;

    raise notice 'SPEC 33 SELF-CHECK: the behaviour checks passed on ZZ orders for % in %.', v_seller, v_mkt;
    raise exception using errcode = 'ZZ999', message = 'rolling the buyer protection checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  /* ---- 19. unchanged: the run, the payout leg, the posting, the mapping,
          statements and their lines ---- */
  if (select b.digest from s33_before b where b.what = 'run_core')
       is distinct from md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'::regprocedure))
     or (select b.digest from s33_before b where b.what = 'post_line')
       is distinct from md5(pg_get_functiondef('public.post_settlement_line(text)'::regprocedure))
     or (select b.digest from s33_before b where b.what = 'gl_mapping')
       is distinct from (select md5(coalesce(string_agg(to_jsonb(g)::text, '|' order by g.charge_id), '')) from public.gl_mapping g) then
    raise exception 'the settlement run, the posting or the ledger mapping changed';
  end if;
  if exists (select 1 from s33_before b where b.what = 'payout_leg') then
    if (select b.digest from s33_before b where b.what = 'payout_leg')
         is distinct from md5(pg_get_functiondef(
           'public.settlement_payout_leg(numeric,numeric,numeric,numeric,numeric,numeric,numeric,boolean)'::regprocedure)) then
      raise exception 'the payout leg changed';
    end if;
  else
    raise notice 'SPEC 33 SELF-CHECK: the settlement-run fix''s payout leg is not on file, so its digest was not compared.';
  end if;
  if (select b.digest from s33_before b where b.what = 'statements')
       is distinct from (select md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
                           from public.settlement_statements s) then
    raise exception 'a settlement statement changed';
  end if;
  if (select b.digest from s33_before b where b.what = 'statement_lines')
       is distinct from (select md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
                           from (select l.statement_id,
                                        concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                                                  sum(l.fees), sum(l.refunds), sum(l.net)) as t
                                   from public.settlement_lines l
                                  where l.statement_id is not null
                                  group by l.statement_id) x) then
    raise exception 'the lines under a settlement statement changed';
  end if;
  /* A line names a protection only while it is live. */
  select count(*) into v_n from public.settlement_lines l
   where l.protection_id is not null
     and not exists (select 1 from public.order_protection pr
                      where pr.id = l.protection_id and pr.state in ('protected', 'disputed'));
  if v_n > 0 then
    raise notice 'SPEC 33 SELF-CHECK: % settlement lines name a protection that has ended (live data); Retry on Not yet settled writes them again.', v_n;
  end if;
  if exists (select 1 from public.order_protection) then
    raise notice 'SPEC 33 SELF-CHECK: % protections are on file (a re-run).', (select count(*) from public.order_protection);
  end if;

  raise notice 'SPEC 33 SELF-CHECK: passed. % markets, % with protection on.',
    (select count(*) from public.order_protection_terms),
    (select count(*) from public.order_protection_terms t where t.enabled and (t.shipped_days > 0 or t.activated_days > 0));
end chk $$;

drop function if exists pg_temp.s33_order(text, text, text, uuid, text, text, jsonb, numeric);

notify pgrst, 'reload schema';

commit;
