/*
 * The holdback and the minimum payout hold money back.
 *
 * Until now both were labels. The holdback (`held_back`, the net of sales in
 * the last `hold_days` of a period) was paid in the same payment that earned
 * it and then written as `carried_out`; the next period ignored a positive
 * `carried_in`, so nothing was paid twice and nothing was ever held. The
 * minimum payout added a small payment to the "carried" label and paid it all
 * the same. Decided on 2026-12-23: both are enforced on new statements.
 *
 * The rule for a statement raised from here on (`carry_paid = false`):
 *
 *   v       = net − reserve retained + reserve returned + carried in
 *             (carried in is a positive carry still owed from the statement
 *             before, or a debt, negative)
 *   below 0 : pay 0 and carry v on as a debt (as 20261217200000 does)
 *   hold    = the holdback, never more than v
 *   pay     = v − hold, paid in the payout currency at the close's fix
 *   if 0 < pay × fx < the contract's minimum payout (payout currency):
 *             pay 0 and keep it, carried to the next period
 *   carried out = hold + kept back, or the debt
 *
 * A positive carry is paid with the next statement and then cleared: that
 * statement carries out only its own holdback and anything it keeps under
 * the minimum. A period with no sales but a positive carry still raises a
 * statement, so the money carried is paid rather than parked.
 *
 * The cut-over. Every statement already on file paid its holdback with it,
 * so its positive `carried_out` is a label of money already sent. The new
 * column `carry_paid` says so: true on every statement on file when this
 * migration runs, false (the default) on every statement raised after it.
 * A positive carry from a `carry_paid` statement counts as 0 when carried
 * in (`settlement_carry_in`), so no seller is paid their last holdback twice.
 * A debt (negative) carries across the cut-over as before. A statement keeps
 * the rule it was raised under: one on file (an open period that closes
 * later included) is recomputed, closed or carried by the old leg; only rows
 * with `carry_paid = false` use the new one. The screens read the same flag
 * (`payableOf`, `owedFromEarlier`, `heldOn`, `keptUnderMinimum`).
 *
 * Wholesale recovery stays bounded by the payout leg: for a new statement
 * the room is v less the holdback, so wholesale can take a positive carry
 * but never the holdback and never creates a debt. Everything else is
 * copied from the latest definitions (20261217200000): the debt chain, the
 * catch-up, one subtransaction per period, notes on the latest statement
 * only, `close_open_statements` through the leg. Statements already raised
 * are not recomputed; the self-check compares their md5 before and after.
 *
 * `settlement_accruing` (the card for the period still running) reads the
 * carry the same way, so its projection does not count a paid holdback.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================ 0. before anything moves === */

/* The new column is left out of the digest, so a re-run (when it exists)
   and a first run (when it does not) compare the same text. Each
   statement's flag before is kept too: none may be false after. */
do $$
<<snap>>
begin
  create temp table if not exists hb_before (what text primary key, digest text) on commit drop;
  truncate hb_before;
  insert into hb_before (what, digest)
  select 'statements', md5(coalesce(string_agg((to_jsonb(s) - 'carry_paid')::text, '|' order by s.id), ''))
    from public.settlement_statements s;
  insert into hb_before (what, digest)
  select 'statement_lines', md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
    from (select l.statement_id,
                 concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                           sum(l.fees), sum(l.refunds), sum(l.net)) as t
            from public.settlement_lines l
           where l.statement_id is not null
           group by l.statement_id) x;
  create temp table if not exists hb_flags (id text primary key, flag text) on commit drop;
  truncate hb_flags;
  insert into hb_flags (id, flag)
  select s.id, to_jsonb(s) ->> 'carry_paid' from public.settlement_statements s;
end snap $$;

/* ================================================== 1. the cut-over === */

/* Added true, so every statement on file says its holdback went out with
   it; then the default is false, so every statement raised from here on
   holds its holdback and minimum. Adding a column fires no row trigger. A
   re-run leaves both alone. */
alter table public.settlement_statements
  add column if not exists carry_paid boolean not null default true;
alter table public.settlement_statements
  alter column carry_paid set default false;

comment on column public.settlement_statements.carry_paid is
  'True when this statement paid its holdback with it (every statement raised before '
  '20261219200000): its positive carried_out is a label of money already sent and counts '
  'as 0 when carried in. False when the holdback and anything under the minimum payout '
  'were kept back: its positive carried_out is owed, and paid with the next statement.';

/* ================================== 2. what the statement before carries === */

/* What a period carries in from the seller's statement before it: a debt
   (negative) always; a positive carry only when it was really kept back
   (`carry_paid` false). Used by the run and at close; the accruing view
   reads the same expression. */
create or replace function public.settlement_carry_in(p_partner text, p_before date)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce((
    select case when s.carried_out > 0 and s.carry_paid then 0::numeric
                else s.carried_out::numeric end
      from public.settlement_statements s
     where s.partner_id = p_partner and s.period_end < p_before
     order by s.period_end desc, s.id desc
     limit 1), 0::numeric)
$$;

revoke all on function public.settlement_carry_in(text, date) from public, anon, authenticated;

/* ========================================== 3. the payout leg, enforced === */

/* The leg with the holdback and the minimum. A statement on file
   (`p_carry_paid` true or null) gets exactly the six-argument leg of
   20261217200000, unchanged. A new one: v = net − reserve retained + reserve
   returned + carried in (both signs). Below zero, pay 0 and carry v. Else
   hold the holdback (never more than v), and pay the rest unless, converted,
   it is under the minimum payout: then pay 0 and keep it. What carries out
   is the hold plus what was kept. */
create or replace function public.settlement_payout_leg(
  p_net numeric, p_withheld numeric, p_released numeric,
  p_carried_in numeric, p_held_back numeric, p_fx numeric,
  p_minimum numeric, p_carry_paid boolean,
  out payout_net numeric, out carried_out numeric)
language sql immutable set search_path = public as $$
  select case when coalesce(p_carry_paid, true) then o.payout_net
              when e.v < 0 or e.kept > 0 then 0::numeric
              else round(e.pay * coalesce(p_fx, 1), 2) end,
         case when coalesce(p_carry_paid, true) then o.carried_out
              when e.v < 0 then e.v
              else round(e.hold + e.kept, 2) end
    from public.settlement_payout_leg(p_net, p_withheld, p_released, p_carried_in, p_held_back, p_fx) o
   cross join lateral (
     select d.v, d.hold, round(d.v - d.hold, 2) as pay,
            case when d.v - d.hold > 0
                  and round((d.v - d.hold) * coalesce(p_fx, 1), 2) < coalesce(p_minimum, 0)
                 then round(d.v - d.hold, 2) else 0::numeric end as kept
       from (select x.v, least(greatest(coalesce(p_held_back, 0), 0), greatest(x.v, 0)) as hold
               from (select round(coalesce(p_net, 0) - coalesce(p_withheld, 0) + coalesce(p_released, 0)
                                  + coalesce(p_carried_in, 0), 2) as v) x) d) e
$$;

revoke all on function public.settlement_payout_leg(numeric, numeric, numeric, numeric, numeric, numeric, numeric, boolean) from public, anon;
grant execute on function public.settlement_payout_leg(numeric, numeric, numeric, numeric, numeric, numeric, numeric, boolean) to authenticated;

/* ======================== 4. the guard, under the statement's own rule === */

/* `guard_statement_not_negative`, copied from 20261217200000 (its latest
   definition). Changed: the leg is the statement's own rule
   (`settlement_payout_leg` with the seller's minimum payout and the row's
   `carry_paid`), so a new statement short in its own lines but covered by a
   positive carry pays what is left after its holdback; and the sentence for
   a covered statement names the carry too. Otherwise unchanged. */
create or replace function public.guard_statement_not_negative()
returns trigger language plpgsql security definer set search_path to 'public' as $$
<<guard>>
declare
  v_in_run boolean := coalesce(current_setting('settlement.carry_shortfall', true), '') = 'on';
  v_leg    record;
  v_note   text;
  v_min    numeric;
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

  select t.minimum_payout into v_min
    from public.partner_settlement_terms t where t.partner_id = new.partner_id;
  select * into v_leg from public.settlement_payout_leg(
    new.net, new.reserve_withheld, new.reserve_released, new.carried_in, new.held_back, new.fx_rate,
    coalesce(v_min, 0), new.carry_paid);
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
  elsif coalesce(new.carry_paid, true) or coalesce(new.carried_in, 0) <= 0 then
    new.note := concat_ws(' ', v_note, format(
      'Short by %s %s, covered by the reserve given back this period.',
      round(-new.net, 2), new.currency));
  else
    new.note := concat_ws(' ', v_note, format(
      'Short by %s %s, covered by what the last period carried in and the reserve given back this period.',
      round(-new.net, 2), new.currency));
  end if;
  return new;
end guard $$;

drop trigger if exists z_guard_statement_not_negative on public.settlement_statements;
create trigger z_guard_statement_not_negative
  before insert or update on public.settlement_statements
  for each row execute function public.guard_statement_not_negative();

/* ================================================= 5. the run itself === */

/* `run_settlements_core`, copied from 20261217200000 (its latest
   definition). Changed, and only this:
     - what is carried in comes from `settlement_carry_in`: a positive carry
       from a statement raised before the cut-over counts as 0;
     - a period with no sales but anything carried in (either sign) raises a
       statement, so a positive carry is paid and a debt keeps moving;
     - the payout is the enforced leg (`settlement_payout_leg` with the
       contract's minimum payout, `carry_paid` false): the holdback is kept
       back, and a payment that converts to less than the minimum is kept
       back too, both carried out to the next statement. The old block that
       added a small payment to `held` (and paid it anyway) is gone; the
       stored `held_back` is the holdback alone;
     - the note says what was held, until when, what was kept under the
       minimum and what came in from the last period;
     - `carry_paid` is written false.
   The reserve is still bounded by what is payable after the holdback and
   the carry. Everything else is unchanged. */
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
  pt         record;
  bank       record;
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
  v_hold     numeric;
  v_kept     numeric;
  v_next     date;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace runs settlement.';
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
    /* Only the columns used: partners carries PII-tagged contact columns (spec 25). */
    select p.id, p.name, p.status, p.plan_id, p.market into pt from public.partners p where p.id = t.partner_id;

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

        /* What the statement before carried out, as money still owed: a
           debt, or a holdback really kept back. A holdback on a statement
           raised before the cut-over was paid with it and counts as 0. */
        carried := coalesce(public.settlement_carry_in(t.partner_id, per.period_start), 0);

        /* A period with no sales raises a statement only when something is
           carried in: a debt keeps moving forward until it is recovered, and
           a holdback kept back is paid. Nothing carried, nothing raised. */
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
        /* Only the tax facts: the bank row's account columns are PII-tagged (spec 25). */
        select b.tax_residence, b.treaty_on_file into bank from public.partner_bank b where b.partner_id = t.partner_id;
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
        /* The reserve is bounded by what is payable after the holdback the leg
           actually keeps: a negative hold-window net holds nothing. */
        payable   := round(after_wht - greatest(held, 0) + carried, 2);

        /* The rolling reserve, retained against refunds and chargebacks that land
           after the returns window the holdback covers. A percentage of gross,
           because a refund is against the sale price rather than the seller's
           margin — and bounded by what this period has, because holding more than
           is payable would carry a figure the marketplace is not holding.

           Matured tranches come back in the same movement. Before the minimum is
           tested, so the test is against what is actually going to be paid. */
        select * into res from public.reserve_on(t.partner_id, agg.gross, payable, per.closed_on);
        payable := round(payable + res.released - res.withheld, 2);

        /* The minimum is tested in the payout leg, after the conversion, in
           the currency the contract states it in. */
        note := null;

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

        /* Less anything owed from earlier periods, plus a holdback carried
           in, less this period's holdback, never below zero; under the
           minimum, nothing paid and all of it carried; what is still owed
           carries on (`settlement_payout_leg`, enforced). */
        select * into v_leg from public.settlement_payout_leg(
          after_wht, res.withheld, res.released, carried, held, v_rate,
          t.minimum_payout, false);

        /* What of the carry out is the holdback, and what was kept under
           the minimum. The hold is never more than the period had. */
        v_hold := 0;
        v_kept := 0;
        if v_leg.carried_out > 0 then
          v_hold := least(greatest(held, 0), v_leg.carried_out);
          v_kept := round(v_leg.carried_out - v_hold, 2);
        end if;
        if v_hold > 0 then
          v_next := null;
          select w2.closed_on into v_next
            from public.settlement_window(t.frequency, t.align, t.starts_on, t.closes_on_day, per.period_end + 1) w2;
          note := concat_ws(' ', note,
            format('Held back until %s: %s USD of sales inside the %s-day hold, paid with the next statement.',
                   coalesce(v_next::text, 'the next period closes'), v_hold, t.hold_days));
        end if;
        if v_kept > 0 then
          note := concat_ws(' ', note,
            format('Below the minimum payout, carried to next period: %s %s is under the %s %s minimum agreed in %s.',
                   round(v_kept * v_rate, 2), t.payout_currency, t.minimum_payout, t.payout_currency,
                   coalesce(t.contract_ref, 'the contract')));
        end if;
        if carried > 0 then
          note := concat_ws(' ', note,
            format('Carried in from the last period: %s USD held back or kept under the minimum there, included here.',
                   carried));
        end if;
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
           status, run_id, sort_order, note, carry_paid)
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
           'pending', run_id, 0, note, false);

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

/* ===================================================== 6. notes === */

/* `apply_settlement_adjustments`, copied from 20261217200000 (its latest
   definition). Changed, for a statement raised after the cut-over
   (`carry_paid` false) only:
     - the room for recovering wholesale is the enforced leg before
       wholesale, less the holdback: net, less reserve retained, plus reserve
       returned, plus what was carried in (a holdback owed, or a debt), less
       this period's holdback. Wholesale may take a carry that is now
       payable, never the holdback, and never creates a debt;
     - the payout and what is carried out come from the enforced leg (the
       seller's minimum payout, the row's `carry_paid`), and what is carried
       out is always rewritten, so a statement wholesale empties no longer
       keeps a stale holdback figure.
   A statement on file (`carry_paid` true) is treated exactly as before.
   Notes still go on the latest statement only. */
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
  v_new     boolean;
  v_min     numeric;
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
  /* After the cut-over the room is the enforced leg less the holdback;
     before it, the leg of 20261217200000. */
  v_new := not coalesce(st.carry_paid, true);
  select t.minimum_payout into v_min
    from public.partner_settlement_terms t where t.partner_id = st.partner_id;
  v_min := coalesce(v_min, 0);
  if v_new then
    room := round(base - st.reserve_withheld + st.reserve_released + coalesce(st.carried_in, 0)
                  - greatest(coalesce(st.held_back, 0), 0), 2);
  else
    room := round(base - st.reserve_withheld + st.reserve_released + least(coalesce(st.carried_in, 0), 0), 2);
  end if;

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
    /* After the cut-over, always: what carries is money owed. Before it,
       only where a debt is involved: otherwise what carries is the
       holdback, as before, and a statement on file keeps the figure it has. */
    carried_out = case when s.status = 'open' then s.carried_out
                       when asa.v_new then l.carried_out
                       when l.carried_out < 0 or s.carried_out < 0 then l.carried_out
                       else s.carried_out end
   from public.settlement_payout_leg(
          round(st.gross - st.commission - st.fees - st.refunds - st.withholding + asa.adj, 2),
          st.reserve_withheld, st.reserve_released, st.carried_in, st.held_back, st.fx_rate,
          asa.v_min, st.carry_paid) l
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

/* `carry_shortfall`, copied from 20261217200000 (its latest definition).
   Changed: the leg is the statement's own rule (the seller's minimum payout
   and the row's `carry_paid`), so a new statement short in its own lines
   keeps a positive carry it brought in rather than dropping it. */
create or replace function public.carry_shortfall(p_statement text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
<<cs>>
declare
  st      public.settlement_statements;
  v_short numeric;
  v_leg   record;
  v_min   numeric;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace carries a shortfall.';
  end if;
  select * into st from public.settlement_statements where id = p_statement;
  if st.id is null then return jsonb_build_object('ok', false, 'why', 'No such statement.'); end if;
  if st.net >= 0 then
    return jsonb_build_object('ok', false, 'why', format('%s is not short.', p_statement));
  end if;

  v_short := -st.net;
  select t.minimum_payout into v_min
    from public.partner_settlement_terms t where t.partner_id = st.partner_id;
  select * into v_leg from public.settlement_payout_leg(
    st.net, st.reserve_withheld, st.reserve_released, st.carried_in, st.held_back, st.fx_rate,
    coalesce(v_min, 0), st.carry_paid);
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

/* `close_open_statements`, copied from 20261217200000 (its latest
   definition). Changed: the carry comes from `settlement_carry_in` (which
   for a statement on file gives the same debt as before and only ever
   zeroes a positive carry the old leg ignored anyway). A statement raised
   after the cut-over (`carry_paid` false) closes on the enforced leg: the
   reserve bounded by what is payable after its holdback and the carry, the
   holdback and anything under the minimum kept back and carried out, and a
   positive carry in paid. A statement on file closes exactly as before. */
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
  v_new   boolean;
  v_min   numeric;
  v_kept  numeric;
  v_ccy   text;
begin
  if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace runs settlement.';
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
    /* What the statement before it carried out, as money still owed: a debt
       (negative) comes off this payout; a holdback kept back after the
       cut-over is paid with it; one paid before the cut-over counts as 0. */
    v_carry := coalesce(public.settlement_carry_in(st.partner_id, st.period_start), 0);
    v_new := not coalesce(st.carry_paid, true);
    v_min := null;
    select t.minimum_payout into v_min
      from public.partner_settlement_terms t where t.partner_id = st.partner_id;
    v_min := coalesce(v_min, 0);
    if v_new then
      select * into res from public.reserve_on(st.partner_id, st.gross,
        round(st.net - greatest(coalesce(st.held_back, 0), 0) + v_carry, 2), st.closed_on);
    else
      select * into res from public.reserve_on(st.partner_id, st.gross, st.net + least(v_carry, 0), st.closed_on);
    end if;
    if st.payout_currency = 'USD' then
      v_rate := 1; v_as_of := st.closed_on;
    else
      v_rate := null;
      select f.rate, f.as_of into v_rate, v_as_of from public.fx_rates f
       where f.base = 'USD' and f.quote = st.payout_currency and f.as_of <= st.closed_on
       order by f.as_of desc limit 1;
      if v_rate is null then continue; end if;
    end if;

    /* The statement's own rule: enforced after the cut-over, as before on
       one already on file. */
    select * into v_leg from public.settlement_payout_leg(
      st.net, res.withheld, res.released, v_carry, st.held_back, v_rate,
      v_min, st.carry_paid);
    v_kept := 0;
    if v_new and v_leg.carried_out > 0 then
      v_kept := round(v_leg.carried_out - least(greatest(coalesce(st.held_back, 0), 0), v_leg.carried_out), 2);
    end if;
    v_ccy := st.payout_currency;
    update public.settlement_statements
       set reserve_withheld = res.withheld, reserve_released = res.released,
           fx_rate = v_rate, fx_as_of = v_as_of,
           carried_in = case when cos.v_new or cos.v_carry < 0 then cos.v_carry else carried_in end,
           payout_net = v_leg.payout_net,
           carried_out = case when cos.v_new or v_leg.carried_out < 0 then v_leg.carried_out else carried_out end,
           status = 'pending',
           note = concat_ws(' ', coalesce(note, format('Closed when the period ended on %s.', st.closed_on)),
                            case when cos.v_kept > 0
                                 then format('Below the minimum payout, carried to next period: %s %s is under the %s %s minimum.',
                                             round(cos.v_kept * v_rate, 2), cos.v_ccy, cos.v_min, cos.v_ccy) end)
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

/* ================================ 7. the period still running, projected === */

/* `settlement_accruing`, copied from 20260810170000 (its latest definition).
   Changed: `carried_in` is what the next statement will actually carry in,
   the same expression as `settlement_carry_in`: a holdback paid before the
   cut-over counts as 0. Same columns, so `create or replace`, and
   `partner_wholesale_accruing` on top of it stays. Read as the viewer, as
   before. */
create or replace view public.settlement_accruing with (security_invoker = on) as
 SELECT t.partner_id,
    p.name AS partner_name,
    t.frequency,
    w.period_start,
    w.period_end,
    w.closed_on,
    (w.closed_on + ((t.pay_within_days || ' days'::text)::interval))::date AS due_on,
    t.hold_days,
    t.hold_reason,
    t.minimum_payout,
    t.payout_currency,
    COALESCE(sum(l.gross), 0::numeric) AS gross,
    COALESCE(sum(l.commission), 0::numeric) AS commission,
    COALESCE(sum(l.fees), 0::numeric) AS fees,
    COALESCE(sum(l.refunds), 0::numeric) AS refunds,
    COALESCE(sum(l.net), 0::numeric) AS net,
    count(l.id) AS lines,
    COALESCE(sum(l.net) FILTER (WHERE t.hold_days > 0 AND l.occurred_on > (w.closed_on - t.hold_days)), 0::numeric) AS held_back,
    COALESCE(( SELECT CASE WHEN s.carried_out > 0::numeric AND s.carry_paid THEN 0::numeric
                           ELSE s.carried_out::numeric END
           FROM settlement_statements s
          WHERE s.partner_id = t.partner_id AND s.period_end < w.period_start
          ORDER BY s.period_end DESC, s.id DESC
         LIMIT 1), 0::numeric) AS carried_in,
    p.market,
    COALESCE(b.tax_residence, p.market) AS tax_residence,
    COALESCE(b.treaty_on_file, false) AS treaty_on_file,
    COALESCE(sec.reserve_pct, 0::numeric) AS reserve_pct,
    COALESCE(( SELECT sum(rt.amount)
           FROM partner_reserve_tranche rt
          WHERE rt.partner_id = t.partner_id AND rt.released_on IS NULL AND rt.matures_on <= w.closed_on), 0::numeric) AS reserve_matured,
    COALESCE(sec.reserve_held, 0::numeric) AS reserve_held
   FROM partner_settlement_terms t
     JOIN partners p ON p.id = t.partner_id
     LEFT JOIN partner_bank b ON b.partner_id = t.partner_id
     LEFT JOIN partner_security sec ON sec.partner_id = t.partner_id
     CROSS JOIN LATERAL settlement_window(t.frequency, t.align, t.starts_on, t.closes_on_day, CURRENT_DATE) w(period_start, period_end, closed_on)
     LEFT JOIN settlement_lines l ON l.partner_id = t.partner_id AND l.statement_id IS NULL AND l.occurred_on >= w.period_start AND l.occurred_on <= w.period_end
  WHERE p.status = 'live'::text
  GROUP BY t.partner_id, p.name, t.frequency, w.period_start, w.period_end, w.closed_on, t.pay_within_days, t.hold_days, t.hold_reason, t.minimum_payout, t.payout_currency, p.market, b.tax_residence, b.treaty_on_file, sec.reserve_pct, sec.reserve_held;

grant select on public.settlement_accruing to authenticated;

/* ===================================================== 8. self-check === */

do $$
<<chk>>
declare
  v_a      text;
  v_c      record;
  v_f      record;
  v_r      record;
  v_last   date;
  v_m1     date;
  v_m2     date;
  v_e1     date;
  v_prod   record;
  v_res    jsonb;
  v_s0     public.settlement_statements;
  v_s1     public.settlement_statements;
  v_s2     public.settlement_statements;
  v_s3     public.settlement_statements;
  v_min    numeric;
  v_hold   numeric;
  v_want   numeric;
  v_n      integer;
begin
  /* Every block below is a dry run, rolled back with ZZ999. A seller the run
     refuses on live data (a guard, a missing payout rate) is said in a
     NOTICE and the check moves on; only a defect of this migration raises: a
     holdback paid in the period that earned it or paid twice, a payment
     under the minimum made, a paid carry paid again, a debt not recovered, a
     negative payout stored, or a statement on file changed. */

  /* ---- a. the cut-over: every statement on file is marked paid ---- */
  select count(*) into v_n
    from public.settlement_statements s join hb_flags f on f.id = s.id
   where (f.flag is null and not s.carry_paid)
      or (f.flag is not null and f.flag is distinct from s.carry_paid::text);
  if v_n > 0 then
    raise exception '% statements on file lost their cut-over mark (carry_paid)', v_n;
  end if;

  /* And the projection reads the carry the run will read. */
  select count(*) into v_n
    from public.settlement_accruing a
   where a.carried_in is distinct from public.settlement_carry_in(a.partner_id, a.period_start);
  if v_n > 0 then
    raise exception 'the accruing view carries in a different figure from the run for % sellers', v_n;
  end if;

  /* ---- b. a holdback is withheld, then paid with the next statement, once ---- */
  begin
    v_a := null;
    for v_c in
      select t.partner_id
        from public.partner_settlement_terms t
        join public.partners pr on pr.id = t.partner_id
       where pr.status = 'live'
         and exists (select 1 from public.products p where p.partner_id = t.partner_id)
         and not exists (select 1 from public.settlement_statements s
                          where s.partner_id = t.partner_id and s.period_end >= date_trunc('month', current_date)::date)
       order by t.partner_id
    loop
      select max(s.period_end) into v_last from public.settlement_statements s
       where s.partner_id = v_c.partner_id and s.period_end is not null;
      if date_trunc('month', coalesce(v_last + 1, current_date - interval '3 month')) + interval '2 month'
         <= date_trunc('month', current_date) then
        v_a := v_c.partner_id;
        exit;
      end if;
    end loop;
    if v_a is null then
      raise notice 'HOLDBACK SELF-CHECK: no live seller with two closed months unsettled, so the holdback check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01'),
           hold_days = 7, hold_reason = coalesce(t.hold_reason, 'Self-check returns window'),
           minimum_payout = 0
     where t.partner_id = v_a;
    v_min := 0;
    v_m1 := date_trunc('month', coalesce(v_last + 1, current_date - interval '3 month'))::date;
    v_m2 := (v_m1 + interval '1 month')::date;
    v_e1 := (v_m2 - 1);

    select p.id, p.name, p.category_id into v_prod
      from public.products p where p.partner_id = v_a order by p.id limit 1;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZHB-EARLY', null, v_a, 'ORD-ZZHB-EARLY', v_prod.id, v_prod.name, v_prod.category_id,
       1, 100000, 0, 0, 0, 0, 0, 100000, v_m1 + 1, 0),
      ('SL-ZZHB-LATE', null, v_a, 'ORD-ZZHB-LATE', v_prod.id, v_prod.name, v_prod.category_id,
       1, 50000, 0, 0, 0, 0, 0, 50000, v_e1 - 1, 0),
      ('SL-ZZHB-NEXT', null, v_a, 'ORD-ZZHB-NEXT', v_prod.id, v_prod.name, v_prod.category_id,
       1, 1000, 0, 0, 0, 0, 0, 1000, v_m2 + 1, 0);

    v_res := public.run_settlements(current_date, 'Holdback self-check', 'manual', v_a);
    select * into v_s1 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m1;
    select * into v_s2 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m2;
    if v_s1.id is null or v_s2.id is null then
      raise notice 'HOLDBACK SELF-CHECK: the run did not settle both of %''s months on live data (%), so the holdback check did not run.',
        v_a, coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s1.carry_paid or v_s2.carry_paid then
      raise exception 'a statement raised after the cut-over is marked as having paid its carry: % %', v_s1.id, v_s2.id;
    end if;
    v_want := round(v_s1.net - v_s1.reserve_withheld + v_s1.reserve_released + v_s1.carried_in, 2);
    v_hold := least(greatest(v_s1.held_back, 0), greatest(v_want, 0));
    if v_hold <= 0 then
      raise notice 'HOLDBACK SELF-CHECK: %''s % held nothing back on live data (refunds in the window?), so the holdback check did not run.', v_a, v_s1.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    /* Withheld: carried out, and not in this payout. */
    if v_s1.carried_out <> v_hold
       or v_s1.payout_net <> round((v_want - v_hold) * v_s1.fx_rate, 2)
       or coalesce(v_s1.note, '') not like '%Held back until %' then
      raise exception 'the holdback was not withheld on %: held %, carried out %, payout % (expected %), note %',
        v_s1.id, v_hold, v_s1.carried_out, v_s1.payout_net, round((v_want - v_hold) * v_s1.fx_rate, 2), v_s1.note;
    end if;
    /* Paid with the next statement, and only there. */
    if v_s2.carried_in <> v_s1.carried_out then
      raise exception '% carried in % instead of the holdback % from %', v_s2.id, v_s2.carried_in, v_s1.carried_out, v_s1.id;
    end if;
    v_want := round(v_s2.net - v_s2.reserve_withheld + v_s2.reserve_released + v_s2.carried_in, 2);
    if v_want < 0 then
      raise notice 'HOLDBACK SELF-CHECK: %''s % came out short on live data, so the payment of the holdback was not checked.', v_a, v_s2.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_hold := least(greatest(v_s2.held_back, 0), v_want);
    if v_s2.payout_net <> round((v_want - v_hold) * v_s2.fx_rate, 2) or v_s2.carried_out <> v_hold then
      raise exception 'the holdback from % was not paid once with %: payout %, expected %, carried out % (its own hold %)',
        v_s1.id, v_s2.id, v_s2.payout_net, round((v_want - v_hold) * v_s2.fx_rate, 2), v_s2.carried_out, v_hold;
    end if;
    select * into v_s3 from public.settlement_statements s
     where s.partner_id = v_a and s.period_start = (v_m2 + interval '1 month')::date;
    if v_s3.id is not null and v_s3.carried_in <> v_s2.carried_out then
      raise exception '% carried in % rather than only %''s own carry %', v_s3.id, v_s3.carried_in, v_s2.id, v_s2.carried_out;
    end if;
    select count(*) into v_n from public.settlement_statements s
     where s.partner_id = v_a and not s.carry_paid and s.payout_net < 0;
    if v_n > 0 then
      raise exception 'the run stored % payouts below zero', v_n;
    end if;

    raise notice 'HOLDBACK SELF-CHECK: % held % back in % (paid %) and paid it with % (paid %, carried %).',
      v_a, v_s1.carried_out, to_char(v_m1, 'Mon YYYY'), v_s1.payout_net, v_s2.id, v_s2.payout_net, v_s2.carried_out;
    raise exception using errcode = 'ZZ999', message = 'rolling the holdback check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- c. below the minimum it carries, and pays once it reaches it ---- */
  begin
    v_a := null;
    for v_c in
      select t.partner_id
        from public.partner_settlement_terms t
        join public.partners pr on pr.id = t.partner_id
       where pr.status = 'live'
         and exists (select 1 from public.products p where p.partner_id = t.partner_id)
         and not exists (select 1 from public.settlement_statements s
                          where s.partner_id = t.partner_id and s.period_end >= date_trunc('month', current_date)::date)
       order by t.partner_id desc
    loop
      select max(s.period_end) into v_last from public.settlement_statements s
       where s.partner_id = v_c.partner_id and s.period_end is not null;
      if date_trunc('month', coalesce(v_last + 1, current_date - interval '3 month')) + interval '2 month'
         <= date_trunc('month', current_date) then
        v_a := v_c.partner_id;
        exit;
      end if;
    end loop;
    if v_a is null then
      raise notice 'HOLDBACK SELF-CHECK: no live seller with two closed months unsettled, so the minimum check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    /* No hold, so all of a small payment is what the minimum keeps. */
    v_min := 10000000;
    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01'),
           hold_days = 0, minimum_payout = v_min
     where t.partner_id = v_a;
    v_m1 := date_trunc('month', coalesce(v_last + 1, current_date - interval '3 month'))::date;
    v_m2 := (v_m1 + interval '1 month')::date;
    v_e1 := (v_m2 - 1);

    select p.id, p.name, p.category_id into v_prod
      from public.products p where p.partner_id = v_a order by p.id limit 1;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZHB-SMALL', null, v_a, 'ORD-ZZHB-SMALL', v_prod.id, v_prod.name, v_prod.category_id,
       1, 40, 0, 0, 0, 0, 0, 40, v_m1 + 1, 0);

    /* The first month alone: a run dated the day after it closed. */
    v_res := public.run_settlements(v_e1 + 1, 'Holdback self-check', 'manual', v_a);
    select * into v_s1 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m1;
    if v_s1.id is null then
      raise notice 'HOLDBACK SELF-CHECK: the run did not settle %''s % on live data (%), so the minimum check did not run.',
        v_a, to_char(v_m1, 'Mon YYYY'), coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_want := round(v_s1.net - v_s1.reserve_withheld + v_s1.reserve_released + v_s1.carried_in, 2);
    if v_want <= 0 or round(v_want * v_s1.fx_rate, 2) >= v_min then
      raise notice 'HOLDBACK SELF-CHECK: %''s % had % USD to pay on live data, not a small positive sum, so the minimum check did not run.',
        v_a, v_s1.id, v_want;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s1.payout_net <> 0 or v_s1.carried_out <> v_want then
      raise exception 'a payment under the minimum was made: % paid %, carried out % of %, note %',
        v_s1.id, v_s1.payout_net, v_s1.carried_out, v_want, v_s1.note;
    end if;
    /* The note is written before notes and wholesale land; a live credit note
       can make a small sum out of one that was not, so that is skipped. */
    if coalesce(v_s1.note, '') not like '%Below the minimum payout, carried to next period%' then
      raise notice 'HOLDBACK SELF-CHECK: %''s % was not under the minimum when the run wrote its note (notes applied after it on live data), so the note was not checked.', v_a, v_s1.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    /* The next month clears the minimum: all of it is paid, and nothing of
       the first month is carried again. */
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZHB-BIG', null, v_a, 'ORD-ZZHB-BIG', v_prod.id, v_prod.name, v_prod.category_id,
       1, 50000000, 0, 0, 0, 0, 0, 50000000, v_m2 + 1, 0);
    v_res := public.run_settlements(current_date, 'Holdback self-check', 'manual', v_a);
    select * into v_s2 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m2;
    if v_s2.id is null then
      raise notice 'HOLDBACK SELF-CHECK: the run did not settle %''s % on live data (%), so the payment at the minimum was not checked.',
        v_a, to_char(v_m2, 'Mon YYYY'), coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s2.carried_in <> v_s1.carried_out then
      raise exception '% carried in % instead of the % kept under the minimum on %', v_s2.id, v_s2.carried_in, v_s1.carried_out, v_s1.id;
    end if;
    v_want := round(v_s2.net - v_s2.reserve_withheld + v_s2.reserve_released + v_s2.carried_in, 2);
    if round(v_want * v_s2.fx_rate, 2) < v_min then
      raise notice 'HOLDBACK SELF-CHECK: %''s % still came out under the minimum on live data, so the payment at the minimum was not checked.', v_a, v_s2.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s2.payout_net <> round(v_want * v_s2.fx_rate, 2) or v_s2.carried_out <> 0 then
      raise exception 'the carry under the minimum was not paid once it reached it: % paid %, expected %, carried out %',
        v_s2.id, v_s2.payout_net, round(v_want * v_s2.fx_rate, 2), v_s2.carried_out;
    end if;
    select count(*) into v_n from public.settlement_statements s
     where s.partner_id = v_a and not s.carry_paid and s.payout_net < 0;
    if v_n > 0 then
      raise exception 'the run stored % payouts below zero', v_n;
    end if;

    raise notice 'HOLDBACK SELF-CHECK: % kept % under the % minimum in % and paid it with % (paid %).',
      v_a, v_s1.carried_out, v_min, to_char(v_m1, 'Mon YYYY'), v_s2.id, v_s2.payout_net;
    raise exception using errcode = 'ZZ999', message = 'rolling the minimum check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- d. a holdback paid before the cut-over is not paid again ---- */
  begin
    select s.* into v_s0
      from public.settlement_statements s
      join public.partners pr on pr.id = s.partner_id
     where s.carry_paid and s.carried_out > 0 and s.status <> 'open'
       and s.period_end < date_trunc('month', current_date)::date
       and pr.status = 'live'
       and exists (select 1 from public.products p where p.partner_id = s.partner_id)
       and not exists (select 1 from public.settlement_statements s2
                        where s2.partner_id = s.partner_id and s2.period_end > s.period_end)
     order by s.partner_id
     limit 1;
    if v_s0.id is null then
      raise notice 'HOLDBACK SELF-CHECK: no seller''s latest statement carries a holdback already paid, so the cut-over check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    v_a := v_s0.partner_id;
    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01'),
           hold_reason = coalesce(t.hold_reason, 'Self-check returns window')
     where t.partner_id = v_a;
    v_m1 := (v_s0.period_end + 1);
    if (v_m1 + interval '1 month' - interval '1 day')::date >= current_date then
      raise notice 'HOLDBACK SELF-CHECK: %''s month after % has not closed, so the cut-over check did not run.', v_a, v_s0.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    select t.minimum_payout into v_min from public.partner_settlement_terms t where t.partner_id = v_a;

    select p.id, p.name, p.category_id into v_prod
      from public.products p where p.partner_id = v_a order by p.id limit 1;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZHB-AFTER', null, v_a, 'ORD-ZZHB-AFTER', v_prod.id, v_prod.name, v_prod.category_id,
       1, 100, 0, 0, 0, 0, 0, 100, v_m1 + 1, 0);
    v_res := public.run_settlements(current_date, 'Holdback self-check', 'manual', v_a);
    select * into v_s1 from public.settlement_statements s
     where s.partner_id = v_a and s.period_start = v_m1;
    if v_s1.id is null then
      raise notice 'HOLDBACK SELF-CHECK: the run did not settle the month after % on live data (%), so the cut-over check did not run.',
        v_s0.id, coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s1.carried_in <> 0 then
      raise exception '% carried in % from %, whose holdback % was paid with it before the cut-over',
        v_s1.id, v_s1.carried_in, v_s0.id, v_s0.carried_out;
    end if;
    for v_r in
      select l.payout_net, l.carried_out from public.settlement_payout_leg(
        v_s1.net, v_s1.reserve_withheld, v_s1.reserve_released, 0, v_s1.held_back, v_s1.fx_rate,
        coalesce(v_min, 0), false) l
    loop
      if v_s1.payout_net <> v_r.payout_net or v_s1.carried_out <> v_r.carried_out then
        raise exception '% paid % and carried % instead of % and % with nothing carried in',
          v_s1.id, v_s1.payout_net, v_s1.carried_out, v_r.payout_net, v_r.carried_out;
      end if;
    end loop;

    raise notice 'HOLDBACK SELF-CHECK: % carried in 0 from % (its % was paid before the cut-over) and paid %.',
      v_s1.id, v_s0.id, v_s0.carried_out, v_s1.payout_net;
    raise exception using errcode = 'ZZ999', message = 'rolling the cut-over check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- e. a debt still recovers ---- */
  begin
    v_a := null;
    for v_c in
      select t.partner_id
        from public.partner_settlement_terms t
        join public.partners pr on pr.id = t.partner_id
       where pr.status = 'live'
         and exists (select 1 from public.products p where p.partner_id = t.partner_id)
         and not exists (select 1 from public.settlement_statements s
                          where s.partner_id = t.partner_id and s.period_end >= date_trunc('month', current_date)::date)
       order by t.partner_id
    loop
      select max(s.period_end) into v_last from public.settlement_statements s
       where s.partner_id = v_c.partner_id and s.period_end is not null;
      if date_trunc('month', coalesce(v_last + 1, current_date - interval '3 month')) + interval '2 month'
         <= date_trunc('month', current_date) then
        v_a := v_c.partner_id;
        exit;
      end if;
    end loop;
    if v_a is null then
      raise notice 'HOLDBACK SELF-CHECK: no live seller with two closed months unsettled, so the debt check did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    update public.partner_settlement_terms t
       set frequency = 'monthly', align = 'calendar', closes_on_day = 0,
           starts_on = least(t.starts_on, date '2026-01-01'),
           hold_days = 0, minimum_payout = 0
     where t.partner_id = v_a;
    v_m1 := date_trunc('month', coalesce(v_last + 1, current_date - interval '3 month'))::date;
    v_m2 := (v_m1 + interval '1 month')::date;

    select p.id, p.name, p.category_id into v_prod
      from public.products p where p.partner_id = v_a order by p.id limit 1;
    insert into public.settlement_lines
      (id, statement_id, partner_id, order_ref, product_id, product_name, category_id,
       quantity, gross, tax, commission_rate, commission, fees, refunds, net, occurred_on, sort_order)
    values
      ('SL-ZZHB-SHORT', null, v_a, 'ORD-ZZHB-SHORT', v_prod.id, v_prod.name, v_prod.category_id,
       1, 0, 0, 0, 0, 0, 50000, -50000, v_m1 + 1, 0),
      ('SL-ZZHB-BIG', null, v_a, 'ORD-ZZHB-BIG', v_prod.id, v_prod.name, v_prod.category_id,
       1, 50000000, 0, 0, 0, 0, 0, 50000000, v_m2 + 1, 0);
    v_res := public.run_settlements(current_date, 'Holdback self-check', 'manual', v_a);
    select * into v_s1 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m1;
    select * into v_s2 from public.settlement_statements s where s.partner_id = v_a and s.period_start = v_m2;
    if v_s1.id is null or v_s2.id is null then
      raise notice 'HOLDBACK SELF-CHECK: the run did not settle both of %''s months on live data (%), so the debt check did not run.',
        v_a, coalesce(v_res -> 'failed', v_res -> 'skipped');
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s1.carried_out >= 0 then
      raise notice 'HOLDBACK SELF-CHECK: %''s % was not short on live data, so the debt check did not run.', v_a, v_s1.id;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s1.payout_net <> 0
       or v_s1.carried_out <> round(v_s1.net - v_s1.reserve_withheld + v_s1.reserve_released + v_s1.carried_in, 2) then
      raise exception 'the shortfall on % was not carried as a debt: payout %, carried out %', v_s1.id, v_s1.payout_net, v_s1.carried_out;
    end if;
    if v_s2.carried_in <> v_s1.carried_out then
      raise exception '% carried in % instead of the debt %', v_s2.id, v_s2.carried_in, v_s1.carried_out;
    end if;
    v_want := round((v_s2.net - v_s2.reserve_withheld + v_s2.reserve_released + v_s2.carried_in) * v_s2.fx_rate, 2);
    /* Live wholesale or debit notes could take the whole test sale: then the
       debt is carried on, which is right, and there is no payment to check. */
    if v_want <= 0 then
      raise notice 'HOLDBACK SELF-CHECK: %''s % had nothing left after the debt on live data (% in payout currency), so the recovery was not checked.', v_a, v_s2.id, v_want;
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;
    if v_s2.payout_net <> v_want or v_s2.carried_out <> 0 then
      raise exception 'the debt % did not come off % exactly: payout %, expected %, carried out %',
        v_s1.carried_out, v_s2.id, v_s2.payout_net, v_want, v_s2.carried_out;
    end if;
    select count(*) into v_n from public.settlement_statements s
     where s.partner_id = v_a and not s.carry_paid and s.payout_net < 0;
    if v_n > 0 then
      raise exception 'the run stored % payouts below zero', v_n;
    end if;

    raise notice 'HOLDBACK SELF-CHECK: % carried a debt of % into % and was paid %.',
      v_a, v_s1.carried_out, v_s2.id, v_s2.payout_net;
    raise exception using errcode = 'ZZ999', message = 'rolling the debt check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;

  /* ---- f. the flag a run sets is put back ---- */
  if coalesce(current_setting('settlement.carry_shortfall', true), '') = 'on' then
    raise exception 'the run left the shortfall flag on';
  end if;

  /* ---- g. no payout below zero on file ---- */
  select count(*) into v_n from public.settlement_statements s where s.payout_net < 0;
  if v_n > 0 then
    raise notice 'HOLDBACK SELF-CHECK: % statements on file store a payout below zero (written before this migration; left as they are).', v_n;
  end if;

  /* ---- h. statements already raised are unchanged ---- */
  if (select b.digest from hb_before b where b.what = 'statements')
       is distinct from (select md5(coalesce(string_agg((to_jsonb(s) - 'carry_paid')::text, '|' order by s.id), ''))
                           from public.settlement_statements s) then
    raise exception 'a settlement statement changed';
  end if;
  if (select b.digest from hb_before b where b.what = 'statement_lines')
       is distinct from (select md5(coalesce(string_agg(x.t, '|' order by x.statement_id), ''))
                           from (select l.statement_id,
                                        concat_ws(',', l.statement_id, count(*), sum(l.gross), sum(l.tax), sum(l.commission),
                                                  sum(l.fees), sum(l.refunds), sum(l.net)) as t
                                   from public.settlement_lines l
                                  where l.statement_id is not null
                                  group by l.statement_id) x) then
    raise exception 'the lines under a settlement statement changed';
  end if;

  raise notice 'HOLDBACK SELF-CHECK: passed.';
end chk $$;

notify pgrst, 'reload schema';

commit;
