/* The volume a seller's commission tier is read against. Pure.
 *
 * Both the seller's dashboard and the Settlement plan screen used to read the
 * tier against `PARTNER_ORDERS` in data.ts: five demo orders, the same for
 * every seller. This is the one place both now take it from: the seller's own
 * lines on paid orders in the trailing twelve months (`trailingGross`),
 * expressed in the marketplace's reporting currency, the currency the ladder
 * is published in, at the rates already loaded. A currency with no rate is
 * left out and named, never guessed.
 */
import { trailingGross, type SellerOrder, type SellerLine } from './fulfilment'
import { money, totalIn, type Currency, type Rate } from './money'

export interface TierVolume {
  amount: number
  currency: string
  /** Currencies the seller sold in that could not be converted and are not in `amount`. */
  missing: string[]
}

export function sellerTierVolume(
  book: { orders: readonly SellerOrder[]; lines: readonly SellerLine[]; mine: ReadonlySet<string> },
  market: { currencies: readonly Currency[]; rates: readonly Rate[] },
  now: number,
): TierVolume {
  const target = market.currencies.find(c => c.is_reporting)?.code ?? 'USD'
  const asOf = new Date(now).toISOString().slice(0, 10)
  const list = trailingGross(book, now).map(m => money(m.amount, m.currency))
  const { total, missing } = totalIn(list, target, market.rates, asOf, market.currencies)
  return { amount: total.amount, currency: target, missing }
}
