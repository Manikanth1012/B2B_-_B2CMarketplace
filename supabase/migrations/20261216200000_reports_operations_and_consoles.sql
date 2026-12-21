/*
 * Spec 28 (task 2): the operator's Operations reports, and the seller's and the
 * business buyer's report sets.
 *
 * docs/superpowers/specs/2026-12-15-reports-design.md, sections 2 (7–10), 3, 4.
 * Applies after 20261215200000 (task 1), whose report_range, report_filter,
 * report_views and report_totals it uses.
 *
 *   1. Operations (operator):
 *        report_orders_by_status        orders by month, market, status and stage,
 *                                       with time to fulfil
 *        report_ticket_sla              tickets by month and priority: met, breached,
 *                                       at risk, median first response (spec 24)
 *        report_onboarding_funnel       applications and onboarding gates by stage and
 *                                       market, with days in each
 *        report_risk                    held and flagged orders, and account bands, by
 *                                       month (specs 13 and 22)
 *   2. Seller (RLS scopes every row to the seller):
 *        report_sales_by_category       my sales and commission by category and month
 *        report_fulfilment_times        my parts' times to despatch and deliver
 *      and, reused from task 1, report_settlements and report_refunds_disputes.
 *   3. Business buyer (RLS scopes every row to the account):
 *        report_spend_against_budget    spend by cost centre, category and seller,
 *                                       against the cost centre's budget, in the
 *                                       account's own currencies, never mixed
 *        report_requisition_approvals   requisitions by month, cost centre, approval
 *                                       and state, with days to a decision
 *      and, reused from task 1, report_receivables_ageing.
 *   4. report_totals: its latest definition (20261215200000, fix round 2) with
 *      only the list of reports it may total extended.
 *   5. Help articles for the Reports screens of the seller (`pt-reports`) and the
 *      business buyer (`en-reports`).
 *
 * Every function is SECURITY INVOKER with `search_path = public`, so row-level
 * security decides the rows: the operator reads everything, a seller their own,
 * a business account its own. No personal-data column is read (spec 25: they are
 * closed on the base tables): ids, business and company names, statuses, times
 * and amounts only. No row limit in SQL; the page pages and report_totals totals.
 *
 * Reports only read. Idempotent, one transaction, self-check last (rolled back
 * with ZZ999).
 */

begin;

/* ============================================ 1. the Operations reports === */

/* ---- 7. Orders by status and stage ------------------------------------------
   By the month placed, market, status and stage, in the order's currency. An
   order is fulfilled when every part of it is delivered or active; its time to
   fulfil is the days from placing to the last delivery. A seller filter keeps
   the orders the seller supplies a part of. */
drop function if exists public.report_orders_by_status(jsonb);
create function public.report_orders_by_status(filters jsonb default '{}'::jsonb)
returns table (month date, market text, status text, stage text, stage_order integer, currency text,
               orders bigint, value numeric, fulfilled bigint, median_days_to_fulfil numeric,
               most_days_to_fulfil integer)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<ob>>
declare
  v_from     date;
  v_to       date;
  v_market   text := public.report_filter(filters, 'market');
  v_currency text := public.report_filter(filters, 'currency');
  v_seller   text := public.report_filter(filters, 'seller');
  v_status   text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.month, x.market, x.status, x.stage, x.stage_order, x.cur,
           count(*)::bigint, sum(x.total),
           count(*) filter (where x.done)::bigint,
           round(percentile_cont(0.5) within group (order by x.days)::numeric, 1),
           max(x.days)::integer
      from (
        select date_trunc('month', o.created_at)::date as month,
               o.market,
               o.status,
               coalesce(o.stages[o.stage + 1], 'Stage ' || o.stage) as stage,
               o.stage as stage_order,
               o.currency as cur,
               o.total,
               coalesce(f.done, false) as done,
               (case when f.done and f.last_delivered is not null then f.last_delivered - o.created_at::date end) as days
          from public.orders o
          left join lateral (
            select bool_and(op.state in ('delivered', 'active')) as done, max(op.delivered_on) as last_delivered
              from public.order_part op where op.order_id = o.id) f on true
         where o.created_at::date between v_from and v_to
           and (v_market is null or o.market = v_market)
           and (v_status is null or o.status = v_status)
           and (v_seller is null or exists (select 1 from public.order_part sp
                                             where sp.order_id = o.id and sp.partner_id = v_seller))
      ) x
     where (v_currency is null or x.cur = v_currency)
     group by x.month, x.market, x.status, x.stage, x.stage_order, x.cur
     order by x.month, x.market, x.stage_order, x.status, x.cur;
end ob $$;

revoke all on function public.report_orders_by_status(jsonb) from public, anon;
grant execute on function public.report_orders_by_status(jsonb) to authenticated;

/* ---- 8. Ticket SLA ----------------------------------------------------------
   Tickets by the month opened and priority. The SLA state is the central
   ticketing system's (spec 24, `ticket_sla`); a ticket it never reported on
   counts as breached if it was marked so, met if it closed in time, and
   otherwise open. First response in minutes, the median of those answered. */
drop function if exists public.report_ticket_sla(jsonb);
create function public.report_ticket_sla(filters jsonb default '{}'::jsonb)
returns table (month date, priority text, tickets bigint, met bigint, breached bigint, at_risk bigint,
               still_open bigint, median_first_response_mins numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<ts>>
declare
  v_from   date;
  v_to     date;
  v_status text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.month, x.priority, count(*)::bigint,
           count(*) filter (where x.sla = 'met')::bigint,
           count(*) filter (where x.sla = 'breached')::bigint,
           count(*) filter (where x.sla = 'at_risk')::bigint,
           count(*) filter (where x.sla = 'open')::bigint,
           round(percentile_cont(0.5) within group (order by x.first_mins)::numeric, 0)
      from (
        select date_trunc('month', t.opened_at)::date as month,
               t.priority,
               coalesce(t.first_response_mins, t.response_mins) as first_mins,
               (case
                  when s.state = 'met' then 'met'
                  when s.state = 'breached' then 'breached'
                  when s.state = 'at_risk' then 'at_risk'
                  when s.state is not null then 'open'
                  when t.breached then 'breached'
                  when t.status in ('resolved', 'closed') then 'met'
                  else 'open' end) as sla
          from public.support_tickets t
          left join public.ticket_sla s on s.ticket_id = t.id
         where t.opened_at::date between v_from and v_to
           and (v_status is null or t.priority = v_status)
      ) x
     group by x.month, x.priority
     order by x.month, x.priority;
end ts $$;

revoke all on function public.report_ticket_sla(jsonb) from public, anon;
grant execute on function public.report_ticket_sla(jsonb) to authenticated;

/* ---- 9. Onboarding funnel ---------------------------------------------------
   Applications (stage 0) and each seller onboarding gate, by stage, market and
   status. Days in an application: from starting it to submitting it (to today
   while unsubmitted). Days in a gate: from submitting it to its review (to
   today while unreviewed); a gate never submitted has no days. An application
   is dated by when it was started, a gate by its submission or review; a gate
   with neither is counted in every range. Company names, contacts and emails
   are not read. */
drop function if exists public.report_onboarding_funnel(jsonb);
create function public.report_onboarding_funnel(filters jsonb default '{}'::jsonb)
returns table (stage_order integer, stage text, kind text, market text, status text,
               cases bigint, median_days numeric, most_days integer)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<ofn>>
declare
  v_from   date;
  v_to     date;
  v_market text := public.report_filter(filters, 'market');
  v_status text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.stage_order, x.stage, x.kind, x.market, x.status, count(*)::bigint,
           round(percentile_cont(0.5) within group (order by x.days)::numeric, 1),
           max(x.days)::integer
      from (
        select 0 as stage_order, 'Application'::text as stage, a.kind_of as kind, a.country as market,
               a.state as status,
               (coalesce(a.submitted_on, now())::date - a.started::date) as days,
               a.started::date as on_day
          from public.applications a
        union all
        select g.gate_order, g.gate_name, 'seller'::text, p.market, g.status,
               (case when g.submitted_at is not null then coalesce(g.reviewed_at, now())::date - g.submitted_at::date end),
               coalesce(g.submitted_at, g.reviewed_at)::date
          from public.onboarding_gates g
          left join public.partners p on p.id = g.partner_id
      ) x
     where (x.on_day is null or x.on_day between v_from and v_to)
       and (v_market is null or x.market = v_market)
       and (v_status is null or x.status = v_status)
     group by x.stage_order, x.stage, x.kind, x.market, x.status
     order by x.stage_order, x.stage, x.kind, x.market, x.status;
end ofn $$;

revoke all on function public.report_onboarding_funnel(jsonb) from public, anon;
grant execute on function public.report_onboarding_funnel(jsonb) to authenticated;

/* ---- 10. Risk ----------------------------------------------------------------
   Held and flagged orders (bands hold and review) by the month scored, with what
   was decided and their value in the order's currency; and every account's band
   by the month it was last scored. An account keeps only its latest score, so
   earlier bands are not in this report. Accounts carry no money. */
drop function if exists public.report_risk(jsonb);
create function public.report_risk(filters jsonb default '{}'::jsonb)
returns table (month date, subject text, band text, outcome text, currency text, cases bigint, value numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<rk>>
declare
  v_from   date;
  v_to     date;
  v_market text := public.report_filter(filters, 'market');
  v_status text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.month, x.subject, x.band, x.outcome, x.cur, count(*)::bigint, sum(x.amount)
      from (
        select date_trunc('month', r.scored_at)::date as month, 'order'::text as subject, r.band,
               coalesce(r.decision, (case when r.band = 'hold' then 'held' else 'flagged' end)) as outcome,
               o.currency as cur, o.total as amount, o.market, r.scored_at::date as on_day
          from public.order_risk r
          join public.orders o on o.id = r.order_id
         where r.band in ('review', 'hold')
        union all
        select date_trunc('month', a.scored_at)::date, a.kind, a.band, null::text, null::text, null::numeric,
               null::text, a.scored_at::date
          from public.account_risk a
      ) x
     where x.on_day between v_from and v_to
       and (v_market is null or x.market = v_market)
       and (v_status is null or x.band = v_status)
     group by x.month, x.subject, x.band, x.outcome, x.cur
     order by x.month, x.subject, x.band, x.outcome, x.cur;
end rk $$;

revoke all on function public.report_risk(jsonb) from public, anon;
grant execute on function public.report_risk(jsonb) to authenticated;

/* ============================================== 2. the seller's reports === */

/* ---- My sales and commission by category and month ---------------------------
   Settlement lines (sales that reached a statement), by month, category and
   currency. RLS gives a seller their own lines only. */
drop function if exists public.report_sales_by_category(jsonb);
create function public.report_sales_by_category(filters jsonb default '{}'::jsonb)
returns table (month date, category_id text, category text, currency text, lines bigint,
               gross numeric, tax numeric, net_sales numeric, commission numeric, effective_rate numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<sc>>
declare
  v_from     date;
  v_to       date;
  v_currency text := public.report_filter(filters, 'currency');
  v_category text := public.report_filter(filters, 'category');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select date_trunc('month', l.occurred_on)::date, l.category_id, max(c.name), s.currency,
           count(*)::bigint, sum(l.gross), sum(l.tax), sum(l.gross - l.tax), sum(l.commission),
           round(100 * sum(l.commission) / nullif(sum(l.gross), 0), 2)
      from public.settlement_lines l
      join public.settlement_statements s on s.id = l.statement_id
      left join public.categories c on c.id = l.category_id
     where l.occurred_on between v_from and v_to
       and (v_currency is null or s.currency = v_currency)
       and (v_category is null or l.category_id = v_category)
     group by 1, l.category_id, s.currency
     order by 1, l.category_id, s.currency;
end sc $$;

revoke all on function public.report_sales_by_category(jsonb) from public, anon;
grant execute on function public.report_sales_by_category(jsonb) to authenticated;

/* ---- My orders' fulfilment times ---------------------------------------------
   Order parts by the month the order was placed, kind and state: how many, how
   many delivered, and the days to despatch and to deliver. A seller may read
   every part of an order they supply (to see the order whole), so a seller is
   held to their own parts here as well as by RLS. */
drop function if exists public.report_fulfilment_times(jsonb);
create function public.report_fulfilment_times(filters jsonb default '{}'::jsonb)
returns table (month date, kind text, state text, parts bigint, delivered bigint,
               median_days_to_despatch numeric, median_days_to_deliver numeric, most_days_to_deliver integer)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<ft>>
declare
  v_from    date;
  v_to      date;
  v_seller  text := public.report_filter(filters, 'seller');
  v_status  text := public.report_filter(filters, 'status');
  v_partner text := (case when public.current_persona() = 'partner' then public.current_partner_id() end);
  v_is_pt   boolean := public.current_persona() is not distinct from 'partner';
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select date_trunc('month', o.created_at)::date, op.kind, op.state, count(*)::bigint,
           count(*) filter (where op.delivered_on is not null)::bigint,
           round(percentile_cont(0.5) within group (order by (op.despatched_on - o.created_at::date))::numeric, 1),
           round(percentile_cont(0.5) within group (order by (op.delivered_on - o.created_at::date))::numeric, 1),
           max(op.delivered_on - o.created_at::date)::integer
      from public.order_part op
      join public.orders o on o.id = op.order_id
     where o.created_at::date between v_from and v_to
       and (not v_is_pt or op.partner_id = v_partner)
       and (v_seller is null or op.partner_id = v_seller)
       and (v_status is null or op.state = v_status)
     group by 1, op.kind, op.state
     order by 1, op.kind, op.state;
end ft $$;

revoke all on function public.report_fulfilment_times(jsonb) from public, anon;
grant execute on function public.report_fulfilment_times(jsonb) to authenticated;

/* ===================================== 3. the business buyer's reports === */

/* ---- Spend by category and cost centre against budget -------------------------
   Order lines of the account's orders placed in the range (not failed,
   cancelled, refunded, unpaid or held by a risk review), by cost centre,
   category, seller and the order's currency. The budget is a cost centre's cap
   for one quarter (`cap_quarter`, in the account's currency), so it is set
   against that cost centre's spend inside that quarter alone, whatever range is
   chosen. `quarter`, `budget`, `quarter_spend` and `share_of_budget` are the
   cost centre's, repeated on each of its rows in the account's currency and
   never added up; a row in another currency, or with no cost centre, carries
   none. A quarter is dated from `2026-Q3`, or from `Q1 FY27` with the account's
   `fy_starts` month (FY27 being the year the fiscal year ends, unless it
   starts in January); a quarter that cannot be dated still shows its label and
   budget, with no quarter spend or share. `spend` and `lines` follow the range
   and the filters. The account's own orders only: an explicit predicate beside
   RLS. */
drop function if exists public.report_quarter_start(text, date);
create function public.report_quarter_start(p_quarter text, p_fy_starts date)
returns date language sql immutable security invoker set search_path = public as $$
  select (case
    when p_quarter ~ '^[0-9]{4}-Q[1-4]$'
      then make_date(substr(p_quarter, 1, 4)::integer, (substr(p_quarter, 7, 1)::integer - 1) * 3 + 1, 1)
    when p_quarter ~ '^Q[1-4] FY[0-9]{2}$' and p_fy_starts is not null
      then (make_date(2000 + substr(p_quarter, 6, 2)::integer - (case when extract(month from p_fy_starts) > 1 then 1 else 0 end),
                      extract(month from p_fy_starts)::integer, 1)
            + (substr(p_quarter, 2, 1)::integer - 1) * 3 * interval '1 month')::date
  end)
$$;

revoke all on function public.report_quarter_start(text, date) from public, anon;
grant execute on function public.report_quarter_start(text, date) to authenticated;

create index if not exists orders_cost_centre_idx on public.orders (cost_centre) where cost_centre is not null;

drop function if exists public.report_spend_against_budget(jsonb);
create function public.report_spend_against_budget(filters jsonb default '{}'::jsonb)
returns table (cost_centre_id text, cost_centre text, category text, seller text, currency text,
               lines bigint, spend numeric, budget_currency text, quarter text, budget numeric,
               quarter_spend numeric, share_of_budget numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<sb>>
declare
  v_from     date;
  v_to       date;
  v_currency text := public.report_filter(filters, 'currency');
  v_category text := public.report_filter(filters, 'category');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    with ccq as (
      select cc.id, cc.account_id, public.report_quarter_start(cc.quarter, a.fy_starts) as q_start
        from public.enterprise_cost_centres cc
        join public.enterprise_accounts a on a.id = cc.account_id
    ), qs as (
      select ccq.id, sum(i2.price * i2.quantity) as q_spend
        from ccq
        join public.orders o2 on o2.cost_centre = ccq.id
        join public.order_items i2 on i2.order_id = o2.id
        join public.enterprise_accounts a2 on a2.id = ccq.account_id
       where ccq.q_start is not null
         and (public.current_persona() = 'operator' or o2.account_id = public.current_account_id())
         and o2.created_at::date >= ccq.q_start
         and o2.created_at::date < (ccq.q_start + interval '3 months')::date
         and not coalesce(o2.failed, false)
         and o2.status not in ('cancelled', 'refunded', 'awaiting_payment', 'failed', 'held')
         and coalesce(o2.currency, a2.currency) = a2.currency
       group by ccq.id
    )
    select x.cc_id, coalesce(max(x.cc_name), 'No cost centre'), x.category, x.seller, x.cur,
           count(*)::bigint, sum(x.amount), max(x.acct_cur),
           (case when x.cur = max(x.acct_cur) then max(x.q_label) end),
           (case when x.cur = max(x.acct_cur) then max(x.cap) end),
           (case when x.cur = max(x.acct_cur) and bool_or(x.dated) then coalesce(max(x.q_spend), 0) end),
           (case when x.cur = max(x.acct_cur) and bool_or(x.dated) and max(x.cap) > 0
                 then round(100 * coalesce(max(x.q_spend), 0) / max(x.cap), 1) end)
      from (
        select o.cost_centre as cc_id, cc.name as cc_name, cc.cap_quarter as cap, cc.quarter as q_label,
               (ccq.q_start is not null) as dated, qs.q_spend,
               coalesce(c.name, pr.category_id, 'Uncategorised') as category,
               coalesce(pa.name, pr.seller, '—') as seller,
               coalesce(o.currency, a.currency) as cur, a.currency as acct_cur,
               i.price * i.quantity as amount
          from public.order_items i
          join public.orders o on o.id = i.order_id
          left join public.enterprise_accounts a on a.id = o.account_id
          left join public.enterprise_cost_centres cc on cc.id = o.cost_centre
          left join ccq on ccq.id = o.cost_centre
          left join qs on qs.id = o.cost_centre
          left join public.products pr on pr.id = i.product_id
          left join public.categories c on c.id = pr.category_id
          left join public.partners pa on pa.id = pr.partner_id
         where o.account_id is not null
           and (public.current_persona() = 'operator' or o.account_id = public.current_account_id())
           and o.created_at::date between v_from and v_to
           and not coalesce(o.failed, false)
           and o.status not in ('cancelled', 'refunded', 'awaiting_payment', 'failed', 'held')
           and (v_category is null or pr.category_id = v_category)
      ) x
     where (v_currency is null or x.cur = v_currency)
     group by x.cc_id, x.category, x.seller, x.cur
     order by x.cc_id nulls last, sum(x.amount) desc, x.category, x.seller, x.cur;
end sb $$;

revoke all on function public.report_spend_against_budget(jsonb) from public, anon;
grant execute on function public.report_spend_against_budget(jsonb) to authenticated;

/* ---- Requisition approval times ----------------------------------------------
   Requisitions by the month raised, cost centre, the approval they needed and
   their state: how many, their value in the requisition's currency, and the days
   from raising to a decision. Who raised or decided is not read. RLS gives an
   account its own requisitions only. */
drop function if exists public.report_requisition_approvals(jsonb);
create function public.report_requisition_approvals(filters jsonb default '{}'::jsonb)
returns table (month date, cost_centre text, approval text, state text, currency text,
               requisitions bigint, value numeric, decided bigint, median_days_to_decide numeric,
               most_days_to_decide integer)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<ra>>
declare
  v_from     date;
  v_to       date;
  v_currency text := public.report_filter(filters, 'currency');
  v_status   text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.month, x.cc, x.need, x.state, x.cur, count(*)::bigint, sum(x.amount),
           count(*) filter (where x.days is not null)::bigint,
           round(percentile_cont(0.5) within group (order by x.days)::numeric, 1),
           max(x.days)::integer
      from (
        select date_trunc('month', r.raised_on)::date as month,
               coalesce(cc.name, 'No cost centre') as cc,
               r.need, r.state,
               coalesce(r.currency, a.currency) as cur,
               r.amount,
               (r.decided_on - r.raised_on) as days
          from public.enterprise_requisitions r
          left join public.enterprise_cost_centres cc on cc.id = r.cost_centre
          left join public.enterprise_accounts a on a.id = r.account_id
         where r.raised_on between v_from and v_to
           and (v_status is null or r.state = v_status)
      ) x
     where (v_currency is null or x.cur = v_currency)
     group by x.month, x.cc, x.need, x.state, x.cur
     order by x.month, x.cc, x.need, x.state, x.cur;
end ra $$;

revoke all on function public.report_requisition_approvals(jsonb) from public, anon;
grant execute on function public.report_requisition_approvals(jsonb) to authenticated;

/* ========================================================= 4. totals === */

/* The latest definition (20261215200000, fix round 2), with only the list of
   reports extended to the ones above. */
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
                                                    'spend_against_budget', 'requisition_approvals'])) then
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

/* ================================================ 5. the help articles === */

do $$
<<kb>>
declare
  v_id text;
  n    int;
begin
  if to_regclass('public.kb_articles') is null then
    raise notice 'REPORTS: no kb_articles table, so the Reports help articles were not added.';
    return;
  end if;
  if not exists (select 1 from public.kb_articles where view = 'pt-reports') then
    select coalesce(max(substring(id from '^KB-P(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-P\d+$';
    v_id := 'KB-P' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'partner', 'howto', 'Your reports', 3, to_char(current_date, 'DD Mon YYYY'), 'pt-reports',
      array['PR-OWNER'], array['reports', 'sales', 'settlement', 'csv'],
      'Your sales and commission, settlements and payouts, refunds and disputes, and fulfilment times.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'What this screen shows',
          'text', 'Four reports, each about your business only: sales and commission by category and month, your settlement statements and payouts, your refunds and disputes, and how long your parts of orders take to despatch and deliver. Nobody else''s figures are ever in them.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Filters, totals and CSV',
          'text', 'A report covers at most 24 months. Totals are per currency and never added across currencies. Download CSV exports the rows in the table, at most 5,000; Save view keeps your filters, for you only.')
      ),
      'published', n, array['partner'], '', array[]::text[]);
  end if;
  if not exists (select 1 from public.kb_articles where view = 'en-reports') then
    select coalesce(max(substring(id from '^KB-B(\d+)$')::int), 0) + 1 into n
      from public.kb_articles where id ~ '^KB-B\d+$';
    v_id := 'KB-B' || lpad(n::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_id, 'enterprise', 'howto', 'Your reports', 3, to_char(current_date, 'DD Mon YYYY'), 'en-reports',
      array['BY-ADMIN', 'BY-FIN'], array['reports', 'spend', 'budget', 'invoices', 'csv'],
      'Spend against budget, invoices and ageing, and how long requisitions take to approve.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'What this screen shows',
          'text', 'Three reports about your account only: spend by cost centre, category and seller against each cost centre''s quarterly budget; the invoices you still owe, by days past due; and how long requisitions take to be decided.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Currencies',
          'text', 'Every figure is in the currency it was spent or billed in. Budget is set beside spend in your account''s currency only; spend in another currency is shown apart and never added to it.')
      ),
      'published', n, array['enterprise'], '', array[]::text[]);
  end if;
end kb $$;

/* ====================================================== 6. self-check === */

do $$
<<chk>>
declare
  v_n      integer;
  v_m      numeric;
  v_op     uuid;
  v_pt     uuid;
  v_ptid   text;
  v_en     uuid;
  v_acct   text;
  v_filter jsonb := jsonb_build_object('from', to_char((current_date - interval '24 months')::date + 1, 'YYYY-MM-DD'),
                                       'to', to_char(current_date, 'YYYY-MM-DD'));
  v_from   date := (current_date - interval '24 months')::date + 1;
  v_fn     text;
  s1       text;
  v_got    jsonb;
  v_want   jsonb;
  v_ccs    text[];
  v_lines  numeric;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  foreach v_fn in array array['report_orders_by_status', 'report_ticket_sla', 'report_onboarding_funnel', 'report_risk',
                              'report_sales_by_category', 'report_fulfilment_times',
                              'report_spend_against_budget', 'report_requisition_approvals'] loop
    if to_regprocedure('public.' || v_fn || '(jsonb)') is null then
      raise exception 'the report function % is missing', v_fn;
    end if;
    if exists (select 1 from pg_proc p where p.oid = to_regprocedure('public.' || v_fn || '(jsonb)') and p.prosecdef) then
      raise exception '% runs as its owner; a report must run as the caller so RLS applies', v_fn;
    end if;
    if has_function_privilege('anon', 'public.' || v_fn || '(jsonb)', 'execute') then
      raise exception 'an anonymous caller can run %', v_fn;
    end if;
    if not has_function_privilege('authenticated', 'public.' || v_fn || '(jsonb)', 'execute') then
      raise exception 'a signed-in caller cannot run %', v_fn;
    end if;
    /* Spec 25: never a personal-data column. This text match covers only
       alias-qualified names and a partial list, so it is a tripwire, not the
       proof. The proof is the operator run below: it plans every function under
       `authenticated`, and spec 25's column grants make a read of any column
       tagged in `pii_columns` fail there with 42501, which aborts this check. */
    if pg_get_functiondef(to_regprocedure('public.' || v_fn || '(jsonb)')) ~*
       '\.(buyer_name|buyer_email|shipping_address|opened_by|contact_name|email|phone|contact|owner|raised_by|decided_by)\M' then
      raise exception '% reads a personal-data column', v_fn;
    end if;
  end loop;
  if exists (select 1 from pg_proc p where p.oid = 'public.report_totals(text,jsonb,jsonb)'::regprocedure and p.prosecdef)
     or has_function_privilege('anon', 'public.report_totals(text,jsonb,jsonb)', 'execute') then
    raise exception 'report_totals runs as its owner or an anonymous caller can run it';
  end if;
  select string_agg(x.proname || ' x' || x.n, ', ') into s1 from (
    select p.proname, count(*) as n
      from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
     where ns.nspname = 'public'
       and p.proname in ('report_orders_by_status', 'report_ticket_sla', 'report_onboarding_funnel', 'report_risk',
                         'report_sales_by_category', 'report_fulfilment_times',
                         'report_spend_against_budget', 'report_requisition_approvals', 'report_totals')
     group by p.proname having count(*) > 1) x;
  if s1 is not null then raise exception 'these report functions have more than one signature: %', s1; end if;

  /* report_totals still refuses what is not a report, and knows every one. */
  begin
    perform public.report_totals('renewal', '{}'::jsonb, '[]'::jsonb);
    raise exception 'report_totals totalled a function that is not a report';
  exception when sqlstate '22023' then
    null;
  end;
  foreach v_fn in array array['revenue_by_market', 'commission_by_seller', 'settlements', 'receivables_ageing',
                              'refunds_disputes', 'einvoice_clearance', 'orders_by_status', 'ticket_sla',
                              'onboarding_funnel', 'risk', 'sales_by_category', 'fulfilment_times',
                              'spend_against_budget', 'requisition_approvals'] loop
    perform public.report_totals(v_fn, '{}'::jsonb, '[]'::jsonb);
  end loop;

  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
  select pr.id, pr.partner_id into v_pt, v_ptid from public.profiles pr
   where pr.persona = 'partner' and pr.partner_id is not null order by pr.id limit 1;
  select pr.id, pr.account_id into v_en, v_acct from public.profiles pr
   where pr.persona = 'enterprise' and pr.account_id is not null order by pr.id limit 1;

  /* ---- rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);

    /* 1: the operator runs every new report, every money row names a currency,
          and report_totals agrees with the orders report's rows. */
    if v_op is null then
      raise notice 'REPORTS SELF-CHECK: no operator profile, so the operator runs did not happen.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        select count(*) into v_n from public.report_orders_by_status(v_filter) r where r.currency is null;
        if v_n > 0 then raise notice 'REPORTS SELF-CHECK: % order rows have no currency (an order that carries no currency is shown with none, not with a guess).', v_n; end if;
        select count(*) into v_n from public.report_ticket_sla(v_filter);
        select count(*) into v_n from public.report_onboarding_funnel(v_filter);
        select count(*) into v_n from public.report_risk(v_filter) r where r.subject = 'order' and r.currency is null;
        if v_n > 0 then raise notice 'REPORTS SELF-CHECK: % risk order rows have no currency.', v_n; end if;
        select count(*) into v_n from public.report_sales_by_category(v_filter) r where r.currency is null;
        if v_n > 0 then raise exception 'sales rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_fulfilment_times(v_filter);
        select count(*) into v_n from public.report_spend_against_budget(v_filter) r where r.currency is null;
        if v_n > 0 then raise notice 'REPORTS SELF-CHECK: % spend rows have no currency.', v_n; end if;
        select count(*) into v_n from public.report_requisition_approvals(v_filter) r where r.currency is null;
        if v_n > 0 then raise notice 'REPORTS SELF-CHECK: % requisition rows have no currency.', v_n; end if;
        select coalesce(jsonb_object_agg(a.c, a.n), '{}'::jsonb) into v_got
          from (select coalesce(r.currency, '-') as c, sum(r.value) as n
                  from public.report_orders_by_status(v_filter) r group by 1) a;
        select coalesce(jsonb_object_agg(coalesce(a.currency, '-'), a.total), '{}'::jsonb) into v_want
          from public.report_totals('orders_by_status', v_filter,
                 '[{"id":"value","key":"value","currency_key":"currency"}]'::jsonb) a;
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      if v_got <> v_want then
        raise exception 'report_totals gave % for the orders report; its rows hold %', v_want, v_got;
      end if;
    end if;

    /* 2: a seller sees only their own: their sales are exactly their own lines,
          and their fulfilment report counts no more than their own parts. */
    if v_pt is null then
      raise notice 'REPORTS SELF-CHECK: no seller profile, so the seller scoping check did not run.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_pt, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        select coalesce(jsonb_object_agg(a.currency, a.g), '{}'::jsonb) into v_got
          from (select r.currency, sum(r.gross) as g
                  from public.report_sales_by_category(v_filter) r group by r.currency) a;
        select coalesce(sum(r.parts), 0) into v_m from public.report_fulfilment_times(v_filter) r;
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      select coalesce(jsonb_object_agg(b.currency, b.g), '{}'::jsonb) into v_want
        from (select s.currency, sum(l.gross) as g
                from public.settlement_lines l join public.settlement_statements s on s.id = l.statement_id
               where l.occurred_on between v_from and current_date and l.partner_id = v_ptid and s.partner_id = v_ptid
               group by s.currency) b;
      if v_got <> v_want then
        raise exception 'a seller''s sales report (%) is not exactly their own lines (%)', v_got, v_want;
      end if;
      /* Their own parts, on the orders the seller policy lets them see
         (partner_read_own_orders: not held, not fraud-cancelled). */
      select count(*) into v_n
        from public.order_part op join public.orders o on o.id = op.order_id
       where op.partner_id = v_ptid and o.created_at::date between v_from and current_date
         and o.status <> 'held' and not public.order_fraud_cancelled(o.id)
         and exists (select 1 from public.order_items i join public.products p on p.id = i.product_id
                      where i.order_id = o.id and p.partner_id = v_ptid);
      if v_m > v_n then
        raise exception 'a seller''s fulfilment report counts % parts; at most % are theirs', v_m, v_n;
      elsif v_m < v_n then
        raise notice 'REPORTS SELF-CHECK: a seller''s fulfilment report counts % of the % parts the seller policy shows them.', v_m, v_n;
      end if;
    end if;

    /* 3: a business account sees only its own: every cost centre in its spend
          report is its own, its spend lines (cost centre or none) and its
          requisitions are exactly its own. */
    if v_en is null then
      raise notice 'REPORTS SELF-CHECK: no business profile, so the business scoping check did not run.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_en, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        select coalesce(array_agg(distinct r.cost_centre_id) filter (where r.cost_centre_id is not null), array[]::text[])
          into v_ccs from public.report_spend_against_budget(v_filter) r;
        select coalesce(sum(r.requisitions), 0) into v_m from public.report_requisition_approvals(v_filter) r;
        select coalesce(sum(r.lines), 0) into v_lines from public.report_spend_against_budget(v_filter) r;
        select count(*) into v_n from public.report_spend_against_budget(v_filter) r
         where r.share_of_budget is not null and (r.quarter is null or r.budget is null);
        if v_n > 0 then raise exception '% spend rows show a share of budget with no budget quarter', v_n; end if;
        select count(*) into v_n from public.report_spend_against_budget(v_filter) r
         where r.budget is not null and r.currency is distinct from r.budget_currency;
        if v_n > 0 then raise exception 'a budget was set beside spend in another currency in % rows', v_n; end if;
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);
      select count(*) into v_n from public.enterprise_cost_centres cc
       where cc.id = any (v_ccs) and cc.account_id is distinct from v_acct;
      if v_n > 0 then
        raise exception 'a business account''s spend report shows % cost centres of other accounts', v_n;
      end if;
      /* Exactly the account's own order lines in range, with the report's own
         exclusions, including those with no cost centre. */
      select string_agg(distinct cc.id || ' (' || cc.quarter || ')', ', ') into s1
        from public.enterprise_cost_centres cc join public.enterprise_accounts a on a.id = cc.account_id
       where public.report_quarter_start(cc.quarter, a.fy_starts) is null;
      if s1 is not null then
        raise notice 'REPORTS SELF-CHECK: these cost centre quarters cannot be dated, so they show a budget but no quarter spend: %', s1;
      end if;
      select count(*) into v_n
        from public.order_items i join public.orders o on o.id = i.order_id
       where o.account_id = v_acct and o.created_at::date between v_from and current_date
         and not coalesce(o.failed, false)
         and o.status not in ('cancelled', 'refunded', 'awaiting_payment', 'failed', 'held');
      if v_lines <> v_n then
        raise exception 'a business account''s spend report counts % lines; it has exactly % of its own', v_lines, v_n;
      end if;
      select count(*) into v_n from public.enterprise_requisitions r
       where r.account_id = v_acct and r.raised_on between v_from and current_date;
      if v_m <> v_n then
        raise exception 'a business account''s requisition report counts %; it has %', v_m, v_n;
      end if;
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the reports check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);
end chk $$;

notify pgrst, 'reload schema';

commit;
