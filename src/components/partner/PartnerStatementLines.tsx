import { useState, useEffect, useCallback } from 'react'
import { payableOf, owedFromEarlier, paidFromEarlier, heldOn, keptUnderMinimum } from '../../lib/settlementCycle'
import { Pager, usePaging } from '../Pager'
import { CircleCheck as CheckCircle, TriangleAlert as AlertTriangle, Download } from 'lucide-react'
import { SectionCard, Table, Td, Btn, StatusPill, toast, fmtMoney, fmtUsd, fmtInt } from '../operator/shared'
import { Callout } from '../OnboardingJourney'
import { loadSellerStatements } from '../../lib/ledgerRepo'
import type { SellerStatements } from '../../lib/ledgerRepo'
import { reconcileStatement, revenueSplit, toCsv } from '../../lib/ledger'
import type { Statement, SettlementLine } from '../../lib/ledger'
import { adjustmentNoun } from '../../lib/wholesale'
import { taxBasisLabel } from '../../lib/settlementLines'
import { PageLoading } from '../ui/PageLoading'

/* A line on a reverse-charge or exempt invoice carried no tax (20261220100000):
   its gross is the untaxed price, so the Tax column has nothing to show. A
   correcting line (source tax_basis) shows its own, negative, figures. */
const untaxed = (l: SettlementLine) => l.source !== 'tax_basis' && !!taxBasisLabel(l.tax_basis)
const basisWords = (b: string | null | undefined) => (b === 'reverse_charge' ? 'reverse charge' : b === 'exempt' ? 'exempt' : 'standard rate')
import { isProtectionHold } from '../../lib/protection'

/* The seller's half of the reconciliation.
 *
 * "Your statement reconciles to your order lines" was a claim on a screen. It
 * is now a sum: the same rows the marketplace reads, under the seller's own
 * row-level security, with every deduction named and the arithmetic shown. A
 * seller who cannot check a deduction has to take it on trust, and a
 * marketplace that asks sellers to take money on trust spends its week on
 * disputes.
 */

export function PartnerStatementLines({ partnerId }: { partnerId: string }) {
  const [snap, setSnap] = useState<SellerStatements | null>(null)
  const [openId, setOpenId] = useState<string | null>(null)

  const reload = useCallback(async () => setSnap(await loadSellerStatements(partnerId)), [partnerId])
  useEffect(() => { void reload() }, [reload])

  /* Above the loading guard, and above the "no statements yet" one: `usePaging`
     is a hook, and a hook after an early return runs on some renders and not
     others. */
  const showingId = openId ?? snap?.statements[0]?.id ?? null
  const linesPage = usePaging(
    (snap?.lines ?? []).filter(l => l.statement_id === showingId),
    { resetKey: showingId ?? '' },
  )

  if (!snap) return <PageLoading label="Loading your statement lines…" />

  const held = snap.lines.filter(l => l.held_reason)

  if (snap.statements.length === 0) {
    return (
      <>
      <HeldLines lines={held} />
      <SectionCard title="How it reconciles">
        <div style={{ padding: '20px', fontSize: 'var(--text-sm)', color: 'var(--text-tertiary)' }}>
          No statement has been raised against this account yet. When one is, every figure on it appears here
          with the order lines behind it.
        </div>
      </SectionCard>
      </>
    )
  }

  const showing = openId ?? snap.statements[0].id
  const statement = snap.statements.find(s => s.id === showing)!
  const lines = snap.lines.filter(l => l.statement_id === statement.id)
  const check = reconcileStatement(statement, lines)
  const split = revenueSplit(lines, [statement])
  const failing = snap.statements.filter(s =>
    !reconcileStatement(s, snap.lines.filter(l => l.statement_id === s.id)).ok)

  const download = () => {
    const rows: string[][] = [[
      'statement', 'period', 'order', 'product_id', 'product', 'quantity',
      'gross', 'tax', 'commission_rate', 'commission', 'fees', 'refunds', 'net', 'tax_basis',
    ]]
    for (const l of snap.lines) {
      const s = snap.statements.find(x => x.id === l.statement_id)
      rows.push([l.statement_id, s?.period ?? '', l.order_ref, l.product_id, l.product_name,
        String(l.quantity), Number(l.gross).toFixed(2), Number(l.tax).toFixed(2),
        String(l.commission_rate), Number(l.commission).toFixed(2), Number(l.fees).toFixed(2),
        Number(l.refunds).toFixed(2), Number(l.net).toFixed(2), l.tax_basis ?? 'standard'])
    }
    const blob = new Blob([toCsv(rows)], { type: 'text/csv' })
    const a = document.createElement('a')
    a.href = URL.createObjectURL(blob)
    a.download = `settlement-lines-${partnerId}.csv`
    a.click()
    URL.revokeObjectURL(a.href)
    toast(`${snap.lines.length} lines exported — finance reconciles from a file, not a screen`)
  }

  return (
    <div className="c-stack">
      {snap.loadError && <Callout tone="danger" title="Some of this did not load">{snap.loadError}</Callout>}

      {failing.length > 0 && (
        <Callout tone="danger" title={`${failing.length} statement${failing.length === 1 ? ' does' : 's do'} not equal the lines behind ${failing.length === 1 ? 'it' : 'them'}`}>
          Do not accept these. A statement that does not reconcile is not payable, and the marketplace should
          hold the run until the missing orders are found. Raise it from Disputes and support.
        </Callout>
      )}

      <HeldLines lines={held} />

      <SectionCard
        title="How it reconciles"
        subtitle="The same rows the marketplace reads. Every figure on the statement is the sum of the lines below it."
        action={<Btn variant="secondary" size="sm" onClick={download}><Download size={12} aria-hidden="true" /> Export lines</Btn>}
      >
        <div style={{ padding: '14px 20px', display: 'flex', gap: '6px', flexWrap: 'wrap' }}>
          {snap.statements.map(s => (
            <button key={s.id} type="button" className="c-chip" aria-pressed={s.id === showing}
              onClick={() => setOpenId(s.id)}>{s.period}</button>
          ))}
        </div>

        <div style={{
          margin: '0 20px 14px', padding: '11px 14px', borderRadius: 'var(--radius-md)',
          display: 'flex', gap: '10px', alignItems: 'flex-start',
          background: check.ok ? 'var(--success-bg)' : 'var(--danger-bg)',
        }}>
          {check.ok
            ? <CheckCircle size={16} aria-hidden="true" style={{ color: 'var(--success)', flexShrink: 0, marginTop: '2px' }} />
            : <AlertTriangle size={16} aria-hidden="true" style={{ color: 'var(--danger)', flexShrink: 0, marginTop: '2px' }} />}
          <div style={{ fontSize: 'var(--text-sm)', lineHeight: 1.5 }}>
            {check.ok ? (
              <>
                <strong>{statement.id} reconciles.</strong> ${fmtMoney(Number(statement.gross))} of gross
                across {lines.length} order line{lines.length === 1 ? '' : 's'}, less
                ${fmtMoney(Number(statement.commission))} commission at {statement.commission_rate}%,
                ${fmtMoney(Number(statement.fees))} of fees
                {Number(statement.refunds) > 0 ? ` and $${fmtMoney(Number(statement.refunds))} of refunds` : ''}
                {Number(statement.withholding) > 0 ? `, less $${fmtMoney(Number(statement.withholding))} withheld at source` : ''}
                {' '}= ${fmtMoney(Number(statement.net))} for the period
                {owedFromEarlier(statement) > 0 ? `, less $${fmtMoney(owedFromEarlier(statement))} owed from earlier periods` : ''}
                {paidFromEarlier(statement) > 0 ? `, plus $${fmtMoney(paidFromEarlier(statement))} carried in from last period (held back or under the minimum)` : ''}
                {heldOn(statement) > 0 ? `, less $${fmtMoney(heldOn(statement))} held back until the next statement` : ''}
                {keptUnderMinimum(statement) > 0 ? `, less $${fmtMoney(keptUnderMinimum(statement))} below the minimum payout, carried to next period` : ''}
                ; <strong>${fmtMoney(payableOf(statement))}</strong> payable to you.
              </>
            ) : (
              <>
                <strong>{statement.id} does not reconcile.</strong>{' '}
                {check.variances.map(v => `${v.what} is out by $${fmtMoney(v.difference)}`).join('; ')}.
                {' '}{check.remedy}
              </>
            )}
          </div>
        </div>

        <><Table headers={['Order', 'Product', 'Qty', 'Gross', 'Tax', 'Commission', 'Fees', 'Refunds', 'Yours']}>
          {linesPage.rows.map(l => (
            <tr key={l.id}>
              <Td kind="id">{l.order_ref}</Td>
              <Td>
                {l.source === 'tax_basis' ? (
                  <>
                    Tax correction for {l.order_ref} ({basisWords(l.tax_basis)})
                    <CorrectedLine line={l} lines={snap.lines} onOpen={setOpenId} />
                  </>
                ) : (
                  <>
                    {l.product_name}
                    <div className="c-sub">{l.product_id}</div>
                    {untaxed(l) && <div><StatusPill status="info" label={taxBasisLabel(l.tax_basis) ?? ''} /></div>}
                  </>
                )}
              </Td>
              <Td kind="num">{fmtInt(l.quantity)}</Td>
              <Td kind="num">{fmtUsd(Number(l.gross))}</Td>
              <Td kind="num">{untaxed(l) ? '—' : fmtUsd(Number(l.tax))}</Td>
              <Td kind="num">
                {fmtUsd(Number(l.commission))}
                <div className="c-sub">at {l.commission_rate}%</div>
              </Td>
              <Td kind="num">{fmtUsd(Number(l.fees))}</Td>
              <Td kind="num">{Number(l.refunds) ? fmtUsd(Number(l.refunds)) : '—'}</Td>
              <Td kind="num"><strong>{fmtUsd(Number(l.net))}</strong></Td>
            </tr>
          ))}
          <tr style={{ borderTop: '2px solid var(--border)' }}>
            <Td><strong>Your statement</strong></Td>
            <Td><span className="c-sub">{statement.id}</span></Td>
            <Td kind="num"><strong>{fmtInt(statement.order_count)}</strong></Td>
            <Td kind="num"><strong>{fmtUsd(Number(statement.gross))}</strong></Td>
            <Td kind="num"><strong>{fmtUsd(split.tax)}</strong></Td>
            <Td kind="num"><strong>{fmtUsd(Number(statement.commission))}</strong></Td>
            <Td kind="num"><strong>{fmtUsd(Number(statement.fees))}</strong></Td>
            <Td kind="num"><strong>{Number(statement.refunds) ? fmtUsd(Number(statement.refunds)) : '—'}</strong></Td>
            <Td kind="num"><strong>{fmtUsd(Number(statement.net))}</strong></Td>
          </tr>
        </Table>
        <div style={{ padding: '0 18px 12px' }}><Pager page={linesPage} noun="lines" /></div></>

        <div className="c-sub" style={{ padding: '14px 20px', fontSize: 'var(--text-xs)', lineHeight: 1.7 }}>
          Tax is shown so you can see what of the gross was never yours or ours — it is collected on the
          authority’s behalf and does not change your share. On reverse-charge and exempt sales no tax was
          collected, so none is in the gross and there is none for you to remit.
          {/* Two things sit between the lines and the payout, and both are at
              statement level. Naming only withholding left the arithmetic short
              by exactly the note, which reads to a seller as a statement that
              does not add up. */}
          {(Number(statement.withholding) > 0 || Number(statement.adjustments ?? 0) !== 0) && (
            <> The lines total ${fmtMoney(lines.reduce((a, l) => a + Number(l.net), 0))} and the payout is{' '}
            ${fmtMoney(Number(statement.net))}, because
            {Number(statement.withholding) > 0 && (
              <> withholding of ${fmtMoney(Number(statement.withholding))} is deducted at statement level
              rather than per line</>
            )}
            {Number(statement.withholding) > 0 && Number(statement.adjustments ?? 0) !== 0 && <>, and</>}
            {Number(statement.adjustments ?? 0) !== 0 && (
              <> {Number(statement.adjustments) > 0 ? 'a credit' : 'a debit'} of{' '}
              ${fmtMoney(Math.abs(Number(statement.adjustments)))} was applied{' '}
              {adjustmentNoun(statement.adjustment_detail)} — an adjustment that
              is not about any one sale, so it belongs to no line</>
            )}.</>
          )}
        </div>
      </SectionCard>
    </div>
  )
}

/* A correcting line names the sale it corrects and takes the seller to the
   statement that sale was settled on (20261220100000). */
function CorrectedLine({ line, lines, onOpen }: {
  line: SettlementLine; lines: readonly SettlementLine[]; onOpen: (statementId: string) => void
}) {
  const original = lines.find(x => x.id === line.refund_of)
  const where = original?.statement_id
  return (
    <div className="c-sub">
      {/* A positive correction puts back tax the invoice did charge after all. */}
      {line.tax_basis === 'standard' || Number(line.gross) > 0
        ? <>Tax collected after all: standard rate.</>
        : <>Tax not collected: {basisWords(line.tax_basis)}.</>}{' '}
      {where
        ? <Btn variant="tertiary" size="sm" onClick={() => onOpen(where)}>See the sale on {where}</Btn>
        : <>The sale it corrects is {line.refund_of ?? 'not on file'}.</>}
    </div>
  )
}

/* Sales recorded for this seller that cannot be paid yet (spec 15): no USD
   rate for the order's money on its date, no settlement terms, or no
   commission plan for the category. They carry no figure until that is put
   right, and then join the next statement like any other sale. */
function HeldLines({ lines: all }: { lines: SettlementLine[] }) {
  /* Spec 33: sales held under buyer protection are counted apart from the
     structural holds; the buyer has paid, and each is released on its date. */
  const protectedLines = all.filter(isProtectionHold)
  const lines = all.filter(l => !isProtectionHold(l))
  return (
    <>
      {protectedLines.length > 0 && (
        <SectionCard
          title="Paid, held under buyer protection"
          subtitle={`${protectedLines.length} ${protectedLines.length === 1 ? 'sale is' : 'sales are'} paid by the buyer and held until they confirm or the window passes. Each joins your next statement once it is released.`}>
          <Table headers={['Order', 'Product', 'Delivered', 'Amount', 'Held until']}>
            {protectedLines.map(l => (
              <tr key={l.id}>
                <Td kind="id">{l.order_ref}</Td>
                <Td>{l.product_name}</Td>
                <Td kind="date">{l.occurred_on}</Td>
                <Td kind="num">{l.orig_gross == null ? '—' : `${fmtMoney(Number(l.orig_gross))} ${l.orig_currency ?? ''}`.trim()}</Td>
                <Td><StatusPill status="degraded" label="protected" /> <span className="c-sub">{l.held_reason}</span></Td>
              </tr>
            ))}
          </Table>
        </SectionCard>
      )}
      {lines.length > 0 && <StructuralHolds lines={lines} />}
    </>
  )
}

function StructuralHolds({ lines }: { lines: SettlementLine[] }) {
  return (
    <SectionCard
      title="Sold, not yet payable"
      subtitle={`${lines.length} ${lines.length === 1 ? 'sale is' : 'sales are'} recorded but cannot be paid until the reason below is resolved. Nothing is lost: each joins your next statement once it is.`}>
      <Table headers={['Order', 'Product', 'Sold', 'Amount', 'Why it is waiting']}>
        {lines.map(l => (
          <tr key={l.id}>
            <Td kind="id">{l.order_ref}</Td>
            <Td>{l.product_name}</Td>
            <Td kind="date">{l.occurred_on}</Td>
            <Td kind="num">{l.orig_gross == null ? '—' : `${fmtMoney(Number(l.orig_gross))} ${l.orig_currency ?? ''}`.trim()}</Td>
            <Td><StatusPill status="degraded" label="waiting" /> <span className="c-sub">{l.held_reason}</span></Td>
          </tr>
        ))}
      </Table>
    </SectionCard>
  )
}

export type { Statement }
