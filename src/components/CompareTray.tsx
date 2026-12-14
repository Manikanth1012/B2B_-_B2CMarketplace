import { useState } from 'react'
import { X, Scale, Check } from 'lucide-react'
import {
  COMPARE_CAP, capHint, canCompare, compareRows, differingOnly, sameCount, highlightNote,
} from '../lib/compare'
import type { Comparable } from '../lib/compare'

/* The tray and the table, shared by both buy sides.
 *
 * The consumer storefront and the enterprise catalogue ask the same question —
 * which of these three — and answer it with different money, different words
 * for the action, and the same rules. So the rules live in `compare.ts`, the
 * chrome lives here once, and each persona passes in its own formatter and its
 * own verb: a shopper adds to the basket, a buyer adds to a requisition.
 */

interface TrayProps {
  picks: Comparable[]
  onRemove: (id: string) => void
  onClear: () => void
  onOpen: () => void
}

export function CompareTray({ picks, onRemove, onClear, onOpen }: TrayProps) {
  if (picks.length === 0) return null

  return (
    <div className="sx-CompareTray-1">
      <div className="sx-CompareTray-2">
        <Scale size={18} style={{ color: 'var(--brand-navy)', flexShrink: 0 }} />

        <div className="sx-CompareTray-3">
          {picks.map(p => (
            <span key={p.id} className="sx-CompareTray-4">
              <span className="sx-CompareTray-5">
                {p.name}
              </span>
              <button onClick={() => onRemove(p.id)} aria-label={`Remove ${p.name} from the comparison`}
                      className="sx-CompareTray-6">
                <X size={13} style={{ color: 'var(--text-tertiary)' }} />
              </button>
            </span>
          ))}
        </div>

        {/* Said here rather than only when the fourth pick is refused. */}
        <span className="sx-CompareTray-7">
          {capHint(picks.length)}
        </span>

        <button onClick={onClear} className="sx-CompareTray-8">Clear</button>

        <button onClick={onOpen} disabled={!canCompare(picks.map(p => p.id))}
                title={canCompare(picks.map(p => p.id)) ? undefined : 'Pick at least two'}
                className="sx-CompareTray-9" style={{ background: canCompare(picks.map(p => p.id)) ? 'var(--brand-navy)' : 'var(--gray-100)', color: canCompare(picks.map(p => p.id)) ? 'var(--surface)' : 'var(--text-tertiary)', cursor: canCompare(picks.map(p => p.id)) ? 'pointer' : 'not-allowed' }}>
          Compare {picks.length}
        </button>
      </div>
    </div>
  )
}

/* ---- The table ------------------------------------------------------------ */

interface TableProps {
  picks: Comparable[]
  /* Each persona prints money its own way — the shopper's market currency, the
     account's billing currency — so the formatter comes in rather than being
     decided here. */
  money: (n: number, currency: string) => string
  /* "Add to basket" for a shopper, "Add to requisition" for a buyer. */
  actionLabel: string
  onAction: (item: Comparable) => void
  onRemove: (id: string) => void
  onClose: () => void
  /* Not every product can be bought right now — out of stock, or an enterprise
     product the account is not approved for. */
  canAct?: (item: Comparable) => boolean
}

export function CompareTable({
  picks, money, actionLabel, onAction, onRemove, onClose, canAct,
}: TableProps) {
  const [onlyDiffer, setOnlyDiffer] = useState(false)
  const all = compareRows(picks, money)
  const rows = onlyDiffer ? differingOnly(all) : all
  const same = sameCount(all)

  return (
    <div
      onClick={onClose}
      className="sx-CompareTray-10">
      <div onClick={e => e.stopPropagation()} className="sx-CompareTray-11">
        <div className="sx-CompareTray-12">
          <div>
            <h2 className="sx-CompareTray-13">
              Comparing {picks.length}
            </h2>
            <p className="sx-CompareTray-14">
              {highlightNote(all)}
            </p>
          </div>
          <div className="sx-CompareTray-15">
            {same > 0 && (
              <label className="sx-CompareTray-16">
                <input type="checkbox" checked={onlyDiffer} onChange={e => setOnlyDiffer(e.target.checked)} />
                Only what differs ({same} the same)
              </label>
            )}
            <button onClick={onClose} aria-label="Close the comparison"
                    className="sx-CompareTray-17">
              <X size={20} style={{ color: 'var(--text-tertiary)' }} />
            </button>
          </div>
        </div>

        <div className="sx-CompareTray-18">
          <table className="sx-CompareTray-19">
            <thead>
              <tr>
                <th className="sx-CompareTray-20" style={{ ...th }} />
                {picks.map(p => (
                  <th key={p.id} className="sx-CompareTray-21" style={{ ...th }}>
                    <div className="sx-CompareTray-22">
                      <div className="sx-CompareTray-23">
                        <span className="sx-CompareTray-24">
                          {p.name}
                        </span>
                        <button onClick={() => onRemove(p.id)} aria-label={`Remove ${p.name}`}
                                className="sx-CompareTray-6">
                          <X size={14} style={{ color: 'var(--text-tertiary)' }} />
                        </button>
                      </div>
                      <button
                        onClick={() => onAction(p)}
                        disabled={canAct ? !canAct(p) : false}
                        className="sx-CompareTray-25" style={{ background: canAct && !canAct(p) ? 'var(--gray-100)' : 'var(--brand-navy)', color: canAct && !canAct(p) ? 'var(--text-tertiary)' : 'var(--surface)', cursor: canAct && !canAct(p) ? 'not-allowed' : 'pointer' }}>
                        {canAct && !canAct(p) ? 'Unavailable' : actionLabel}
                      </button>
                    </div>
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {rows.map((row, ri) => (
                <tr key={row.label} style={{ background: ri % 2 ? 'var(--bg-alt)' : 'var(--surface)' }}>
                  <td className="sx-CompareTray-26" style={{ ...td }}>
                    {row.label}
                    {row.note && (
                      <div className="sx-CompareTray-27">
                        {row.note}
                      </div>
                    )}
                  </td>
                  {row.cells.map((cell, ci) => {
                    const wins = row.best.includes(ci)
                    return (
                      <td key={ci} style={{
                        ...td,
                        color: cell.text === null ? 'var(--text-tertiary)' : 'var(--text)',
                        fontWeight: wins ? 700 : 400,
                        background: wins ? 'var(--success-bg)' : undefined,
                      }}>
                        <span className="sx-CompareTray-28">
                          {wins && <Check size={13} style={{ color: 'var(--success)' }} />}
                          {/* Never a zero standing in for a blank. */}
                          {cell.text ?? 'Not stated'}
                        </span>
                      </td>
                    )
                  })}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>
    </div>
  )
}

const th: React.CSSProperties = {
  padding: '14px 16px', borderBottom: '1px solid var(--border)',
  fontSize: 'var(--text-xs)', verticalAlign: 'top',
}

const td: React.CSSProperties = {
  padding: '11px 16px', borderBottom: '1px solid var(--border-light)',
  fontSize: 'var(--text-sm)', verticalAlign: 'top',
}
