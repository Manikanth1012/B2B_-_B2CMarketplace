import { useState, useEffect, useCallback, useMemo } from 'react'
import {
  ShieldAlert, TriangleAlert, Info, CircleCheck as CheckCircle, Package,
  BadgeCheck, User, CircleHelp,
} from 'lucide-react'
import { supabase } from '../../lib/supabase'
import type { Product } from '../../types'
import {
  orderForDisplay, validateModeration, stars, provenanceOf, PROVENANCE_NOTE,
  REVIEW_REASONS, type Review, type RejectReason, type Provenance,
} from '../../lib/reviews'
import { screenAll, triage, screeningSummary } from '../../lib/reviewScreening'
import type { Screening, Severity, Flag } from '../../lib/reviewScreening'
import { SectionCard, EmptyState, Btn, Select, toast, PageHeader } from './shared'
import { Tabs } from '../ui/Tabs'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Callout } from '../OnboardingJourney'

/* Moderation. Every review is checked before it is published, which is only
   true if there is a screen where that happens — and useful only if the person
   at that screen is not reading twenty reviews to find the three that matter.
   The automated pass does the finding; it does not do the deciding. */

const SEVERITY: Record<Severity, { label: string; icon: typeof Info }> = {
  serious: { label: 'Serious', icon: ShieldAlert },
  suspect: { label: 'Worth a look', icon: TriangleAlert },
  note: { label: 'Note', icon: Info },
}

export function OperatorReviews() {
  const [reviews, setReviews] = useState<Review[]>([])
  const [products, setProducts] = useState<Record<string, Product>>({})
  const [loading, setLoading] = useState(true)
  const [reason, setReason] = useState<Record<string, RejectReason>>({})
  const [tab, setTab] = useState<'pending' | 'published' | 'rejected'>('pending')
  const [flaggedOnly, setFlaggedOnly] = useState(false)

  const load = useCallback(async () => {
    const [{ data: rows }, { data: prods }] = await Promise.all([
      supabase.from('product_reviews').select('*'),
      supabase.from('products').select('*'),
    ])
    setReviews((rows ?? []) as Review[])
    setProducts(Object.fromEntries(((prods ?? []) as Product[]).map(p => [p.id, p])))
    setLoading(false)
  }, [])

  useEffect(() => { load() }, [load])

  /* Screened against every review on the marketplace, published ones included —
     a copy of something already on the site is exactly what this is for. */
  const screenings = useMemo(() => {
    const sellers = [...new Set(Object.values(products).map(p => p.seller))]
    return screenAll(reviews, { corpus: reviews, otherSellers: sellers })
  }, [reviews, products])

  const decide = async (r: Review, decision: 'published' | 'rejected') => {
    const why = decision === 'rejected' ? (reason[r.id] ?? null) : null
    const problem = validateModeration(decision, why)
    if (problem) { toast(problem, 'error'); return }

    const { error } = await supabase.from('product_reviews')
      .update({ status: decision, reject_reason: why })
      .eq('id', r.id)
    if (error) { toast(`That did not save: ${error.message}`, 'error'); return }
    await load()
    toast(decision === 'published' ? 'Review published' : `Review refused — ${why}`)
  }

  if (loading) return <div className="gov-loading"><div className="spinner" /></div>

  const pendingRaw = reviews.filter(r => r.status === 'pending')
  const pending = triage(pendingRaw, screenings)
  const published = orderForDisplay(reviews)
  const rejected = reviews.filter(r => r.status === 'rejected')

  const summary = screeningSummary(new Map(pendingRaw.map(r => [r.id, screenings.get(r.id)!])))

  const base = tab === 'pending' ? pending : tab === 'published' ? published : rejected
  const shown = flaggedOnly && tab === 'pending'
    ? base.filter(r => (screenings.get(r.id)?.flags.length ?? 0) > 0)
    : base

  return (
    <div className="gov-page">
      <PageHeader title="Reviews"
        description={`${pending.length} awaiting a decision · ${published.length} published · ${rejected.length} refused`} />

      <Callout tone="info">
        Every review is screened automatically before it reaches this queue — for duplicates, junk text,
        contact details, links, and a rating that contradicts what it says. The screen never publishes and
        never refuses: it says what is wrong and shows the text that set it off, and a person decides. What
        it saves is the reading, not the judgement.
      </Callout>

      {tab === 'pending' && pendingRaw.length > 0 && (
        <KpiRow>
          <KpiCard label="Awaiting a decision" value={String(summary.total)}
                   context="Oldest first within each severity" />
          <KpiCard label="Serious" value={String(summary.serious)} tone={summary.serious > 0 ? 'danger' : undefined}
                   context="Duplicate, junk or personal data" />
          <KpiCard label="Worth a look" value={String(summary.suspect)} tone={summary.suspect > 0 ? 'warning' : undefined}
                   context="A link, a rival named, or the stars disagree" />
          <KpiCard label="Nothing flagged" value={String(summary.clean)} tone="success"
                   context="Still needs a decision — clean is not published" />
        </KpiRow>
      )}

      <Tabs ariaLabel="Review status" panelIdPrefix="reviews-panel-" value={tab}
        onChange={id => setTab(id as typeof tab)}
        tabs={[
          { id: 'pending', label: 'Awaiting', count: pending.length },
          { id: 'published', label: 'Published', count: published.length },
          { id: 'rejected', label: 'Refused', count: rejected.length },
        ]} />

      <div role="tabpanel" id={`reviews-panel-${tab}`} aria-labelledby={`reviews-panel-${tab}-tab`} className="gov-page">
        {tab === 'pending' && summary.total > 0 && (
          <label className="gov-check">
            <input type="checkbox" checked={flaggedOnly} onChange={e => setFlaggedOnly(e.target.checked)} />
            Only the {summary.serious + summary.suspect} the screen flagged
          </label>
        )}

        <SectionCard title={tab === 'pending' ? 'Awaiting a decision' : tab === 'published' ? 'Published' : 'Refused'}>
          {shown.length === 0 ? <EmptyState message="Nothing here" /> : (
            <div className="gov-stack">
              {shown.map(r => {
                const s = screenings.get(r.id)
                const worst = s?.worst ?? null
                const flagTone = worst === 'serious' ? 'danger' : worst === 'suspect' ? 'warning' : null
                const tinted = tab === 'pending' ? (worst === 'note' ? 'note' : flagTone) : null
                const product = products[r.product_id]

                return (
                  <div key={r.id} className={`gov-card${tinted ? ` gov-card--${tinted}` : ''}`}>
                    <div className={`gov-card__head${tinted ? ` gov-card__head--${tinted}` : ''}`}>
                      <Package size={14} className="gov-card__head-icon" />
                      <span className="gov-card__title">
                        {product?.name ?? r.product_id}
                      </span>
                      {/* Who carries the consequence of this review. A seller's
                          rating moves; a first-party listing's does not answer to
                          anyone outside the marketplace. */}
                      <span className="gov-card__meta">
                        {product ? (product.partner_id ? `sold by ${product.seller}` : 'first party') : ''}
                      </span>
                      <span className="gov-card__stars">{stars(r.rating)}</span>
                      <span className="gov-card__meta gov-card__meta--end">
                        {r.author} · {r.submitted}
                      </span>
                    </div>

                    <ProvenanceRow review={r} />

                    <div className="gov-card__body">
                      <div className="gov-card__title">{r.title}</div>
                      <p className="gov-card__text">{r.body}</p>
                      {r.reject_reason && (
                        <p className="gov-card__refused">
                          Refused — {r.reject_reason}
                        </p>
                      )}
                    </div>

                    {tab === 'pending' && s && (
                      <ScreenPanel
                        screening={s}
                        onUseReason={code => setReason({ ...reason, [r.id]: code as RejectReason })}
                      />
                    )}

                    {tab === 'pending' && (
                      <div className="gov-card__foot">
                        <Btn variant="success" size="sm" onClick={() => decide(r, 'published')}>Publish</Btn>
                        {/* A refusal must carry its reason, so the reason is chosen
                            before the button rather than asked for afterwards. */}
                        <div className="gov-card__foot-reason">
                          <Select aria-label={`Reason for refusing ${r.title}`}
                            value={reason[r.id] ?? ''}
                            onChange={(e) => setReason({ ...reason, [r.id]: e.target.value as RejectReason })}
                          >
                            <option value="">Reason for refusing…</option>
                            {REVIEW_REASONS.map(x => <option key={x} value={x}>{x}</option>)}
                          </Select>
                        </div>
                        <Btn variant="danger" size="sm" onClick={() => decide(r, 'rejected')}>Refuse</Btn>
                      </div>
                    )}
                  </div>
                )
              })}
            </div>
          )}
        </SectionCard>
      </div>
    </div>
  )
}

/* Where the review came from, on every card in every tab.
 *
   The automated screen reads the text; this reads the ledger, and they answer
   different questions. A moderator deciding whether to publish wants to know
   whether there is an order behind the words before they read the words —
   which is why this sits above the body and not in the screening panel.

   Unlike the shopper's view, all three states are spelled out here. The absence
   of a badge is the message on a product page; on a moderation queue an absence
   is just something easy to miss. */
const PROVENANCE_ICON: Record<Provenance, typeof Info> = {
  verified: BadgeCheck,
  known: User,
  anonymous: CircleHelp,
}

function ProvenanceRow({ review }: { review: Review }) {
  const p = provenanceOf(review)
  const Icon = PROVENANCE_ICON[p]
  return (
    <div className={`gov-row gov-row--${p}`}>
      <Icon size={13} className={`gov-row__icon gov-row__icon--${p}`} />
      <span>{PROVENANCE_NOTE[p]}</span>
      {/* The order itself, not a tick claiming there is one. A moderator who
          doubts the link can go and look it up. */}
      {review.order_ref && <span className="gov-chip">{review.order_ref}</span>}
    </div>
  )
}

/* What the automated pass found, with the text that set each check off. A flag
   with no evidence behind it is a machine asking to be trusted, which is the
   thing a moderation queue should never do. */
function ScreenPanel({ screening, onUseReason }: {
  screening: Screening
  onUseReason: (reason: string) => void
}) {
  if (screening.flags.length === 0) {
    return (
      <div className="gov-row gov-row--clean">
        <CheckCircle size={13} className="gov-row__icon gov-row__icon--verified" />
        <span>
          Nothing flagged by the automated screen. It still needs a decision — clean is not the same as published.
        </span>
      </div>
    )
  }

  return (
    <div className="gov-panel">
      <div className="gov-row gov-row--head">
        <span className="gov-eyebrow">Automated screen</span>
        <span className="gov-card__meta">
          {screening.flags.length} finding{screening.flags.length === 1 ? '' : 's'} · recommends: <strong>{screening.recommendation}</strong>
        </span>
      </div>
      {screening.flags.map(f => <FlagRow key={f.code} flag={f} onUseReason={onUseReason} />)}
    </div>
  )
}

function FlagRow({ flag, onUseReason }: { flag: Flag; onUseReason: (reason: string) => void }) {
  const Icon = SEVERITY[flag.severity].icon
  return (
    <div className="gov-flag">
      <Icon size={13} className={`gov-row__icon gov-row__icon--${flag.severity}`} />
      <div className="gov-flag__body">
        <div className={`gov-flag__label gov-flag__label--${flag.severity}`}>{flag.label}</div>
        <div className="gov-flag__why">{flag.why}</div>
        {flag.evidence && <div className="gov-flag__evidence">{flag.evidence}</div>}
      </div>
      {/* The check already worked out which refusal reason applies. Making
          somebody re-derive it from a dropdown is asking them to repeat work the
          screen did. */}
      {flag.suggests && (
        <button type="button" onClick={() => onUseReason(flag.suggests!)}
                className={`gov-flag__use gov-flag__use--${flag.severity}`}>
          Use “{flag.suggests}”
        </button>
      )}
    </div>
  )
}
