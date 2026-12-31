import { useCallback, useEffect, useState } from 'react'
import { RotateCcw } from 'lucide-react'
import { SectionCard, Table, Td, StatusPill, EmptyState, Btn, fmtDate, fmtMoney, fmtDateTime, toast } from './shared'
import { Callout } from '../OnboardingJourney'
import { loadNotYetSettled, retryHolds, retrySummary } from '../../lib/settlementHoldsRepo'
import type { Got, NotYetSettled as Book, UnsettledLine } from '../../lib/settlementHoldsRepo'
import { loadProtectionHoldIds } from '../../lib/protectionRepo'

/* Operator › Settlement › Not yet settled (spec 15).
 *
 * Every sale now writes a settlement line when it is delivered. Most go
 * straight into the seller's open period; this is the rest:
 *   - held: written with no figure because a rate, the seller's terms or a
 *     commission plan was missing. Nothing invents one, so it waits here.
 *   - late: dated in a period the seller had already been settled for, so it
 *     moved to the next one. The date it really happened is kept.
 *   - faults: a sale that could not be written at all. The delivery still went
 *     through; the fault is what is left to put right.
 */

/* ISO day as a local date, so the day printed is the day stored. */
const day = (iso: string | null) => (iso ? fmtDate(`${iso}T00:00:00`) : '—')

const KIND_LABEL: Record<string, string> = {
  part: 'Delivered part', order: 'Order', invoice_line: 'Subscription invoice line',
  refund: 'Refund', posting: 'Ledger posting', retax: 'Tax basis (reverse charge or exempt)',
  refund_untaxed: 'Refund over the untaxed gross (reverse charge or exempt)', reseller: 'Reseller commission',
}

export function NotYetSettled({ onOpenProtection }: { onOpenProtection?: () => void } = {}) {
  const [book, setBook] = useState<Got<Book> | null>(null)
  const [busy, setBusy] = useState(false)
  /* Spec 33: lines held under buyer protection have their own queue. */
  const [protectedIds, setProtectedIds] = useState<Set<string>>(new Set())

  const reload = useCallback(async () => {
    const [b, ids] = await Promise.all([loadNotYetSettled(), loadProtectionHoldIds()])
    setProtectedIds(ids)
    setBook(b)
  }, [])
  useEffect(() => { void reload() }, [reload])

  if (!book) return <p role="status" className="c-sub">Loading what is not yet settled…</p>
  if (!book.ok) {
    return book.missing
      ? <Callout tone="info" title="Sales do not reach settlement yet">
          The migration that writes a settlement line for every delivered sale (20261216100000) has not been applied,
          so there is nothing held or late to show.
        </Callout>
      : <Callout tone="danger" title="What is not yet settled did not load">{book.error}</Callout>
  }

  const b = { ...book.value, held: book.value.held.filter(l => !protectedIds.has(l.id)) }
  const underProtection = book.value.held.length - b.held.length
  const seller = (l: UnsettledLine) => {
    const id = l.partner_id ?? l.held_for
    return id ? (b.partners[id] ?? id) : '—'
  }

  const retry = async () => {
    setBusy(true)
    const r = await retryHolds()
    setBusy(false)
    toast(r.ok ? retrySummary(r.value) : r.error, r.ok ? 'success' : 'error')
    await reload()
  }

  return (
    <>
      {underProtection > 0 && (
        <Callout tone="info" title={`${underProtection} ${underProtection === 1 ? 'line is' : 'lines are'} under buyer protection`}>
          They are paid by the buyer and released when the buyer confirms or the window passes, so they are not listed here.{' '}
          {onOpenProtection && <Btn size="sm" variant="tertiary" onClick={onOpenProtection}>See Buyer protection</Btn>}
        </Callout>
      )}
      <SectionCard
        title="Held"
        subtitle={b.held.length === 0
          ? 'Every sale written so far has its figures.'
          : `${b.held.length} ${b.held.length === 1 ? 'line waits' : 'lines wait'} for a rate, terms or a plan. Not paid until released.`}
        action={
          <Btn size="sm" variant="secondary" onClick={() => void retry()} disabled={busy}>
            <RotateCcw size={14} /> {busy ? 'Retrying…' : 'Retry'}
          </Btn>
        }>
        {b.held.length === 0 ? <EmptyState message="Nothing is held" /> : (
          <Table headers={['Seller', 'Order', 'Item', 'Sold', 'Amount', 'Why it is held']}>
            {b.held.map(l => (
              <tr key={l.id}>
                <Td kind="text">{seller(l)}</Td>
                <Td kind="id"><span className="c-mono">{l.order_ref}</span></Td>
                <Td kind="text">{l.product_name}</Td>
                <Td kind="date">{day(l.occurred_on)}</Td>
                <Td kind="num">{l.orig_gross == null ? '—' : `${fmtMoney(l.orig_gross)} ${l.orig_currency ?? ''}`.trim()}</Td>
                <Td kind="text">
                  <StatusPill status="degraded" label="held" /> <span className="c-sub">{l.held_reason}</span>
                </Td>
              </tr>
            ))}
          </Table>
        )}
      </SectionCard>

      <SectionCard
        title="Late"
        subtitle={b.late.length === 0
          ? 'No sale arrived after its period was settled.'
          : `${b.late.length} ${b.late.length === 1 ? 'line' : 'lines'} sold in a period already settled, moved to the next one. Paid at the next run.`}>
        {b.late.length === 0 ? <EmptyState message="Nothing is late" /> : (
          <Table headers={['Seller', 'Order', 'Item', 'Sold on', 'Settles in period from', 'Gross (USD)', 'Net (USD)']}>
            {b.late.map(l => (
              <tr key={l.id}>
                <Td kind="text">{seller(l)}</Td>
                <Td kind="id"><span className="c-mono">{l.order_ref}</span></Td>
                <Td kind="text">{l.product_name}{l.source === 'refund' && <span className="c-sub"> · refund</span>}{l.source === 'tax_basis' && <span className="c-sub"> · tax correction</span>}</Td>
                <Td kind="date">{day(l.late_from)}</Td>
                <Td kind="date">{day(l.occurred_on)}</Td>
                <Td kind="num">{fmtMoney(l.gross)}</Td>
                <Td kind="num">{fmtMoney(l.net)}</Td>
              </tr>
            ))}
          </Table>
        )}
      </SectionCard>

      {b.faults.length > 0 && (
        <SectionCard title="Could not be written" subtitle={`${b.faults.length} open. The sale itself went through; Retry tries again.`}>
          <Table headers={['What', 'Reference', 'Seller', 'Last tried', 'Fault']}>
            {b.faults.map(f => (
              <tr key={f.id}>
                <Td kind="text">{KIND_LABEL[f.kind] ?? f.kind}</Td>
                <Td kind="id"><span className="c-mono">{f.ref}</span></Td>
                <Td kind="text">{f.partner_id ? (b.partners[f.partner_id] ?? f.partner_id) : '—'}</Td>
                <Td kind="date">{fmtDateTime(f.last_at)}</Td>
                <Td kind="text"><span className="c-sub">{f.fault}</span></Td>
              </tr>
            ))}
          </Table>
        </SectionCard>
      )}
    </>
  )
}
