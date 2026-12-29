import { useState, useEffect, useCallback } from 'react'
import { Bell, Check, Minus, Lock, History, RotateCcw, ChevronDown } from 'lucide-react'
import { loadMine, savePreference, resetPreference } from '../lib/notificationRepo'
import type { NotificationBook } from '../lib/notificationRepo'
import {
  myRules, byCategory, summarisePrefs, toggleKind, validatePreference, orderKinds,
  filterLog, notDelivered, explain, when, STATE_LABEL, PERSONA_LABEL,
} from '../lib/notifications'
import { Btn } from './ui/Btn'
import { loadMyStatus, saveMyOptout, saveMyMarketingConsent } from '../lib/notifyRepo'
import type { MyStatus } from '../lib/notifyRepo'
import { quietLine } from '../lib/notify'
import type { Persona, KindId, Effective, LogState, LogEntry, Preference } from '../lib/notifications'

/* One preferences screen, shared by the seller, the enterprise buyer and the
 * customer. Their consoles look different but their choice is the same one, and
 * three copies of it would be three places for the rules to drift apart.
 *
 * What a recipient can do here is deliberately narrow. The marketplace decides
 * what is worth sending and on which channels; this screen decides where, among
 * those, it reaches you — and refuses, in plain words, the two things the
 * database will refuse anyway: silencing something mandatory, and picking a
 * channel nothing is written for.
 */

export function NotificationPreferencesView({
  persona, partnerId, onToast,
}: {
  persona: Persona
  /* Set for a seller: their choices are made once for the whole account, because
     "who at your company hears this" is a company decision. */
  partnerId?: string
  onToast?: (msg: string, kind?: 'success' | 'error') => void
}) {
  const [book, setBook] = useState<NotificationBook | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const [showHistory, setShowHistory] = useState(false)
  const [note, setNote] = useState<{ text: string; bad: boolean } | null>(null)

  const reload = useCallback(async () => setBook(await loadMine(persona)), [persona])
  useEffect(() => { void reload() }, [reload])

  const say = (text: string, bad = false) => {
    setNote({ text, bad })
    onToast?.(text, bad ? 'error' : 'success')
    setTimeout(() => setNote(null), 5000)
  }

  if (!book) {
    return <div className="np-loading">Loading your preferences…</div>
  }

  const scope: 'user' | 'partner' = partnerId ? 'partner' : 'user'
  const mine = myRules(book.rules, persona, book.preferences)
  const summary = summarisePrefs(mine)
  const groups = byCategory(mine, book.events)

  const setEnabled = async (e: Effective, enabled: boolean) => {
    const check = validatePreference(e.rule, enabled, enabled ? e.kinds : [])
    if (!check.ok) { say(check.reason, true); return }
    setBusy(e.rule.id)
    const res = await savePreference({
      rule: e.rule, current: e, enabled, kinds: enabled ? e.kinds : [], scope, partnerId,
    })
    setBusy(null)
    say(res.ok ? res.note ?? 'Saved' : res.reason, !res.ok)
    if (res.ok) await reload()
  }

  const flipKind = async (e: Effective, kind: KindId) => {
    const out = toggleKind(e.rule, e, kind)
    if (!out.ok) { say(out.reason, true); return }
    setBusy(e.rule.id)
    const res = await savePreference({
      rule: e.rule, current: e, enabled: e.enabled, kinds: out.kinds!, scope, partnerId,
    })
    setBusy(null)
    say(res.ok ? res.note ?? 'Saved' : res.reason, !res.ok)
    if (res.ok) await reload()
  }

  const restore = async (e: Effective) => {
    if (!e.pref) return
    setBusy(e.rule.id)
    const res = await resetPreference(e.pref, e.rule)
    setBusy(null)
    say(res.ok ? res.note ?? 'Reset' : res.reason, !res.ok)
    if (res.ok) await reload()
  }

  return (
    <div className="np-stack">
      <Banner>
        Pick what reaches you and where. The switch turns a whole subject off; the chips beside it decide which
        channels the ones you keep are sent on.
        <br />
        <strong>{summary.on} of {summary.total} on</strong>
        {summary.byKind.length > 0 && <> · {summary.byKind.map(k => `${k.kind} ${k.count}`).join(' · ')}</>}
        {summary.locked > 0 && <> · {summary.locked} cannot be switched off</>}
        {scope === 'partner' && <> · these apply to everybody on the {partnerId} account</>}
      </Banner>

      {note && (
        <div className={`np-note${note.bad ? ' np-note--bad' : ''}`}>{note.text}</div>
      )}

      {book.loadError && (
        <div className="np-note np-note--bad np-note--plain">{book.loadError}</div>
      )}

      {groups.map(group => (
        <Panel key={group.category} icon={<Bell size={18} aria-hidden="true" />} title={group.category}>
          <div>
            {group.items.map(e => {
              const templates = book.templates.filter(t => t.rule_id === e.rule.id)
              return (
                <RuleRow
                  key={e.rule.id}
                  entry={e}
                  busy={busy === e.rule.id}
                  sample={templates}
                  onEnabled={on => setEnabled(e, on)}
                  onKind={k => flipKind(e, k)}
                  onReset={() => restore(e)}
                />
              )
            })}
          </div>
        </Panel>
      ))}

      {mine.length === 0 && (
        <Panel icon={<Bell size={18} aria-hidden="true" />} title="Nothing is set up yet">
          <div className="np-empty">
            The marketplace has not published any notifications for {PERSONA_LABEL[persona].toLowerCase()} yet.
          </div>
        </Panel>
      )}

      {scope === 'user' && <DeliveryChoices book={book} persona={persona} onSaid={say} />}

      <Panel
        icon={<History size={18} aria-hidden="true" />}
        title="What was actually sent to you"
        subtitle={`${book.log.length} messages · including anything we decided not to send, and why`}
        action={
          <Btn variant="tertiary" size="sm" onClick={() => setShowHistory(s => !s)} aria-expanded={showHistory}>
            {showHistory ? 'Hide' : 'Show'}
            <span className={`np-chev${showHistory ? ' np-chev--open' : ''}`}><ChevronDown size={14} aria-hidden="true" /></span>
          </Btn>
        }
      >
        {showHistory ? <HistoryList log={book.log} /> : (
          <div className="np-empty">
            {notDelivered(book.log).length > 0
              ? `${notDelivered(book.log).length} of these never reached you. Open the list to see why.`
              : 'Everything we sent got through.'}
          </div>
        )}
      </Panel>

      <div className="np-foot">
        Anything about a payment failing, a service being interrupted or a price changing is always sent,
        whatever is set here — you would want to know, and in most places we are required to tell you. Those
        subjects still let you choose the channel, as long as one is left on.
      </div>
    </div>
  )
}

/* ------------------------------------------------ delivery (spec 37) -- */

/* What only the recipient can decide about delivery: dated consent to
   marketing, stopping a kind, and the quiet hours, stated. Absent before
   migration 20261224100000. */
function DeliveryChoices({ book, persona, onSaid }: {
  book: NotificationBook; persona: Persona; onSaid: (text: string, bad?: boolean) => void
}) {
  const [status, setStatus] = useState<MyStatus | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const reload = useCallback(async () => setStatus(await loadMyStatus()), [])
  useEffect(() => { void reload() }, [reload])
  if (!status?.available) return null

  const marketing = book.rules.filter(r => r.persona === persona && r.enabled && (r as { class?: string }).class === 'marketing')
  const external = (['email', 'sms', 'whatsapp', 'push'] as KindId[])
    .filter(k => book.rules.some(r => r.persona === persona && r.kinds.includes(k)))
  const stoppedOf = (k: string) => status.stopped.find(s => s.kind === k)
  const label = (k: string) => book.kinds.find(x => x.id === k)?.label ?? k
  const quiet = quietLine(status.quiet)

  const act = async (key: string, f: () => Promise<{ ok: true; note?: string } | { ok: false; reason: string }>) => {
    setBusy(key)
    const r = await f()
    setBusy(null)
    onSaid(r.ok ? r.note ?? 'Saved' : r.reason, !r.ok)
    if (r.ok) await reload()
  }

  return (
    <Panel icon={<Bell size={18} aria-hidden="true" />} title="How messages reach you"
      subtitle={quiet ?? 'Where messages may be stopped, and what you have agreed to'}>
      <div>
        {external.map(k => {
          const s = stoppedOf(k)
          return (
            <div key={k} className="np-row">
              <div className="np-row__main">
                <strong>{label(k)}</strong>
                <div className="np-row__sub">
                  {s ? `${label(k)} stopped on ${new Date(s.at).toLocaleDateString('en-GB', { day: '2-digit', month: 'short' })}${s.source === 'stop_keyword' ? ' because you replied STOP' : ''}. Mandatory messages still reach you another way.`
                     : 'On for everything you have chosen above.'}
                </div>
              </div>
              <Btn variant="secondary" size="sm" loading={busy === `o-${k}`}
                onClick={() => void act(`o-${k}`, () => saveMyOptout(k, !s))}>{s ? 'Resume' : `Stop ${label(k)}`}</Btn>
            </div>
          )
        })}
        {marketing.map(r => {
          const pref = book.preferences.find(p => p.rule_id === r.id && p.scope === 'user') as (Preference & { consented_at?: string | null }) | undefined
          const agreed = pref?.consented_at ? pref.kinds : []
          return (
            <div key={r.id} className="np-row">
              <div className="np-row__main">
                <strong>{r.name}</strong>
                <div className="np-row__sub">
                  Marketing is sent only with your consent.{pref?.consented_at ? ` Given on ${new Date(pref.consented_at).toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' })}.` : ' Not given.'}
                </div>
              </div>
              <div className="np-chips">
                {r.kinds.filter(k => k !== 'inapp').map(k => {
                  const on = agreed.includes(k)
                  return (
                    <Btn key={k} variant={on ? 'primary' : 'secondary'} size="sm" aria-pressed={on} loading={busy === `m-${r.id}-${k}`}
                      onClick={() => void act(`m-${r.id}-${k}`, () => saveMyMarketingConsent(r.id, on ? agreed.filter(x => x !== k) : [...agreed, k]))}>
                      {label(k)}
                    </Btn>
                  )
                })}
              </div>
            </div>
          )
        })}
      </div>
    </Panel>
  )
}

/* ------------------------------------------------------------------ rows -- */

function RuleRow({ entry, busy, sample, onEnabled, onKind, onReset }: {
  entry: Effective
  busy: boolean
  sample: { kind_id: KindId; subject: string; body: string }[]
  onEnabled: (on: boolean) => void
  onKind: (k: KindId) => void
  onReset: () => void
}) {
  const [open, setOpen] = useState(false)
  const { rule } = entry
  const allowed = orderKinds(rule.kinds)

  return (
    <div data-rule={rule.id} className={`np-rule${busy ? ' np-rule--busy' : ''}`}>
      <div className="np-rule__row">
        <div className="np-rule__main">
          <div className="np-rule__name">
            {rule.name}
            {rule.mandatory && (
              <span className="np-rule__flag np-rule__flag--info">
                <Lock size={10} aria-hidden="true" /> always sent
              </span>
            )}
            {entry.customised && (
              <span className="np-rule__flag">you changed this</span>
            )}
          </div>
          <div className="np-rule__why">{rule.why}</div>
          <div className="np-rule__meta">
            <span>{rule.throttle}</span>
            <span>Goes to: {rule.audience}</span>
            <span>Last sent: {rule.last_sent ?? 'never'}</span>
            <button type="button" onClick={() => setOpen(o => !o)} aria-expanded={open} className="np-link">
              {open ? 'Hide the wording' : 'See what it says'}
            </button>
            {entry.pref && (
              <button type="button" onClick={onReset} className="np-link np-link--quiet">
                <RotateCcw size={10} aria-hidden="true" /> Back to default
              </button>
            )}
          </div>
        </div>

        <div className="np-chips">
          {allowed.map(k => {
            const on = entry.kinds.includes(k)
            const last = on && entry.kinds.length === 1
            const stuck = last && (rule.mandatory || entry.enabled)
            return (
              <button
                key={k}
                type="button"
                onClick={() => onKind(k)}
                disabled={busy}
                aria-pressed={on}
                title={stuck
                  ? rule.mandatory
                    ? 'This has to reach you somewhere — add another channel first'
                    : 'It would have nowhere to go. Turn the whole subject off instead.'
                  : undefined}
                /* With the whole subject off, a chosen channel is drawn as an
                   outline rather than faded to 45%: faded white-on-teal was
                   2.32:1, and the chip is still a live control. */
                className={`c-chip np-chip${on && !entry.enabled ? ' np-chip--idle' : ''}${busy ? ' np-chip--busy' : ''}`}
              >
                {on ? <Check size={12} aria-hidden="true" /> : <Minus size={12} aria-hidden="true" />}
                {k}
              </button>
            )
          })}
        </div>

        <button
          type="button"
          className={`np-switch${entry.enabled ? ' np-switch--on' : ''}`}
          onClick={() => onEnabled(!entry.enabled)}
          disabled={busy || rule.mandatory}
          aria-label={`Turn ${rule.name} ${entry.enabled ? 'off' : 'on'}`}
          title={rule.mandatory ? 'This one cannot be switched off — choose where it reaches you instead' : undefined}
        >
          <span className="np-switch__thumb" aria-hidden="true" />
        </button>
      </div>

      {open && (
        <div className="np-sample-list">
          {sample.filter(s => entry.kinds.includes(s.kind_id)).map(s => (
            <div key={s.kind_id} className="np-sample">
              <div className="np-sample__kind">{s.kind_id.toUpperCase()}</div>
              <div className="np-sample__subject">{s.subject}</div>
              <div className="np-sample__body">{s.body}</div>
            </div>
          ))}
          {sample.filter(s => entry.kinds.includes(s.kind_id)).length === 0 && (
            <div className="np-empty">
              Nothing is going out on this while every channel is off.
            </div>
          )}
        </div>
      )}
    </div>
  )
}

/* --------------------------------------------------------------- history -- */

function HistoryList({ log }: { log: LogEntry[] }) {
  const [state, setState] = useState<LogState | 'all'>('all')
  const rows = filterLog(log, { state })

  return (
    <div>
      <div className="np-chips np-chips--history">
        {(['all', 'delivered', 'failed', 'suppressed'] as const).map(s => (
          <button key={s} type="button" className="c-chip" aria-pressed={state === s} onClick={() => setState(s)}>
            {s === 'all' ? 'Everything' : STATE_LABEL[s]}
            {' '}({s === 'all' ? log.length : log.filter(e => e.state === s).length})
          </button>
        ))}
      </div>

      {rows.length === 0 && <div className="np-empty">Nothing here.</div>}

      {rows.map(e => (
        <div key={e.id} className="np-log">
          <div className="np-log__head">
            <div className="np-log__subject">{e.subject}</div>
            <div className={`np-log__state np-log__state--${e.state}`}>
              {STATE_LABEL[e.state]} · {e.kind_id} · {when(e.sent_at)}
            </div>
          </div>
          <div className="np-log__body">{e.body}</div>
          {(e.state === 'failed' || e.state === 'suppressed') && (
            <div className={`np-log__why np-log__state--${e.state}`}>{explain(e)}</div>
          )}
        </div>
      ))}
    </div>
  )
}

/* ---------------------------------------------------------------- chrome -- */

/* Deliberately plain, because this component is dropped into three consoles
   with three different card components. Borrowing one console's Card would
   make the other two look like a mistake. */
function Panel({ icon, title, subtitle, action, children }: {
  icon: React.ReactNode; title: string; subtitle?: string
  action?: React.ReactNode; children: React.ReactNode
}) {
  return (
    <div className="np-panel">
      <div className="np-panel__head">
        <div className="np-panel__title">
          <span className="np-panel__icon">{icon}</span>
          <div>
            <div className="np-panel__name">{title}</div>
            {subtitle && <div className="np-panel__sub">{subtitle}</div>}
          </div>
        </div>
        {action}
      </div>
      {children}
    </div>
  )
}

function Banner({ children }: { children: React.ReactNode }) {
  return (
    <div className="np-banner">
      <span className="np-banner__icon"><Bell size={20} aria-hidden="true" /></span>
      <div className="np-banner__text">{children}</div>
    </div>
  )
}
