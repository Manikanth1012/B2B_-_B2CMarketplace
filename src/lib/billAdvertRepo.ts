/* Which advert one document carries, asked of the database.
 *
 * `pick_bill_advert` (migration 20261128200000) is the single source of
 * truth; every document — the customer's bill, the business invoice and the
 * operator's preview of either — asks it the same question, built by
 * `advertQueryFor`. Before the migration the function does not exist, and the
 * caller is told `legacy` so it can do exactly what it did before.
 */
import { supabase } from './supabase'
import { isMissing } from './basketRepo'
import { noAdvertBecause } from './billTemplate'
import type { AdvertQuery, BillFacts } from './billTemplate'

export type AdvertPick =
  | { source: 'placements'; advert: BillFacts['advert']; advertWhy?: string }
  | { source: 'legacy' }

interface PickRow {
  title: string; subtitle: string | null; cta: string; accent: string | null
  image_url: string | null; alt: string | null
}

export async function pickBillAdvert(q: AdvertQuery): Promise<AdvertPick> {
  const { data, error } = await supabase.rpc('pick_bill_advert', {
    p_market: q.market, p_audience: q.audience, p_on: q.on,
    p_kind: q.kind ?? 'bill', p_overdue: !!q.overdue,
  })
  if (error) {
    if (isMissing(error)) return { source: 'legacy' }
    /* Any other failure prints no offer rather than a guessed one: a missing
       advert is harmless, a wrong one on somebody's bill is not. */
    return { source: 'placements', advert: null }
  }
  const row = (Array.isArray(data) ? data[0] : data) as PickRow | null | undefined
  if (!row) {
    const why = noAdvertBecause(q)
    return why ? { source: 'placements', advert: null, advertWhy: why } : { source: 'placements', advert: null }
  }
  return {
    source: 'placements',
    advert: {
      title: row.title, subtitle: row.subtitle ?? null, cta: row.cta, accent: row.accent || '#0D47A1',
      image_url: row.image_url, alt: row.alt,
    },
  }
}
