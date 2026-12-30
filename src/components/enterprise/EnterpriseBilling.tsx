import { useState, useEffect, useCallback } from 'react'
import { Download, Wallet, Receipt, TriangleAlert as AlertTriangle, Building2 } from 'lucide-react'
import {
  SectionCard, Table, Td, Id, StatusPill, fmtInt, Btn, toast, Modal,
  FormField, TextArea, EmptyState, PageHeader, RowActions,
} from '../operator/shared'
import { KpiCard, KpiRow, groupsToKpi } from '../ui/KpiCard'
import { byCurrency, money as asMoney, formatGroups, rankingIn } from '../../lib/money'
import { Callout } from '../OnboardingJourney'
import { useAccountMoney } from './money'
import { loadAccount, startInvoicePayment, disputeInvoice, invoiceCsv } from '../../lib/enterpriseRepo'
import { mayPayInvoices, mayQueryInvoices, ASK_TO_PAY } from '../../lib/enterpriseAdmin'
import { loadPaymentCatalogue } from '../../lib/gatewayRepo'
import type { PaymentCatalogue } from '../../lib/gatewayRepo'
import { offersIn, describe as describeAttempt } from '../../lib/gateway'
import type { PaymentAttempt, PaymentMethod } from '../../lib/gateway'
import { PaymentGateway } from '../PaymentGateway'
import { Spinner } from '../ui/Spinner'
import { loadDocumentSetup } from '../../lib/documentRepo'
import { loadClearanceFor } from '../../lib/einvoiceRepo'
import { ClearanceStamp } from '../ClearanceStamp'
import { taxLabelFor, advertQueryFor } from '../../lib/billTemplate'
import { pickBillAdvert } from '../../lib/billAdvertRepo'
import { useMarket } from '../../lib/MarketContext'
import type { DocumentSetup } from '../../lib/documentRepo'
import { invoiceFacts } from '../../lib/documentFacts'
import type { InvoiceRow, InvoiceLineRow, AccountRow } from '../../lib/documentFacts'
import { billPdf, pdfNameFor, saveBlob } from '../../lib/billPdf'
import type { AccountBook } from '../../lib/enterpriseRepo'
import {
  outstanding, budgetPosition, bySeller, byCostCentre, reconcileInvoice, arrears,
  taxPosition, idleSeats, renewingWithin, day,
} from '../../lib/enterprise'
import type { Invoice } from '../../lib/enterprise'
import { Pager, usePaging } from '../Pager'
import { UsageThisMonth } from './UsageThisMonth'
import { loadUsageBook } from '../../lib/usageRepo'
import type { UsageBook } from '../../lib/usageRepo'
import { disputeNote, tierText } from '../../lib/usage'

/* Billing, for an account that buys from six companies and pays one bill.
 *
 * That consolidation is the whole point of buying through a marketplace, and
 * it is also the thing that makes an invoice hard to trust: a total covering
 * sellers the buyer never contracted with individually is a total somebody
 * disputes. So every invoice here opens into the lines behind it, broken down
 * the two ways finance actually asks for — by seller and by cost centre — and
 * the page checks the arithmetic rather than asking anybody to take it on
 * faith.
 */

const TODAY = new Date().toISOString().slice(0, 10)

export function EnterpriseBilling() {
  const [book, setBook] = useState<AccountBook | null>(null)
  const [open, setOpen] = useState<string | null>(null)
  const [paying, setPaying] = useState<Invoice | null>(null)
  const [disputing, setDisputing] = useState<Invoice | null>(null)
  /* Spec 32: the note "Dispute this usage" fills in. */
  const [disputeText, setDisputeText] = useState('')
  const [usage, setUsage] = useState<UsageBook | null>(null)
  useEffect(() => { void loadUsageBook().then(setUsage) }, [])

  const reload = useCallback(async () => setBook(await loadAccount()), [])
  const { money, money0 } = useAccountMoney(book?.account?.currency)
  /* The markets catalogue, for what the tax is called where this account is
     registered. */
  /* `fmtIn` and not this module's `money`: the rules in `enterprise.ts` write
     figures into sentences, and with no currency table they fall back to
     "INR 401,258.00" beside a header that says "₹4,01,258.00". */
  const { book: moneyBook, fmtIn } = useMarket()
  useEffect(() => { void reload() }, [reload])

  /* Above the loading guard, and reading through an empty list until the book
     arrives: `usePaging` is a hook, and a hook below an early return runs on
     some renders and not others. */
  const page = usePaging(book?.invoices ?? [])
  /* The template every business invoice is issued on, and the identity it
     is issued under. Loaded once for the screen. */
  const [doc, setDoc] = useState<DocumentSetup>({ issuer: null, template: null, ids: [], sections: [] })
  /* Issued by the entity registered in this account's market, so it waits for
     the account. Was the Indian company on every invoice in every market. */
  const accountMarket = book?.account?.market ?? null
  useEffect(() => {
    void loadDocumentSetup('enterprise', null, accountMarket).then(setDoc)
  }, [accountMarket])

  if (!book) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  const { account } = book
  if (!account) {
    return <Callout tone="danger" title="This console is not attached to an account">{book.loadError ?? 'No enterprise account is linked to the signed-in user.'}</Callout>
  }

  const due = outstanding(book.invoices)
  const budget = budgetPosition(book.invoices, account, TODAY)
  const idle = idleSeats(book.subscriptions)
  /* Invoices and subscriptions each carry their own currency (a buyer may buy
     in a second one the market takes), so every sum is grouped, never added. */
  const rank = rankingIn(account.currency, moneyBook.rates, TODAY)
  const invCur = (i: Invoice) => i.currency || account.currency
  const subCur = (s: { currency?: string | null }) => s.currency || account.currency
  const dueBy = byCurrency(book.invoices.filter(i => i.status === 'open' || i.status === 'overdue').map(i => asMoney(i.total, invCur(i))))
  const overdueBy = byCurrency(book.invoices.filter(i => i.status === 'overdue').map(i => asMoney(i.total, invCur(i))))
  const dueKpi = groupsToKpi(dueBy, fmtIn, '—', rank)
  const liveSubs = book.subscriptions.filter(s => s.status !== 'cancelled')
  const billedBy = byCurrency(liveSubs.map(s => asMoney(s.monthly, subCur(s))))
  const renewingBy = byCurrency(liveSubs.filter(s => s.status === 'active').map(s => asMoney(s.monthly, subCur(s))))
  const runningOutBy = byCurrency(liveSubs.filter(s => s.status !== 'active').map(s => asMoney(s.monthly, subCur(s))))
  const billedKpi = groupsToKpi(billedBy, fmtIn, '—', rank)
  const idleBy = byCurrency(book.subscriptions.filter(s => s.status === 'active')
    .map(s => asMoney((s.quantity - s.seats_used) * s.unit_price, subCur(s))))
  const idleYearBy = idleBy.map(g => ({ ...g, total: asMoney(g.total.amount * 12, g.currency) }))
  const monthBill = currentInvoice(book)
  const monthMoney = (n: number) => fmtIn(n, monthBill ? invCur(monthBill) : account.currency)
  const tax = taxPosition(account, book.invoices, fmtIn)
  const late = book.invoices.filter(i => i.status === 'overdue')
  const sellers = new Set(book.invoiceLines.map(l => l.seller))
  const broken = book.invoices
    .map(i => ({ invoice: i, check: reconcileInvoice(i, book.invoiceLines, fmtIn) }))
    .filter(r => !r.check.ok)

  /* The invoice as a document, on the template the operator assigned to
     business accounts. It used to come out as CSV — a spreadsheet of a legal
     document, which is a different thing from the document, and not something
     accounts payable can file. The CSV is still offered beside it, because
     reconciling a hundred lines in a spreadsheet is exactly what it is for. */
  const download = async (invoice: Invoice) => {
    if (!doc.template) { toast('The invoice format is still loading', 'error'); return }
    /* The advert the database chooses for this invoice (spec 20); before the
       migration, none, as before. */
    const pick = await pickBillAdvert(advertQueryFor(invoice, 'enterprise', 'invoice', TODAY))
    const advert = pick.source === 'placements' ? pick.advert : null
    const facts = invoiceFacts(
      invoice as unknown as InvoiceRow,
      book.invoiceLines as unknown as InvoiceLineRow[],
      {
        issuer: doc.issuer, account: account as unknown as AccountRow, template: doc.template,
        /* The tax is called what it is called where the account is registered.
           Left to the template a Kenyan invoice printed "VAT / GST at 16%",
           which tells its reader the issuer is unsure which country they are
           in. */
        taxLabel: taxLabelFor(account.market, moneyBook.markets, doc.template),
        advert,
      })
    saveBlob(billPdf(facts, doc.template, doc.ids, doc.sections), pdfNameFor(facts))
    toast(`${invoice.id} downloaded as a PDF`)
  }

  const downloadCsv = (invoice: Invoice) => {
    saveBlob(new Blob([invoiceCsv(invoice, book.invoiceLines)], { type: 'text/csv' }), `${invoice.id}.csv`)
    toast(`${invoice.id} exported with every line behind it`)
  }

  const canPay = mayPayInvoices(book.me, book.roles)
  const canQuery = mayQueryInvoices(book.me, book.roles)
  const anyUnpaid = book.invoices.some(i => i.status !== 'paid')

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Billing"
        description={<>One invoice covers every seller · {account.terms} · {formatGroups(dueBy, fmtIn, fmtIn(0, account.currency))} outstanding</>} />

      {book.loadError && <Callout tone="danger" title="Some of this did not load">{book.loadError}</Callout>}

      {broken.length > 0 && (
        <Callout tone="danger" title={`${broken.length} invoice${broken.length === 1 ? ' does' : 's do'} not add up`}>
          {broken.map(b => b.check.ok ? '' : b.check.reason).join('; ')}. Do not pay these until they are corrected.
        </Callout>
      )}

      {late.map(i => {
        const a = arrears(i, TODAY)
        return (
          <Callout key={i.id} tone={a?.stage === 'suspended' ? 'danger' : 'warning'}
                   title={`${i.id} is overdue — ${fmtIn(i.total, invCur(i))} was due ${day(i.due)}`}>
            {a ? `${a.days} day${a.days === 1 ? '' : 's'} late. ${a.what}` : ''}
            {i.note ? ` ${i.note}` : ''}
          </Callout>
        )
      })}

      <KpiRow label="Billing summary">
        <KpiCard variant="money" label="Outstanding" value={dueKpi.value} unit={dueKpi.unit}
                 breakdown={dueKpi.breakdown}
                 context={`${due.count} unsettled${overdueBy.length ? ` · ${formatGroups(overdueBy, fmtIn)} of it overdue` : ''}`}
                 tone={overdueBy.length ? 'danger' : undefined} />
        <KpiCard variant="money" label="Billed each month" value={billedKpi.value} unit={billedKpi.unit}
                 breakdown={billedKpi.breakdown}
                 context={runningOutBy.length
                   ? `${formatGroups(renewingBy, fmtIn)} renewing · ${formatGroups(runningOutBy, fmtIn)} running to contract end`
                   : `${book.subscriptions.filter(s => s.status === 'active').length} subscriptions`} />
        <KpiCard variant="ops" label="Budget used" value={`${budget.pct}%`}
                 context={`${money0(budget.spent)} of ${money0(budget.budget)} · ${budget.yearPct}% of the year gone · ${budget.ahead ? 'ahead of the year' : 'not ahead of the year'}${budget.excluded.length ? ` · excludes ${budget.excluded.map(x => fmtIn(x.amount, x.currency)).join(', ')}` : ''}`}
                 tone={budget.ahead ? 'warning' : 'success'} />
        <KpiCard variant="ops" label="Sellers on one invoice" value={fmtInt(sellers.size)}
                 context="The marketplace settles each of them separately" />
      </KpiRow>

      {budget.ahead && (
        <Callout tone="warning" title="Spend is ahead of the year">
          {money0(budget.spent)} of {money0(budget.budget)} is {budget.pct}% of the budget with {budget.yearPct}%
          of the financial year gone. At this rate the year ends about {money0(budget.spent / Math.max(budget.yearPct, 1) * 100)} against a {money0(budget.budget)} budget.
        </Callout>
      )}

      {idle.worst && (
        <Callout tone="info" title={`${fmtInt(idle.seats)} seats are paid for and not assigned`}>
          About {formatGroups(idleBy, fmtIn)} a month, {formatGroups(idleYearBy, fmtIn)} a year. The largest single piece is{' '}
          {idle.worst.name} — {fmtInt(idle.worst.quantity - idle.worst.seats_used)} of {fmtInt(idle.worst.quantity)}{' '}
          {idle.worst.unit.replace('/mo', '')} unassigned. Reducing at renewal is the cheapest saving on this page.
        </Callout>
      )}

      <UsageThisMonth subscriptions={book.subscriptions.filter(s => s.status !== 'cancelled').map(s => ({ id: s.id, name: s.name, seller: s.seller }))} />

      <SectionCard title="Invoices" subtitle="Click a row to see every line behind the total">
        {!canPay && anyUnpaid && <Callout tone="info" title="Paying is for your finance approver or account admin">{ASK_TO_PAY}</Callout>}
        {book.invoices.length === 0 ? <EmptyState message="No invoices have been issued yet" /> : (
          <Table headers={['Invoice', 'Issued', 'Due', 'Subscriptions', 'One-off', 'Tax', 'Total', 'State', 'Actions']}>
            {page.rows.map(i => {
              const lines = book.invoiceLines.filter(l => l.invoice_id === i.id)
              return (
                <>
                  <tr key={i.id} onClick={() => setOpen(open === i.id ? null : i.id)} style={{ cursor: 'pointer' }}>
                    <Td kind="id">
                      {/* An identifier, so it holds its line. The hyphens in
                          `INV-2026-0779` are break opportunities CSS takes by
                          default, and the column was printing it down three
                          lines as three fields. */}
                      <div style={{ fontWeight: 600, fontVariantNumeric: 'tabular-nums' }}><Id>{i.id}</Id></div>
                      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{i.period}</div>
                    </Td>
                    <Td kind="date">{day(i.issued)}</Td>
                    <Td kind="date">{day(i.due)}</Td>
                    <Td kind="num">{i.recurring ? fmtIn(i.recurring, i.currency) : '—'}</Td>
                    <Td kind="num">{i.oneoff ? fmtIn(i.oneoff, i.currency) : '—'}</Td>
                    <Td kind="num">{fmtIn(i.tax, i.currency)}</Td>
                    <Td kind="num" style={{ fontWeight: 700 }}>{fmtIn(i.total, i.currency)}</Td>
                    <Td kind="status">
                      <StatusPill status={i.status === 'overdue' ? 'escalated' : i.status === 'paid' ? 'resolved' : i.status === 'disputed' ? 'pending' : 'open'} />
                      {i.paid_on && <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '2px' }}>{day(i.paid_on)}</div>}
                    </Td>
                    <Td>
                      <RowActions label={i.id} actions={[
                        canPay && i.status !== 'paid' && { id: 'pay', label: 'Pay', variant: 'primary' as const, srOnly: i.id, onClick: () => setPaying(i) },
                        canQuery && i.status !== 'paid' && { id: 'query', label: 'Query', variant: 'secondary' as const, srOnly: i.id, onClick: () => { setDisputeText(''); setDisputing(i) } },
                        { id: 'pdf', label: 'PDF', variant: 'secondary' as const, srOnly: i.id, icon: <Download size={12} aria-hidden="true" />, onClick: () => { void download(i) } },
                        { id: 'csv', label: 'CSV', variant: 'secondary' as const, srOnly: i.id, onClick: () => downloadCsv(i) },
                      ]} />
                    </Td>
                  </tr>
                  {open === i.id && (
                    <tr key={`${i.id}-lines`}>
                      <td colSpan={9} style={{ padding: '14px 18px', background: 'var(--bg-alt)', borderBottom: '1px solid var(--border)' }}>
                        <InvoiceDetail invoice={i} book={book} usage={usage}
                          onDispute={note => { setDisputeText(note); setDisputing(i) }} />
                      </td>
                    </tr>
                  )}
                </>
              )
            })}
          </Table>
        )}
        <Pager page={page} noun="invoices" />
      </SectionCard>

      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(320px, 1fr))', gap: '16px' }}>
        <SectionCard title="This month by seller"
                     subtitle="You receive and pay one invoice; the marketplace settles each seller separately">
          <Table headers={['Seller', 'Lines', 'Monthly', 'Share']}>
            {bySeller(book.invoiceLines.filter(l => l.invoice_id === currentInvoice(book)?.id && l.kind === 'subscription')).map(r => (
              <tr key={r.seller}>
                <Td kind="text" clamp>{r.seller}</Td>
                <Td kind="num">{r.lines}</Td>
                <Td kind="num">{monthMoney(r.amount)}</Td>
                <Td kind="num">{r.share}%</Td>
              </tr>
            ))}
          </Table>
        </SectionCard>

        <SectionCard title="This month by cost centre" subtitle="Where the recurring spend is attributed">
          <Table headers={['Cost centre', 'Monthly', 'Share']}>
            {byCostCentre(
              book.invoiceLines.filter(l => l.invoice_id === currentInvoice(book)?.id && l.kind === 'subscription'),
              book.centres,
            ).map(r => (
              <tr key={r.id}>
                <Td kind="text">{r.name}<div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{r.id}</div></Td>
                <Td kind="num">{monthMoney(r.amount)}</Td>
                <Td kind="num">{r.share}%</Td>
              </tr>
            ))}
          </Table>
        </SectionCard>
      </div>

      <SectionCard title="What is renewing" subtitle="The next 90 days, and what happens if nothing is done">
        {renewingWithin(book.subscriptions, 90, TODAY).length === 0
          ? <EmptyState message="Nothing renews in the next 90 days" />
          : (
            <Table headers={['Service', 'Seller', 'Licensed', 'Assigned', 'Monthly', 'Renews', 'What happens']}>
              {renewingWithin(book.subscriptions, 90, TODAY).map(s => (
                <tr key={s.id}>
                  <Td kind="text"><div style={{ fontWeight: 600 }}>{s.name}</div>
                      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{s.contract_ref}</div></Td>
                  <Td kind="text" clamp>{s.seller}</Td>
                  <Td kind="num">{fmtInt(s.quantity)}</Td>
                  <Td kind="num">{fmtInt(s.seats_used)}</Td>
                  <Td kind="num">{fmtIn(s.monthly, subCur(s))}</Td>
                  <Td kind="date">{day(s.renews)}</Td>
                  <Td kind="text" style={{ maxWidth: '320px' }}>
                    {s.status === 'suspended'
                      ? 'Does not renew — it ends on this date'
                      : s.auto_renew
                        ? `Renews automatically at ${fmtIn(s.monthly, subCur(s))} a month`
                        : 'Will lapse unless somebody renews it'}
                  </Td>
                </tr>
              ))}
            </Table>
          )}
      </SectionCard>

      <SectionCard title="Tax and registration" subtitle="What can be reclaimed, and what stops it">
        <div style={{ padding: '18px 20px', display: 'flex', flexDirection: 'column', gap: '14px' }}>
          <Callout tone={tax.blocked ? 'danger' : 'success'}
                   title={tax.blocked ? 'Input tax cannot be reclaimed' : `${money(tax.reclaimable)} of input tax on these invoices`}>
            {tax.why}
          </Callout>
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(200px, 1fr))', gap: '14px' }}>
            <Fact label="Registration type" value={account.reg_type} />
            <Fact label="Registration number" value={account.registration ?? 'Not on file'} />
            <Fact label="Place of supply" value={account.place_of_supply} />
            <Fact label="Payment terms" value={account.terms} />
            <Fact label="Purchase order" value={account.po_required ? 'Required on every invoice' : 'Not required'} />
            <Fact label="Reverse charge" value={account.reverse_charge ? 'Applied where the rules allow' : 'Not applied'} />
            <Fact label="Cost centre breakdown" value={account.cost_centre_on_invoice ? 'Shown on the invoice' : 'Not shown'} />
            <Fact label="Legal entity" value={account.legal_name} />
          </div>
          <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', lineHeight: 1.6 }}>
            The invoice itself is the marketplace’s document and is not editable here — two parties holding
            different versions of the same legal record is worse than one of them finding it inconvenient. What
            this account controls is where it goes and how it is broken down.
          </div>
        </div>
      </SectionCard>

      {paying && <PayModal invoice={paying} accountMarket={account.market} onClose={() => setPaying(null)} onDone={async () => { setPaying(null); await reload() }} />}
      {disputing && <DisputeModal invoice={disputing} initial={disputeText} onClose={() => setDisputing(null)} onDone={async () => { setDisputing(null); await reload() }} />}
    </div>
  )
}

/* The invoice the monthly breakdowns describe: the newest recurring one. */
function currentInvoice(book: AccountBook): Invoice | undefined {
  return book.invoices.filter(i => i.kind === 'recurring')
    .sort((a, b) => b.issued.localeCompare(a.issued))[0]
}

function InvoiceDetail({ invoice, book, usage, onDispute }: {
  invoice: Invoice; book: AccountBook; usage?: UsageBook | null; onDispute?: (note: string) => void
}) {
  /* The invoice's own currency rather than the account's. They agree — the
     guard sees to that — but a document is read in the money it was issued in,
     and a reprint of an old one must not follow the account somewhere else. */
  const { money } = useAccountMoney(invoice.currency)
  const { fmtIn } = useMarket()
  /* The statutory registration. On a B2B invoice this is the field the
     customer's own finance team looks for first: without an IRN an Indian
     invoice cannot be claimed against, and finding that out from an auditor is
     the expensive way. */
  const [stamp, setStamp] = useState<Awaited<ReturnType<typeof loadClearanceFor>> | null>(null)
  useEffect(() => {
    let live = true
    void loadClearanceFor('enterprise_invoice', invoice.id).then(r => { if (live) setStamp(r) })
    return () => { live = false }
  }, [invoice.id])
  const all = book.invoiceLines.filter(l => l.invoice_id === invoice.id)
  /* Spec 32: credit lines under their own heading; usage lines with their tiers. */
  const lines = all.filter(l => l.kind !== 'credit')
  const credits = all.filter(l => l.kind === 'credit')
  const chargeOf = (l: { usage_charge_id?: string | null }) =>
    l.usage_charge_id ? usage?.charges.find(c => c.id === l.usage_charge_id) : undefined
  const check = reconcileInvoice(invoice, book.invoiceLines, fmtIn)
  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '10px' }}>
      <div style={{ fontSize: 'var(--text-xs)', fontWeight: 700, color: 'var(--text-tertiary)' }}>
        {all.length} LINES BEHIND {invoice.id}
      </div>
      <Table headers={['What', 'Seller', 'Cost centre', 'Qty', 'Unit', 'Amount']}>
        {lines.map(l => (
          <tr key={l.id}>
            <Td kind="text">
              {l.description}
              {l.requisition_id && <span style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}> · {l.requisition_id}</span>}
              {l.kind === 'usage' && (() => {
                const c = chargeOf(l)
                return (
                  <div className="c-sub">
                    {c && c.breakdown.length > 0 && c.breakdown.map(t => tierText(t, c.unit)).join(' · ')}
                    {onDispute && invoice.status !== 'paid' && (
                      <Btn variant="secondary" size="sm" onClick={() => onDispute(disputeNote(l))}>Dispute this usage</Btn>
                    )}
                  </div>
                )
              })()}
            </Td>
            <Td kind="text" clamp>{l.seller}</Td>
            <Td kind="text" clamp>
              {book.centres.find(c => c.id === l.cost_centre)?.name ?? 'Not allocated'}
            </Td>
            <Td kind="num">{l.quantity === null ? '—' : fmtInt(l.quantity)}</Td>
            <Td kind="num">{l.unit_price === null ? '—' : money(l.unit_price)}</Td>
            <Td kind="num" style={{ fontWeight: 600 }}>{money(l.amount)}</Td>
          </tr>
        ))}
      </Table>
      {credits.length > 0 && (
        <>
          <h4 className="c-subhead">Credits and adjustments</h4>
          <Table headers={['What', 'Seller', 'Amount']}>
            {credits.map(l => (
              <tr key={l.id}>
                <Td kind="text">{l.description}</Td>
                <Td kind="text" clamp>{l.seller}</Td>
                <Td kind="num" style={{ fontWeight: 600 }}>{money(l.amount)}</Td>
              </tr>
            ))}
          </Table>
        </>
      )}
      <div style={{ fontSize: 'var(--text-xs)', color: check.ok ? 'var(--success)' : 'var(--danger)', fontWeight: 600 }}>
        {check.ok
          ? `Checks out — ${check.note}, totalling ${money(invoice.total)}.`
          : check.reason}
      </div>
      {invoice.po_ref && (
        <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>Against purchase order {invoice.po_ref}.</div>
      )}
      {stamp && <ClearanceStamp regime={stamp.regime} record={stamp.record} />}
    </div>
  )
}

function Fact({ label, value }: { label: string; value: string }) {
  return (
    <div>
      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{label}</div>
      <div style={{ fontSize: 'var(--text-sm)', fontWeight: 600 }}>{value}</div>
    </div>
  )
}

/* Paying an invoice is a payment like a top-up (spec 38 part 3, SEC-08): the
   buyer picks a way to pay that the invoice's market offers, the server starts
   it at the invoice's open amount, and the provider (or the sandbox) decides
   it. The invoice is marked paid by the database when the payment succeeds,
   never by this screen. */
export function PayModal({ invoice, accountMarket, onClose, onDone }: {
  invoice: Invoice; accountMarket?: string | null; onClose: () => void; onDone: () => Promise<void>
}) {
  const { money } = useAccountMoney(invoice.currency)
  const [busy, setBusy] = useState(false)
  const [catalogue, setCatalogue] = useState<PaymentCatalogue | null>(null)
  const [chosen, setChosen] = useState<string | null>(null)
  const [away, setAway] = useState<{ attempt: PaymentAttempt; method: PaymentMethod } | null>(null)
  const [outcome, setOutcome] = useState<PaymentAttempt | null>(null)

  useEffect(() => { void loadPaymentCatalogue().then(setCatalogue) }, [])

  /* Not on credit, not on account, not from a shopper's wallet. */
  const offers = (catalogue ? offersIn(invoice.market ?? accountMarket ?? null, catalogue.methods, catalogue.links) : [])
    .filter(o => !o.method.financed && !['financing', 'account', 'stored_value'].includes(o.method.kind as string))
  const method = offers.find(o => o.method.id === chosen)?.method ?? null

  if (outcome) {
    const d = describeAttempt({ ...outcome, purpose: 'invoice' }, money)
    return (
      <Modal open onClose={onClose} title={d.headline}
        footer={<Btn size="sm" onClick={onClose}>Done</Btn>}>
        <Callout tone={d.tone === 'good' ? 'success' : d.tone === 'bad' ? 'danger' : 'warning'} title={d.headline}>
          {d.detail}
        </Callout>
      </Modal>
    )
  }

  if (away) {
    return (
      <PaymentGateway
        attempt={away.attempt}
        method={away.method}
        savedLabel={null}
        merchant="Aventa Telecom"
        money={money}
        onSettled={async settled => {
          setAway(null)
          setOutcome(settled)
          if (settled.state === 'succeeded') await onDone()
        }}
      />
    )
  }

  const submit = async () => {
    if (!method) return
    setBusy(true)
    try {
      const res = await startInvoicePayment(invoice, method.id)
      if (!res.ok) { toast(res.reason, 'error'); return }
      setAway({ attempt: res.value, method })
    } finally { setBusy(false) }
  }
  return (
    <Modal open onClose={onClose} title={`Pay ${invoice.id}`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={submit} disabled={busy || !method}>{busy ? 'Starting…' : `Pay ${money(invoice.total)}`}</Btn>
      </>}>
      <div className="wl-stack">
        <p style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)', lineHeight: 1.6 }}>
          {money(invoice.total)} against {invoice.id} for {invoice.period}. The invoice is marked paid when the
          payment provider confirms the payment.
        </p>
        {invoice.status === 'overdue' && (
          <Callout tone="info" title="This clears the arrears">
            Paying it lifts anything that was restricted immediately — new orders resume across every seller on
            the account.
          </Callout>
        )}
        {catalogue?.loadError && <Callout tone="danger">{catalogue.loadError}</Callout>}
        <FormField label="Pay with" required>
          {!catalogue ? (
            <Spinner size={18} />
          ) : offers.length === 0 ? (
            <Callout tone="warning">
              No way to pay online is set up for this market. Pay by bank transfer; billing marks the invoice paid
              when it arrives.
            </Callout>
          ) : (
            <div className="av-list av-list--tight">
              {offers.map(o => (
                <button key={o.method.id} type="button" aria-pressed={chosen === o.method.id}
                        onClick={() => setChosen(o.method.id)}
                        className={`wl-offer${chosen === o.method.id ? ' wl-offer--on' : ''}`}>
                  <div className="wl-offer__head">
                    <strong>{o.method.label}</strong>
                    <span className="wl-pot__text">via {o.provider} · {o.method.typical}</span>
                  </div>
                  <div className="wl-pot__text">{o.method.blurb}</div>
                </button>
              ))}
            </div>
          )}
        </FormField>
      </div>
    </Modal>
  )
}

function DisputeModal({ invoice, initial = '', onClose, onDone }: {
  invoice: Invoice; initial?: string; onClose: () => void; onDone: () => Promise<void>
}) {
  const [why, setWhy] = useState(initial)
  const [busy, setBusy] = useState(false)
  const submit = async () => {
    setBusy(true)
    const res = await disputeInvoice(invoice, why)
    setBusy(false)
    toast(res.ok ? res.note ?? 'Raised' : res.reason, res.ok ? 'success' : 'error')
    if (res.ok) await onDone()
  }
  return (
    <Modal open onClose={onClose} title={`Query ${invoice.id}`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={submit} disabled={busy}>{busy ? 'Raising…' : 'Raise the query'}</Btn>
      </>}>
      <FormField label="What is wrong with it" required
                 hint="Name the line if you can — a query with no reason cannot be investigated">
        <TextArea rows={4} value={why} onChange={e => setWhy(e.target.value)}
                  placeholder="e.g. the Sentinel MDR line bills 250 endpoints and we reduced to 220 in June" />
      </FormField>
      <Callout tone="info" title="The balance stands while it is open">
        Nothing is suspended and no reminder goes out on a queried invoice, but it is not treated as paid
        either. If the query is about something that was delivered and then went wrong, a refund against the
        order is the faster route.
      </Callout>
    </Modal>
  )
}

export { Wallet, Receipt, AlertTriangle, Building2 }
