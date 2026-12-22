/* The graduated-rating cases the client and the database must agree on
   (spec 32). `usage.test.ts` runs them through `rateLadder`, and
   `usageBilling.migration.test.ts` checks the migration's self-check works the
   same numbers through `rate_ladder`. Change one, change both. */
import type { Tier } from './usage'

export const SELF_CHECK_TIERS: Tier[] = [{ up_to: 100, unit_price: 0.5 }, { up_to: null, unit_price: 0.25 }]
export const IOT_TIERS: Tier[] = [{ up_to: 500, unit_price: 0.8 }, { up_to: null, unit_price: 0.5 }]
export const SMS_TIERS: Tier[] = [{ up_to: null, unit_price: 0.0045 }]

export interface LadderCase { name: string; used: number; included: number; tiers: Tier[]; billable: number; amount: number; tiersUsed: number }

export const LADDER_CASES: LadderCase[] = [
  { name: 'two tiers over an allowance', used: 130, included: 10, tiers: SELF_CHECK_TIERS, billable: 120, amount: 55, tiersUsed: 2 },
  { name: 'the boundary unit is priced in the lower tier', used: 110, included: 10, tiers: SELF_CHECK_TIERS, billable: 100, amount: 50, tiersUsed: 1 },
  { name: 'inside the allowance', used: 5, included: 10, tiers: SELF_CHECK_TIERS, billable: 0, amount: 0, tiersUsed: 0 },
  { name: 'IoT Connect 2 GB, one tier', used: 912.4, included: 800, tiers: IOT_TIERS, billable: 112.4, amount: 89.92, tiersUsed: 1 },
  { name: 'IoT Connect 2 GB, both tiers', used: 1500, included: 800, tiers: IOT_TIERS, billable: 700, amount: 500, tiersUsed: 2 },
  { name: 'per-unit pricing, rounded once', used: 12345, included: 0, tiers: SMS_TIERS, billable: 12345, amount: 55.55, tiersUsed: 1 },
]

/* The spec's own wording of a usage line. */
export const SPEC_LINE = 'IoT Connect 2 GB — Data, Dec 2026: 912.4 GB used, 800 GB included, 112.4 GB at 0.80'
