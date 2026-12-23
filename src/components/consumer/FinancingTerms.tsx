import { StatusBadge } from '../ui/StatusBadge'
import { financingQuote, fundedByLine } from '../../lib/financing'
import type { RateCardRow } from '../../lib/financing'

/**
 * The device-plan terms at checkout (spec 36), with everything a buyer needs
 * before they apply: the monthly amount, the APR, the total payable and the
 * cost of credit, the fees, who pays the interest, the term and the
 * representative example. The figures are representative; the financier
 * confirms the binding plan before the buyer accepts.
 */
export function FinancingTerms({ rows, amount, fmt, chosen, onChoose }: {
  rows: RateCardRow[]
  amount: number
  fmt: (n: number) => string
  chosen: string | null
  onChoose: (id: string) => void
}) {
  if (rows.length === 0) return null
  const provider = rows[0].provider
  return (
    <div className="c-vstack--tight c-mt-2" role="radiogroup" aria-label="Device plan terms">
      {rows[0].sandbox && <StatusBadge tone="warning">Sandbox: simulated financier</StatusBadge>}
      {rows.map(r => {
        const q = financingQuote(amount, r)
        if (!q) return null
        const on = chosen === r.id
        const fees = r.upfront_fee > 0 || r.monthly_fee > 0
          ? [r.upfront_fee > 0 ? `${fmt(r.upfront_fee)} once` : null, r.monthly_fee > 0 ? `${fmt(r.monthly_fee)} a month` : null].filter(Boolean).join(', ')
          : 'None'
        return (
          <label key={r.id} className={`co-term${on ? ' co-term--on' : ''}`}>
            <input type="radio" name="device-plan-term" checked={on} onChange={() => onChoose(r.id)} />
            <div className="c-grow">
              <div className="c-cluster c-items-baseline">
                <strong className="c-text-sm">{r.term_months} months</strong>
                <span className="c-text-sm c-w-700">{fmt(q.monthly)}/mo</span>
                <span className="c-text-xs c-text-muted">{fundedByLine(r)}</span>
              </div>
              <dl className="co-term__facts">
                <div><dt>APR (nominal)</dt><dd>{q.apr.toFixed(1)}%</dd></div>
                <div><dt>Total payable</dt><dd>{fmt(q.total_payable)}</dd></div>
                <div><dt>Cost of credit</dt><dd>{fmt(q.cost_of_credit)}</dd></div>
                <div><dt>Fees</dt><dd>{fees}</dd></div>
                <div><dt>Term</dt><dd>{r.term_months} monthly payments{q.last !== q.monthly ? ` (the last ${fmt(q.last)})` : ''}</dd></div>
                <div><dt>Cooling-off</dt><dd>{r.cooling_off_days} days</dd></div>
              </dl>
              <div className="co-indicative">{r.representative_example}</div>
            </div>
          </label>
        )
      })}
      <div className="co-indicative">
        Representative. {provider} confirms your plan before you accept. The lender is {provider}, not Aventa: you repay them.
      </div>
    </div>
  )
}
