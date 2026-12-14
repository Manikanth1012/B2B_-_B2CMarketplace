import { Package, Truck, Check, Clock, Zap, TriangleAlert as AlertTriangle } from 'lucide-react'
import { RAIL, labelFor, progressOf, onRail } from '../lib/orderParts'
import type { Part, FulfilKind } from '../lib/orderParts'

/* The parts of an order, each on its own journey.
 *
 * An order used to draw one rail from `orders.stages`. On a basket of a handset
 * and an eSIM that rail is one of the two journeys the order is actually on,
 * printed over both halves — so the eSIM appeared to be waiting for a van and
 * the handset appeared to be provisioning.
 *
 * One rail per part. A single-part order draws one, which is what it always
 * drew; a mixed one draws two and stops lying about one of them.
 */

const KIND_ICON: Record<FulfilKind, typeof Package> = {
  shipped: Truck, instant: Zap, esim: Zap, provisioned: Package, activation: Package,
}

const KIND_NOUN: Record<FulfilKind, string> = {
  shipped: 'Shipped', instant: 'Instant', esim: 'eSIM',
  provisioned: 'Provisioned', activation: 'Activation',
}

export function OrderParts({ parts, showSeller = true }: {
  parts: readonly Part[]
  /* Off on a seller's own screen, where every part on show is theirs and the
     name would be the same word repeated down the page. */
  showSeller?: boolean
}) {
  if (parts.length === 0) return null
  return (
    <div className="opart-list">
      {parts.map(p => <PartRail key={p.id} part={p} showSeller={showSeller} />)}
    </div>
  )
}

function PartRail({ part, showSeller }: { part: Part; showSeller: boolean }) {
  const rail = RAIL[part.kind] ?? RAIL.instant
  const { at } = progressOf(part)
  const off = !onRail(part)
  const Icon = KIND_ICON[part.kind] ?? Package
  const bad = part.state === 'failed'

  return (
    <div className={`opart${bad ? ' opart--bad' : ''}`}>
      <div className={`opart__head${off ? '' : ' opart__head--rail'}`}>
        <span className="opart__icon"><Icon size={14} aria-hidden="true" /></span>
        <span className="opart__kind">
          {KIND_NOUN[part.kind] ?? part.kind}
        </span>
        {showSeller && (
          <span className="opart__seller">
            from {part.seller}
          </span>
        )}
        <span className={`opart__state${bad ? ' opart__state--bad' : ''}`}>
          {labelFor(part)}
        </span>
      </div>

      {/* A part that failed or was refunded is not partway along a road, so it
          gets a sentence rather than a rail with an arbitrary position on it. */}
      {off ? (
        <div className="opart__note">
          <span className={`opart__warn${bad ? ' opart__warn--bad' : ''}`}><AlertTriangle size={12} aria-hidden="true" /></span>
          {bad
            ? 'This part could not be fulfilled. Nothing else on the order is affected.'
            : 'This part was refunded.'}
        </div>
      ) : (
        <div className="opart__rail">
          {rail.map((state, i) => {
            const done = i <= at
            const last = i === rail.length - 1
            return (
              <div key={state} className={`opart__step${last ? ' opart__step--last' : ''}`}>
                <div className="opart__node">
                  <div className={`opart__dot${done ? ' opart__dot--done' : ''}`}>
                    {done ? <Check size={11} aria-hidden="true" /> : <Clock size={11} aria-hidden="true" />}
                  </div>
                  <span className={`opart__label${i === at ? ' opart__label--now' : ''}${done ? ' opart__label--done' : ''}`}>
                    {labelFor({ kind: part.kind, state })}
                  </span>
                </div>
                {!last && <div className={`opart__bar${i < at ? ' opart__bar--done' : ''}`} />}
              </div>
            )
          })}
        </div>
      )}

      {/* Carriage belongs to the part that ships, and to no other. The header
          used to carry one tracking number for the whole order — on a mixed
          basket it was the handset's, printed under the eSIM as well. */}
      {part.tracking_ref && (
        <div className="opart__carriage">
          <Truck size={12} aria-hidden="true" /> {part.carrier} · {part.tracking_ref}
        </div>
      )}
    </div>
  )
}
