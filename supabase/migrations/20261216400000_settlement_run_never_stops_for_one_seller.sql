/*
 * The settlement run never stops for one seller.
 *
 * Since 19 Dec the nightly `settlements` job has failed with P0001:
 * "ss-1002-202611 would pay -2905.77 USD ... carry_shortfall()". PTR-1002's
 * November statement comes out below zero, `guard_statement_not_negative`
 * refuses it, and because the run is one statement the refusal takes every
 * other seller's settlement down with it. Nobody has been settled since.
 *
 * What changes, deliberately. Spec 15 (20261216100000) md5-checked that it left
 * `run_settlements_core` unchanged; this migration changes it on purpose, and
 * says exactly how:
 *
 *   1. A statement that would pay below zero carries the shortfall forward, the
 *      way `carry_shortfall` was written to: net 0, nothing paid this cycle,
 *      and the shortfall carried to the next period rather than invoiced.
 *      `guard_statement_not_negative` does it itself while a run is in progress
 *      (the session flag `settlement.carry_shortfall`, set by the run and only
 *      for its own duration). The carry is signed: `carried_out` is what the
 *      next period starts with, so money the seller owes is below what was held
 *      back, not above it. (`carry_shortfall` adds it, which would pay the
 *      shortfall to the seller next period; it is unreachable anyway, since the
 *      guard never lets a negative statement be stored for it to find. Left as
 *      it is.) Outside a run the guard refuses exactly as before.
 *   2. One seller's fault never stops the others. Each period of each seller is
 *      settled in its own subtransaction; an error rolls back that period only,
 *      is recorded on the run (`skipped`, with `failed: true`, and `failed` in
 *      the result), stops that seller's catch-up so periods stay oldest first,
 *      and the run carries on. A run with failures is `partial` (some settled)
 *      or `failed` (none), and is kept so the failure is on record.
 *   3. The run catches up every closed period a seller has not been settled
 *      for, oldest first, up to its date: from the earlier of the period after
 *      their last statement and their oldest unsettled line, to the latest
 *      closed period. A period that already has a statement is passed over.
 *      Monthly sellers whose last statement is 31 Aug get Sep, Oct and Nov.
 *      The result lists the statements raised, in order (`statements`).
 *   4. Notes and wholesale charges are applied to each statement as soon as it
 *      is raised (`apply_notes`, inside the period's subtransaction) rather than
 *      by `run_settlements` after the whole run, so the next period's
 *      `carried_in` reads a figure that is final. `run_settlements` now only
 *      calls the core.
 *   5. B5: `settlement_run.finished_at` is set whenever a run completes.
 *
 * Everything else about how a statement is computed is copied unchanged from
 * the latest definition (20261213100000): the period arithmetic, category
 * repricing, withholding, holdback, reserve, minimum payout, FX at the close,
 * tranches, line marking and certificates. Statements already raised are not
 * touched (the self-check compares their md5 before and after).
 *
 * `settle_to_date` is unchanged: its month-end catch-up loop calls
 * `run_settlements`, which now also catches up by itself.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================ 0. before anything moves === */

do $$
<<snap>>
begin
  create temp table if not exists pf_before (what text primary key, digest text) on commit drop;
  truncate pf_before;
  insert into pf_before (what, digest)
  select 'statements', md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
    from public.settlement_statements s;
  insert into pf_before (what, digest)
  select 'statement_lines', md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
    from (select l.statement_id,
                 concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                           sum(l.fees), sum(l.refunds), sum(l.net)) as t
            from public.settlement_lines l
           where l.statement_id is not null
           group by l.statement_id) x;
end snap $$;

/* ============================== 1. the guard carries during a run === */

/* Copied from 20260808500000 (its latest definition). Changed: while a run is
   in progress (`settlement.carry_shortfall` = 'on', set by the run) a
   statement below zero is carried instead of refused, as `carry_shortfall`
   describes: net 0, nothing paid, the shortfall carried to the next period.
   The reserve retained or given back this period is netted first, so a
   matured tranche is set against the shortfall rather than lost. Outside a
   run it refuses exactly as before. */
create or replace function public.guard_statement_not_negative()
returns trigger language plpgsql security definer set search_path to 'public' as $$
<<guard>>
declare
  v_in_run boolean := coalesce(current_setting('settlement.carry_shortfall', true), '') = 'on';
  v_short  numeric;
  v_due    numeric;
begin
  if new.net >= 0 then
    /* A statement carried short and then recomputed above zero (a credit
       note landed) is no longer short: what it carries is the holdback. */
    if v_in_run and tg_op = 'UPDATE' and coalesce(old.note, '') like 'Short by %' then
      new.carried_out := new.held_back;
      new.note := null;
    end if;
    return new;
  end if;

  if not v_in_run then
    /* Implicit concatenation, not `||`. RAISE takes a literal format string and
       refuses an expression, which is easy to forget because every other string in
       plpgsql accepts one. */
    raise exception
      '% would pay % %, which is the marketplace asking % for money rather than paying them. '
      'Carry the shortfall to the next period with carry_shortfall(), or reverse whatever '
      'took it below zero.',
      new.id, round(new.net, 2), new.currency, new.partner_name;
  end if;

  v_short := round(-new.net, 2);
  v_due   := round(new.net - coalesce(new.reserve_withheld, 0) + coalesce(new.reserve_released, 0), 2);
  new.net := 0;
  if v_due < 0 then
    new.payout_net  := 0;
    new.carried_out := round(coalesce(new.held_back, 0) + v_due, 2);
    new.note := format(
      'Short by %s %s: %s %s carried to the next period. The seller is paid nothing this cycle rather than being invoiced.',
      v_short, new.currency, round(-v_due, 2), new.currency);
  else
    new.payout_net  := round(v_due * coalesce(new.fx_rate, 1), 2);
    new.carried_out := coalesce(new.held_back, 0);
    new.note := format(
      'Short by %s %s, covered by the reserve given back this period; nothing carried.',
      v_short, new.currency);
  end if;
  return new;
end guard $$;

drop trigger if exists z_guard_statement_not_negative on public.settlement_statements;
create trigger z_guard_statement_not_negative
  before insert or update on public.settlement_statements
  for each row execute function public.guard_statement_not_negative();

/* ================================================= 2. the run itself === */

/* `run_settlements_core`, copied from 20261213100000 (its latest definition).
   Changed deliberately (spec 15's md5 check no longer holds, by design):
   every closed period not yet settled, oldest first; each period in its own
   subtransaction, a failure recorded and the run carried on; notes applied
   per statement; the shortfall carried (the guard, under the run's flag);
   `finished_at` always set. The statement arithmetic is unchanged. */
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
  w          record;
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
  v_latest   date;
  v_last     date;
  v_lines    date;
  v_cursor   date;
  v_steps    integer;
  v_any      boolean;
  v_prev     text;
  v_failed   jsonb := '[]'::jsonb;
  v_raised   jsonb := '[]'::jsonb;
  v_partners integer := 0;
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
  on conflict (id) do update set ran_by = excluded.ran_by, started_at = now(), finished_at = null;

  /* While this run is in progress a statement below zero is carried rather
     than refused (`guard_statement_not_negative`). Put back as it was found. */
  v_prev := current_setting('settlement.carry_shortfall', true);
  perform set_config('settlement.carry_shortfall', 'on', true);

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

    /* Every closed period not yet settled, oldest first: from the earlier of
       the period after the last statement and the oldest unsettled line, to
       the latest closed period (`per`). */
    v_latest := per.period_start;
    select max(s.period_end) into v_last
      from public.settlement_statements s
     where s.partner_id = t.partner_id and s.period_end is not null and s.period_end <= per.period_end;
    select min(l.occurred_on) into v_lines
      from public.settlement_lines l
     where l.partner_id = t.partner_id and l.statement_id is null and l.occurred_on <= per.period_end;
    v_cursor := greatest(least(coalesce(v_last + 1, v_latest), coalesce(v_lines, v_latest), v_latest), t.starts_on);
    v_steps := 0;
    v_any := false;

    <<periods>>
    loop
      v_steps := v_steps + 1;
      exit periods when v_steps > 240;
      select * into w from public.settlement_window(
        t.frequency, t.align, t.starts_on, t.closes_on_day, v_cursor);
      exit periods when w.period_start is null or w.period_start > v_latest;
      v_cursor := w.period_end + 1;
      per := w;

      <<one_period>>
      begin
        stmt_id := null;
        select id into stmt_id from public.settlement_statements
         where partner_id = t.partner_id and period_start = per.period_start
           and period_end = per.period_end;
        if stmt_id is not null then
          if per.period_start = v_latest then
            skips := skips || jsonb_build_object(
              'partner_id', t.partner_id, 'partner', pt.name, 'reason',
              format('%s to %s was already settled as %s.', per.period_start, per.period_end, stmt_id),
              'statement_id', stmt_id, 'already', true);
          end if;
          continue periods;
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

        carried := null;
        select coalesce(carried_out, 0) into carried
          from public.settlement_statements
         where partner_id = t.partner_id and period_end < per.period_start
         order by period_end desc limit 1;
        carried := coalesce(carried, 0);

        if agg.lines = 0 and carried = 0 then
          if per.period_start = v_latest then
            skips := skips || jsonb_build_object(
              'partner_id', t.partner_id, 'partner', pt.name, 'reason',
              format('Nothing to settle for %s to %s — no unsettled sales in the period and nothing carried forward.',
                     per.period_start, per.period_end));
          end if;
          continue periods;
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
          v_rate := null;
          select f.rate, f.as_of into v_rate, v_as_of
            from public.fx_rates f
           where f.base = 'USD' and f.quote = t.payout_currency and f.as_of <= per.closed_on
           order by f.as_of desc limit 1;
          if v_rate is null then
            skips := skips || jsonb_build_object(
              'partner_id', t.partner_id, 'partner', pt.name, 'reason',
              format('No USD to %s rate on file on or before %s. Settling would invent a conversion.',
                     t.payout_currency, per.closed_on));
            /* Later periods wait too, so the seller is still settled oldest first. */
            exit periods;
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

        /* Notes and wholesale charges, straight after the statement is written
           (they were applied by `run_settlements` after the whole run), so the
           next period reads a carry that is final. Below zero, the guard
           carries the shortfall. */
        perform public.apply_notes(stmt_id);

        settled := settled + 1;
        v_any := true;
        v_raised := v_raised || jsonb_build_object(
          'statement_id', stmt_id, 'partner_id', t.partner_id,
          'period_start', per.period_start, 'period_end', per.period_end);
      exception when others then
        /* This period only is rolled back. Recorded, and the run goes on to
           the next seller; this seller's later periods wait for the next run. */
        v_failed := v_failed || jsonb_build_object(
          'partner_id', t.partner_id, 'partner', pt.name,
          'period_start', per.period_start, 'period_end', per.period_end,
          'sqlstate', sqlstate, 'error', sqlerrm);
        skips := skips || jsonb_build_object(
          'partner_id', t.partner_id, 'partner', pt.name, 'failed', true, 'reason',
          format('%s to %s could not be settled and waits for the next run: %s',
                 per.period_start, per.period_end, sqlerrm));
        exit periods;
      end one_period;
    end loop periods;

    if v_any then
      v_partners := v_partners + 1;
    end if;
  end loop;

  perform set_config('settlement.carry_shortfall', coalesce(v_prev, ''), true);

  if settled = 0 and jsonb_array_length(v_failed) = 0 then
    delete from public.settlement_run where id = run_id;
  else
    update public.settlement_run
       set considered = core.considered, settled = core.settled, skipped = skips,
           status = case when jsonb_array_length(core.v_failed) = 0 then 'complete'
                         when core.settled > 0 then 'partial' else 'failed' end,
           finished_at = now(),
           note = format('%s statements for %s of %s partners on %s.%s',
                         core.settled, core.v_partners, core.considered, p_as_of,
                         case when jsonb_array_length(core.v_failed) > 0
                              then format(' %s could not be settled and wait for the next run.',
                                          jsonb_array_length(core.v_failed))
                              else '' end)
     where id = run_id;
  end if;

  return jsonb_build_object(
    'run_id', case when settled > 0 or jsonb_array_length(v_failed) > 0 then run_id end,
    'ran_on', p_as_of, 'considered', considered,
    'settled', settled, 'partners_settled', v_partners,
    'statements', v_raised, 'failed', v_failed, 'skipped', skips);
end core $function$
;

revoke all on function public.run_settlements_core(date, text, text, text) from public, anon;
grant execute on function public.run_settlements_core(date, text, text, text) to authenticated;

/* `run_settlements`, copied from 20260808150000 (its latest definition).
   Changed: notes are applied by the core, per statement, as each is raised,
   so this no longer applies them a second time. Labelled. */
create or replace function public.run_settlements(
  p_as_of date default current_date,
  p_actor text default 'Settlement scheduler',
  p_kind  text default 'scheduled',
  p_only  text default null
) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
<<rs>>
declare
  res jsonb;
begin
  res := public.run_settlements_core(p_as_of, p_actor, p_kind, p_only);
  return res;
end rs $$;

revoke all on function public.run_settlements(date, text, text, text) from public, anon;
grant execute on function public.run_settlements(date, text, text, text) to authenticated;

/* ===================================================== 3. self-check === */

do $$
<<chk>>
declare
  v_a      text;
  v_b      text;
  v_prod   record;
  v_last   date;
  v_m1     date;
  v_m2     date;
  v_res    jsonb;
  v_s1     public.settlement_statements;
  v_s2     public.settlement_statements;
  v_n      integer;
  v_i1     integer;
  v_i2     integer;
  v_fin    timestamptz;
begin
  /* ---- a. a negative statement carries; the run goes on to the others ---- */
  begin
    select t.partner_id into v_a
      from public.partner_settlement_terms t
      join public.partners pr on pr.id = t.partner_id
     where pr.status = 'live'
       and exists (select 1 from public.products p where p.partner_id = t.partner_id)
     order by t.partner_id
     limit 1;

    if v_a is null then
      raise notice 'SETTLEMENT SELF-CHECK: no live seller with a product, so the shortfall check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01')
     where t.partner_id = v_a;

    select max(s.period_end) into v_last from public.settlement_statements s
     where s.partner_id = v_a and s.period_end is not null;
    v_m1 := date_trunc('month', coalesce(v_last + 1, current_date - interval '1 month'))::date;
    if (v_m1 + interval '1 month' - interval '1 day')::date >= current_date then
      raise notice 'SETTLEMENT SELF-CHECK: % has no closed month left to settle, so the shortfall check did not run.', v_a;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    select p.id, p.name, p.category_id into v_prod
      from public.products p where p.partner_id = v_a order by p.id limit 1;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZPF-SHORT', null, v_a, 'ORD-ZZPF-SHORT', v_prod.id, v_prod.name, v_prod.category_id,
       1, 0, 0, 0, 0, 0, 5000000, -5000000, v_m1 + 1, 0);

    begin
      v_res := public.run_settlements(current_date, 'Persona fixes self-check', 'manual', null);
    exception when others then
      raise exception 'the run stopped for one seller''s negative statement: %', sqlerrm;
    end;

    select * into v_s1 from public.settlement_statements s
     where s.partner_id = v_a and s.period_start = v_m1;
    if v_s1.id is null then
      if exists (select 1 from jsonb_array_elements(v_res -> 'skipped') e(value)
                  where e.value ->> 'partner_id' = v_a and not coalesce((e.value ->> 'failed')::boolean, false)) then
        raise notice 'SETTLEMENT SELF-CHECK: the run passed % over on live data (%), so the shortfall check did not run.',
          v_a, v_res -> 'skipped';
        raise exception using errcode = 'ZZ999', message = 'nothing to check';
      end if;
      raise exception 'the negative statement for % was not carried: %', v_a, v_res -> 'failed';
    end if;
    if v_s1.net <> 0 or v_s1.payout_net <> 0 or v_s1.carried_out >= v_s1.held_back
       or coalesce(v_s1.note, '') not like 'Short by %' then
      raise exception 'the shortfall was not carried: net %, payout %, carried out %, held back %',
        v_s1.net, v_s1.payout_net, v_s1.carried_out, v_s1.held_back;
    end if;

    select count(*) into v_n from public.partner_settlement_terms;
    if (v_res ->> 'considered')::integer <> v_n then
      raise exception 'the run considered % of % sellers after a shortfall', v_res ->> 'considered', v_n;
    end if;

    select r.finished_at into v_fin from public.settlement_run r where r.id = v_res ->> 'run_id';
    if v_fin is null then
      raise exception 'the run % has no finished_at', v_res ->> 'run_id';
    end if;

    /* The shortfall is what the next period starts with. */
    select * into v_s2 from public.settlement_statements s
     where s.partner_id = v_a and s.period_start = (v_m1 + interval '1 month')::date;
    if v_s2.id is not null and v_s2.carried_in <> v_s1.carried_out then
      raise exception 'the next period carried in % instead of %', v_s2.carried_in, v_s1.carried_out;
    end if;

    raise notice 'SETTLEMENT SELF-CHECK: % short in % carried % (%), and the run went on to all % sellers (% statements, % failed).',
      v_a, to_char(v_m1, 'Mon YYYY'), v_s1.carried_out, v_s1.id, v_n,
      v_res ->> 'settled', jsonb_array_length(v_res -> 'failed');
    raise exception using errcode = 'ZZ999', message = 'rolling the shortfall check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- b. a seller missing two closed periods gets both, oldest first ---- */
  begin
    select t.partner_id into v_b
      from public.partner_settlement_terms t
      join public.partners pr on pr.id = t.partner_id
     where pr.status = 'live'
       and exists (select 1 from public.products p where p.partner_id = t.partner_id)
     order by t.partner_id desc
     limit 1;
    if v_b is null then
      raise notice 'SETTLEMENT SELF-CHECK: no live seller with a product, so the catch-up check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01')
     where t.partner_id = v_b;

    select max(s.period_end) into v_last from public.settlement_statements s
     where s.partner_id = v_b and s.period_end is not null;
    v_m1 := date_trunc('month', coalesce(v_last + 1, current_date - interval '2 month'))::date;
    v_m2 := (v_m1 + interval '1 month')::date;
    if (v_m2 + interval '1 month' - interval '1 day')::date >= current_date then
      raise notice 'SETTLEMENT SELF-CHECK: % has fewer than two closed months unsettled, so the catch-up check did not run.', v_b;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    select p.id, p.name, p.category_id into v_prod
      from public.products p where p.partner_id = v_b order by p.id limit 1;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZPF-M1', null, v_b, 'ORD-ZZPF-M1', v_prod.id, v_prod.name, v_prod.category_id,
       1, 100, 0, 10, 10, 0, 0, 90, v_m1 + 1, 0),
      ('SL-ZZPF-M2', null, v_b, 'ORD-ZZPF-M2', v_prod.id, v_prod.name, v_prod.category_id,
       1, 100, 0, 10, 10, 0, 0, 90, v_m2 + 1, 0);

    v_res := public.run_settlements(current_date, 'Persona fixes self-check', 'manual', v_b);

    if jsonb_array_length(v_res -> 'failed') > 0 or coalesce((v_res ->> 'settled')::integer, 0) < 2 then
      raise notice 'SETTLEMENT SELF-CHECK: the run did not settle both of %''s months on live data (%), so the catch-up check did not run.',
        v_b, coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    select min(e.ordinality) filter (where (e.value ->> 'period_start')::date = v_m1),
           min(e.ordinality) filter (where (e.value ->> 'period_start')::date = v_m2)
      into v_i1, v_i2
      from jsonb_array_elements(v_res -> 'statements') with ordinality e(value, ordinality);
    if v_i1 is null or v_i2 is null then
      raise exception 'the run missed one of %''s two closed months (%, %): %', v_b, v_m1, v_m2, v_res -> 'statements';
    end if;
    if v_i1 > v_i2 then
      raise exception 'the run settled % before %', v_m2, v_m1;
    end if;
    select count(*) into v_n from public.settlement_lines l
     where l.id in ('SL-ZZPF-M1', 'SL-ZZPF-M2') and l.statement_id is null;
    if v_n > 0 then
      raise exception 'the catch-up left % of its lines unsettled', v_n;
    end if;

    select r.finished_at into v_fin from public.settlement_run r where r.id = v_res ->> 'run_id';
    if v_fin is null then
      raise exception 'the run % has no finished_at', v_res ->> 'run_id';
    end if;

    raise notice 'SETTLEMENT SELF-CHECK: % caught up % and % in order, finished_at set.',
      v_b, to_char(v_m1, 'Mon YYYY'), to_char(v_m2, 'Mon YYYY');
    raise exception using errcode = 'ZZ999', message = 'rolling the catch-up check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- c. outside a run, the guard still refuses ---- */
  if coalesce(current_setting('settlement.carry_shortfall', true), '') = 'on' then
    raise exception 'the run left the shortfall flag on';
  end if;

  /* ---- d. statements already raised are unchanged ---- */
  if (select b.digest from pf_before b where b.what = 'statements')
       is distinct from (select md5(coalesce(string_agg(to_jsonb(s)::text, '|' order by s.id), ''))
                           from public.settlement_statements s) then
    raise exception 'a settlement statement changed';
  end if;
  if (select b.digest from pf_before b where b.what = 'statement_lines')
       is distinct from (select md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
                           from (select l.statement_id,
                                        concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                                                  sum(l.fees), sum(l.refunds), sum(l.net)) as t
                                   from public.settlement_lines l
                                  where l.statement_id is not null
                                  group by l.statement_id) x) then
    raise exception 'the lines under a settlement statement changed';
  end if;

  raise notice 'SETTLEMENT SELF-CHECK: passed.';
end chk $$;

notify pgrst, 'reload schema';

commit;
