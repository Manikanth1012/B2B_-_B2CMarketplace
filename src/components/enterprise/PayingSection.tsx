import { SectionCard } from '../operator/shared'
import { Callout } from '../OnboardingJourney'
import {
  hasPaying, netLabel, availableCreditLine, estimateSentence, payingHold, holdSentence,
} from '../../lib/credit'
import type { Position, Fmt } from '../../lib/credit'
import { day } from '../../lib/enterprise'

/* How a business pays for what it raises (spec 30): on account, against its
 * credit limit, invoiced on its terms. A fixed section rather than a picker,
 * because on account is the only way a business pays today.
 *
 * It warns before raising when the approval would be held, and never stops
 * Raise: a hold is not a refusal, and `guard_requisition_credit` is what
 * decides. Before the migration (no spec 30 columns on the position) it draws
 * nothing; with no position at all it says so and raising works as before.
 */
export function PayingSection({ loaded, position, amount, currency, invoices, today, fmt }: {
  /* Whether the account has finished loading: nothing is said before. */
  loaded: boolean
  position: Position | null
  amount: number
  currency: string
  invoices: readonly { id: string; due: string; status: string }[]
  today: string
  fmt: Fmt
}) {
  if (!loaded) return null
  if (!position) {
    return (
      <SectionCard title="Paying" pad>
        <p className="c-text-sm c-text-muted c-m-0">Credit position unavailable</p>
      </SectionCard>
    )
  }
  if (!hasPaying(position)) return null

  const days = position.net_days ?? 30
  const hold = payingHold(position, amount, currency, invoices)

  return (
    <SectionCard title="Paying" pad>
      <div className="c-vstack--tight">
        <Fact label="How" value={`On account · ${netLabel(days)}`} />
        <Fact label="Credit" value={availableCreditLine(position, fmt)} />
        <Fact label="Due" value={estimateSentence(today, days, day)} />
        {hold && (
          <Callout tone="warning" title="This will be held on credit">
            {holdSentence(hold, position.currency, fmt, day)}
          </Callout>
        )}
      </div>
    </SectionCard>
  )
}

function Fact({ label, value }: { label: string; value: string }) {
  return (
    <div>
      <div className="c-text-xs c-text-muted">{label}</div>
      <div className="c-text-sm c-w-600">{value}</div>
    </div>
  )
}
