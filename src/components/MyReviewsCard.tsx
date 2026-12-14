import { useState, useEffect, useCallback } from 'react'
import { Star, Pencil } from 'lucide-react'
import { supabase } from '../lib/supabase'
import type { Product } from '../types'
import {
  validateReview, canReview, stars, MIN_BODY, type Review,
} from '../lib/reviews'
import { formatDateOnly } from '../lib/subscriptions'
import { StatusBadge } from './ui/StatusBadge'
import { Btn } from './ui/Btn'
import { TextInput, TextArea } from './operator/shared'

/* "Reviews you have written", plus the things you bought and have not reviewed yet.
   The second half is the point: without it a shopper has no way to find the product
   they meant to write about. */

export function MyReviewsCard({ showToast }: { showToast: (m: string) => void }) {
  const [mine, setMine] = useState<Review[]>([])
  const [purchased, setPurchased] = useState<Product[]>([])
  const [writing, setWriting] = useState<Product | null>(null)
  const [rating, setRating] = useState(5)
  const [title, setTitle] = useState('')
  const [body, setBody] = useState('')
  const [error, setError] = useState<string | null>(null)
  const [saving, setSaving] = useState(false)

  const load = useCallback(async () => {
    const [{ data: reviews }, { data: items }] = await Promise.all([
      supabase.from('product_reviews').select('*').order('submitted', { ascending: false }),
      supabase.from('order_items').select('product_id'),
    ])
    /* The public policy also returns other people's published reviews, so narrow to
       this account's own — "reviews you have written" means yours. */
    const { data: me } = await supabase.auth.getUser()
    setMine(((reviews ?? []) as Review[]).filter(r => r.user_id && r.user_id === me.user?.id))

    const ids = [...new Set(((items ?? []) as { product_id: string }[]).map(i => i.product_id))]
    if (ids.length > 0) {
      const { data: prods } = await supabase.from('products').select('*').in('id', ids)
      setPurchased((prods ?? []) as Product[])
    }
  }, [])

  useEffect(() => { load() }, [load])

  const open = (p: Product) => {
    setWriting(p); setRating(5); setTitle(''); setBody(''); setError(null)
  }

  const submit = async () => {
    if (!writing) return
    const problem = validateReview(rating, title, body)
    if (problem) { setError(problem); return }

    setSaving(true)
    const { error: writeError } = await supabase.from('product_reviews').insert({
      id: `REV-${Date.now().toString().slice(-8)}`,
      product_id: writing.id,
      rating, title: title.trim(), body: body.trim(),
      author: 'Priya Raman',
      /* Never published straight away — the insert policy pins this too. */
      status: 'pending',
    })
    setSaving(false)

    if (writeError) {
      setError(/row-level security/i.test(writeError.message)
        ? 'Only people who bought this can review it.'
        : 'We could not save that just now.')
      return
    }
    setWriting(null)
    await load()
    showToast('Thanks — your review goes live once it has been checked')
  }

  const unreviewed = purchased.filter(p => canReview(p.id, purchased.map(x => x.id), mine).ok)

  return (
    <div className="av-panel">
      <div className="av-head">
        <span className="av-head__icon"><Star size={18} aria-hidden="true" /></span>
        <h2 className="av-head__title">Your reviews</h2>
      </div>
      <p className="av-lede">
        Only things you have bought, and each one once
      </p>

      {mine.length > 0 && (
        <div className="av-list av-list--spaced">
          {mine.map(r => (
            <div key={r.id} className="av-item av-item--stack">
              <div className="av-item__row">
                <div className="av-item__main">
                  <div className="av-item__title">{r.title}</div>
                  <div className="av-stars">{stars(r.rating)}</div>
                </div>
                <StatusBadge tone={r.status === 'published' ? 'success' : r.status === 'pending' ? 'warning' : 'danger'}>
                  {r.status === 'pending' ? 'Being checked' : r.status === 'published' ? 'Live' : 'Not published'}
                </StatusBadge>
              </div>
              <p className="av-hint">{r.body}</p>
              {/* A refusal without its reason is not something anyone can act on. */}
              {r.status === 'rejected' && r.reject_reason && (
                <p className="av-hint av-hint--danger">
                  Not published — {r.reject_reason.toLowerCase()}
                </p>
              )}
              {r.reply_text && (
                <div className="av-section">
                  <div className="av-item__title">
                    {r.reply_by} replied{r.reply_at && ` · ${formatDateOnly(r.reply_at)}`}
                  </div>
                  <p className="av-hint">{r.reply_text}</p>
                </div>
              )}
            </div>
          ))}
        </div>
      )}

      {writing ? (
        <div className="av-form av-item">
          <div className="av-item__title">{writing.name}</div>
          <div className="av-dots">
            {[1, 2, 3, 4, 5].map(n => (
              <button
                key={n}
                type="button"
                onClick={() => setRating(n)}
                aria-label={`${n} star${n === 1 ? '' : 's'}`}
                aria-pressed={rating === n}
                className={`av-star-btn${n <= rating ? ' av-star-btn--on' : ''}`}
              >
                ★
              </button>
            ))}
          </div>
          <TextInput
            value={title}
            onChange={e => { setTitle(e.target.value); setError(null) }}
            placeholder="A short headline"
            aria-label="Review headline"
          />
          <TextArea
            value={body}
            onChange={e => { setBody(e.target.value); setError(null) }}
            rows={4}
            placeholder={`What was it like? At least ${MIN_BODY} characters.`}
            aria-label="Your review"
          />
          <p className="av-hint">
            Reviews are checked before they go live. Yours will show here while it waits.
          </p>
          {error && <div role="alert" className="av-error">{error}</div>}
          <div className="av-form__actions">
            <Btn size="sm" onClick={submit} disabled={saving}>
              {saving ? 'Sending…' : 'Submit review'}
            </Btn>
            <Btn variant="secondary" size="sm" onClick={() => setWriting(null)}>Cancel</Btn>
          </div>
        </div>
      ) : unreviewed.length > 0 ? (
        <div>
          <h3 className="av-section__title">Waiting on your verdict</h3>
          <div className="av-list av-list--tight">
            {unreviewed.map(p => (
              <div key={p.id} className="av-item__row av-item__row--center">
                <span className="av-ellipsis">{p.name}</span>
                <Btn variant="secondary" size="sm" onClick={() => open(p)}>
                  <Pencil size={12} aria-hidden="true" /> Write a review
                </Btn>
              </div>
            ))}
          </div>
        </div>
      ) : mine.length === 0 ? (
        <p className="av-hint">
          Once you have bought something, you can review it here.
        </p>
      ) : null}
    </div>
  )
}
