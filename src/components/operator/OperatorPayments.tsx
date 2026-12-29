/* Operator › Payments (spec 38 part 2): the payment mode and the providers.

   Sandbox: payments are played and no money moves; a shopper "pays" through
   the sandbox. Live: only a payment provider's signed webhook decides a
   payment. The switch to live is the server's to refuse, with its reason:
   never while a sandbox payment exists (the demo project never goes live,
   on purpose), never without a verified provider, and never back. It needs
   billing at full. The providers are read-only here: a provider is added
   with its adapter, its webhook secret in Vault, and its origin in the CSP. */
import { useCallback, useEffect, useState } from 'react'
import { StatusBadge } from '../ui/StatusBadge'
import { Btn, EmptyState, PageHeader, SectionCard, Table, TableRow, Td, fmtDateTime, toast } from './shared'
import { loadPaymentSettings, savePaymentMode } from '../../lib/payments/paymentsRepo'
import type { PaymentSettings } from '../../lib/payments/paymentsRepo'

export function OperatorPayments({ load = loadPaymentSettings, save = savePaymentMode }: {
  load?: typeof loadPaymentSettings
  save?: typeof savePaymentMode
}) {
  const [book, setBook] = useState<PaymentSettings | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [refused, setRefused] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)

  const reload = useCallback(async () => {
    const r = await load()
    if (r.ok) { setBook(r.value); setError(null) } else setError(r.reason)
  }, [load])

  useEffect(() => { void reload() }, [reload])

  const goLive = async () => {
    setBusy(true)
    setRefused(null)
    try {
      const r = await save('live')
      if (!r.ok) { setRefused(r.reason); return }
      toast('Payments are live')
      await reload()
    } finally { setBusy(false) }
  }

  return (
    <div className="c-stack">
      <PageHeader title="Payments"
        description="How payments are decided. In the sandbox nothing is charged; live, only the payment provider's signed answer decides a payment." />

      {error && <div role="alert" className="c-text-sm c-text-danger">{error}</div>}
      {!error && !book && <p role="status" className="c-text-sm c-text-subtle">Loading the payment settings…</p>}

      {book && (
        <>
          <SectionCard title="Payment mode" subtitle={book.mode === 'live'
            ? `Live since ${fmtDateTime(book.live_since)}. A live project never goes back to the sandbox.`
            : 'Sandbox: shoppers pay through a labelled stand-in, and no money moves.'}>
            <div className="c-row">
              <StatusBadge tone={book.mode === 'live' ? 'success' : 'warning'}>{book.mode === 'live' ? 'Live' : 'Sandbox'}</StatusBadge>
              {book.sandboxAttempts !== null && book.mode === 'sandbox' && (
                <span className="c-text-sm c-text-subtle">{book.sandboxAttempts} sandbox payments on this project</span>
              )}
            </div>
            {book.mode === 'sandbox' && (
              <div className="c-mt-2">
                <Btn size="sm" disabled={busy} onClick={() => void goLive()}>{busy ? 'Asking…' : 'Switch to live'}</Btn>
              </div>
            )}
            {refused && (
              <div role="alert" className="c-mt-2 c-text-sm c-text-danger">Not switched: {refused}</div>
            )}
          </SectionCard>

          <SectionCard title="Payment providers" subtitle="Each provider's webhook secret is kept in Vault as payment_webhook_<psp>. Live mode needs a verified provider that is not the sandbox.">
            {book.providers.length === 0 ? (
              <EmptyState message="No payment provider is set up." />
            ) : (
              <Table headers={['Provider', 'Name', 'Hosted page', 'Signature', 'Verified']}>
                {book.providers.map(p => (
                  <TableRow key={p.psp}>
                    <Td kind="id">{p.psp}</Td>
                    <Td>{p.label}</Td>
                    <Td>{p.hosted_origin ?? '—'}</Td>
                    <Td>{p.signature_scheme}</Td>
                    <Td>
                      {p.verified_at
                        ? <StatusBadge tone="success">{fmtDateTime(p.verified_at)}</StatusBadge>
                        : <StatusBadge tone="neutral">Not verified</StatusBadge>}
                    </Td>
                  </TableRow>
                ))}
              </Table>
            )}
          </SectionCard>
        </>
      )}
    </div>
  )
}
