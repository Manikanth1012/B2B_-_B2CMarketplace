/* Delivery rules (spec 37, phase 1), pure so they can be tested without a
   network. Each mirrors a database function in 20261224100000; the database
   is the authority and these explain it on the screens:

     routeDecision     notification_route (class, consent, gateway, address, opt-out)
     quietUntil        notify_quiet_until
     ianaOf            notify_iana
     nextAfterFailure  notify_mark_sent_core (retries, failover, the cap)
     receiptOutcome    notify_ingest_receipt_core (ranks, stale, failed after sent)
     sandboxOutcome    notify_sandbox_run (13, 77)
     waParams          notify_wa_params
     keywordAction     notify_keywords (phase 3 receives them)
     liveBlockers      notify_live_blockers
*/
export { smsSegments, isGsm7 } from '../../supabase/functions/_shared/notify/segments'

export type NotifyClass = 'transactional' | 'service' | 'marketing'
export type DeliveryState = 'queued' | 'sending' | 'sent' | 'delivered' | 'read' | 'failed' | 'suppressed'

/* ------------------------------------------------------------- routing -- */

export interface RouteInput {
  kind: string
  rule: { name: string; class: NotifyClass; mandatory: boolean; enabled: boolean; kinds: string[] } | null
  pref: { enabled: boolean; kinds: string[]; consented_at: string | null } | null
  /** Gateways per kind that the router would pick (null: none). */
  gateway: (kind: string) => string | null
  /** Whether the recipient has an address for a kind. */
  hasAddress: (kind: string) => boolean
  /** Whether that kind's address is opted out (all non-mandatory). */
  optedOut: (kind: string) => boolean
}

export type RouteResult =
  | { state: 'queued'; kind: string; gateway: string; cls: NotifyClass; movedFrom?: string }
  | { state: 'suppressed'; cls: NotifyClass; reason: string }
  | { state: 'delivered'; kind: 'inapp'; cls: NotifyClass; movedFrom: string }

export function routeDecision(i: RouteInput): RouteResult {
  const cls: NotifyClass = i.rule ? i.rule.class : 'transactional'
  const mandatory = !!i.rule?.mandatory
  if (i.rule && !i.rule.enabled) return { state: 'suppressed', cls, reason: `The rule "${i.rule.name}" is switched off.` }
  if (cls === 'marketing' && !(i.pref && i.pref.enabled && i.pref.kinds.includes(i.kind) && i.pref.consented_at)) {
    return { state: 'suppressed', cls, reason: 'Marketing needs the recipient\'s dated consent, and there is none.' }
  }
  if (i.pref && !mandatory) {
    if (!i.pref.enabled) return { state: 'suppressed', cls, reason: `The recipient switched "${i.rule!.name}" off.` }
    if (!i.pref.kinds.includes(i.kind)) return { state: 'suppressed', cls, reason: `The recipient chose not to get "${i.rule!.name}" by ${i.kind}.` }
  }
  const gw = i.gateway(i.kind)
  if (!gw) return { state: 'suppressed', cls, reason: `No connected gateway for ${i.kind}` }
  if (!i.hasAddress(i.kind)) return { state: 'suppressed', cls, reason: 'No address on file' }
  if (!i.optedOut(i.kind)) return { state: 'queued', kind: i.kind, gateway: gw, cls }
  if (!mandatory) return { state: 'suppressed', cls, reason: `${i.kind} stopped by the recipient.` }
  for (const k of (i.pref?.kinds ?? i.rule!.kinds)) {
    if (k === i.kind || k === 'inapp') continue
    const g = i.gateway(k)
    if (g && i.hasAddress(k) && !i.optedOut(k)) return { state: 'queued', kind: k, gateway: g, cls, movedFrom: i.kind }
  }
  return { state: 'delivered', kind: 'inapp', cls, movedFrom: i.kind }
}

/* --------------------------------------------------------- quiet hours -- */

/** "Asia/Kolkata (IST)" → "Asia/Kolkata", when the runtime knows the zone. */
export function ianaOf(zone: string | null | undefined): string | null {
  const z = (zone ?? '').trim().split(' ')[0]
  if (!z) return null
  try { new Intl.DateTimeFormat('en-GB', { timeZone: z }); return z } catch { return null }
}

const localParts = (at: Date, tz: string) => {
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-GB', {
    timeZone: tz, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit',
  }).formatToParts(at).map(x => [x.type, x.value]))
  return { y: +p.year, mo: +p.month, d: +p.day, mins: +p.hour * 60 + +p.minute + +p.second / 60 }
}

const toMins = (hhmm: string) => { const [h, m] = hhmm.split(':').map(Number); return h * 60 + (m || 0) }

/** The instant a local wall time in tz falls on (iterating the offset twice covers DST). */
function zonedInstant(y: number, mo: number, d: number, mins: number, tz: string): Date {
  let guess = Date.UTC(y, mo - 1, d, 0, mins)
  for (let k = 0; k < 2; k++) {
    const l = localParts(new Date(guess), tz)
    const asUtc = Date.UTC(l.y, l.mo - 1, l.d, 0, l.mins)
    guess += Date.UTC(y, mo - 1, d, 0, mins) - asUtc
  }
  return new Date(guess)
}

/** When a held message may go, or null when it is not held. */
export function quietUntil(cls: NotifyClass, kind: string, quiet: { starts: string; ends: string; classes: string[] } | null,
                           tz: string, at: Date): Date | null {
  if (!quiet || cls === 'transactional' || kind === 'email' || kind === 'inapp' || !quiet.classes.includes(cls)) return null
  const s = toMins(quiet.starts)
  const e = toMins(quiet.ends)
  const l = localParts(at, tz)
  let dayShift: number
  if (s > e) {
    if (l.mins >= s) dayShift = 1
    else if (l.mins < e) dayShift = 0
    else return null
  } else if (l.mins >= s && l.mins < e) dayShift = 0
  else return null
  const base = new Date(Date.UTC(l.y, l.mo - 1, l.d + dayShift))
  return zonedInstant(base.getUTCFullYear(), base.getUTCMonth() + 1, base.getUTCDate(), e, tz)
}

/** "We don't send non-urgent messages between 21:00 and 09:00 India time." */
export function quietLine(q: { starts: string; ends: string; market_name?: string } | null): string | null {
  if (!q) return null
  return `We don't send non-urgent messages between ${q.starts} and ${q.ends} ${q.market_name ?? 'local'} time.`
}

/* -------------------------------------------------- retries and receipts -- */

export function retryDelayMinutes(attempts: number): number | null {
  return ({ 1: 1, 2: 5, 3: 30, 4: 120 } as Record<number, number>)[attempts] ?? null
}

/** What a failed attempt leads to: failed (permanent or the 5th), or queued again, perhaps on the failover. */
export function nextAfterFailure(o: { attempts: number; onGateway: number; retryAttempts: number; permanent: boolean;
  failover: string | null; failoverReady: boolean; gateway: string; sandbox?: boolean }):
  { state: 'failed' } | { state: 'queued'; gateway: string; delayMinutes: number; failedOver: boolean } {
  const n = o.attempts + 1
  if (o.permanent || n >= 5) return { state: 'failed' }
  const over = o.onGateway + 1 >= Math.max(o.retryAttempts, 1) && !!o.failover && o.failoverReady
  return { state: 'queued', gateway: over ? o.failover! : o.gateway, delayMinutes: o.sandbox ? 0 : retryDelayMinutes(n)!, failedOver: over }
}

export const STATE_RANK: Record<string, number> = { queued: 0, sending: 1, sent: 2, delivered: 3, read: 4 }

export function receiptOutcome(current: DeliveryState, incoming: 'sent' | 'delivered' | 'read' | 'failed' | null): 'applied' | 'stale' | 'unmapped' {
  if (!incoming) return 'unmapped'
  if (current === 'failed' || current === 'suppressed') return 'stale'
  if (incoming === 'failed') return STATE_RANK[current] >= 3 ? 'stale' : 'applied'
  return STATE_RANK[incoming] <= STATE_RANK[current] ? 'stale' : 'applied'
}

/** The two digits a sandbox outcome is chosen by. */
export function sandboxDigits(address: string | null): string | null {
  if (!address) return null
  if (address.includes('@')) return /([0-9]{2})$/.exec(address.split('@')[0])?.[1] ?? null
  return address.replace(/\D/g, '').slice(-2)
}

export function sandboxOutcome(address: string | null, kind: string, attempts: number): 'permanent' | 'transient' | 'ok' {
  const d = sandboxDigits(address)
  if (kind !== 'push' && d === '13') return 'permanent'
  if (kind !== 'push' && d === '77' && attempts < 2) return 'transient'
  return 'ok'
}

/* -------------------------------------------- templates, keywords, mode -- */

/** A template's placeholder values read back from its filled body, in the order of `keys`. */
export function waParams(template: string, body: string, keys: string[]): string[] | null {
  if (!keys.length) return []
  const order = [...template.matchAll(/\{([a-z_][a-z0-9_]*)\}/g)].map(m => m[1])
  const pat = template.split(/\{[a-z_][a-z0-9_]*\}/).map(s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('([\\s\\S]*?)')
  const m = new RegExp(`^${pat}$`).exec(body)
  if (!m) return null
  const out: string[] = []
  for (const k of keys) {
    const i = order.indexOf(k)
    if (i < 0) return null
    out.push(m[i + 1])
  }
  return out
}

export interface Keyword { market: string; word: string; action: 'stop' | 'start' | 'help' }

/** An exact STOP, START or HELP word for the market (or every market), ignoring case and spaces. */
export function keywordAction(text: string, market: string, words: readonly Keyword[]): Keyword['action'] | null {
  const t = text.trim().toUpperCase().replace(/\s+/g, ' ')
  const hit = words.find(w => (w.market === '*' || w.market === market) && w.word === t)
  return hit?.action ?? null
}

/** The kinds that would stop live mode, as notify_live_blockers says. */
export function liveBlockers(rules: readonly { enabled: boolean; kinds: string[] }[],
                             gateways: readonly { kind: string | null; mode?: string; enabled: boolean; status?: string | null }[]): string[] {
  const used = new Set(rules.filter(r => r.enabled).flatMap(r => r.kinds).filter(k => k !== 'inapp'))
  return [...used].filter(k => !gateways.some(g => g.kind === k && g.mode === 'live' && g.enabled && g.status === 'verified')).sort()
}

/** What is known about a key, never the key: "Set in Vault" only when Vault
    says one is there; otherwise the hint as typed, or "Not set". */
export function keyStatus(hint: string | null | undefined, setOn: string | null | undefined, sandbox: boolean,
                          present?: boolean | null): string {
  if (sandbox) return 'Sandbox: no key'
  const d = setOn ? new Date(setOn) : null
  const when = d && !Number.isNaN(d.getTime()) ? ` · ${d.toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' })}` : ''
  if (present === false) return hint ? `Not set in Vault (hint ends ${hint.slice(-4)})` : 'Not set'
  if (present === true) return hint ? `Set in Vault · ends ${hint.slice(-4)}${when}` : 'Set in Vault'
  return hint ? `Hint ends ${hint.slice(-4)}${when}` : 'Not set'
}

export function webhookUrl(base: string, channel: string): string {
  return `${base.replace(/\/$/, '')}/functions/v1/notify-webhook/${channel}/receipt`
}
