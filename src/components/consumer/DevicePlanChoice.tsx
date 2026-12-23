import { Callout } from '../OnboardingJourney'
import { FinancingTerms } from './FinancingTerms'
import { devicePlanProblem, termsFor } from '../../lib/financing'
import type { RateCardRow, Prescreen } from '../../lib/financing'

/**
 * Under the device-plan row at checkout (spec 36): why it cannot be chosen
 * for this basket, or its terms with every figure up front.
 */
export function DevicePlanChoice({ lines, rateCard, amount, screened, fmt, chosen, onChoose }: {
  lines: readonly { category_id?: string | null; model?: string | null }[]
  rateCard: RateCardRow[] | null
  amount: number
  screened: Prescreen | null
  fmt: (n: number) => string
  chosen: string | null
  onChoose: (id: string) => void
}) {
  const problem = devicePlanProblem({ lines, rateCard, amount, screened })
  if (problem) return <Callout tone="info" title="Device plan">{problem}</Callout>
  return <FinancingTerms rows={termsFor(amount, rateCard ?? [])} amount={amount} fmt={fmt} chosen={chosen} onChoose={onChoose} />
}
