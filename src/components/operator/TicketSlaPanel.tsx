import { StatusBadge } from '../ui/StatusBadge'
import { duration } from '../../lib/support'
import {
  STATE_TEXT, stateTone, minutesLeft, fmtLeft, fmtRelative, meterPct, responseStanding, provenance,
} from '../../lib/ticketSla'
import type { TicketSla, EscalationEvent, TicketingConnection } from '../../lib/ticketSla'
import { Btn, fmtDateTime } from './shared'

/* A share of a target used, as a bar. Token colours only; the words beside it
   carry the figure, so the bar is never the only way to read it. */
function Meter({ label, pct, tone }: { label: string; pct: number; tone: 'ok' | 'warning' | 'danger' | 'done' }) {
  return (
    <div className="c-meter" role="meter" aria-label={label} aria-valuemin={0} aria-valuemax={100} aria-valuenow={pct}>
      <span className={`c-meter__fill c-meter__fill--${tone}`} style={{ width: `${pct}%` }} />
    </div>
  )
}

/**
 * The SLA panel above a ticket's conversation (spec 24): first response and
 * resolution against target, the escalation ladder and its history, and where
 * the figures came from.
 */
export function TicketSlaPanel({ sla, openedAt, settled, events, request, connection, now, onDemoSync }: {
  sla: TicketSla
  openedAt: string
  /** Resolved or closed: the clock has stopped. */
  settled: boolean
  events: readonly EscalationEvent[]
  /** The ticket's latest escalation request to the central system, if any. */
  request: { status: 'pending' | 'failed'; system: string } | null
  connection: TicketingConnection | null
  now: Date
  /** Sandbox only: load sample central figures for this ticket. */
  onDemoSync?: () => void
}) {
  const resp = responseStanding(sla, openedAt, now)
  const left = minutesLeft(sla, now, settled)
  const target = sla.resolve_target_mins
  const usedPct = meterPct(sla.elapsed_mins, target)
  const resolveTone = sla.state === 'breached' ? 'danger' : sla.state === 'at_risk' ? 'warning' : sla.state === 'met' ? 'done' : 'ok'
  const over = settled && target != null && sla.elapsed_mins > target ? sla.elapsed_mins - target : 0

  return (
    <section className="c-sla" aria-label="SLA">
      <div className="c-sla__head">
        <h5 className="c-sla__title">SLA</h5>
        <StatusBadge tone={stateTone(sla.state)}>{STATE_TEXT[sla.state]}</StatusBadge>
        {sla.policy && <span className="c-sub">{sla.policy}</span>}
      </div>

      <div className="c-sla__clock">
        <div className="c-sla__label">First response</div>
        <Meter label="First response" pct={meterPct(resp.used, resp.target)}
          tone={resp.late ? 'danger' : resp.met ? 'done' : 'ok'} />
        <div className="c-sla__figures">
          {resp.met
            ? `Met in ${duration(resp.used)}${resp.target != null ? ` of ${duration(resp.target)}` : ''}${resp.late ? ' — late' : ''}`
            : `Due ${sla.respond_due_at ? fmtDateTime(sla.respond_due_at) : '—'} · ${duration(resp.used)}${resp.target != null ? ` of ${duration(resp.target)}` : ''}`}
        </div>
      </div>

      <div className="c-sla__clock">
        <div className="c-sla__label">Resolution</div>
        <Meter label="Resolution" pct={usedPct} tone={resolveTone} />
        <div className="c-sla__figures">
          {duration(sla.elapsed_mins)}{target != null ? ` of ${duration(target)}` : ''}
          {left !== null && ` · ${fmtLeft(left)}`}
          {over > 0 && ` · resolved ${duration(over)} over target`}
          {sla.paused_mins > 0 && ` · paused ${duration(sla.paused_mins)}`}
          {sla.paused_since && !settled && ' (clock paused now)'}
        </div>
      </div>

      <div className="c-sla__clock">
        <div className="c-sla__label">Escalation</div>
        <div className="c-sla__figures">
          {sla.escalation_level > 0
            ? <>Level {sla.escalation_level}{sla.escalated_to ? ` — with ${sla.escalated_to}` : ''}</>
            : 'Not escalated'}
        </div>
        {sla.next_escalation_at && (
          <div className="c-sla__figures">
            Next: level {sla.escalation_level + 1} {fmtRelative(sla.next_escalation_at, now)}
            {sla.next_escalation_to ? ` to ${sla.next_escalation_to}` : ''}
          </div>
        )}
        {request?.status === 'pending' && <div className="c-sla__pending">Escalation requested, waiting for {request.system}</div>}
        {request?.status === 'failed' && <div className="c-sla__failed">Escalation not confirmed — retry</div>}
        {events.length > 0 && (
          <ol className="c-sla__history" aria-label="Escalation history">
            {events.map(e => (
              <li key={e.id}>
                L{e.level} · {fmtDateTime(e.at)}{e.escalated_to ? ` · ${e.escalated_to}` : ''}
                {' · '}{e.by_kind === 'manual' ? `by ${e.by_name ?? 'the desk'}` : 'by the timer'}
                {e.reason ? <span className="c-sub"> — {e.reason}</span> : null}
              </li>
            ))}
          </ol>
        )}
      </div>

      <div className="c-sla__foot">
        <p className="c-sla__source">{provenance(sla, connection, now, fmtDateTime)}</p>
        {onDemoSync && <Btn variant="secondary" size="sm" onClick={onDemoSync}>Demo sync</Btn>}
      </div>
    </section>
  )
}
