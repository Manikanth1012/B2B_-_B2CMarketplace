import { useState, useEffect, useCallback } from 'react'
import { Bell, X } from 'lucide-react'
import { supabase } from '../lib/supabase'
import type { Product } from '../types'
import {
  orderWatches, watchState, watchStateLabel, isOpen, WATCH_CAVEAT, type Watch,
} from '../lib/stockWatch'
import { formatDateOnly } from '../lib/subscriptions'
import { StatusBadge } from './ui/StatusBadge'
import { Btn } from './ui/Btn'
import { ConfirmDialog } from './ui/ConfirmDialog'

/* "Waiting for stock" — what the shopper has asked to be told about, and on which
   channel. The prototype's table, with its three states kept distinct. */

export function StockWatchCard({ showToast, onAddToCart, onChanged }: {
  showToast: (m: string) => void
  onAddToCart?: (product: Product) => void
  /* Cancelling here changes what a product tile should say. Without telling the
     owner of that state, the tile keeps offering "you will be told" for a watch
     that no longer exists. */
  onChanged?: () => void
}) {
  const [watches, setWatches] = useState<Watch[]>([])
  const [products, setProducts] = useState<Record<string, Product>>({})
  const [cancellingId, setCancellingId] = useState<string | null>(null)

  const load = useCallback(async () => {
    const { data } = await supabase.from('stock_watch').select('*')
    const rows = (data ?? []) as Watch[]
    setWatches(rows)
    if (rows.length > 0) {
      const { data: prods } = await supabase.from('products').select('*')
        .in('id', rows.map(w => w.product_id))
      setProducts(Object.fromEntries(((prods ?? []) as Product[]).map(p => [p.id, p])))
    }
  }, [])

  useEffect(() => { load() }, [load])

  const cancel = async (w: Watch) => {
    await supabase.from('stock_watch').delete().eq('id', w.id)
    await load()
    onChanged?.()
    showToast(`Alert cancelled — nothing will be sent for ${products[w.product_id]?.name ?? w.product_id}`)
  }

  /* Nothing asked for is not a state worth a card. */
  if (watches.length === 0) return <></>

  const open = watches.filter(isOpen).length
  const cancelling = watches.find(w => w.id === cancellingId) ?? null
  const nameOf = (w: Watch) => products[w.product_id]?.name ?? w.product_id

  return (
    <div className="av-panel">
      <div className="av-head">
        <span className="av-head__icon"><Bell size={18} aria-hidden="true" /></span>
        <h2 className="av-head__title">Waiting for stock</h2>
      </div>
      <p className="av-lede">
        {open} waiting · {WATCH_CAVEAT.toLowerCase()}
      </p>

      <div className="av-list">
        {orderWatches(watches).map(w => {
          const product = products[w.product_id]
          const state = watchState(w, product)
          return (
            <div key={w.id} className={`av-item${state === 'told' ? ' av-item--muted' : ''}`}>
              <div className="av-item__main">
                <div className="av-item__title">
                  {product?.name ?? w.product_id}
                </div>
                <div className="av-item__sub">
                  {product?.seller}
                </div>
                {/* The channel is part of what was promised, so it is shown. */}
                <div className="av-item__sub">
                  {w.channel} · {w.to_address} · asked {formatDateOnly(w.since)}
                </div>
              </div>

              <div className="av-item__aside">
                <StatusBadge tone={state === 'back' ? 'success' : state === 'waiting' ? 'warning' : 'neutral'}>
                  {watchStateLabel(state, w.notified_at ? formatDateOnly(w.notified_at) : null)}
                </StatusBadge>

                {/* Back in stock and not yet told: the thing they asked for is
                    buyable now, so offer it rather than making them go and find it. */}
                {state === 'back' && product && onAddToCart && (
                  <Btn size="sm" onClick={() => onAddToCart(product)}>
                    Add to basket
                  </Btn>
                )}
                {isOpen(w) && (
                  <Btn size="sm" variant="secondary" onClick={() => setCancellingId(w.id)}>
                    <X size={12} aria-hidden="true" /> Cancel
                  </Btn>
                )}
              </div>
            </div>
          )
        })}
      </div>

      <ConfirmDialog
        open={cancelling !== null} onClose={() => setCancellingId(null)} danger
        onConfirm={() => { if (cancelling) void cancel(cancelling) }}
        title="Cancel this alert?"
        message={cancelling ? `Cancel the alert for ${nameOf(cancelling)}? Nothing will be sent when it is back in stock.` : ''}
        confirmLabel="Cancel alert" cancelLabel="Keep it"
      />
    </div>
  )
}
