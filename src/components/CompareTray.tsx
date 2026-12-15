import { useState } from 'react'
import { Btn } from './ui/Btn'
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
    <div className="cmp-tray">
      <div className="cmp-tray__inner">
        <Scale size={18} style={{ color: 'var(--brand-navy)', flexShrink: 0 }} />

        <div className="c-cluster pd-score__bars">
          {picks.map(p => (
            <span key={p.id} className="cmp-pick">
              <span className="c-ellipsis">
                {p.name}
              </span>
              <button onClick={() => onRemove(p.id)} aria-label={`Remove ${p.name} from the comparison`}
                      className="cmp-iconbtn">
                <X size={13} style={{ color: 'var(--text-tertiary)' }} />
              </button>
            </span>
          ))}
        </div>

        {/* Said here rather than only when the fourth pick is refused. */}
        <span className="c-text-xs c-text-muted">
          {capHint(picks.length)}
        </span>

        <Btn variant="secondary" size="sm" onClick={onClear}>Clear</Btn>

        <Btn size="sm" onClick={onOpen} disabled={!canCompare(picks.map(p => p.id))}
                title={canCompare(picks.map(p => p.id)) ? undefined : 'Pick at least two'}>
          Compare {picks.length}
        </Btn>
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
      className="cmp-scrim">
      <div onClick={e => e.stopPropagation()} className="cmp-sheet">
        <div className="cmp-sheet__head">
          <div>
            <h2 className="c-text-lg c-text-ink c-w-800">
              Comparing {picks.length}
            </h2>
            <p className="cmp-note">
              {highlightNote(all)}
            </p>
          </div>
          <div className="c-flex c-items-center c-gap-3">
            {same > 0 && (
              <label className="cmp-toggle">
                <input type="checkbox" checked={onlyDiffer} onChange={e => setOnlyDiffer(e.target.checked)} />
                Only what differs ({same} the same)
              </label>
            )}
            <button onClick={onClose} aria-label="Close the comparison"
                    className="cmp-closebtn">
              <X size={20} style={{ color: 'var(--text-tertiary)' }} />
            </button>
          </div>
        </div>

        <div className="cmp-scroll">
          <table className="cmp-table">
            <thead>
              <tr>
                <th style={{ ...th, width: '160px' }} />
                {picks.map(p => (
                  <th key={p.id} style={{ ...th, textAlign: 'left', minWidth: '200px' }}>
                    <div className="c-vstack--tight">
                      <div className="c-flex c-items-start c-gap-2">
                        <span className="c-text-sm c-text-ink c-w-700 c-grow">
                          {p.name}
                        </span>
                        <button onClick={() => onRemove(p.id)} aria-label={`Remove ${p.name}`}
                                className="cmp-iconbtn">
                          <X size={14} style={{ color: 'var(--text-tertiary)' }} />
                        </button>
                      </div>
                      <Btn
                        size="sm"
                        onClick={() => onAction(p)}
                        disabled={canAct ? !canAct(p) : false}>
                        {canAct && !canAct(p) ? 'Unavailable' : actionLabel}
                      </Btn>
                    </div>
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {rows.map((row, ri) => (
                <tr key={row.label} style={{ background: ri % 2 ? 'var(--bg-alt)' : 'var(--surface)' }}>
                  <td className="c-text-subtle c-w-600" style={{ ...td }}>
                    {row.label}
                    {row.note && (
                      <div className="cmp-cellnote">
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
                        <span className="cmp-win">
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
