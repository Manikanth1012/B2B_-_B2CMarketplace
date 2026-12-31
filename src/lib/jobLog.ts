/* What the nightly run did, read from scheduled_job_log. Pure: no database here.
 *
 * run_nightly writes one row per job per night. These functions group them into
 * nights, say whether the night is healthy, and put each job's `result` into a
 * line. `result` shapes belong to the SQL functions and are not a contract, so
 * every key is read defensively: a missing or oddly-typed key is left out of the
 * sentence, and a job nobody wrote a sentence for is "Done". */

export interface JobLogRow {
  id: number
  job: string
  ran_on: string
  started_at: string
  finished_at: string | null
  ok: boolean
  result: unknown
  error: string | null
}

export interface JobRun { job: string; ok: boolean; ms: number | null; summary: string; error: string | null }
export interface Night { ranOn: string; startedAt: string; jobs: JobRun[] }

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']

/** '2026-11-13' (or a timestamp) → '13 Nov'. */
export function shortDate(iso: string): string {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso)
  if (!m) return iso
  return `${Number(m[3])} ${MONTHS[Number(m[2]) - 1] ?? ''}`.trim()
}

/** '2026-11-13T00:30:02Z' → '00:30' in UTC. */
export function utcTime(iso: string): string {
  const d = new Date(iso)
  if (Number.isNaN(d.getTime())) return iso
  return d.toISOString().slice(11, 16)
}

const time = (iso: string) => { const t = new Date(iso).getTime(); return Number.isNaN(t) ? 0 : t }

export function nights(rows: JobLogRow[]): Night[] {
  const byNight = new Map<string, Map<string, JobLogRow>>()
  for (const r of rows) {
    const n = byNight.get(r.ran_on) ?? new Map<string, JobLogRow>()
    const was = n.get(r.job)
    if (!was || time(r.started_at) >= time(was.started_at)) n.set(r.job, r)
    byNight.set(r.ran_on, n)
  }
  return [...byNight.entries()]
    .sort((a, b) => (a[0] < b[0] ? 1 : a[0] > b[0] ? -1 : 0))
    .map(([ranOn, jobs]) => {
      const list = [...jobs.values()].sort((a, b) => time(a.started_at) - time(b.started_at) || a.id - b.id)
      return {
        ranOn,
        startedAt: list.reduce((m, r) => (time(r.started_at) < time(m) ? r.started_at : m), list[0].started_at),
        jobs: list.map(r => ({
          job: r.job,
          ok: r.ok,
          ms: r.finished_at ? Math.max(0, time(r.finished_at) - time(r.started_at)) : null,
          summary: summarise(r.job, r.result),
          error: r.error,
        })),
      }
    })
}

/** The sixteen jobs run_nightly runs, in order, by the names the log carries. `protection` (spec 33) runs after `risk`; `financing` (spec 36) just before `settlements`; `retention` (spec 38 part 8) last. */
export const JOB_NAMES = [
  'reminders', 'agreements', 'enterprise subscriptions', 'subscriptions', 'documents', 'payments',
  'bundle selections', 'baskets', 'tax-rules', 'usage', 'invoices', 'risk', 'protection', 'financing', 'settlements',
  'retention',
] as const

export interface JobFilters {
  /** `YYYY-MM-DD`, inclusive; empty means no bound. */
  from: string
  to: string
  /** A job name, or 'all'. */
  job: string
  status: 'all' | 'ok' | 'failed'
}

export const ALL_JOBS = 'all'

/* Supabase caps a response at 1000 rows by default (max_rows), whatever .limit asks, so
   the cap is 1000. With thirteen jobs that is about 76 nights; a wider range (the screen
   allows 90 days) is cut at the cap, and the screen says so ("capped"), so it stays honest. */
export const JOB_LOG_LIMIT = 1000

/** With no date bound the screen shows this many of the newest nights. */
export const DEFAULT_NIGHTS = 14

/** Keep the runs that match, and the nights that still have a run. Pure; the order is kept. */
export function filterNights(list: Night[], f: JobFilters): Night[] {
  const out: Night[] = []
  for (const n of list) {
    if (f.from && n.ranOn < f.from) continue
    if (f.to && n.ranOn > f.to) continue
    const jobs = n.jobs.filter(j =>
      (f.job === ALL_JOBS || j.job === f.job) &&
      (f.status === 'all' || (f.status === 'ok' ? j.ok : !j.ok)))
    if (jobs.length > 0) out.push({ ...n, jobs })
  }
  return out
}

/** '12 nights · 87 runs'. */
export function filterSummary(list: Night[]): string {
  const runs = list.reduce((t, n) => t + n.jobs.length, 0)
  return `${list.length} ${list.length === 1 ? 'night' : 'nights'} · ${runs} ${runs === 1 ? 'run' : 'runs'}`
}

const STALE_MS = 26 * 60 * 60 * 1000

export function health(rows: JobLogRow[], now: Date): { tone: 'success' | 'warning' | 'danger'; says: string } {
  if (rows.length === 0) return { tone: 'danger', says: 'The night has never run' }
  const newest = rows.reduce((m, r) => (time(r.started_at) > time(m.started_at) ? r : m), rows[0])
  if (now.getTime() - time(newest.started_at) > STALE_MS) {
    return { tone: 'danger', says: `The night has not run since ${shortDate(newest.ran_on)}` }
  }
  const last = nights(rows)[0]
  const failed = last.jobs.filter(j => !j.ok).length
  if (failed > 0) return { tone: 'warning', says: `${failed} of ${last.jobs.length} jobs failed on ${shortDate(last.ranOn)}` }
  return {
    tone: 'success',
    says: `Last night ran at ${utcTime(last.startedAt)} UTC on ${shortDate(last.ranOn)} — ${last.jobs.length} jobs, all succeeded`,
  }
}

/* ------------------------------------------------------------ summaries -- */

const obj = (v: unknown): Record<string, unknown> | null =>
  v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : null

/** A count from an array (its length) or a number; null when the key is absent or another type. */
const count = (o: Record<string, unknown>, key: string): number | null => {
  const v = o[key]
  if (Array.isArray(v)) return v.length
  return typeof v === 'number' && Number.isFinite(v) ? v : null
}

const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`

const join = (parts: (string | null)[], none: string) => {
  const p = parts.filter((x): x is string => x !== null)
  return p.length === 0 ? 'Done' : p.every(x => x.startsWith('0 ')) ? none : p.filter(x => !x.startsWith('0 ')).join(', ')
}

export function summarise(job: string, result: unknown): string {
  const o = obj(result)
  if (!o) return 'Done'
  const c = (k: string, label: (n: number) => string) => { const n = count(o, k); return n === null ? null : label(n) }
  switch (job) {
    case 'agreements':
      return join([c('renewed', n => `${n} renewed`), c('skipped', n => `${n} skipped`)], 'Nothing to renew')
    case 'enterprise subscriptions':
      return join([c('renewed', n => `${n} renewed`), c('ended', n => `${n} ended`)], 'Nothing to renew')
    case 'subscriptions':
      return join([
        c('charged', n => `${n} charged`), c('already', n => `${n} already done`),
        c('rolled', n => `${n} rolled on`), c('skipped', n => `${n} skipped`),
      ], 'Nothing to renew')
    case 'documents': {
      const n = count(o, 'lapsed')
      return n === null ? 'Done' : n === 0 ? 'No documents lapsed' : `${plural(n, 'document')} lapsed`
    }
    case 'settlements': {
      const today = obj(o.today)
      const settled = today ? count(today, 'settled') : null
      const caught = Array.isArray(o.caught_up) ? o.caught_up.length : null
      const closed = count(o, 'closed')
      const parts = [
        settled === null ? null : `${plural(settled, 'partner')} settled`,
        closed === null ? null : `${plural(closed, 'statement')} closed`,
        caught === null ? null : `${plural(caught, 'month')} caught up`,
      ]
      return join(parts, 'No partners settled')
    }
    case 'financing':
      /* run_financing (spec 36): {expired, dropped, payouts, late, purged, failed}. */
      return join([
        c('expired', n => `${plural(n, 'application')} expired`),
        c('payouts', n => `${plural(n, 'payout')} recorded`),
        c('dropped', n => `${plural(n, 'call')} dropped`),
        c('late', n => `${plural(n, 'plan')} late for funding`),
        c('failed', n => `${plural(n, 'fault')}`),
      ], 'Nothing to expire or record')
    case 'retention': {
      /* run_retention (spec 38 part 8): {deleted, cleared, policies}, or
         {skipped} when the night was run from a session. */
      if (typeof o.skipped === 'string') return 'Skipped: runs only on the schedule'
      return join([
        c('deleted', n => `${plural(n, 'row')} deleted`),
        c('cleared', n => `${plural(n, 'value')} cleared`),
      ], 'Nothing was due')
    }
    case 'payments': {
      const n = count(o, 'expired')
      return n === null ? 'Done' : n === 0 ? 'No stale payments' : `${plural(n, 'stale payment')} expired`
    }
    case 'bundle selections': {
      const n = count(o, 'deleted')
      return n === null ? 'Done' : n === 0 ? 'No unused bundle selections' : `${plural(n, 'unused bundle selection')} deleted`
    }
    case 'baskets':
      return join([
        c('flagged', n => `${plural(n, 'basket line')} flagged`),
        c('cleared', n => `${plural(n, 'untouched basket')} cleared`),
      ], 'No baskets to flag or clear')
    case 'invoices': {
      /* Since 20261126100000 the job is run_invoicing: {orders, subscriptions,
         overdue}, each the result of its own function. Before, it was
         bill_account_orders alone: {invoices, orders}. */
      const orders = obj(o.orders), subs = obj(o.subscriptions), overdue = obj(o.overdue)
      if (orders || subs || overdue) {
        const n = orders ? count(orders, 'invoices') : null
        const m = subs ? count(subs, 'invoices') : null
        /* Since 20261128100000: supplementary (-S2) invoices and part-month lines. */
        const s2 = subs ? count(subs, 'supplementary') : null
        const pm = subs ? count(subs, 'part_months') : null
        const k = overdue ? count(overdue, 'overdue') : null
        return join([
          n === null ? null : plural(n, 'order invoice'),
          m === null ? null : plural(m, 'subscription invoice'),
          s2 === null ? null : plural(s2, 'supplementary invoice'),
          pm === null ? null : plural(pm, 'part-month line'),
          k === null ? null : `${k} now overdue`,
        ], 'Nothing to invoice')
      }
      return join([
        c('invoices', n => `${plural(n, 'invoice')} raised`),
        c('orders', n => `${plural(n, 'order')} billed`),
      ], 'Nothing to invoice')
    }
    case 'risk': {
      const n = count(o, 'scored')
      if (n === null) return 'Done'
      if (n === 0) return 'No accounts to score'
      return `${plural(n, 'account')} scored, ${count(o, 'review') ?? 0} to review, ${count(o, 'high') ?? 0} high`
    }
    case 'usage': {
      /* 20261219100000: rate_usage, {rated, restated, adjustments, skipped: [...]}. */
      const n = count(o, 'rated'), m = count(o, 'adjustments')
      const held = Array.isArray(o.skipped) ? o.skipped.length : count(o, 'skipped')
      if (n === null && m === null) return 'Done'
      if (!n && !m && !held) return 'Nothing to rate'
      return [
        `${plural(n ?? 0, 'meter')} rated`, `${plural(m ?? 0, 'adjustment')}`,
        held ? `${held} could not be rated` : null,
      ].filter(Boolean).join(', ')
    }
    case 'protection': {
      /* 20261221100000: release_due_protections, {released, closed, reminded, faults}. */
      const parts = [
        c('released', n => `${plural(n, 'protection')} released`),
        c('closed', n => `${n} closed`),
        c('reminded', n => `${plural(n, 'buyer')} reminded`),
        c('faults', n => `${plural(n, 'fault')} recorded`),
      ]
      return join(parts, 'No protections due')
    }
    case 'tax-rules': {
      /* 20261214300000: {applied} = e-invoicing rule changes whose date came. */
      const n = count(o, 'applied')
      return n === null ? 'Done' : n === 0 ? 'No rule changes due' : `${plural(n, 'rule change')} applied`
    }
    case 'reminders':
      /* run_reminders (20261127400000): {sent, already_sent, skipped, deferred,
         expired, delivered, suppressed, …}. Suppressed: logged, but no gateway carries
         the channel yet. */
      return join([
        c('sent', n => `${plural(n, 'reminder')} sent`),
        c('delivered', n => `${n} delivered in-app`),
        c('suppressed', n => `${n} not sent (no gateway)`),
        c('already_sent', n => `${n} already sent`),
        c('deferred', n => `${n} held for tomorrow`),
        c('expired', n => `${n} held too long, dropped`),
        c('skipped', n => `${n} skipped`),
      ], 'No reminders due')
    default:
      return 'Done'
  }
}
