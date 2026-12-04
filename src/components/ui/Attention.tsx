import type { ReactNode } from 'react'
import { ArrowRight, Info, OctagonAlert, TriangleAlert, CircleCheck } from 'lucide-react'

/* What a home dashboard is for (spec 18): the work waiting on somebody, first,
   in the order it should be done, each line going to the screen where it is
   done. Shared by the operator, seller and business dashboards so the three
   read alike. */

export type AttentionTone = 'danger' | 'warning' | 'info'

export interface AttentionItem {
  id: string
  tone: AttentionTone
  /** What is waiting, as a sentence with its count in it: "3 tickets are past their SLA". */
  title: string
  /** One line more: why it matters, or the money involved. */
  detail?: ReactNode
  /** `srOnly` finishes the button's name for a screen reader; it defaults to
      the item's title, so two "Open My listings" buttons are never the same name. */
  action: { label: string; onClick: () => void; srOnly?: string }
}

const RANK: Record<AttentionTone, number> = { danger: 0, warning: 1, info: 2 }
const WORD: Record<AttentionTone, string> = { danger: 'Urgent', warning: 'Needs action', info: 'For information' }
const ICON = { danger: OctagonAlert, warning: TriangleAlert, info: Info }

/** Entries a caller may leave out inline (`count > 0 && { … }`). */
export type MaybeAttention = AttentionItem | false | null | undefined

/** Most urgent first; within a tone, the order given (the caller's priority). */
export function prioritise(items: readonly MaybeAttention[]): AttentionItem[] {
  return items.filter((it): it is AttentionItem => !!it).map((it, i) => ({ it, i }))
    .sort((a, b) => RANK[a.it.tone] - RANK[b.it.tone] || a.i - b.i)
    .map(x => x.it)
}

/**
 * The "needs attention" list: one line per kind of exception, most urgent
 * first. `false`/`null` entries are dropped, so a caller can write
 * `count > 0 && { … }` inline. The tone is carried three ways (icon shape, colour, and a word read
 * to a screen reader) so it never rests on colour alone. With nothing waiting
 * it says so, rather than leaving an empty card.
 */
export function AttentionList({ items, empty = 'Nothing is waiting on you.', label = 'Needs attention' }: {
  items: readonly MaybeAttention[]
  empty?: string
  label?: string
}) {
  const list = prioritise(items)
  if (list.length === 0) {
    return (
      <p className="attn__empty"><CircleCheck size={16} aria-hidden="true" />{empty}</p>
    )
  }
  return (
    <ul className="attn" aria-label={label}>
      {list.map(it => {
        const Icon = ICON[it.tone]
        return (
          <li key={it.id} className={`attn__item attn__item--${it.tone}`}>
            <span className="attn__icon" aria-hidden="true"><Icon size={16} /></span>
            <div className="attn__text">
              <div className="attn__title"><span className="sr-only">{WORD[it.tone]}: </span>{it.title}</div>
              {it.detail && <div className="attn__detail">{it.detail}</div>}
            </div>
            <button type="button" className="c-btn c-btn--secondary c-btn--sm attn__go" onClick={it.action.onClick}>
              {it.action.label}<span className="sr-only">: {it.action.srOnly ?? it.title}</span>
              <ArrowRight size={14} aria-hidden="true" />
            </button>
          </li>
        )
      })}
    </ul>
  )
}

export interface QuickLink { id: string; label: string; meta?: string; onClick: () => void }

/** Shortcuts to the screens used most, as secondary links: never the page's primary action. */
export function QuickLinks({ links, label = 'Quick actions' }: { links: readonly QuickLink[]; label?: string }) {
  return (
    <nav aria-label={label}>
      <ul className="quick-links">
        {links.map(l => (
          <li key={l.id}>
            <button type="button" className="quick-links__link" onClick={l.onClick}>
              <span className="quick-links__label">{l.label}</span>
              {l.meta && <span className="quick-links__meta">{l.meta}</span>}
              <ArrowRight size={14} aria-hidden="true" className="quick-links__arrow" />
            </button>
          </li>
        ))}
      </ul>
    </nav>
  )
}
