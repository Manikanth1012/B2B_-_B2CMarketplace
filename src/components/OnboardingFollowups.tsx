import { useEffect, useState } from 'react'
import { Callout } from './OnboardingJourney'
import { listFollowups } from '../lib/onboardingRequirementsRepo'
import type { Followup } from '../lib/onboardingRequirementsRepo'

/* A due date as the calendar day it is: `new Date('2026-12-31')` is midnight
   UTC, which is the 30th anywhere west of Greenwich. */
export function dueDay(iso: string): string {
  const [y, m, d] = iso.slice(0, 10).split('-').map(Number)
  if (!y || !m || !d) return iso
  return new Date(y, m - 1, d).toLocaleDateString('en-US', { day: 'numeric', month: 'short', year: 'numeric' })
}

/**
 * What the marketplace has asked an approved seller or business for since it
 * was approved (spec 21): a document a newly published requirement version
 * added, or one past its validity. Read through the follow-ups' own row level
 * security, so a seller or account sees only theirs. Nothing shows when there
 * is nothing open, or before migration 20261201100000 is applied.
 */
export function OnboardingFollowups({ partnerId, accountId }: { partnerId?: string; accountId?: string }) {
  const [rows, setRows] = useState<Followup[]>([])

  useEffect(() => {
    let live = true
    void listFollowups({ state: ['open', 'overdue'], partnerId, accountId }).then(r => {
      if (live) setRows(r.ok ? r.value : [])
    })
    return () => { live = false }
  }, [partnerId, accountId])

  if (rows.length === 0) return null
  const overdue = rows.filter(f => f.state === 'overdue').length
  return (
    <Callout tone={overdue ? 'warning' : 'info'}
      title={rows.length === 1 ? 'The marketplace needs a document from you' : `The marketplace needs ${rows.length} documents from you`}>
      <ul className="onb-followups" aria-label="Documents the marketplace has asked for">
        {rows.map(f => (
          <li key={f.id}>
            {f.reason}: {f.document_label}, due {dueDay(f.due_on)}
            {f.state === 'overdue' && <strong className="onb-followups__late"> (overdue)</strong>}
          </li>
        ))}
      </ul>
      <p className="onb-followups__note">
        Send each one to the marketplace desk. Missing a date flags your account for the desk to follow up; it does
        not suspend it.
      </p>
    </Callout>
  )
}
