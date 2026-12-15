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
 *        report_revenue_by_market      settlement lines by month, market and currency
 *        report_commission_by_seller   settlement lines by seller, category and currency,
 *                                      beside the plan agreed for that category (spec 23)
 *        report_settlements            statements by period, status and currency,
 *                                      withholding included
 *        report_receivables_ageing     business invoices outstanding on a date, by age
 *                                      band (days since issue) and currency
 *        report_refunds_disputes       refunds and disputes, count and value by reason
 *                                      and outcome
 *        report_einvoice_clearance     documents by market and clearance status (spec 27)
 *      All SECURITY INVOKER with `search_path = public`, so row-level security
 *      (and the spec 25 masking, when it lands) applies to whoever runs them: the
 *      operator reads everything, a seller only their own rows. Every money row
 *      carries its currency and no row adds two currencies together. Each returns
 *      at most 5,001 rows so the page can say when the 5,000-row cap was hit.
 *      They read ids, sellers' business names and accounts' company names only,
 *      never a person's name, email or address.
 *
 *   3. `report_views`: saved filters, per user, RLS limited to the owner.
 *
 *   4. A help article for the Reports screen (`op-reports`).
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

/* ================================== 2. the Finance reports, one each === */

/* ---- 1. Revenue by market and month -----------------------------------------
   Settlement lines are the record of what each sale grossed and what the
   marketplace kept. The market is the order's where the order can be read, and
   the seller's otherwise; the currency is the statement's. */
drop function if exists public.report_revenue_by_market(jsonb);
create function public.report_revenue_by_market(filters jsonb default '{}'::jsonb)
returns table (month date, market text, currency text, lines bigint,
               gross numeric, commission numeric, fees numeric, refunds numeric, net numeric)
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
    select date_trunc('month', x.occurred_on)::date,
           x.mkt,
           x.cur,
           count(*)::bigint,
           sum(x.gross), sum(x.commission), sum(x.fees), sum(x.refunds), sum(x.net)
      from (
        select l.occurred_on, l.gross, l.commission, l.fees, l.refunds, l.net,
               s.currency as cur,
               coalesce(o.mkt, p.market) as mkt
          from public.settlement_lines l
          join public.settlement_statements s on s.id = l.statement_id
          left join public.partners p on p.id = l.partner_id
          left join lateral (select od.market as mkt from public.orders od
                              where od.order_ref = l.order_ref limit 1) o on true
         where l.occurred_on between v_from and v_to
           and (v_currency is null or s.currency = v_currency)
           and (v_seller is null or l.partner_id = v_seller)
           and (v_category is null or l.category_id = v_category)
      ) x
     where (v_market is null or x.mkt = v_market)
     group by 1, 2, 3
     order by 1, 2, 3
     limit 5001;
end rv $$;

revoke all on function public.report_revenue_by_market(jsonb) from public, anon;
grant execute on function public.report_revenue_by_market(jsonb) to authenticated;

/* ---- 2. Commission by seller and category -----------------------------------
   What each seller's sales in a category paid, the effective rate, and the plan
   the seller agreed for that category (spec 23, the accepted row). */
drop function if exists public.report_commission_by_seller(jsonb);
create function public.report_commission_by_seller(filters jsonb default '{}'::jsonb)
returns table (seller_id text, seller text, category_id text, category text, currency text,
               lines bigint, gross numeric, commission numeric, effective_rate numeric,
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
    select l.partner_id,
           max(p.name),
           l.category_id,
           max(c.name),
           s.currency,
           count(*)::bigint,
           sum(l.gross),
           sum(l.commission),
           round(100 * sum(l.commission) / nullif(sum(l.gross), 0), 2),
           max(q.plan_id),
           max(cp.name),
           max(cp.base_rate)
      from public.settlement_lines l
      join public.settlement_statements s on s.id = l.statement_id
      left join public.partners p on p.id = l.partner_id
      left join public.categories c on c.id = l.category_id
      left join public.partner_category_plans q
        on q.partner_id = l.partner_id and q.category_id = l.category_id and q.state = 'accepted'
      left join public.commission_plans cp on cp.id = q.plan_id
     where l.occurred_on between v_from and v_to
       and (v_currency is null or s.currency = v_currency)
       and (v_seller is null or l.partner_id = v_seller)
       and (v_category is null or l.category_id = v_category)
       and (v_market is null or p.market = v_market)
     group by l.partner_id, l.category_id, s.currency
     order by sum(l.commission) desc, l.partner_id, l.category_id, s.currency
     limit 5001;
end cs $$;

revoke all on function public.report_commission_by_seller(jsonb) from public, anon;
grant execute on function public.report_commission_by_seller(jsonb) to authenticated;

/* ---- 3. Settlement statements and payouts -----------------------------------
   By period and status, in the statement's currency. A statement is dated by the
   end of its period (the start, or the day it was raised, for the older ones). */
drop function if exists public.report_settlements(jsonb);
create function public.report_settlements(filters jsonb default '{}'::jsonb)
returns table (period text, period_end date, status text, currency text, statements bigint,
               gross numeric, commission numeric, fees numeric, refunds numeric,
               withholding numeric, net numeric)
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
           sum(s.withholding), sum(s.net)
      from public.settlement_statements s
      left join public.partners p on p.id = s.partner_id
     where coalesce(s.period_end, s.period_start, s.submitted_at::date) between v_from and v_to
       and (v_currency is null or s.currency = v_currency)
       and (v_seller is null or s.partner_id = v_seller)
       and (v_status is null or s.status = v_status)
       and (v_market is null or p.market = v_market)
     group by s.period, s.status, s.currency
     order by 2 desc, s.period, s.status, s.currency
     limit 5001;
end st $$;

revoke all on function public.report_settlements(jsonb) from public, anon;
grant execute on function public.report_settlements(jsonb) to authenticated;

/* ---- 4. Accounts receivable ageing ------------------------------------------
   Business invoices still owed on a date (`to`, today when absent): issued by
   then, not credited, and not paid by then. Aged by days since issue, in four
   bands; `overdue` counts those past their due date. No date range: an ageing
   is as of one day. */
drop function if exists public.report_receivables_ageing(jsonb);
create function public.report_receivables_ageing(filters jsonb default '{}'::jsonb)
returns table (band text, band_order integer, currency text, invoices bigint,
               outstanding numeric, overdue bigint, oldest_days integer)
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
           count(*) filter (where x.due < v_asof)::bigint, max(x.age)::integer
      from (
        select i.total, i.due,
               coalesce(i.currency, a.currency) as cur,
               (v_asof - i.issued) as age,
               case when v_asof - i.issued <= 30 then '0–30'
                    when v_asof - i.issued <= 60 then '31–60'
                    when v_asof - i.issued <= 90 then '61–90'
                    else '90+' end as band,
               case when v_asof - i.issued <= 30 then 1
                    when v_asof - i.issued <= 60 then 2
                    when v_asof - i.issued <= 90 then 3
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
     order by x.band_order, x.cur
     limit 5001;
end ag $$;

revoke all on function public.report_receivables_ageing(jsonb) from public, anon;
grant execute on function public.report_receivables_ageing(jsonb) to authenticated;

/* ---- 5. Refunds and disputes ------------------------------------------------
   Count and value by reason and outcome. A refund's outcome is its state; a
   dispute's is how it ended, or its status while it is live. A dispute with no
   currency is reported under XXX (no currency) rather than guessed. */
drop function if exists public.report_refunds_disputes(jsonb);
create function public.report_refunds_disputes(filters jsonb default '{}'::jsonb)
returns table (kind text, reason text, outcome text, currency text, cases bigint, value numeric)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
<<rd>>
declare
  v_from     date;
  v_to       date;
  v_currency text := public.report_filter(filters, 'currency');
  v_seller   text := public.report_filter(filters, 'seller');
  v_account  text := public.report_filter(filters, 'account');
  v_category text := public.report_filter(filters, 'category');
  v_status   text := public.report_filter(filters, 'status');
begin
  select g.r_from, g.r_to into v_from, v_to from public.report_range(filters) g;
  return query
    select x.k, x.reason, x.outcome, x.cur, count(*)::bigint, sum(x.amount)
      from (
        select 'refund'::text as k, r.reason, r.state as outcome, r.currency as cur, r.amount,
               r.requested as on_day, r.partner_id, r.account_id, r.category_id
          from public.refunds r
        union all
        select 'dispute'::text, d.reason, coalesce(d.outcome, d.status), coalesce(d.currency, 'XXX'), d.amount,
               d.raised, d.partner_id, d.account_id, d.category_id
          from public.disputes d
      ) x
     where x.on_day between v_from and v_to
       and (v_currency is null or x.cur = v_currency)
       and (v_seller is null or x.partner_id = v_seller)
       and (v_account is null or x.account_id = v_account)
       and (v_category is null or x.category_id = v_category)
       and (v_status is null or x.outcome = v_status)
     group by x.k, x.reason, x.outcome, x.cur
     order by x.k desc, count(*) desc, x.reason, x.outcome, x.cur
     limit 5001;
end rd $$;

revoke all on function public.report_refunds_disputes(jsonb) from public, anon;
grant execute on function public.report_refunds_disputes(jsonb) to authenticated;

/* ---- 6. Tax and e-invoicing clearance ---------------------------------------
   Documents by market and clearance status (spec 27). A document is dated by
   its first submission (or clearance, delivery or cancellation); one with none
   of those, a pending document never sent, is counted in every range so it is
   never out of sight. */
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
     order by c.market, c.doc_kind, c.audience, c.status
     limit 5001;
end ec $$;

revoke all on function public.report_einvoice_clearance(jsonb) from public, anon;
grant execute on function public.report_einvoice_clearance(jsonb) to authenticated;

/* ===================================================== 3. saved views === */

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

/* ================================================ 4. the help article === */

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
          'text', 'A report covers at most 24 months. The ageing report is as of one day, the To date. A report shows at most 5,000 rows and says so when it was cut short; narrow the filters to see the rest.'),
        jsonb_build_object('kind', 'prose', 'heading', 'Saved views and CSV',
          'text', 'Save view keeps the current filters under a name, for you only. Download CSV exports exactly the rows the filters match, with ISO dates, plain numbers and a currency column beside every amount.')
      ),
      'published', n_op, array['operator'], '', array[]::text[]);
  end if;
end kb $$;

/* ====================================================== 5. self-check === */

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
  v_want   jsonb;
  v_rev_rows integer;
  v_st_rows  integer;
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
  select string_agg(x.proname || ' x' || x.n, ', ') into s1 from (
    select p.proname, count(*) as n
      from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
     where ns.nspname = 'public' and p.proname like 'report\_%'
     group by p.proname having count(*) > 1) x;
  if s1 is not null then raise exception 'these report functions have more than one signature: %', s1; end if;
  if to_regclass('public.report_views') is null then raise exception 'report_views is missing'; end if;
  if not exists (select 1 from pg_class where oid = 'public.report_views'::regclass and relrowsecurity) then
    raise exception 'report_views has no row-level security';
  end if;
  if has_table_privilege('anon', 'public.report_views', 'select') or has_table_privilege('anon', 'public.report_views', 'insert') then
    raise exception 'an anonymous caller can read or write saved views';
  end if;

  /* ---- the range ---- */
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

  select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
  select pr.id into v_co from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;
  select pr.id, pr.partner_id into v_pt, v_ptid from public.profiles pr
   where pr.persona = 'partner' and pr.partner_id is not null order by pr.id limit 1;

  /* ---- rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);

    /* 1: the operator runs every report; every row names its currency; the totals
          per currency are exactly the tables' own, never mixed. Captured under the
          operator's role, compared after it. */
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
        select count(*) into v_n from public.report_settlements(v_filter) r where r.currency is null;
        if v_n > 0 then raise exception 'settlement rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_receivables_ageing(v_filter) r where r.currency is null;
        if v_n > 0 then raise exception 'ageing rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_refunds_disputes(v_filter) r where r.currency is null;
        if v_n > 0 then raise exception 'refund or dispute rows without a currency: %', v_n; end if;
        select count(*) into v_n from public.report_einvoice_clearance(v_filter);
        select count(*) into v_rev_rows from public.report_revenue_by_market(v_filter);
        select coalesce(jsonb_object_agg(a.currency, jsonb_build_array(a.g, a.c)), '{}'::jsonb) into v_got
          from (select r.currency, sum(r.gross) as g, sum(r.commission) as c
                  from public.report_revenue_by_market(v_filter) r group by r.currency) a;
        select count(*) into v_st_rows from public.report_settlements(v_filter);
        select coalesce(jsonb_object_agg(a.currency, jsonb_build_array(a.n, a.w)), '{}'::jsonb) into v_got2
          from (select r.currency, sum(r.net) as n, sum(r.withholding) as w
                  from public.report_settlements(v_filter) r group by r.currency) a;
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);

      select coalesce(jsonb_object_agg(b.currency, jsonb_build_array(b.g, b.c)), '{}'::jsonb) into v_want
        from (select s.currency, sum(l.gross) as g, sum(l.commission) as c
                from public.settlement_lines l join public.settlement_statements s on s.id = l.statement_id
               where l.occurred_on between v_from and current_date group by s.currency) b;
      if v_rev_rows > 5000 then
        raise notice 'REPORTS SELF-CHECK: the revenue report hit its cap, so its totals were not compared.';
      elsif v_got <> v_want then
        raise exception 'the revenue report''s totals per currency (%) are not the settlement lines'' (%)', v_got, v_want;
      end if;

      select coalesce(jsonb_object_agg(b.currency, jsonb_build_array(b.n, b.w)), '{}'::jsonb) into v_want
        from (select s.currency, sum(s.net) as n, sum(s.withholding) as w
                from public.settlement_statements s
               where coalesce(s.period_end, s.period_start, s.submitted_at::date) between v_from and current_date
               group by s.currency) b;
      if v_st_rows > 5000 then
        raise notice 'REPORTS SELF-CHECK: the settlements report hit its cap, so its totals were not compared.';
      elsif v_got2 <> v_want then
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
        select count(*) into v_rev_rows from public.report_revenue_by_market(v_filter);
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
      if v_rev_rows > 5000 then
        raise notice 'REPORTS SELF-CHECK: the seller''s revenue report hit its cap, so it was not compared.';
      elsif v_got <> v_want then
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
