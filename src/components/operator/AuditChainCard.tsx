import { useState } from 'react'
import { SectionCard, Btn, fmtDateTime } from './shared'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { StatusBadge } from '../ui/StatusBadge'
import { verifyAuditChain } from '../../lib/auditRepo'
import type { AuditTable, ChainReport } from '../../lib/auditRepo'

/* Operator › Audit › Verify chain (spec 38 part 6, section 12). The server
   recomputes every link of both logs (verify_audit_chain, audit at read) and
   this card says what it found: the first broken link, or "Intact since"
   the date the chain started. Nothing here is computed in the browser, and
   nothing is shown before it has been checked. */

const LOGS: { table: AuditTable; label: string }[] = [
  { table: 'operator_audit_log', label: 'Operator log' },
  { table: 'consumer_audit_log', label: 'Customer log' },
]

/** The line under a log's figure. Exported for the tests. */
export function chainLine(r: ChainReport): string {
  if (r.intact) return r.since ? `Intact since ${fmtDateTime(r.since)}` : 'Intact'
  const b = r.broken
  if (!b) return 'The chain does not hold.'
  const where = b.id ? `${b.id}${b.seq != null ? ` (link ${b.seq})` : ''}` : (b.seq != null ? `link ${b.seq}` : 'the chain')
  return `First broken link: ${where}`
}

type State =
  | { kind: 'idle' }
  | { kind: 'checking' }
  | { kind: 'done'; reports: ChainReport[] }
  | { kind: 'failed'; reason: string }

export function AuditChainCard() {
  const [state, setState] = useState<State>({ kind: 'idle' })

  const verify = async () => {
    setState({ kind: 'checking' })
    const reports: ChainReport[] = []
    for (const log of LOGS) {
      const res = await verifyAuditChain(log.table)
      if (!res.ok) { setState({ kind: 'failed', reason: res.reason }); return }
      reports.push(res.report)
    }
    setState({ kind: 'done', reports })
  }

  return (
    <SectionCard title="Chain integrity"
      subtitle="Each entry carries the hash of the one before it, written by the server. Verifying recomputes every link."
      action={<Btn variant="secondary" size="sm" loading={state.kind === 'checking'} onClick={verify}>Verify chain</Btn>}>
      <div className="c-section-pad c-stack">
        {state.kind === 'idle' && (
          <p className="c-sub">Not verified yet. Verify chain checks both logs on the server.</p>
        )}
        {state.kind === 'checking' && <p className="c-sub" role="status">Checking every link…</p>}
        {state.kind === 'failed' && <p className="c-sub" role="alert">{state.reason}</p>}
        {state.kind === 'done' && (
          <>
            <KpiRow>
              {state.reports.map(r => {
                const label = LOGS.find(l => l.table === r.table)?.label ?? r.table
                return (
                  <KpiCard key={r.table} label={label} value={r.intact ? 'Intact' : 'Broken'}
                    tone={r.intact ? 'success' : 'danger'} variant={r.intact ? undefined : 'risk'}
                    status={`${r.checked} ${r.checked === 1 ? 'entry' : 'entries'} checked`}
                    context={chainLine(r)} />
                )
              })}
            </KpiRow>
            {state.reports.filter(r => !r.intact && r.broken).map(r => (
              <p key={r.table} className="c-sub" role="alert">
                <StatusBadge tone="danger">{LOGS.find(l => l.table === r.table)?.label ?? r.table}</StatusBadge>{' '}
                {r.broken!.reason}
                {r.broken!.when_ts ? ` Written ${fmtDateTime(r.broken!.when_ts)}.` : ''}
              </p>
            ))}
          </>
        )}
        <p className="c-sub">The chain is for detection, not prevention: it makes a changed or removed entry visible after the fact.</p>
      </div>
    </SectionCard>
  )
}
