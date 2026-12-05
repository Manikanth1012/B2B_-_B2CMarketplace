import { useState, useEffect, useCallback } from 'react'
import { supabase } from '../../lib/supabase'
import type { Product } from '../../types'
import {
  awaitingReply, orderForDisplay, aggregate, hasReply, stars,
  provenanceOf, PROVENANCE_BADGE, type Review,
} from '../../lib/reviews'
import { formatDateOnly } from '../../lib/subscriptions'
import { PageHeader, SectionCard, Btn, TextArea } from '../operator/shared'
import { StatusBadge } from '../ui/StatusBadge'

/* What buyers are saying about this seller's products, and what they have not
   answered. The unanswered low ratings are the reason the screen exists — a reviews
   screen that only shows praise proves nothing. */

export function PartnerReviews({ partnerId }: { partnerId: string }) {
  const [reviews, setReviews] = useState<Review[]>([])
  const [products, setProducts] = useState<Record<string, Product>>({})
  const [loading, setLoading] = useState(true)
  const [replying, setReplying] = useState<string | null>(null)
  const [text, setText] = useState('')
  const [saving, setSaving] = useState(false)

  const load = useCallback(async () => {
    const { data: prods } = await supabase.from('products').select('*').eq('partner_id', partnerId)
    const mine = (prods ?? []) as Product[]
    setProducts(Object.fromEntries(mine.map(p => [p.id, p])))

    if (mine.length > 0) {
      const { data } = await supabase.from('product_reviews').select('*')
        .in('product_id', mine.map(p => p.id))
      setReviews((data ?? []) as Review[])
    }
    setLoading(false)
  }, [partnerId])

  useEffect(() => { load() }, [load])

  const reply = async (r: Review) => {
    if (!text.trim()) return
    setSaving(true)
    await supabase.from('product_reviews').update({
      reply_by: products[r.product_id]?.seller ?? 'Seller',
      reply_at: new Date().toISOString().slice(0, 10),
      reply_text: text.trim(),
    }).eq('id', r.id)
    setSaving(false)
    setReplying(null)
    setText('')
    await load()
  }

  if (loading) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  const agg = aggregate(reviews)
  const unanswered = awaitingReply(reviews)
  const all = orderForDisplay(reviews)
  /* Reviews on this seller's products that a buyer has written but nobody can
     read yet. The seller sees that they exist and where they are, because a
     one-star that has not appeared is otherwise indistinguishable from a
     one-star nobody wrote — and the first thing a seller does about the second
     is open a ticket asking about the first. */
  const inModeration = reviews.filter(r => r.status === 'pending')
  const refused = reviews.filter(r => r.status === 'rejected')

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Reviews"
        description={agg.count === 0
          ? 'Nothing published yet'
          : `${agg.average} average from ${agg.count} published · ${unanswered.length} unanswered`} />

      {agg.count > 0 && (
        <SectionCard title="How buyers rate you" level={2} pad>
          {/* The shape an average hides: four fives and a one is not five threes. */}
          {[5, 4, 3, 2, 1].map(n => {
            const c = agg.distribution[n - 1]
            const pct = agg.count > 0 ? (c / agg.count) * 100 : 0
            return (
              <div key={n} style={{ display: 'flex', alignItems: 'center', gap: '10px', marginBottom: '6px' }}>
                <span className="c-sub" style={{ width: '16px' }}>{n}</span>
                <div style={{ flex: 1, height: '8px', borderRadius: 'var(--radius-sm)', background: 'var(--border-light)', overflow: 'hidden' }}>
                  <div style={{ width: `${pct}%`, height: '100%', background: n <= 2 ? 'var(--danger)' : n === 3 ? 'var(--warning)' : 'var(--success)' }} />
                </div>
                <span className="c-sub" style={{ width: '32px', textAlign: 'right', fontVariantNumeric: 'tabular-nums' }}>{c}</span>
              </div>
            )
          })}
        </SectionCard>
      )}

      {(inModeration.length > 0 || refused.length > 0) && (
        <SectionCard title="Not published" level={2}
          subtitle="Every review is screened and then read by the marketplace before it goes on your product page. You cannot reply until one is published, and you cannot influence the decision — but you can see it is happening."
          pad>
          {inModeration.map(r => (
            <div key={r.id} style={{ display: 'flex', gap: '9px', alignItems: 'baseline', padding: '7px 0', borderTop: '1px solid var(--border-light)', flexWrap: 'wrap' }}>
              <span style={{ color: 'var(--star)', letterSpacing: '1px' }}><span className="sr-only">{r.rating} out of 5 </span>{stars(r.rating)}</span>
              <span style={{ fontWeight: 700, flex: 1, minWidth: '140px' }}>{r.title}</span>
              <span className="c-sub">
                {products[r.product_id]?.name} · {formatDateOnly(r.submitted)}
              </span>
              <StatusBadge tone="warning">With the marketplace</StatusBadge>
            </div>
          ))}

          {refused.map(r => (
            <div key={r.id} style={{ display: 'flex', gap: '9px', alignItems: 'baseline', padding: '7px 0', borderTop: '1px solid var(--border-light)', flexWrap: 'wrap' }}>
              <span className="c-sub" style={{ letterSpacing: '1px' }}><span className="sr-only">{r.rating} out of 5 </span>{stars(r.rating)}</span>
              <span style={{ fontWeight: 700, flex: 1, minWidth: '140px', color: 'var(--text-secondary)' }}>{r.title}</span>
              <span className="c-sub">
                {products[r.product_id]?.name} · {formatDateOnly(r.submitted)}
              </span>
              {/* The reason, not just the outcome. A seller who can see that a
                  review was refused for carrying a phone number does not need to
                  ask whether it was refused for being critical. */}
              <StatusBadge tone="danger">
                Refused{r.reject_reason ? ` — ${r.reject_reason}` : ''}
              </StatusBadge>
            </div>
          ))}
        </SectionCard>
      )}

      <div style={{ display: 'flex', flexDirection: 'column', gap: '12px' }}>
        {all.length === 0 && (
          <p className="c-sub">
            No published reviews on your products yet.
          </p>
        )}
        {all.map(r => (
          <div key={r.id} style={{
            background: 'var(--surface)',
            border: `1px solid ${!hasReply(r) && r.rating <= 2 ? 'var(--warning)' : 'var(--border)'}`,
            borderRadius: 'var(--radius-lg)', padding: '16px',
          }}>
            <div style={{ display: 'flex', alignItems: 'center', gap: '10px', flexWrap: 'wrap' }}>
              <span style={{ color: 'var(--star)', letterSpacing: '1px' }}><span className="sr-only">{r.rating} out of 5 </span>{stars(r.rating)}</span>
              <span style={{ fontWeight: 700 }}>{r.title}</span>
              {/* The same badge the shopper sees, so a seller answering a review
                  knows whether the reader was shown one. */}
              {PROVENANCE_BADGE[provenanceOf(r)] && (
                <StatusBadge tone="success">{PROVENANCE_BADGE[provenanceOf(r)]}</StatusBadge>
              )}
              <span className="c-sub" style={{ marginLeft: 'auto' }}>
                {products[r.product_id]?.name} · {r.author} · {formatDateOnly(r.submitted)}
              </span>
            </div>
            <p style={{ color: 'var(--text-secondary)', margin: '8px 0 0', lineHeight: 1.55 }}>{r.body}</p>

            {hasReply(r) ? (
              <div style={{ marginTop: '12px', paddingLeft: '12px', borderLeft: '3px solid var(--brand-accent-dark)' }}>
                <div style={{ fontWeight: 700 }}>
                  {r.reply_by}{r.reply_at && ` · ${formatDateOnly(r.reply_at)}`}
                </div>
                <p style={{ color: 'var(--text-secondary)', margin: '3px 0 0', lineHeight: 1.55 }}>{r.reply_text}</p>
              </div>
            ) : replying === r.id ? (
              <div style={{ marginTop: '12px', display: 'flex', flexDirection: 'column', gap: '8px' }}>
                <TextArea
                  value={text}
                  onChange={e => setText(e.target.value)}
                  rows={3}
                  aria-label="Your reply"
                  placeholder="Answer the buyer. This is published next to their review."
                />
                <div style={{ display: 'flex', gap: '8px' }}>
                  <Btn onClick={() => reply(r)} disabled={saving || !text.trim()}>
                    {saving ? 'Posting…' : 'Post reply'}
                  </Btn>
                  <Btn variant="secondary" onClick={() => { setReplying(null); setText('') }}>Cancel</Btn>
                </div>
              </div>
            ) : (
              <div style={{ marginTop: '12px' }}>
                <Btn variant="secondary" onClick={() => { setReplying(r.id); setText('') }}>
                  Reply<span className="sr-only"> to {r.title}</span>
                </Btn>
              </div>
            )}
          </div>
        ))}
      </div>
    </div>
  )
}
