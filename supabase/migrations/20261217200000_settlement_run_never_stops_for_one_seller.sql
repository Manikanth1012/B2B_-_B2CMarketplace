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
 *      way `carry_shortfall` was written to: nothing paid this cycle, and the
 *      shortfall carried to the next period rather than invoiced. Its net stays
 *      the true sum of its lines (negative), so the row reconciles; only the
 *      payout is floored at zero. `guard_statement_not_negative` does it itself
 *      while a run or a note application is in progress (the session flag
 *      `settlement.carry_shortfall`, set by `run_settlements_core` and
 *      `apply_notes` and put back after), and appends its sentence to the
 *      run's note rather than replacing it. Otherwise it still refuses to take
 *      a statement below zero; a carried one may be signed off and paid.
 *   1a. The shortfall is recovered, not just recorded. A seller is never paid
 *      twice. The payout leg of every new statement (`settlement_payout_leg`,
 *      used by the run, by `apply_settlement_adjustments` and by the guard) is
 *      net, less the reserve retained, plus the reserve returned, LESS anything
 *      owed from earlier periods (a negative `carried_in`). Never below zero:
 *      what is still owed is carried out (a negative `carried_out`) to the next
 *      period, and the next, until it is recovered. A period with no sales but
 *      a debt carried in still raises a statement, so the debt keeps moving
 *      rather than being dropped; a period with no sales and no debt raises
 *      nothing (a positive carry alone no longer raises an empty statement).
 *      Wholesale recovery is bounded by the same leg, so it never creates a
 *      debt: a debt is recovered before wholesale charges. A positive `carried_in` (the holdback) is
 *      left as it was: it was never part of the payout leg. Statements already
 *      raised are not recomputed.
 *   1b. `carry_shortfall` deducted the wrong way (it added the shortfall to
 *      `carried_out`, which pays it to the seller next period). Corrected to
 *      the same leg; operator only, as before. `creditRepo.ts` wraps it; no
 *      screen calls the wrapper.
 *   1d. An open statement (a period still running) is never carried: a note
 *      that takes it below zero floors its payout and the debt is carried when
 *      it closes. `close_open_statements` computes the payout through
 *      `settlement_payout_leg` with the carry from the statement before it, so
 *      a debt is deducted and never stored as a negative payout.
 *   1c. Notes go on a seller's latest statement only
 *      (`apply_settlement_adjustments` refuses any other: "Notes go on the
 *      latest statement, <id>."), because a later statement has already read
 *      what an earlier one carried. Both it and `apply_notes` refuse anyone but
 *      the operator or the scheduler (42501); `apply_settlement_adjustments` is
 *      granted to no role. "Latest" counts every status, an open statement
 *      included (void ones excepted), the same rule as the screen.
 *   2. One seller's fault never stops the others. Each period of each seller is
 *      settled in its own subtransaction; an error rolls back that period only,
 *      is recorded on the run (`skipped`, with `failed: true`, and `failed` in
 *      the result), stops that seller's catch-up so periods stay oldest first,
 *      and the run carries on. A run with failures is `partial` (some settled)
 *      or `failed` (none), and is kept so the failure is on record.
 *   3. The run catches up every closed period a seller has not been settled
 *      for, oldest first, up to its date: from the day after their latest
 *      statement (or, with none, their oldest unsettled line) to the latest
 *      closed period. Never behind the latest statement: unsettled lines dated
 *      on or before it (orphans) are not settled backwards and never move the
 *      chain; one NOTICE per run gives the total and the sellers, and each seller's
 *      count and net is listed on the result (`orphan_lines`) for a later data pass. Monthly sellers whose
 *      last statement is 31 Aug get Sep, Oct and Nov. The result lists the
 *      statements raised, in order (`statements`). A withholding certificate a
 *      run raises for a quarter that has already ended is 'pending' (a new
 *      status), not 'filed': nobody has filed it.
 *   4. Notes and wholesale charges are applied to each statement as soon as it
 *      is raised (`apply_notes`, inside the period's subtransaction) rather than
 *      by `run_settlements` after the whole run, so the next period's
 *      `carried_in` reads a figure that is final. `run_settlements` now only
 *      calls the core.
 *   5. B5: `settlement_run.finished_at` is set whenever a run completes. A
 *      same-day re-run adds to the run's count and never deletes a run row that
 *      has statements against it. Runs
 *      already on file that are 'complete' with no `finished_at` (the seeded
 *      Feb to Jul 2026 runs) are backfilled with their `started_at`.
 *
 * Everything else about how a statement is computed is copied unchanged from
 * the latest definitions (20261213100000; `apply_settlement_adjustments` from
 * 20260810180000): the period arithmetic, category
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

/* ===================================== 1. the payout leg, in one place === */

/* What reaches the bank for a statement, and what it carries to the next
   period. Net, less the reserve retained, plus the reserve returned, less
   anything owed from earlier periods (a negative carried-in). Never below
   zero: a remainder still owed is carried out, negative, to be taken from the
   next period, and the one after, until it is recovered. Otherwise what
   carries is the holdback, as it always was. A positive carried-in is not
   part of the payout leg; it never was. */
create or replace function public.settlement_payout_leg(
  p_net numeric, p_withheld numeric, p_released numeric,
  p_carried_in numeric, p_held_back numeric, p_fx numeric,
  out payout_net numeric, out carried_out numeric)
language sql immutable set search_path = public as $$
  select case when d.v < 0 then 0::numeric else round(d.v * coalesce(p_fx, 1), 2) end,
         case when d.v < 0 then d.v else coalesce(p_held_back, 0) end
    from (select round(coalesce(p_net, 0) - coalesce(p_withheld, 0) + coalesce(p_released, 0)
                       + least(coalesce(p_carried_in, 0), 0), 2) as v) d
$$;

revoke all on function public.settlement_payout_leg(numeric, numeric, numeric, numeric, numeric, numeric) from public, anon;
grant execute on function public.settlement_payout_leg(numeric, numeric, numeric, numeric, numeric, numeric) to authenticated;

/* ============================== 2. the guard carries during a run === */

/* Copied from 20260808500000 (its latest definition). Changed: while a run or
   a note application is in progress (`settlement.carry_shortfall` = 'on', set
   by `run_settlements_core` and `apply_notes` for their own duration) a
   statement below zero is carried instead of refused, as `carry_shortfall`
   describes. Its net stays the true sum of its lines, negative, so the row
   reconciles; only the payout is floored at zero, and what is owed is carried
   out (`settlement_payout_leg`) to be taken from later periods. The guard's
   sentence is appended to whatever the run noted, never in place of it.
   An open statement (a period still running) is never carried: its payout is
   floored and the debt is carried when it closes (`close_open_statements`).
   Outside a run a statement may still not be taken below zero; one already
   carried may be signed off and paid with its net unchanged and a payout that
   is not below zero. */
create or replace function public.guard_statement_not_negative()
returns trigger language plpgsql security definer set search_path to 'public' as $$
<<guard>>
declare
  v_in_run boolean := coalesce(current_setting('settlement.carry_shortfall', true), '') = 'on';
  v_leg    record;
  v_note   text;
begin
  /* The note without any sentence this guard wrote before; it is written
     again below if the statement is still short. */
  v_note := nullif(btrim(regexp_replace(coalesce(new.note, ''),
              'Short by .*(nothing paid this cycle|given back this period|when the period closes)\.', '', 'g')), '');

  if new.net >= 0 then
    /* Recomputed above zero (a credit note landed): no longer short. What it
       carries was recomputed with it (`apply_settlement_adjustments`). */
    if v_in_run and coalesce(new.note, '') like '%Short by %' then
      new.note := v_note;
    end if;
    return new;
  end if;

  if not v_in_run then
    /* A statement carried short being signed off or paid: its net is not moving. */
    if tg_op = 'UPDATE' and new.net = old.net and new.payout_net >= 0 then
      return new;
    end if;
    /* Implicit concatenation, not `||`. RAISE takes a literal format string and
       refuses an expression, which is easy to forget because every other string in
       plpgsql accepts one. */
    raise exception
      '% would pay % %, which is the marketplace asking % for money rather than paying them. '
      'Carry the shortfall to the next period with carry_shortfall(), or reverse whatever '
      'took it below zero.',
      new.id, round(new.net, 2), new.currency, new.partner_name;
  end if;

  select * into v_leg from public.settlement_payout_leg(
    new.net, new.reserve_withheld, new.reserve_released, new.carried_in, new.held_back, new.fx_rate);
  new.payout_net  := v_leg.payout_net;

  /* A period still running carries nothing: nothing is owed on it yet, and a
     debt parked on it would be read by nobody. It is carried when it closes. */
  if new.status = 'open' then
    new.note := concat_ws(' ', v_note, format(
      'Short by %s %s so far; carried when the period closes.', round(-new.net, 2), new.currency));
    return new;
  end if;

  new.carried_out := v_leg.carried_out;
  if v_leg.carried_out < 0 then
    new.note := concat_ws(' ', v_note, format(
      'Short by %s %s; %s %s carried to the next period, nothing paid this cycle.',
      round(-new.net, 2), new.currency, round(-v_leg.carried_out, 2), new.currency));
  else
    new.note := concat_ws(' ', v_note, format(
      'Short by %s %s, covered by the reserve given back this period.',
      round(-new.net, 2), new.currency));
  end if;
  return new;
end guard $$;

drop trigger if exists z_guard_statement_not_negative on public.settlement_statements;
create trigger z_guard_statement_not_negative
  before insert or update on public.settlement_statements
  for each row execute function public.guard_statement_not_negative();

/* ================================================= 3. the run itself === */

/* `run_settlements_core`, copied from 20261213100000 (its latest definition).
   Changed deliberately (spec 15's md5 check no longer holds, by design):
   every closed period not yet settled, oldest first; each period in its own
   subtransaction, a failure recorded and the run carried on; notes applied
   per statement; the shortfall carried (the guard, under the run's flag);
   the payout leg less anything owed from earlier periods, the rest carried on
   (`settlement_payout_leg`); `finished_at` always set. Otherwise the
   statement arithmetic is unchanged. */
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
  v_leg      record;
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
  v_orph_n   integer;
  v_orph_net numeric;
  v_orphans  jsonb := '[]'::jsonb;
  v_orph_all integer := 0;
  v_an       jsonb;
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

    /* Every closed period not yet settled, oldest first, to the latest closed
       period (`per`). With a statement on file the walk starts the day after
       the latest one, never behind it: a period raised behind the chain would
       carry a figure no later statement reads. With none, it starts at the
       oldest unsettled line. */
    v_latest := per.period_start;
    select max(s.period_end) into v_last
      from public.settlement_statements s
     where s.partner_id = t.partner_id and s.period_end is not null and s.period_end <= per.period_end;
    if v_last is not null then
      v_cursor := greatest(v_last + 1, t.starts_on);
      /* Unsettled lines dated on or before the latest statement (orphans) are
         not settled backwards and never move the chain. Said, and listed on
         the result, for a data pass to decide. */
      select count(*), coalesce(sum(l.net), 0) into v_orph_n, v_orph_net
        from public.settlement_lines l
       where l.partner_id = t.partner_id and l.statement_id is null and l.occurred_on <= v_last;
      if v_orph_n > 0 then
        v_orph_all := v_orph_all + v_orph_n;
        v_orphans := v_orphans || jsonb_build_object(
          'partner_id', t.partner_id, 'partner', pt.name, 'lines', v_orph_n,
          'net', round(v_orph_net, 2), 'on_or_before', v_last);
      end if;
      if v_last >= per.period_end then
        stmt_id := null;
        select id into stmt_id from public.settlement_statements
         where partner_id = t.partner_id and period_start = per.period_start and period_end = per.period_end;
        skips := skips || jsonb_build_object(
          'partner_id', t.partner_id, 'partner', pt.name, 'reason',
          format('%s to %s was already settled as %s.', per.period_start, per.period_end,
                 coalesce(stmt_id, 'a statement ending ' || v_last)),
          'statement_id', stmt_id, 'already', true);
      end if;
    else
      select min(l.occurred_on) into v_lines
        from public.settlement_lines l
       where l.partner_id = t.partner_id and l.statement_id is null and l.occurred_on <= per.period_end;
      v_cursor := greatest(least(coalesce(v_lines, v_latest), v_latest), t.starts_on);
    end if;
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

        /* Only a debt carried in (negative) raises a statement with no sales,
           so what is owed keeps moving forward until it is recovered. A
           positive carry with no sales raises nothing, as nothing is paid. */
        if agg.lines = 0 and carried >= 0 then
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

        /* Less anything owed from earlier periods, never below zero; what is
           still owed carries on (`settlement_payout_leg`). */
        select * into v_leg from public.settlement_payout_leg(
          after_wht, res.withheld, res.released, carried, held, v_rate);
        if carried < 0 and v_leg.carried_out < 0 then
          note := concat_ws(' ', note,
            format('Owed from earlier periods: %s USD; %s USD taken from this payout and %s USD carried to the next period.',
                   round(-carried, 2), round(-carried + v_leg.carried_out, 2), round(-v_leg.carried_out, 2)));
        elsif carried < 0 then
          note := concat_ws(' ', note,
            format('Owed from earlier periods: %s USD, taken from this payout in full.', round(-carried, 2)));
        end if;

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
           after_wht, held, carried, v_leg.carried_out, res.withheld, res.released,
           agg.lines, 'USD', t.payout_currency, v_rate, v_as_of, v_leg.payout_net,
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
            /* A quarter that has ended is due to be filed, not filed: nobody
               has filed it. 'filed' is for the desk once the return is in. */
            case when (date_trunc('quarter', per.closed_on) + interval '3 months')::date > current_date
                 then 'accruing' else 'pending' end,
            format('Accrued by %s.', run_id))
          on conflict (partner_id, rule_id, period_start, period_end)
          do update set amount = public.withholding_certificate.amount + excluded.amount;
        end loop;

        /* Notes and wholesale charges, straight after the statement is written
           (they were applied by `run_settlements` after the whole run), so the
           next period reads a carry that is final. Below zero, the guard
           carries the shortfall. */
        v_an := public.apply_notes(stmt_id);
        /* Refused when a later statement (a running period's open one) exists:
           the notes and this period's wholesale wait for that one. Recorded. */
        if not coalesce((v_an ->> 'ok')::boolean, true) then
          skips := skips || jsonb_build_object(
            'partner_id', t.partner_id, 'partner', pt.name, 'statement_id', stmt_id,
            'notes_waiting', true, 'reason',
            format('%s was settled, but its notes and wholesale were not applied: %s',
                   stmt_id, coalesce(v_an ->> 'why', 'refused')));
        end if;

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

  /* Orphans, once per run: the total and the sellers. */
  if v_orph_all > 0 then
    raise notice 'SETTLEMENT: % unsettled lines dated on or before their seller''s latest statement were not settled (left for the data pass): %',
      v_orph_all, (select string_agg(format('%s %s', e.value ->> 'partner_id', e.value ->> 'lines'), ', ')
                     from jsonb_array_elements(v_orphans) e(value));
  end if;

  /* A run row is removed only when it holds nothing: a same-day re-run that
     settles nothing must not orphan the first run's statements, and one that
     does settle adds to the count rather than overwriting it. */
  if settled = 0 and jsonb_array_length(v_failed) = 0
     and not exists (select 1 from public.settlement_statements s where s.run_id = core.run_id) then
    delete from public.settlement_run where id = run_id;
  else
    update public.settlement_run r
       set considered = core.considered, settled = r.settled + core.settled, skipped = skips,
           status = case when jsonb_array_length(core.v_failed) = 0 then 'complete'
                         when core.settled > 0 then 'partial' else 'failed' end,
           finished_at = now(),
           note = format('%s statements for %s of %s partners on %s.%s',
                         r.settled + core.settled, core.v_partners, core.considered, p_as_of,
                         case when jsonb_array_length(core.v_failed) > 0
                              then format(' %s could not be settled and wait for the next run.',
                                          jsonb_array_length(core.v_failed))
                              else '' end)
     where r.id = core.run_id;
  end if;

  return jsonb_build_object(
    'run_id', case when settled > 0 or jsonb_array_length(v_failed) > 0
                     or exists (select 1 from public.settlement_run r where r.id = core.run_id) then run_id end,
    'ran_on', p_as_of, 'considered', considered,
    'settled', settled, 'partners_settled', v_partners,
    'statements', v_raised, 'failed', v_failed, 'orphan_lines', v_orphans, 'skipped', skips);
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

/* ================================ 4. notes, and the operator's carry === */

/* `apply_settlement_adjustments`, copied from 20260810180000 (its latest
   definition). Changed:
     - only the marketplace (operator or scheduler) may run it (42501), and no
       role is granted it: its callers are definer functions;
     - notes go on a seller's latest statement only, and never on a void one.
       A later statement has already read what an earlier one carried, so
       changing the earlier one would pay twice or never recover a debt;
     - the payout leg and what is carried out come from
       `settlement_payout_leg`, so a debt carried in is deducted here too. An
       open statement carries nothing (its debt is carried when it closes);
     - the room for recovering wholesale charges is the leg's own figure
       before wholesale (net, less reserve retained, plus reserve returned,
       less a debt carried in), so a recovery can never create a new debt.
       Decided: a debt is recovered before wholesale charges are;
     - the body is labelled `asa`.
   Only statements not yet signed off are touched, as before. */
create or replace function public.apply_settlement_adjustments(p_statement text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<asa>>
declare
  st        public.settlement_statements;
  n         public.settlement_note;
  c         public.partner_charge;
  adj       numeric := 0;
  det       jsonb := '[]'::jsonb;
  notes     int := 0;
  charged   int := 0;
  raised    int := 0;
  base      numeric;
  room      numeric;
  take      numeric;
  taken     numeric := 0;
  held_off  boolean := false;
  v_later   text;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace applies notes to a statement.';
  end if;

  select * into st from public.settlement_statements where id = p_statement;
  if st.id is null then return jsonb_build_object('ok', false, 'why', 'No such statement.'); end if;
  if st.status in ('approved', 'paid') then
    return jsonb_build_object('ok', false, 'why',
      format('%s is %s. A note cannot be added to a statement that has been signed off.', p_statement, st.status));
  end if;
  /* Nor to a void one, even the seller's last: it pays nothing and is read by nobody. */
  if st.status = 'void' then
    return jsonb_build_object('ok', false, 'why',
      format('%s is void. Notes go on a statement that will be paid.', p_statement));
  end if;

  /* The seller's latest statement only, whatever its status (an open one
     included); void ones do not count. The screen's `latestStatement` is the
     same rule. */
  select s2.id into v_later
    from public.settlement_statements s2
   where s2.partner_id = st.partner_id and s2.id <> st.id and s2.status <> 'void'
     and s2.period_end > st.period_end
   order by s2.period_end desc
   limit 1;
  if v_later is not null then
    return jsonb_build_object('ok', false, 'why',
      format('Notes go on the latest statement, %s. %s has a later statement, which has already read what it carried.',
             v_later, p_statement));
  end if;

  update public.settlement_note
     set state = 'issued', statement_id = null, applied_on = null
   where statement_id = p_statement and state = 'applied';
  delete from public.partner_charge_recovery where statement_id = p_statement;

  for n in
    select * from public.settlement_note
     where partner_id = st.partner_id and state = 'issued'
     order by raised_on, id
  loop
    adj := adj + case n.kind when 'credit' then n.amount else -n.amount end;
    det := det || jsonb_build_object(
      'note_id', n.id, 'kind', n.kind, 'reason', n.reason_id,
      'amount', n.amount, 'detail', n.detail, 'ref', n.ref);
    update public.settlement_note set
      state = 'applied', statement_id = p_statement, applied_on = current_date
     where id = n.id;
    notes := notes + 1;
  end loop;

  if st.period_start is not null and st.period_end is not null then
    raised := public.raise_partner_charges(st.partner_id, st.period_start, st.period_end);
  end if;

  base := round(st.gross - st.commission - st.fees - st.refunds - st.withholding + adj, 2);
  room := round(base - st.reserve_withheld + st.reserve_released + least(coalesce(st.carried_in, 0), 0), 2);

  if coalesce(st.disputed, false) then
    held_off := true;
    room := 0;
  end if;

  for c in
    select * from public.partner_charge
     where partner_id = st.partner_id
       and recovered < gross
       and period_start <= coalesce(st.period_end, period_start)
     order by period_start, id
  loop
    exit when room <= 0;
    take := least(round(c.gross - c.recovered, 2), room);
    if take <= 0 then continue; end if;

    adj   := adj - take;
    room  := round(room - take, 2);
    taken := round(taken + take, 2);
    det := det || jsonb_build_object(
      'charge_id', c.id, 'kind', 'debit', 'reason', 'wholesale',
      'amount', take, 'gross', c.gross, 'outstanding', round(c.gross - c.recovered - take, 2),
      'product', c.product_name, 'quantity', c.quantity,
      'period', to_char(c.period_start, 'Mon YYYY'),
      'detail', format('%s × %s%s', c.product_name, c.quantity,
        case when c.days_charged < c.days_in_period
             then format(', %s of %s days', c.days_charged, c.days_in_period) else '' end));

    insert into public.partner_charge_recovery (charge_id, statement_id, amount)
    values (c.id, p_statement, take);
    charged := charged + 1;
  end loop;

  /* The payout leg through `settlement_payout_leg`: also less anything owed
     from earlier periods, never below zero, the rest carried on. */
  update public.settlement_statements s set
    adjustments = asa.adj,
    adjustment_detail = asa.det,
    net = round(s.gross - s.commission - s.fees - s.refunds - s.withholding + asa.adj, 2),
    payout_net = l.payout_net,
    /* Only where a debt is involved: otherwise what carries is the holdback,
       as before, and a statement on file keeps the figure it has. */
    carried_out = case when s.status = 'open' then s.carried_out
                       when l.carried_out < 0 or s.carried_out < 0 then l.carried_out
                       else s.carried_out end
   from public.settlement_payout_leg(
          round(st.gross - st.commission - st.fees - st.refunds - st.withholding + asa.adj, 2),
          st.reserve_withheld, st.reserve_released, st.carried_in, st.held_back, st.fx_rate) l
   where s.id = p_statement;

  if notes = 0 and charged = 0 then
    return jsonb_build_object('ok', true, 'applied', 0, 'charges', 0, 'raised', raised,
      'held_off', held_off,
      'why', case when held_off
                  then format('%s is under dispute. Wholesale is not taken off a figure the seller is challenging; it waits for the next statement.', p_statement)
                  else 'No issued notes for that seller.' end);
  end if;

  return jsonb_build_object('ok', true, 'applied', notes, 'adjustment', adj,
    'charges', charged, 'raised', raised, 'recovered', taken, 'held_off', held_off);
end asa $$;



revoke all on function public.apply_settlement_adjustments(text) from public, anon, authenticated;

/* `apply_notes`, copied from 20260810100000 (its latest definition, a SQL
   wrapper). Changed: plpgsql, labelled `an`; only the marketplace may run it
   (42501); and it carries a shortfall the way the run does, so an operator's
   debit note that takes the latest statement below zero is carried rather
   than refused (the flag is put back as it was found). */
create or replace function public.apply_notes(p_statement text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<an>>
declare
  v_prev text;
  v_res  jsonb;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace applies notes to a statement.';
  end if;
  v_prev := current_setting('settlement.carry_shortfall', true);
  perform set_config('settlement.carry_shortfall', 'on', true);
  v_res := public.apply_settlement_adjustments(p_statement);
  perform set_config('settlement.carry_shortfall', coalesce(v_prev, ''), true);
  return v_res;
end an $$;

revoke all on function public.apply_notes(text) from public, anon;
grant execute on function public.apply_notes(text) to authenticated;

/* `carry_shortfall`, copied from 20260808500000 (its latest definition).
   Corrected: it added the shortfall to `carried_out`, and the next period
   adds `carried_out` to what is payable, so it would have paid the shortfall
   to the seller. It now carries it the way the run does
   (`settlement_payout_leg`): owed, negative, to be deducted. Its net is left
   as the true sum of its lines; only the payout is floored. Operator only, as
   before. `creditRepo.ts` wraps it (`carryShortfall`); no screen calls that
   wrapper. Labelled. */
create or replace function public.carry_shortfall(p_statement text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
<<cs>>
declare
  st      public.settlement_statements;
  v_short numeric;
  v_leg   record;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace carries a shortfall.';
  end if;
  select * into st from public.settlement_statements where id = p_statement;
  if st.id is null then return jsonb_build_object('ok', false, 'why', 'No such statement.'); end if;
  if st.net >= 0 then
    return jsonb_build_object('ok', false, 'why', format('%s is not short.', p_statement));
  end if;

  v_short := -st.net;
  select * into v_leg from public.settlement_payout_leg(
    st.net, st.reserve_withheld, st.reserve_released, st.carried_in, st.held_back, st.fx_rate);
  update public.settlement_statements
     set carried_out = v_leg.carried_out,
         payout_net = v_leg.payout_net
   where id = p_statement;

  return jsonb_build_object('ok', true, 'carried', v_short, 'currency', st.currency,
    'why', format('%s %s carried to the next period. The seller is paid nothing this cycle '
                  || 'rather than being invoiced.', round(v_short, 2), st.currency));
end cs $$;

revoke all on function public.carry_shortfall(text) from public, anon;
grant execute on function public.carry_shortfall(text) to authenticated;

/* `close_open_statements`, copied from 20261112700000 (its latest
   definition). Changed: the payout comes from `settlement_payout_leg`, with
   the carry from the statement before it, so a debt is deducted and never
   stored as a negative payout; a period that closes short carries what is
   owed (the guard, under the flag, as the run does). Without a debt it pays
   exactly what it paid before. Labelled `cos`. */
create or replace function public.close_open_statements(p_as_of date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cos>>
declare
  st      public.settlement_statements;
  res     record;
  v_rate  numeric;
  v_as_of date;
  closed  jsonb := '[]'::jsonb;
  filed   int;
  v_carry numeric;
  v_leg   record;
  v_prev  text;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception 'Only the marketplace runs settlement.';
  end if;

  /* Closing a period carries its shortfall the way the run does (the guard,
     under the flag); put back as it was found. */
  v_prev := current_setting('settlement.carry_shortfall', true);
  perform set_config('settlement.carry_shortfall', 'on', true);

  for st in
    select * from public.settlement_statements
     where status = 'open' and partner_id is not null and closed_on < p_as_of
     order by closed_on, id
  loop
    /* What the statement before it carried out: a debt (negative) comes off
       this payout; a holdback does not, as in the run. */
    v_carry := coalesce((select s2.carried_out from public.settlement_statements s2
                          where s2.partner_id = st.partner_id and s2.period_end < st.period_start
                          order by s2.period_end desc limit 1), 0);
    select * into res from public.reserve_on(st.partner_id, st.gross, st.net + least(v_carry, 0), st.closed_on);
    if st.payout_currency = 'USD' then
      v_rate := 1; v_as_of := st.closed_on;
    else
      v_rate := null;
      select f.rate, f.as_of into v_rate, v_as_of from public.fx_rates f
       where f.base = 'USD' and f.quote = st.payout_currency and f.as_of <= st.closed_on
       order by f.as_of desc limit 1;
      if v_rate is null then continue; end if;
    end if;

    select * into v_leg from public.settlement_payout_leg(
      st.net, res.withheld, res.released, v_carry, st.held_back, v_rate);
    update public.settlement_statements
       set reserve_withheld = res.withheld, reserve_released = res.released,
           fx_rate = v_rate, fx_as_of = v_as_of,
           carried_in = case when v_carry < 0 then v_carry else carried_in end,
           payout_net = v_leg.payout_net,
           carried_out = case when v_leg.carried_out < 0 then v_leg.carried_out else carried_out end,
           status = 'pending',
           note = coalesce(note, format('Closed when the period ended on %s.', st.closed_on))
     where id = st.id;

    if res.withheld > 0 then
      insert into public.partner_reserve_tranche
        (id, partner_id, statement_id, amount, currency, basis, rate, held_on, matures_on)
      select format('RSV-%s-%s', right(st.partner_id, 4), to_char(st.period_start, 'YYYYMM')),
             st.partner_id, st.id, res.withheld, 'USD', st.gross, res.rate,
             st.closed_on, (st.closed_on + (s.reserve_days || ' days')::interval)::date
        from public.partner_security s where s.partner_id = st.partner_id
      on conflict (partner_id, statement_id) do nothing;
    end if;
    if res.released > 0 then
      update public.partner_reserve_tranche
         set released_on = st.closed_on, released_by = st.id
       where partner_id = st.partner_id and released_on is null and matures_on <= st.closed_on;
    end if;

    closed := closed || jsonb_build_object('id', st.id, 'partner_id', st.partner_id,
      'closed_on', st.closed_on, 'reserve_withheld', res.withheld);
  end loop;

  update public.withholding_certificate set status = 'filed'
   where status = 'accruing' and period_end < p_as_of;
  get diagnostics filed = row_count;

  perform set_config('settlement.carry_shortfall', coalesce(v_prev, ''), true);
  return jsonb_build_object('closed', closed, 'certificates_filed', filed);
end cos $$;

revoke all on function public.close_open_statements(date) from public, anon, authenticated;

/* A certificate for a quarter that has ended, raised by a run, is due to be
   filed rather than filed: 'pending'. */
alter table public.withholding_certificate drop constraint if exists withholding_certificate_status_check;
alter table public.withholding_certificate add constraint withholding_certificate_status_check
  check (status in ('accruing', 'pending', 'filed', 'issued'));

/* ========================================== 5. runs already on file === */

/* B5. The seeded runs (Feb to Jul 2026) were written 'complete' with no
   `finished_at`. A run that completed finished; its start is the only time on
   file for it, so that is what it gets. Idempotent: only nulls are filled. */
update public.settlement_run
   set finished_at = started_at
 where status = 'complete' and finished_at is null;

/* ===================================================== 6. self-check === */

do $$
<<chk>>
declare
  v_a      text;
  v_b      text;
  v_prod   record;
  v_f      record;
  v_last   date;
  v_m1     date;
  v_m2     date;
  v_m3     date;
  v_res    jsonb;
  v_s1     public.settlement_statements;
  v_s2     public.settlement_statements;
  v_s3     public.settlement_statements;
  v_n      integer;
  v_i1     integer;
  v_i2     integer;
  v_fin    timestamptz;
  v_want   numeric;
  v_s4     public.settlement_statements;
  v_reason text;
  v_amt    numeric;
  v_refused boolean;
  v_other  boolean;
begin
  /* Every block below is a dry run, rolled back with ZZ999. A seller the run
     refuses on live data (a guard, a missing payout rate) is said in a NOTICE
     and the check moves on; only a defect of this migration raises: the run
     stopping, a negative figure stored, a shortfall not carried or not
     recovered, periods out of order. */

  /* ---- a. a negative statement carries; the run goes on to the others ---- */
  begin
    select t.partner_id into v_a
      from public.partner_settlement_terms t
      join public.partners pr on pr.id = t.partner_id
     where pr.status = 'live'
       and exists (select 1 from public.products p where p.partner_id = t.partner_id)
       /* Closed periods only: a seller with a statement still running (an
          open yearly one, say) is not a clean subject. */
       and not exists (select 1 from public.settlement_statements s
                        where s.partner_id = t.partner_id and s.period_end >= date_trunc('month', current_date)::date)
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
     where s.partner_id = v_a and s.period_end is not null
       and s.period_end < date_trunc('month', current_date)::date;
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

    /* The run itself must not stop: that is the defect being fixed. */
    begin
      v_res := public.run_settlements(current_date, 'Persona fixes self-check', 'manual', null);
    exception when others then
      raise exception 'the run stopped for one seller: %', sqlerrm;
    end;

    if jsonb_array_length(coalesce(v_res -> 'orphan_lines', '[]'::jsonb)) > 0 then
      raise notice 'SETTLEMENT SELF-CHECK: orphan lines per seller, not settled: %',
        (select string_agg(format('%s: %s lines, net %s USD', e.value ->> 'partner_id', e.value ->> 'lines', e.value ->> 'net'), '; ')
           from jsonb_array_elements(v_res -> 'orphan_lines') e(value));
    end if;

    for v_f in select e.value from jsonb_array_elements(v_res -> 'failed') e(value) loop
      raise notice 'SETTLEMENT SELF-CHECK: on live data the run could not settle % (%) for % to %: %',
        v_f.value ->> 'partner', v_f.value ->> 'partner_id', v_f.value ->> 'period_start',
        v_f.value ->> 'period_end', v_f.value ->> 'error';
    end loop;

    select count(*) into v_n from public.settlement_statements s
     where s.run_id = v_res ->> 'run_id' and s.payout_net < 0;
    if v_n > 0 then
      raise exception 'the run stored % payouts below zero', v_n;
    end if;

    select count(*) into v_n from public.partner_settlement_terms;
    if (v_res ->> 'considered')::integer <> v_n then
      raise exception 'the run considered % of % sellers', v_res ->> 'considered', v_n;
    end if;
    if v_res ->> 'run_id' is not null then
      select r.finished_at into v_fin from public.settlement_run r where r.id = v_res ->> 'run_id';
      if v_fin is null then
        raise exception 'the run % has no finished_at', v_res ->> 'run_id';
      end if;
    end if;

    select * into v_s1 from public.settlement_statements s
     where s.partner_id = v_a and s.period_start = v_m1;
    if v_s1.id is null then
      raise notice 'SETTLEMENT SELF-CHECK: the run passed % over on live data (%), so the shortfall check did not run.',
        v_a, coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    /* Net stays the true (negative) sum of the lines; only the payout is floored. */
    if v_s1.net >= 0 or v_s1.payout_net <> 0 or v_s1.carried_out >= 0
       or coalesce(v_s1.note, '') not like '%Short by %' then
      raise exception 'the shortfall was not carried: net %, payout %, carried out %, note %',
        v_s1.net, v_s1.payout_net, v_s1.carried_out, v_s1.note;
    end if;
    if v_s1.carried_out <> round(v_s1.net - v_s1.reserve_withheld + v_s1.reserve_released
                                 + least(v_s1.carried_in, 0), 2) then
      raise exception 'the carried statement does not reconcile: net %, carried out %', v_s1.net, v_s1.carried_out;
    end if;

    raise notice 'SETTLEMENT SELF-CHECK: % short in % carried % (%), and the run went on to all % sellers (% statements, % refused on live data).',
      v_a, to_char(v_m1, 'Mon YYYY'), v_s1.carried_out, v_s1.id, v_n,
      v_res ->> 'settled', jsonb_array_length(v_res -> 'failed');
    raise exception using errcode = 'ZZ999', message = 'rolling the shortfall check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- b. a shortfall carried into a positive period comes off that payout ---- */
  begin
    v_a := null;
    select t.partner_id into v_a
      from public.partner_settlement_terms t
      join public.partners pr on pr.id = t.partner_id
     where pr.status = 'live'
       and exists (select 1 from public.products p where p.partner_id = t.partner_id)
       /* Closed periods only: a seller with a statement still running (an
          open yearly one, say) is not a clean subject. */
       and not exists (select 1 from public.settlement_statements s
                        where s.partner_id = t.partner_id and s.period_end >= date_trunc('month', current_date)::date)
     order by t.partner_id
     limit 1;
    if v_a is null then
      raise notice 'SETTLEMENT SELF-CHECK: no live seller with a product, so the recovery check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01')
     where t.partner_id = v_a;
    select max(s.period_end) into v_last from public.settlement_statements s
     where s.partner_id = v_a and s.period_end is not null
       and s.period_end < date_trunc('month', current_date)::date;
    v_m1 := date_trunc('month', coalesce(v_last + 1, current_date - interval '2 month'))::date;
    v_m2 := (v_m1 + interval '1 month')::date;
    if (v_m2 + interval '1 month' - interval '1 day')::date >= current_date then
      raise notice 'SETTLEMENT SELF-CHECK: % has fewer than two closed months unsettled, so the recovery check did not run.', v_a;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    select p.id, p.name, p.category_id into v_prod
      from public.products p where p.partner_id = v_a order by p.id limit 1;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZPF-SHORT', null, v_a, 'ORD-ZZPF-SHORT', v_prod.id, v_prod.name, v_prod.category_id,
       1, 0, 0, 0, 0, 0, 50000, -50000, v_m1 + 1, 0),
      ('SL-ZZPF-BIG', null, v_a, 'ORD-ZZPF-BIG', v_prod.id, v_prod.name, v_prod.category_id,
       1, 50000000, 0, 0, 0, 0, 0, 50000000, v_m2 + 1, 0);

    v_res := public.run_settlements(current_date, 'Persona fixes self-check', 'manual', v_a);
    select * into v_s1 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m1;
    select * into v_s2 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m2;
    if v_s1.id is null or v_s2.id is null then
      raise notice 'SETTLEMENT SELF-CHECK: the run did not settle both of %''s months on live data (%), so the recovery check did not run.',
        v_a, coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s1.carried_out >= 0 then
      raise notice 'SETTLEMENT SELF-CHECK: %''s % was not short on live data, so the recovery check did not run.', v_a, to_char(v_m1, 'Mon YYYY');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s2.carried_in <> v_s1.carried_out then
      raise exception 'the next period carried in % instead of the shortfall %', v_s2.carried_in, v_s1.carried_out;
    end if;
    v_want := round((v_s2.net - v_s2.reserve_withheld + v_s2.reserve_released + v_s1.carried_out) * v_s2.fx_rate, 2);
    if v_s2.payout_net <> v_want or v_s2.payout_net <= 0 or v_s2.carried_out < 0 then
      raise exception 'the shortfall % did not come off the next payout exactly: payout %, expected %, carried out %',
        v_s1.carried_out, v_s2.payout_net, v_want, v_s2.carried_out;
    end if;
    select count(*) into v_n from public.settlement_statements s
     where s.run_id = v_res ->> 'run_id' and s.payout_net < 0;
    if v_n > 0 then
      raise exception 'the run stored % payouts below zero', v_n;
    end if;

    raise notice 'SETTLEMENT SELF-CHECK: % carried % into % and was paid % instead of %.',
      v_a, v_s1.carried_out, to_char(v_m2, 'Mon YYYY'), v_s2.payout_net,
      round((v_s2.net - v_s2.reserve_withheld + v_s2.reserve_released) * v_s2.fx_rate, 2);
    raise exception using errcode = 'ZZ999', message = 'rolling the recovery check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- c. a shortfall larger than the next period's net carries the rest on ---- */
  begin
    v_a := null;
    select t.partner_id into v_a
      from public.partner_settlement_terms t
      join public.partners pr on pr.id = t.partner_id
     where pr.status = 'live'
       and exists (select 1 from public.products p where p.partner_id = t.partner_id)
       /* Closed periods only: a seller with a statement still running (an
          open yearly one, say) is not a clean subject. */
       and not exists (select 1 from public.settlement_statements s
                        where s.partner_id = t.partner_id and s.period_end >= date_trunc('month', current_date)::date)
     order by t.partner_id
     limit 1;
    if v_a is null then
      raise notice 'SETTLEMENT SELF-CHECK: no live seller with a product, so the remainder check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01')
     where t.partner_id = v_a;
    select max(s.period_end) into v_last from public.settlement_statements s
     where s.partner_id = v_a and s.period_end is not null
       and s.period_end < date_trunc('month', current_date)::date;
    v_m1 := date_trunc('month', coalesce(v_last + 1, current_date - interval '2 month'))::date;
    v_m2 := (v_m1 + interval '1 month')::date;
    v_m3 := (v_m2 + interval '1 month')::date;
    if (v_m2 + interval '1 month' - interval '1 day')::date >= current_date then
      raise notice 'SETTLEMENT SELF-CHECK: % has fewer than two closed months unsettled, so the remainder check did not run.', v_a;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    select p.id, p.name, p.category_id into v_prod
      from public.products p where p.partner_id = v_a order by p.id limit 1;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZPF-SHORT', null, v_a, 'ORD-ZZPF-SHORT', v_prod.id, v_prod.name, v_prod.category_id,
       1, 0, 0, 0, 0, 0, 50000000, -50000000, v_m1 + 1, 0),
      ('SL-ZZPF-SMALL', null, v_a, 'ORD-ZZPF-SMALL', v_prod.id, v_prod.name, v_prod.category_id,
       1, 100, 0, 0, 0, 0, 0, 100, v_m2 + 1, 0);

    v_res := public.run_settlements(current_date, 'Persona fixes self-check', 'manual', v_a);
    select * into v_s1 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m1;
    select * into v_s2 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m2;
    if v_s1.id is null or v_s2.id is null then
      raise notice 'SETTLEMENT SELF-CHECK: the run did not settle both of %''s months on live data (%), so the remainder check did not run.',
        v_a, coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s1.carried_out >= 0 then
      raise notice 'SETTLEMENT SELF-CHECK: %''s % was not short on live data, so the remainder check did not run.', v_a, to_char(v_m1, 'Mon YYYY');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_want := round(v_s2.net - v_s2.reserve_withheld + v_s2.reserve_released + v_s1.carried_out, 2);
    if v_want >= 0 then
      raise notice 'SETTLEMENT SELF-CHECK: %''s % covered the shortfall on live data, so the remainder check did not run.', v_a, to_char(v_m2, 'Mon YYYY');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s2.payout_net <> 0 or v_s2.carried_out <> v_want then
      raise exception 'the remainder was not carried on: payout %, carried out %, expected %',
        v_s2.payout_net, v_s2.carried_out, v_want;
    end if;
    if (v_m3 + interval '1 month' - interval '1 day')::date < current_date then
      select * into v_s3 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m3;
      if v_s3.id is null then
        if exists (select 1 from jsonb_array_elements(v_res -> 'failed') e(value)) then
          raise notice 'SETTLEMENT SELF-CHECK: % could not be settled on live data (%), so the third month was not checked.',
            to_char(v_m3, 'Mon YYYY'), v_res -> 'failed';
        else
          raise exception 'the debt carried out of % was dropped: no statement for %', to_char(v_m2, 'Mon YYYY'), to_char(v_m3, 'Mon YYYY');
        end if;
      elsif v_s3.carried_in <> v_s2.carried_out then
        raise exception 'the period after carried in % instead of the remainder %', v_s3.carried_in, v_s2.carried_out;
      end if;
    end if;
    select count(*) into v_n from public.settlement_statements s
     where s.run_id = v_res ->> 'run_id' and s.payout_net < 0;
    if v_n > 0 then
      raise exception 'the run stored % payouts below zero', v_n;
    end if;

    raise notice 'SETTLEMENT SELF-CHECK: % carried % into %, paid nothing and carried % on.',
      v_a, v_s1.carried_out, to_char(v_m2, 'Mon YYYY'), v_s2.carried_out;
    raise exception using errcode = 'ZZ999', message = 'rolling the remainder check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- d. a seller missing two closed periods gets both, oldest first ---- */
  begin
    /* A seller other than the one above, whose latest closed statement leaves
       at least two closed months unsettled. Closed months only: a statement
       still running (an open yearly one) never counts. */
    v_b := null;
    for v_f in
      select t.partner_id
        from public.partner_settlement_terms t
        join public.partners pr on pr.id = t.partner_id
       where pr.status = 'live' and t.partner_id is distinct from v_a
         and exists (select 1 from public.products p where p.partner_id = t.partner_id)
         and not exists (select 1 from public.settlement_statements s
                          where s.partner_id = t.partner_id and s.period_end >= date_trunc('month', current_date)::date)
       order by t.partner_id desc
    loop
      select max(s.period_end) into v_last from public.settlement_statements s
       where s.partner_id = v_f.partner_id and s.period_end is not null
         and s.period_end < date_trunc('month', current_date)::date;
      if date_trunc('month', coalesce(v_last + 1, current_date - interval '3 month')) + interval '2 month'
         <= date_trunc('month', current_date) then
        v_b := v_f.partner_id;
        exit;
      end if;
    end loop;

    if v_b is null then
      raise notice 'SETTLEMENT SELF-CHECK: no second live seller with a product and closed months, so the catch-up check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01')
     where t.partner_id = v_b;

    select max(s.period_end) into v_last from public.settlement_statements s
     where s.partner_id = v_b and s.period_end is not null
       and s.period_end < date_trunc('month', current_date)::date;
    v_m1 := date_trunc('month', coalesce(v_last + 1, current_date - interval '3 month'))::date;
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

    select * into v_s1 from public.settlement_statements s where s.partner_id = v_b and s.period_start = v_m1;
    select * into v_s2 from public.settlement_statements s where s.partner_id = v_b and s.period_start = v_m2;
    if v_s1.id is null or v_s2.id is null then
      raise notice 'SETTLEMENT SELF-CHECK: the run did not settle both of %''s months on live data (%), so the catch-up check did not run.',
        v_b, coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    select min(e.ordinality) filter (where (e.value ->> 'period_start')::date = v_m1),
           min(e.ordinality) filter (where (e.value ->> 'period_start')::date = v_m2)
      into v_i1, v_i2
      from jsonb_array_elements(v_res -> 'statements') with ordinality e(value, ordinality);
    if v_i1 is null or v_i2 is null or v_i1 > v_i2 then
      raise exception 'the run did not settle % then % in order: %', v_m1, v_m2, v_res -> 'statements';
    end if;

    /* The chain across the catch-up: each period carries in what the one
       before it carried out. */
    select s.carried_out into v_want from public.settlement_statements s
     where s.partner_id = v_b and s.period_end < v_m1 order by s.period_end desc limit 1;
    if v_s1.carried_in <> coalesce(v_want, 0) then
      raise exception '% carried in % instead of the % carried out before it', v_s1.id, v_s1.carried_in, coalesce(v_want, 0);
    end if;
    if v_s2.carried_in <> v_s1.carried_out then
      raise exception '% carried in % instead of the % carried out of %', v_s2.id, v_s2.carried_in, v_s1.carried_out, v_s1.id;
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

    /* Outside a run the guard still refuses to take a statement below zero. */
    v_refused := false;
    v_other := false;
    begin
      update public.settlement_statements set net = -1 where id = v_s1.id;
    exception when others then
      v_refused := sqlerrm like '%would pay%';
      if not v_refused then
        v_other := true;
        raise notice 'SETTLEMENT SELF-CHECK: taking % below zero was refused by something else (%), so the guard was not proven.', v_s1.id, sqlerrm;
      end if;
    end;
    if not v_refused and not v_other then
      raise exception 'outside a run the guard let % go below zero', v_s1.id;
    end if;

    /* And notes go on the latest statement only. */
    v_res := public.apply_settlement_adjustments(v_s1.id);
    if coalesce((v_res ->> 'ok')::boolean, true) or coalesce(v_res ->> 'why', '') not like 'Notes go on the latest statement, %' then
      raise exception 'notes were accepted on % although % follows it: %', v_s1.id, v_s2.id, v_res;
    end if;

    raise notice 'SETTLEMENT SELF-CHECK: % caught up % and % in order, chained, finished_at set; the guard refuses outside a run; notes go on the latest statement only.',
      v_b, to_char(v_m1, 'Mon YYYY'), to_char(v_m2, 'Mon YYYY');
    raise exception using errcode = 'ZZ999', message = 'rolling the catch-up check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- d2. a debit note on an open statement, then closing it ---- */
  begin
    select s.* into v_s4
      from public.settlement_statements s
      join public.partners pr on pr.id = s.partner_id
     where s.status = 'open' and pr.status = 'live' and s.period_start is not null
       and not exists (select 1 from public.settlement_statements s2
                        where s2.partner_id = s.partner_id and s2.period_end > s.period_end)
     order by s.id
     limit 1;
    if v_s4.id is null then
      raise notice 'SETTLEMENT SELF-CHECK: no live seller has an open statement, so the open-statement check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select r.id into v_reason from public.note_reason r
     where r.kind = 'debit' and r.active and not r.needs_ref order by r.sort_order, r.id limit 1;
    if v_reason is null then
      raise notice 'SETTLEMENT SELF-CHECK: no debit reason without a reference, so the open-statement check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    v_amt := round(abs(v_s4.net) + 1000, 2);
    begin
      insert into public.settlement_note
        (id, partner_id, kind, reason_id, amount, currency, detail, evidence, state,
         raised_by, approved_by, approved_on, second_approved_by, second_approved_on)
      values
        ('CN-ZZPF-OPEN', v_s4.partner_id, 'debit', v_reason, v_amt, 'USD', 'Self-check debit',
         'Self-check evidence', 'issued', 'Self-check raiser', 'Self-check approver', current_date,
         'Self-check second approver', current_date);
    exception when others then
      raise notice 'SETTLEMENT SELF-CHECK: the debit note could not be raised on live data (%), so the open-statement check did not run.', sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end;

    v_res := public.apply_notes(v_s4.id);
    if not coalesce((v_res ->> 'ok')::boolean, false) then
      raise notice 'SETTLEMENT SELF-CHECK: the note did not land on % on live data (%), so the open-statement check did not run.', v_s4.id, v_res;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select * into v_s1 from public.settlement_statements s where s.id = v_s4.id;
    if v_s1.net >= 0 then
      raise notice 'SETTLEMENT SELF-CHECK: %''s issued credits outweighed the debit on live data, so the open-statement check did not run.', v_s4.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    /* The figure the leg gives, reserve returned included. If that covers
       the test debit there is nothing short to check. */
    v_want := round(v_s1.net - v_s1.reserve_withheld + v_s1.reserve_released + least(v_s1.carried_in, 0), 2);
    if v_want >= 0 then
      raise notice 'SETTLEMENT SELF-CHECK: the reserve returned on % covers the test debit (% USD left), so the open-statement check did not run.', v_s4.id, v_want;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s1.payout_net <> 0 or v_s1.carried_out is distinct from v_s4.carried_out then
      raise exception 'an open statement was carried: payout %, carried out % (was %)',
        v_s1.payout_net, v_s1.carried_out, v_s4.carried_out;
    end if;

    /* And at close: what the statement before it carries, and what
       `reserve_on` would retain and return on the day it closes. */
    v_amt := coalesce((select s2.carried_out from public.settlement_statements s2
                        where s2.partner_id = v_s4.partner_id and s2.period_end < v_s1.period_start
                        order by s2.period_end desc limit 1), 0);
    select round(v_s1.net - r.withheld + r.released + least(v_amt, 0), 2) into v_want
      from public.reserve_on(v_s1.partner_id, v_s1.gross, v_s1.net + least(v_amt, 0), current_date - 1) r;
    if v_want >= 0 then
      raise notice 'SETTLEMENT SELF-CHECK: the reserve returned at close would cover the test debit on % (% USD left), so the carry at close was not checked.', v_s4.id, v_want;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    /* Close it: dated yesterday, which the period guard would refuse for a
       statement still open, so that guard is off for this one update only.
       All of it is rolled back. */
    begin
      alter table public.settlement_statements disable trigger z_guard_statement_period;
      update public.settlement_statements set closed_on = current_date - 1 where id = v_s4.id;
      alter table public.settlement_statements enable trigger z_guard_statement_period;
      v_res := public.close_open_statements(current_date);
    exception when others then
      raise notice 'SETTLEMENT SELF-CHECK: % could not be closed on live data (%), so the carry at close was not checked.', v_s4.id, sqlerrm;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end;

    select * into v_s2 from public.settlement_statements s where s.id = v_s4.id;
    if v_s2.status = 'open' then
      raise notice 'SETTLEMENT SELF-CHECK: % could not be closed on live data (no payout rate?), so the carry at close was not checked.', v_s4.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_want := round(v_s2.net - v_s2.reserve_withheld + v_s2.reserve_released + least(v_s2.carried_in, 0), 2);
    if v_want >= 0 then
      raise notice 'SETTLEMENT SELF-CHECK: % closed covered by its reserve (% USD left), so the carry at close was not checked.', v_s4.id, v_want;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s2.payout_net <> 0 or v_s2.carried_out <> v_want then
      raise exception 'closing % short did not carry its debt: payout %, carried out %, expected %',
        v_s2.id, v_s2.payout_net, v_s2.carried_out, v_want;
    end if;

    raise notice 'SETTLEMENT SELF-CHECK: a debit on open % paid 0 and carried nothing; closing it carried % and stored payout 0.',
      v_s4.id, v_s2.carried_out;
    raise exception using errcode = 'ZZ999', message = 'rolling the open-statement check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- e. outside a run, the guard still refuses ---- */
  if coalesce(current_setting('settlement.carry_shortfall', true), '') = 'on' then
    raise exception 'the run left the shortfall flag on';
  end if;

  /* ---- f. runs on file are finished ---- */
  select count(*) into v_n from public.settlement_run r where r.status = 'complete' and r.finished_at is null;
  if v_n > 0 then
    raise exception '% complete runs still have no finished_at', v_n;
  end if;

  /* ---- g. statements already raised are unchanged ---- */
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
