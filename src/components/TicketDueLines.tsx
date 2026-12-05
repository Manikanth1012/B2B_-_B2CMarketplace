import type { RequesterSla } from '../lib/ticketSlaRepo'

function when(at: string): string {
  const d = new Date(at)
  return `${d.toLocaleDateString('en-GB', { day: '2-digit', month: 'short' })} ${d.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' })}`
}

/**
 * What a requester is promised on one ticket (spec 24): "We'll reply by …" and
 * "Target to resolve by …", from the same figures the desk works to. Nothing
 * when there are none (before the migration, or a settled ticket).
 */
export function TicketDueLines({ sla }: { sla: RequesterSla | undefined }) {
  if (!sla || sla.state === 'met') return null
  const reply = !sla.responded && sla.respond_due_at
  const resolve = sla.resolve_due_at
  if (!reply && !resolve) return null
  return (
    <div className="c-due-lines">
      {reply && <span>We&rsquo;ll reply by {when(sla.respond_due_at as string)}</span>}
      {resolve && (
        <span>
          Target to resolve by {when(resolve)}
          {sla.state === 'paused' && ' — the clock is paused while we wait on you'}
        </span>
      )}
    </div>
  )
}
