import { useState, useEffect, useCallback, useMemo } from 'react'
import { RefreshCw, Globe, Plus } from 'lucide-react'
import { SectionCard, EmptyState, Btn, StatusPill, Table, Td, RowActions, toast, fmtDateTime } from './shared'
import { StatusBadge } from '../ui/StatusBadge'
import { Tabs } from '../ui/Tabs'
import { Callout } from '../OnboardingJourney'
import { Pager, usePaging } from '../Pager'
import { AuthorityDrawer, AddAuthorityDrawer } from './OperatorAuthorityDrawer'
import { loadClearanceBook, clearDocument } from '../../lib/einvoiceRepo'
import type { ClearanceBook, ClearanceDoc } from '../../lib/einvoiceRepo'
import { loadAuthorityBook, NO_AUTHORITIES } from '../../lib/taxAuthorityRepo'
import type { AuthorityBook } from '../../lib/taxAuthorityRepo'
import { CONNECTION_STATUS_TEXT, connectionTone, recentCounts, marketsWithoutRegime, heldByPause } from '../../lib/taxAuthority'
import type { AuthorityConnection } from '../../lib/taxAuthority'
import {
  regimeFor, regimeLine, outstanding, coverage, canIssue, faceOfDocument,
  cancellable, scannable, authorityLink, STATUS_LABEL, STATUS_TONE,
} from '../../lib/einvoice'
import type { Regime } from '../../lib/einvoice'
import { useMarket } from '../../lib/MarketContext'

/* Statutory clearance.
 *
 * The marketplace computed tax in three jurisdictions correctly and registered
 * the resulting documents with nobody. In India that is not a paperwork gap —
 * an unregistered invoice is not a tax invoice, the customer cannot claim input
 * credit against it, and the supplier is penalised per document.
 *
 * The screen is arranged around the one distinction that decides what anybody
 * does about a row: whether the regime clears BEFORE the document is issued. A
 * rejection under India's IRP is blocking a customer from being invoiced at
 * all; the same rejection in the Emirates is a reporting backlog. Sorting them
 * into one undifferentiated "uncleared" list is how the urgent one waits.
 *
 * Spec 27: each card opens a drawer where the operator manages the authority —
 * its rules, its connection, and what has gone to it. Before the migration the
 * cards are read-only, as they always were.
 */

function AuthorityCard({ regime, book, conn, now, onOpen }: {
  regime: Regime
  book: ClearanceBook
  conn: AuthorityConnection | null
  now: number
  onOpen?: () => void
}) {
  const records = book.docs.map(d => d.record)
  const c = coverage(records, regime.market)
  const recent = recentCounts(records, regime.market, now)
  const body = (
    <>
      <div className="c-authority-card__head">
        <span className="c-authority-card__title"><Globe size={14} aria-hidden="true" /> {regime.scheme}</span>
        {conn && <StatusBadge tone={connectionTone(conn.status)}>{CONNECTION_STATUS_TEXT[conn.status]}</StatusBadge>}
      </div>
      <div>
        <span className={c.failed > 0 ? 'c-authority-card__figure c-authority-card__figure--bad' : 'c-authority-card__figure'}>{c.pct}%</span>
        {' '}
        <span className="c-authority-card__line">
          {c.cleared} of {c.inScope} registered{c.failed > 0 && <> · <strong>{c.failed} rejected</strong></>}
        </span>
      </div>
      <p className="c-authority-card__line">{regimeLine(regime)}</p>
      {conn && (
        <>
          <p className="c-authority-card__line">
            {regime.authority} · {conn.mode === 'live' ? 'Live' : 'Sandbox'} · Last successful call: {conn.last_call_at ? fmtDateTime(conn.last_call_at) : 'never'}
          </p>
          <p className="c-authority-card__line">
            Last 30 days: {recent.cleared} cleared · {recent.failed} failed · {recent.pending} pending
          </p>
        </>
      )}
      {regime.effective_from > new Date().toISOString().slice(0, 10) && (
        <p className="c-authority-card__warn">Not in force until {regime.effective_from}.</p>
      )}
    </>
  )
  return onOpen
    ? <button type="button" className="c-authority-card" aria-label={`Manage ${regime.scheme}`} onClick={onOpen}>{body}</button>
    : <div className="c-authority-card">{body}</div>
}

export function OperatorClearance() {
  const [book, setBook] = useState<ClearanceBook | null>(null)
  const [auth, setAuth] = useState<AuthorityBook>(NO_AUTHORITIES)
  const [busy, setBusy] = useState<string | null>(null)
  const [open, setOpen] = useState<string | null>(null)
  const [adding, setAdding] = useState(false)
  const { fmtIn } = useMarket()

  const reload = useCallback(async () => {
    /* The authority book first: it applies any rule change whose date has come,
       and the regimes the cards show must be read after that. */
    const a = await loadAuthorityBook().catch(() => NO_AUTHORITIES)
    const b = await loadClearanceBook()
    setBook(b); setAuth(a)
  }, [])
  useEffect(() => { void reload() }, [reload])

  const submit = async (d: ClearanceDoc) => {
    setBusy(d.record.id)
    const r = await clearDocument(
      d.record.doc_kind, d.record.doc_id, d.record.market, d.record.audience)
    setBusy(null)
    if (!r.ok) { toast(r.why ?? 'The portal refused the document.', 'error'); return }
    toast(r.status === 'not-required'
      ? `${d.record.doc_id} is out of scope — ${r.why}`
      : r.status === 'pending'
        ? `${d.record.doc_id} is queued — ${r.why}`
        : `${d.record.doc_id} is registered.`)
    await reload()
  }

  if (!book) {
    return <div className="c-section-pad"><div className="spinner" /></div>
  }
  if (book.loadError) {
    return <Callout tone="danger" title="The clearance record did not load">{book.loadError}</Callout>
  }

  const records = book.docs.map(d => d.record)
  const queue = outstanding(records, book.regimes)
  const byId = new Map(book.docs.map(d => [d.record.id, d]))
  const blocking = queue.filter(q => q.blocking)
  const now = Date.now()
  const opened = open ? regimeFor(book.regimes, open) : null
  const addable = marketsWithoutRegime(auth.markets, book.regimes)

  return (
    <div className="c-stack">
      {blocking.length > 0 && (
        <Callout tone="danger" title={`${blocking.length} ${blocking.length === 1 ? 'invoice cannot' : 'invoices cannot'} be issued`}>
          {blocking[0].regime?.scheme} registers an invoice before it is issued. Until these are
          registered they are not tax invoices — the customer cannot claim input credit against
          them and the supplier is penalised per document.
        </Callout>
      )}

      {auth.error && <Callout tone="warning" title="Some of the authority record did not load">{auth.error}</Callout>}

      {auth.available && (
        <div className="c-action-bar">
          <Btn variant="secondary" onClick={() => setAdding(true)} disabled={addable.length === 0}
            title={addable.length === 0 ? 'Every market already has an authority.' : undefined}>
            <Plus size={14} aria-hidden="true" /> Add an authority
          </Btn>
        </div>
      )}

      <div className="c-authority-grid">
        {book.regimes.map(r => (
          <AuthorityCard key={r.market} regime={r} book={book} now={now}
            conn={auth.available ? auth.connections[r.market] ?? null : null}
            onOpen={auth.available ? () => setOpen(r.market) : undefined} />
        ))}
      </div>

      {opened && (
        <AuthorityDrawer regime={opened} conn={auth.connections[opened.market] ?? null}
          pending={auth.revisions.find(v => v.market === opened.market) ?? null}
          records={records} onClose={() => setOpen(null)} onChanged={reload} />
      )}
      {adding && <AddAuthorityDrawer markets={addable} onClose={() => setAdding(false)} onChanged={reload} />}

      <SectionCard
        title="Waiting on an authority"
        subtitle="Blocking first — a rejection under a before-issue regime is stopping a customer being invoiced. Everything below it is a reporting backlog."
      >
        {queue.length === 0
          ? <EmptyState message="Every document in scope is registered." />
          : (
            <Table headers={['Document', 'Market', 'Issued to', { label: 'Amount', align: 'right' }, 'State', 'Why', '']}>
              {queue.map(q => {
                const d = byId.get(q.record.id)!
                const gate = canIssue(q.regime, q.record, q.record.audience)
                return (
                  <tr key={q.record.id}>
                    <Td kind="id">
                      <strong className="c-mono">{q.record.doc_id}</strong>
                      <div className="c-sub">
                        {q.record.doc_kind === 'consumer_bill' ? 'Consumer bill' : 'Enterprise invoice'} · {q.record.audience.toUpperCase()}
                      </div>
                    </Td>
                    <Td kind="text">{q.regime?.scheme ?? q.record.market}</Td>
                    <Td kind="text">{d?.doc?.party ?? '—'}</Td>
                    <Td kind="num">{d?.doc ? fmtIn(d.doc.total, d.doc.currency) : '—'}</Td>
                    <Td kind="status"><StatusPill status={STATUS_TONE[q.record.status]} label={heldByPause(q.record) ? 'Held by a pause' : STATUS_LABEL[q.record.status]} /></Td>
                    <Td kind="text" clamp={3}>
                      {heldByPause(q.record)
                        ? q.record.failure_reason ?? 'Submissions are paused.'
                        : gate.ok ? 'The obligation is outstanding but the document has been issued.' : gate.reason}
                    </Td>
                    <Td>
                      <RowActions label={q.record.doc_id} actions={[{
                        id: 'submit', label: busy === q.record.id ? 'Submitting…' : q.record.attempts > 0 ? 'Resubmit' : 'Submit',
                        variant: q.blocking ? 'primary' : 'secondary', disabled: busy === q.record.id,
                        icon: <RefreshCw size={12} aria-hidden="true" />, onClick: () => void submit(d),
                      }]} />
                    </Td>
                  </tr>
                )
              })}
            </Table>
          )}
      </SectionCard>

      <Registered book={book} />
    </div>
  )
}

/* What came back, and what therefore goes on the face of each document. The
   three jurisdictions return three different things and one of them returns
   nothing at all, which is why this is a table of labels rather than a column
   headed "IRN". */
function Registered({ book }: { book: ClearanceBook }) {
  const [market, setMarket] = useState<string>('all')
  const rows = useMemo(
    () => book.docs.filter(d =>
      (d.record.status === 'cleared' || d.record.status === 'cancelled' || d.record.status === 'not-required')
      && (market === 'all' || d.record.market === market)),
    [book.docs, market],
  )
  const paged = usePaging(rows, { initialSize: 10, resetKey: market })
  const now = new Date().toISOString()

  return (
    <SectionCard
      title="Registered documents"
      subtitle="What the authority returned, and what is therefore printed on the customer's copy."
      action={
        <Tabs ariaLabel="Market" value={market} onChange={setMarket}
          tabs={[{ id: 'all', label: 'All' }, ...book.regimes.map(r => ({ id: r.market, label: r.market }))]} />
      }
    >
      {rows.length === 0
        ? <EmptyState message="Nothing has been registered in this market yet." />
        : (
          <>
            <Table headers={['Document', 'Market', 'State', 'On the face of the document', 'Scan', 'Cancellable']}>
              {paged.rows.map(d => {
                const regime = regimeFor(book.regimes, d.record.market)
                const face = faceOfDocument(regime, d.record)
                const cancel = cancellable(regime, d.record, now)
                const scan = scannable(d.record)
                return (
                  <tr key={d.record.id}>
                    <Td kind="id">
                      <strong className="c-mono">{d.record.doc_id}</strong>
                      <div className="c-sub">{d.doc?.party ?? '—'}</div>
                    </Td>
                    <Td kind="text">{regime?.scheme ?? d.record.market}</Td>
                    <Td kind="status"><StatusPill status={STATUS_TONE[d.record.status]} label={STATUS_LABEL[d.record.status]} /></Td>
                    <Td kind="text">
                      {face.length === 0
                        ? (
                          <span className="c-sub">
                            {d.record.status === 'not-required'
                              ? `${regime?.scheme ?? 'The regime'} does not cover this document.`
                              : d.record.transmission_ref
                                ? `Nothing is printed. Reported as ${d.record.transmission_ref}.`
                                : 'Nothing has come back yet.'}
                          </span>
                        )
                        : face.map(f => (
                          <div key={f.label}>
                            <span className="c-sub">{f.label} </span>
                            <span className={f.mono ? 'c-mono' : undefined}>{f.value}</span>
                          </div>
                        ))}
                    </Td>
                    <Td kind="text">
                      {scan === null
                        ? <span className="c-sub">—</span>
                        : scan === 'signed'
                          ? <StatusBadge tone="success">Signed QR</StatusBadge>
                          : authorityLink(scan)
                            ? <a href={authorityLink(scan) ?? undefined} target="_blank" rel="noopener noreferrer">Authority page</a>
                            /* Not https on a tax authority's own host (spec 38 part 9). */
                            : <span className="c-sub">Link not shown</span>}
                    </Td>
                    <Td kind="text">
                      <span className={cancel.ok ? undefined : 'c-sub'}>
                        {cancel.ok ? `Until ${cancel.until.slice(0, 16).replace('T', ' ')}` : cancel.reason}
                      </span>
                    </Td>
                  </tr>
                )
              })}
            </Table>
            <Pager page={paged} noun="documents" />
          </>
        )}
    </SectionCard>
  )
}
