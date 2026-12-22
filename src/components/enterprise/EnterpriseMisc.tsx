import { useState, useEffect } from 'react'
import { SectionCard, Table, Td, EmptyState, PageHeader } from '../operator/shared'
import { StatusBadge } from '../ui/StatusBadge'
import { Callout } from '../OnboardingJourney'
import { Pager, usePaging } from '../Pager'
import { loadAccount } from '../../lib/enterpriseRepo'
import { loadAdmin } from '../../lib/enterpriseAdminRepo'
import { auditTrail } from '../../lib/enterpriseAdmin'
import type { AuditEntry } from '../../lib/enterpriseAdmin'
import { day } from '../../lib/enterprise'
import { loadUnitLog } from '../../lib/businessUnitsRepo'
import { unitLogEntries } from '../../lib/businessUnits'

/* The audit log.
 *
 * It is derived from the requisitions, invoices and people already on the
 * account rather than kept as a second record of the same events. Five
 * hand-typed lines were how this page came to name an "Anita Rao" who does not
 * exist while every requisition on the account was raised by Anita Desai — a
 * log that can disagree with the screens it describes is worse than no log,
 * because somebody will quote it.
 */
export function EnterpriseAudit() {
  const [entries, setEntries] = useState<AuditEntry[] | null>(null)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    void (async () => {
      const [account, admin, unitLog] = await Promise.all([loadAccount(), loadAdmin(), loadUnitLog()])
      setError(account.loadError ?? admin.loadError ?? null)
      const trail = auditTrail({
        requisitions: account.requisitions,
        invoices: account.invoices,
        people: admin.people,
      }, account.account?.currency ?? 'USD')
      /* Spec 31: who changed the units, their rules and who sits where.
         Nothing before the units migration. */
      const units = unitLog.length ? unitLogEntries(unitLog, admin.people, account.units ?? []) : []
      setEntries([...trail, ...units].sort((a, b) => b.when.localeCompare(a.when)))
    })()
  }, [])

  /* An append-only log only grows — 26 entries today and more every week —
     so it is paged like every other record list. Above the loading guard:
     `usePaging` is a hook, and a hook below an early return runs on some
     renders and not others. */
  const page = usePaging(entries ?? [])

  if (!entries) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Audit Log"
        description={<><strong>Your account only.</strong> Who raised what, who signed it and what it cost — the evidence trail behind your
          procurement. It is drawn from the records themselves, so it cannot drift from what the other screens show.</>} />

      {error && <Callout tone="warning" title="Some of this did not load">{error}</Callout>}

      <SectionCard title="Recent activity" subtitle={`${entries.length} entries, newest first`}>
        {entries.length === 0
          ? <EmptyState message="Nothing has happened on this account yet." />
          : (
            <Table headers={['When', 'Who', 'Action', 'Detail', 'Severity']}>
              {page.rows.map((e, i) => (
                <tr key={i}>
                  <Td kind="date">{day(e.when)}</Td>
                  <Td kind="text" clamp>{e.who}</Td>
                  <Td kind="text" clamp>{e.action}</Td>
                  <Td kind="text" clamp>{e.detail}</Td>
                  <Td kind="status">
                    <StatusBadge tone={e.severity === 'high' ? 'danger' : e.severity === 'normal' ? 'info' : 'neutral'}>
                      {e.severity}
                    </StatusBadge>
                  </Td>
                </tr>
              ))}
            </Table>
          )}
        <Pager page={page} noun="entries" />
      </SectionCard>

      <p style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', maxWidth: '72ch' }}>
        Entries cannot be edited or deleted. What you can read here depends on your role — somebody who cannot see the
        billing position does not see invoice lines in this log either.
      </p>
    </div>
  )
}
