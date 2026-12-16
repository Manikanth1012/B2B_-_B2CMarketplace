/*
 * Spec 28 (task 1): Reports, the framework and the operator's Finance set.
 *
 * docs/superpowers/specs/2026-12-15-reports-design.md
 *
 *   1. `report_range(filters)`: the date range every report shares, with the
 *      24-month limit. `to` defaults to today, `from` to a year before it.
 *
 *   2. Six aggregation functions, one per Finance report, each
 *      `report_<id>(filters jsonb)`:
 *        report_revenue_by_market      settlement lines by month, market and currency,
 *                                      gross incl. tax, tax and net of tax apart
 *        report_commission_by_seller   settlement lines by seller, category, currency
 *                                      and the plan in force on each line's date (spec 23)
 *        report_settlements            statements by period, status and currency, with
 *                                      withholding and the payout in its own currency
 *        report_receivables_ageing     business invoices owed on a date, by days past due
 *                                      (Current, 1–30, 31–60, 61–90, 90+) and currency
 *        report_refunds_disputes       refunds and disputes by reason and outcome:
 *                                      count, requested and refunded
 *        report_einvoice_clearance     documents by market and clearance status (spec 27)
 *      All SECURITY INVOKER with `search_path = public`, so row-level security
 *      (and the spec 25 masking, when it lands) applies to whoever runs them: the
 *      operator reads everything, a seller only their own rows. Every money row
 *      carries its currency and no row adds two currencies together. No row
 *      limit in SQL: the page reads at most 5,000 rows in pages of 1,000
 *      (PostgREST's max_rows) and says when it stopped.
 *      They read ids, sellers' business names and accounts' company names only,
 *      never a person's name, email or address.
 *
 *   3. `report_totals(report, filters, spec)`: the headline totals, per currency,
 *      over every row a report returns, so they are right whatever the page
 *      cap. Invoker as well; only the reports named in it can be totalled.
 *
 *   4. `report_views`: saved filters, per user, RLS limited to the owner.
 *
 *   5. Indexes on the dates the reports range over, and a help article for
 *      the Reports screen (`op-reports`).
 *
 * Reports only read. Idempotent, one transaction, self-check last (rolled back
 * with ZZ999).
 */

begin;

/* ======================================================== 1. the range === */

create or replace function public.report_range(p_filters jsonb, out r_from date, out r_to date)
language plpgsql stable security invoker set search_path = public as $$
<<rr>>
begin
  r_to := coalesce(nullif(btrim(coalesce(p_filters ->> 'to', '')), '')::date, current_date);
  r_from := coalesce(nullif(btrim(coalesce(p_filters ->> 'from', '')), '')::date, (r_to - interval '12 months')::date + 1);
  if r_from > r_to then
    raise exception using errcode = '22023', message = 'The start date is after the end date.';
  end if;
  if r_from < (r_to - interval '24 months')::date then
    raise exception using errcode = '22023', message = 'A report covers at most 24 months.';
  end if;
end rr $$;

revoke all on function public.report_range(jsonb) from public, anon;
grant execute on function public.report_range(jsonb) to authenticated;

/* A filter's text value, or null when it is absent or blank. */
create or replace function public.report_filter(p_filters jsonb, p_key text)
returns text language sql immutable security invoker set search_path = public as $$
  select nullif(btrim(coalesce(p_filters ->> p_key, '')), '')
$$;

revoke all on function public.report_filter(jsonb, text) from public, anon;
grant execute on function public.report_filter(jsonb, text) to authenticated;

/* The dates the reports range over. `orders.order_ref` is already unique. */
create index if not exists settlement_lines_occurred_idx on public.settlement_lines (occurred_on);
create index if not exists refunds_requested_idx on public.refunds (requested);
create index if not exists disputes_raised_idx on public.disputes (raised);
create index if not exists enterprise_invoices_issued_idx on public.enterprise_invoices (issued);

/* ================================== 2. the Finance reports, one each === */

/* ---- 1. Revenue by market and month -----------------------------------------
   Settlement lines are the record of what each sale grossed and what the
   marketplace kept: sales that have reached a statement, an open (accruing)
   one included, and not orders still unsettled. Gross includes the tax
   collected for the authority, so the tax and the net of it are returned
   apart. The market is the order's where the order can be read, and the
   seller's otherwise; the currency is the statement's. */
drop function if exists public.report_revenue_by_market(jsonb);
create function public.report_revenue_by_market(filters jsonb default '{}'::jsonb)
returns table (month date, market text, currency text, lines bigint,
               gross numeric, tax numeric, net_sales numeric,
               commission numeric, fees numeric, refunds numeric, net numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<rv>>
declare
  v_from     date;
  v_to       date;
  v_market   text := public.report_filter(filters, 'market');
  v_currency text := public.report_filter(filters, 'currency');
  v_seller   text := public.report_filter(filters, 'seller');
  v_category text := public.report_filter(filters, 'category');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select date_trunc('month', l.occurred_on)::date,
           coalesce(od.market, p.market),
           s.currency,
           count(*)::bigint,
           sum(l.gross), sum(l.tax), sum(l.gross - l.tax),
           sum(l.commission), sum(l.fees), sum(l.refunds), sum(l.net)
      from public.settlement_lines l
      join public.settlement_statements s on s.id = l.statement_id
      left join public.partners p on p.id = l.partner_id
      left join public.orders od on od.order_ref = l.order_ref
     where l.occurred_on between v_from and v_to
       and (v_currency is null or s.currency = v_currency)
       and (v_seller is null or l.partner_id = v_seller)
       and (v_category is null or l.category_id = v_category)
       and (v_market is null or coalesce(od.market, p.market) = v_market)
     group by 1, 2, 3
     order by 1, 2, 3;
end rv $$;

revoke all on function public.report_revenue_by_market(jsonb) from public, anon;
grant execute on function public.report_revenue_by_market(jsonb) to authenticated;

/* ---- 2. Commission by seller and category -----------------------------------
   What each seller's sales in a category paid, the effective rate, and the plan
   in force on each line's date (spec 23 `category_plan_for`): a seller whose
   plan changed inside the range gets one row per plan, so the effective rate
   sits beside the plan it was earned under. */
drop function if exists public.report_commission_by_seller(jsonb);
create function public.report_commission_by_seller(filters jsonb default '{}'::jsonb)
returns table (seller_id text, seller text, category_id text, category text, currency text,
               lines bigint, gross numeric, tax numeric, commission numeric, effective_rate numeric,
               plan_id text, plan text, plan_rate numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<cs>>
declare
  v_from     date;
  v_to       date;
  v_market   text := public.report_filter(filters, 'market');
  v_currency text := public.report_filter(filters, 'currency');
  v_seller   text := public.report_filter(filters, 'seller');
  v_category text := public.report_filter(filters, 'category');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.partner_id, max(x.pname), x.category_id, max(x.cname), x.cur,
           count(*)::bigint, sum(x.gross), sum(x.tax), sum(x.commission),
           round(100 * sum(x.commission) / nullif(sum(x.gross), 0), 2),
           x.plan_id, max(cp.name), max(cp.base_rate)
      from (
        select l.partner_id, l.category_id, l.gross, l.tax, l.commission,
               p.name as pname, c.name as cname, s.currency as cur,
               public.category_plan_for(l.partner_id, l.category_id, l.occurred_on) as plan_id
          from public.settlement_lines l
          join public.settlement_statements s on s.id = l.statement_id
          left join public.partners p on p.id = l.partner_id
          left join public.categories c on c.id = l.category_id
         where l.occurred_on between v_from and v_to
           and l.partner_id is not null
           and (v_currency is null or s.currency = v_currency)
           and (v_seller is null or l.partner_id = v_seller)
           and (v_category is null or l.category_id = v_category)
           and (v_market is null or p.market = v_market)
      ) x
      left join public.commission_plans cp on cp.id = x.plan_id
     group by x.partner_id, x.category_id, x.cur, x.plan_id
     order by sum(x.commission) desc, x.partner_id, x.category_id, x.cur, x.plan_id;
end cs $$;

revoke all on function public.report_commission_by_seller(jsonb) from public, anon;
grant execute on function public.report_commission_by_seller(jsonb) to authenticated;

/* ---- 3. Settlement statements and payouts -----------------------------------
   By period and status, in the statement's currency, with what was paid out
   (`payout_net`) in the currency the seller is paid in. A statement is dated by
   the end of its period (the start, or the day it was raised, for the older
   ones). A statement with no payout currency is paid in its own. */
drop function if exists public.report_settlements(jsonb);
create function public.report_settlements(filters jsonb default '{}'::jsonb)
returns table (period text, period_end date, status text, currency text, statements bigint,
               gross numeric, commission numeric, fees numeric, refunds numeric,
               withholding numeric, net numeric, payout_currency text, paid_out numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<st>>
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
    select s.period,
           max(coalesce(s.period_end, s.period_start, s.submitted_at::date)),
           s.status,
           s.currency,
           count(*)::bigint,
           sum(s.gross), sum(s.commission), sum(s.fees), sum(s.refunds),
           sum(s.withholding), sum(s.net),
           coalesce(s.payout_currency, s.currency),
           sum(coalesce(s.payout_net, s.net))
      from public.settlement_statements s
      left join public.partners p on p.id = s.partner_id
     where coalesce(s.period_end, s.period_start, s.submitted_at::date) between v_from and v_to
       and (v_currency is null or s.currency = v_currency)
       and (v_seller is null or s.partner_id = v_seller)
       and (v_status is null or s.status = v_status)
       and (v_market is null or p.market = v_market)
     group by s.period, s.status, s.currency, coalesce(s.payout_currency, s.currency)
     order by 2 desc, s.period, s.status, s.currency, 12;
end st $$;

revoke all on function public.report_settlements(jsonb) from public, anon;
grant execute on function public.report_settlements(jsonb) to authenticated;

/* ---- 4. Accounts receivable ageing ------------------------------------------
   Business invoices still owed on a date (`to`, today when absent): issued by
   then and not paid by then, aged by days past due: Current (not yet due),
   1–30, 31–60, 61–90, 90+. An invoice records no date it was credited, so a
   credited invoice is left out by its status today. No date range: an ageing
   is as of one day. */
drop function if exists public.report_receivables_ageing(jsonb);
create function public.report_receivables_ageing(filters jsonb default '{}'::jsonb)
returns table (band text, band_order integer, currency text, invoices bigint,
               outstanding numeric, past_due bigint, most_days_past_due integer)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<ag>>
declare
  v_asof     date := coalesce(public.report_filter(filters, 'to')::date, current_date);
  v_market   text := public.report_filter(filters, 'market');
  v_currency text := public.report_filter(filters, 'currency');
  v_account  text := public.report_filter(filters, 'account');
begin
  return query
    select x.band, x.band_order, x.cur, count(*)::bigint, sum(x.total),
           count(*) filter (where x.late > 0)::bigint, greatest(max(x.late), 0)::integer
      from (
        select i.total,
               coalesce(i.currency, a.currency) as cur,
               (v_asof - i.due) as late,
               case when v_asof - i.due <= 0 then 'Current'
                    when v_asof - i.due <= 30 then '1–30'
                    when v_asof - i.due <= 60 then '31–60'
                    when v_asof - i.due <= 90 then '61–90'
                    else '90+' end as band,
               case when v_asof - i.due <= 0 then 0
                    when v_asof - i.due <= 30 then 1
                    when v_asof - i.due <= 60 then 2
                    when v_asof - i.due <= 90 then 3
                    else 4 end as band_order
          from public.enterprise_invoices i
          left join public.enterprise_accounts a on a.id = i.account_id
         where i.issued <= v_asof
           and i.status <> 'credited'
           and (i.paid_on is null or i.paid_on > v_asof)
           and (v_market is null or i.market = v_market)
           and (v_account is null or i.account_id = v_account)
      ) x
     where (v_currency is null or x.cur = v_currency)
     group by x.band, x.band_order, x.cur
     order by x.band_order, x.cur;
end ag $$;

revoke all on function public.report_receivables_ageing(jsonb) from public, anon;
grant execute on function public.report_receivables_ageing(jsonb) to authenticated;

/* ---- 5. Refunds and disputes ------------------------------------------------
   Count, what was asked for and what went back, by reason and outcome. A
   refund's outcome is its state and what went back is `refunded`; a dispute's
   outcome is how it ended (its status while live), and what went back is its
   amount when it ended refunded or partly refunded. A dispute with no currency
   is reported under XXX (no currency) rather than guessed. The market is the
   order's, where there is an order and it can be read. */
drop function if exists public.report_refunds_disputes(jsonb);
create function public.report_refunds_disputes(filters jsonb default '{}'::jsonb)
returns table (kind text, reason text, outcome text, currency text, cases bigint,
               requested numeric, refunded numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<rd>>
declare
  v_from     date;
  v_to       date;
  v_market   text := public.report_filter(filters, 'market');
  v_currency text := public.report_filter(filters, 'currency');
  v_seller   text := public.report_filter(filters, 'seller');
  v_account  text := public.report_filter(filters, 'account');
  v_category text := public.report_filter(filters, 'category');
  v_status   text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.k, x.reason, x.outcome, x.cur, count(*)::bigint, sum(x.amount), sum(x.back)
      from (
        select 'refund'::text as k, r.reason, r.state as outcome, r.currency as cur, r.amount,
               coalesce(r.refunded, 0) as back,
               r.requested as on_day, r.partner_id, r.account_id, r.category_id, r.order_ref
          from public.refunds r
        union all
        select 'dispute'::text, d.reason, coalesce(d.outcome, d.status), coalesce(d.currency, 'XXX'), d.amount,
               (case when d.outcome in ('refunded', 'partial') then d.amount else 0 end),
               d.raised, d.partner_id, d.account_id, d.category_id, d.order_ref
          from public.disputes d
      ) x
      left join public.orders od on od.order_ref = x.order_ref
     where x.on_day between v_from and v_to
       and (v_currency is null or x.cur = v_currency)
       and (v_seller is null or x.partner_id = v_seller)
       and (v_account is null or x.account_id = v_account)
       and (v_category is null or x.category_id = v_category)
       and (v_status is null or x.outcome = v_status)
       and (v_market is null or od.market = v_market)
     group by x.k, x.reason, x.outcome, x.cur
     order by x.k desc, count(*) desc, x.reason, x.outcome, x.cur;
end rd $$;

revoke all on function public.report_refunds_disputes(jsonb) from public, anon;
grant execute on function public.report_refunds_disputes(jsonb) to authenticated;

/* ---- 6. Tax and e-invoicing clearance ---------------------------------------
   Documents by market and clearance status (spec 27). A document is dated by
   its first submission (or clearance, delivery or cancellation); one with none
   of those, a pending document never sent, is counted in every range so it is
   never out of sight (the screen says so). */
drop function if exists public.report_einvoice_clearance(jsonb);
create function public.report_einvoice_clearance(filters jsonb default '{}'::jsonb)
returns table (market text, doc_kind text, audience text, status text,
               documents bigint, attempts bigint, failed bigint)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<ec>>
declare
  v_from   date;
  v_to     date;
  v_market text := public.report_filter(filters, 'market');
  v_status text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select c.market, c.doc_kind, c.audience, c.status, count(*)::bigint,
           sum(c.attempts)::bigint, count(*) filter (where c.failure_code is not null)::bigint
      from public.einvoice_clearance c
     where (coalesce(c.submitted_at, c.cleared_at, c.delivered_at, c.cancelled_at) is null
            or coalesce(c.submitted_at, c.cleared_at, c.delivered_at, c.cancelled_at)::date between v_from and v_to)
       and (v_market is null or c.market = v_market)
       and (v_status is null or c.status = v_status)
     group by c.market, c.doc_kind, c.audience, c.status
     order by c.market, c.doc_kind, c.audience, c.status;
end ec $$;

revoke all on function public.report_einvoice_clearance(jsonb) from public, anon;
grant execute on function public.report_einvoice_clearance(jsonb) to authenticated;

/* ========================================================= 3. totals === */

/* The headline totals of a report, over every row it returns. `p_spec` is an
   array of {id, key, currency_key?, exclude?: {key, values}, only?: {key,
   values}}: the column to add up, the column holding its currency (none for a
   count), and the rows to leave out or keep. One row per id and currency; a
   count has a null currency. Only the reports listed here can be totalled, and
   every name and value is quoted, so nothing a client sends becomes SQL. At
   most 20 items, all answered in one query: the report runs once (a
   materialized CTE) and each item is one aggregate over it. A row whose
   excluded field is null counts as '' and so is kept. Task 2 adds its reports
   to the list. */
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
                                                    'receivables_ageing', 'refunds_disputes', 'einvoice_clearance'])) then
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

/* ===================================================== 4. saved views === */

create table if not exists public.report_views (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  report_id  text not null check (report_id ~ '^[a-z][a-z0-9_]{1,60}$'),
  name       text not null check (char_length(btrim(name)) between 1 and 80),
  filters    jsonb not null default '{}'::jsonb check (jsonb_typeof(filters) = 'object'),
  created_at timestamptz not null default now(),
  constraint report_views_one_name unique (user_id, report_id, name)
);

create index if not exists report_views_owner on public.report_views (user_id, report_id);

alter table public.report_views enable row level security;

drop policy if exists "owner_read_report_views" on public.report_views;
drop policy if exists "owner_insert_report_views" on public.report_views;
drop policy if exists "owner_update_report_views" on public.report_views;
drop policy if exists "owner_delete_report_views" on public.report_views;
create policy "owner_read_report_views" on public.report_views
  for select to authenticated using (user_id = auth.uid());
create policy "owner_insert_report_views" on public.report_views
  for insert to authenticated with check (user_id = auth.uid());
create policy "owner_update_report_views" on public.report_views
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "owner_delete_report_views" on public.report_views
  for delete to authenticated using (user_id = auth.uid());

revoke all on public.report_views from public, anon;
revoke truncate, references, trigger on public.report_views from authenticated;
grant select, insert, update, delete on public.report_views to authenticated;

/* ================================================ 5. the help article === */

do $$
<<kb>>
declare
  v_op text;
  n_op int;
begin
  if to_regclass('public.kb_articles') is null then
    raise notice 'REPORTS: no kb_articles table, so the Reports help article was not added.';
    return;
  end if;
  if not exists (select 1 from public.kb_articles where view = 'op-reports') then
    select coalesce(max(substring(id from '^KB-O(\d+)$')::int), 0) + 1 into n_op
      from public.kb_articles where id ~ '^KB-O\d+$';
    v_op := 'KB-O' || lpad(n_op::text, 2, '0');
    insert into public.kb_articles
      (id, persona, kind, title, mins, updated, view, roles, tags, summary,
       body, status, sort_order, personas, audience_note, audience_ids)
    values (
      v_op, 'operator', 'howto', 'Reports', 4, to_char(current_date, 'DD Mon YYYY'), 'op-reports',
      array['OR-ADMIN', 'OR-FIN'], array['reports', 'finance', 'csv', 'export'],
      'Finance reports with filters, totals per currency, a chart and a CSV export.',
      jsonb_build_array(
        jsonb_build_object('kind', 'prose', 'heading', 'What this screen shows',
          'text', 'Each report answers one question: revenue by market and month, commission by seller and category, settlement statements and payouts, receivables ageing, refunds and disputes, and e-invoicing clearance. Pick a report, set its filters, and the totals, chart and table follow. Totals are shown per currency and never added across currencies; the chart shows one currency at a time.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Filters and limits',
          'text', 'A report covers at most 24 months. The ageing report is as of one day, the To date, and ages invoices by days past due. The table and the CSV hold at most 5,000 rows and the screen says when that cap was hit; the totals always cover every row.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Saved views and CSV',
          'text', 'Save view keeps the current filters under a name, for you only. Download CSV exports the rows in the table, with ISO dates, plain numbers and a currency column beside every amount.')
      ),
      'published', n_op, array['operator'], '', array[]::text[]);
  end if;
end kb $$;

/* ====================================================== 6. self-check === */

do $$
<<chk>>
declare
  v_n      integer;
  v_op     uuid;
  v_co     uuid;
  v_pt     uuid;
  v_ptid   text;
  v_filter jsonb := jsonb_build_object('from', to_char((current_date - interval '24 months')::date + 1, 'YYYY-MM-DD'),
                                       'to', to_char(current_date, 'YYYY-MM-DD'));
  v_from   date := (current_date - interval '24 months')::date + 1;
  v_fn     text;
  s1       text;
  v_got    jsonb;
  v_got2   jsonb;
  v_got3   jsonb;
  v_want   jsonb;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  foreach v_fn in array array['report_revenue_by_market', 'report_commission_by_seller', 'report_settlements',
                              'report_receivables_ageing', 'report_refunds_disputes', 'report_einvoice_clearance'] loop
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
  end loop;
  if exists (select 1 from pg_proc p where p.oid = 'public.report_totals(text,jsonb,jsonb)'::regprocedure and p.prosecdef)
     or has_function_privilege('anon', 'public.report_totals(text,jsonb,jsonb)', 'execute') then
    raise exception 'report_totals runs as its owner or an anonymous caller can run it';
  end if;
  /* Only these names: `report_` is not this migration's alone (report_renewal). */
  select string_agg(x.proname || ' x' || x.n, ', ') into s1 from (
    select p.proname, count(*) as n
      from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
     where ns.nspname = 'public'
       and p.proname in ('report_revenue_by_market', 'report_commission_by_seller', 'report_settlements',
                         'report_receivables_ageing', 'report_refunds_disputes', 'report_einvoice_clearance',
                         'report_range', 'report_filter', 'report_totals')
     group by p.proname having count(*) > 1) x;
  if s1 is not null then raise exception 'these report functions have more than one signature: %', s1; end if;
  if to_regclass('public.report_views') is null then raise exception 'report_views is missing'; end if;
  if not exists (select 1 from pg_class where oid = 'public.report_views'::regclass and relrowsecurity) then
    raise exception 'report_views has no row-level security';
  end if;
  if has_table_privilege('anon', 'public.report_views', 'select') or has_table_privilege('anon', 'public.report_views', 'insert') then
    raise exception 'an anonymous caller can read or write saved views';
  end if;

  /* ---- the range, and totals of a report that is not one ---- */
  begin
    perform public.report_range(jsonb_build_object('from', '2020-01-01', 'to', '2026-01-01'));
    raise exception 'a range of six years was accepted';
  exception when sqlstate '22023' then
    null;
  end;
  begin
    perform public.report_range(jsonb_build_object('from', '2026-02-01', 'to', '2026-01-01'));
    raise exception 'a range that ends before it starts was accepted';
  exception when sqlstate '22023' then
    null;
  end;
  begin
    perform public.report_totals('renewal', '{}'::jsonb, '[]'::jsonb);
    raise exception 'report_totals totalled a function that is not a report';
  exception when sqlstate '22023' then
    null;
  end;
  begin
    perform public.report_totals('settlements', '{}'::jsonb, '[{"id":"x","key":"net; drop table x"}]'::jsonb);
    raise exception 'report_totals took a column name that is not one';
  exception when sqlstate '22023' then
    null;
  end;
  begin
    perform public.report_totals('settlements', '{}'::jsonb,
      (select jsonb_agg(jsonb_build_object('id', 'x' || g, 'key', 'net')) from generate_series(1, 21) g));
    raise exception 'report_totals took 21 totals at once';
  exception when sqlstate '22023' then
    null;
  end;

  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
  select pr.id into v_co from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
  select pr.id, pr.partner_id into v_pt, v_ptid from public.profiles pr
   where pr.persona = 'partner' and pr.partner_id is not null order by pr.id limit 1;

  /* ---- rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);

    /* 1: the operator runs every report; every row names its currency; the totals
          per currency are exactly the tables' own, never mixed, and report_totals
          agrees. Captured under the operator's role, compared after it. */
    if v_op is null then
      raise notice 'REPORTS SELF-CHECK: no operator profile, so the operator runs did not happen.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        select count(*) into v_n from public.report_revenue_by_market(v_filter) r where r.currency is null;
        if v_n > 0 then raise exception 'revenue rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_commission_by_seller(v_filter) r where r.currency is null;
        if v_n > 0 then raise exception 'commission rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_settlements(v_filter) r where r.currency is null or r.payout_currency is null;
        if v_n > 0 then raise exception 'settlement rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_receivables_ageing(v_filter) r where r.currency is null;
        if v_n > 0 then raise exception 'ageing rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_refunds_disputes(v_filter) r where r.currency is null;
        if v_n > 0 then raise exception 'refund or dispute rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_einvoice_clearance(v_filter);
        select coalesce(jsonb_object_agg(a.currency, jsonb_build_array(a.g, a.t, a.c)), '{}'::jsonb) into v_got
          from (select r.currency, sum(r.gross) as g, sum(r.tax) as t, sum(r.commission) as c
                  from public.report_revenue_by_market(v_filter) r group by r.currency) a;
        select coalesce(jsonb_object_agg(a.currency, a.total), '{}'::jsonb) into v_got3
          from public.report_totals('revenue_by_market', v_filter,
                 '[{"id":"gross","key":"gross","currency_key":"currency"}]'::jsonb) a;
        select coalesce(jsonb_object_agg(a.k, a.n), '{}'::jsonb) into v_got2
          from (select r.currency || '/' || r.payout_currency as k, jsonb_build_array(sum(r.net), sum(r.withholding), sum(r.paid_out)) as n
                  from public.report_settlements(v_filter) r group by r.currency, r.payout_currency) a;
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);

      select coalesce(jsonb_object_agg(b.currency, jsonb_build_array(b.g, b.t, b.c)), '{}'::jsonb) into v_want
        from (select s.currency, sum(l.gross) as g, sum(l.tax) as t, sum(l.commission) as c
                from public.settlement_lines l join public.settlement_statements s on s.id = l.statement_id
               where l.occurred_on between v_from and current_date group by s.currency) b;
      if v_got <> v_want then
        raise exception 'the revenue report''s totals per currency (%) are not the settlement lines'' (%)', v_got, v_want;
      end if;
      select coalesce(jsonb_object_agg(b.currency, b.g), '{}'::jsonb) into v_want
        from (select s.currency, sum(l.gross) as g
                from public.settlement_lines l join public.settlement_statements s on s.id = l.statement_id
               where l.occurred_on between v_from and current_date group by s.currency) b;
      if v_got3 <> v_want then
        raise exception 'report_totals gave gross % for revenue; the lines hold %', v_got3, v_want;
      end if;

      select coalesce(jsonb_object_agg(b.k, b.n), '{}'::jsonb) into v_want
        from (select s.currency || '/' || coalesce(s.payout_currency, s.currency) as k,
                     jsonb_build_array(sum(s.net), sum(s.withholding), sum(coalesce(s.payout_net, s.net))) as n
                from public.settlement_statements s
               where coalesce(s.period_end, s.period_start, s.submitted_at::date) between v_from and current_date
               group by s.currency, coalesce(s.payout_currency, s.currency)) b;
      if v_got2 <> v_want then
        raise exception 'the settlements report''s totals per currency (%) are not the statements'' (%)', v_got2, v_want;
      end if;
    end if;

    /* 2: a seller sees only their own rows. */
    if v_pt is null then
      raise notice 'REPORTS SELF-CHECK: no seller profile, so the seller scoping check did not run.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_pt, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        select count(*) into v_n from public.report_commission_by_seller(v_filter) r
         where r.seller_id is distinct from v_ptid;
        if v_n > 0 then raise exception 'a seller read % commission rows of other sellers', v_n; end if;
        select count(*) into v_n from public.report_refunds_disputes(v_filter);
        select count(*) into v_n from public.report_einvoice_clearance(v_filter);
        select coalesce(jsonb_object_agg(a.currency, a.g), '{}'::jsonb) into v_got
          from (select r.currency, sum(r.gross) as g
                  from public.report_revenue_by_market(v_filter) r group by r.currency) a;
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
        raise exception 'a seller''s revenue report (%) is not exactly their own lines (%)', v_got, v_want;
      end if;
    end if;

    /* 3: saved views belong to their owner. */
    if v_op is null or v_co is null then
      raise notice 'REPORTS SELF-CHECK: no operator or no shopper profile, so the saved view check did not run.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        insert into public.report_views (report_id, name, filters)
        values ('revenue_by_market', 'Self-check view', jsonb_build_object('currency', 'INR'));
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      select count(*) into v_n from public.report_views v where v.user_id = v_op and v.name = 'Self-check view';
      if v_n <> 1 then raise exception 'the operator could not save a view'; end if;

      perform set_config('request.jwt.claims', json_build_object('sub', v_co, 'role', 'authenticated')::text, true);
      set local role authenticated;
      select count(*) into v_n from public.report_views v where v.name = 'Self-check view';
      begin
        insert into public.report_views (user_id, report_id, name) values (v_op, 'revenue_by_market', 'Planted view');
        reset role;
        raise exception 'a shopper saved a view in somebody else''s name';
      exception when insufficient_privilege then
        reset role;
      end;
      if v_n > 0 then raise exception 'a shopper read somebody else''s saved view'; end if;
      perform set_config('request.jwt.claims', null, true);
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the reports check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);
end chk $$;

notify pgrst, 'reload schema';

commit;
