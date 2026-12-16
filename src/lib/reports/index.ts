/* Every report, for the Reports screens of the operator, the seller and the
   business buyer; each screen lists the ones its persona may run. */
import type { Persona } from '../../types/view'
import { FINANCE_REPORTS } from './finance'
import { OPERATIONS_REPORTS } from './operations'
import { BUSINESS_REPORTS, SELLER_REPORTS } from './consoles'
import { reportsFor } from './framework'
import type { ReportDef } from './types'

export const REPORTS: readonly ReportDef[] = [...FINANCE_REPORTS, ...OPERATIONS_REPORTS, ...SELLER_REPORTS, ...BUSINESS_REPORTS]

export const SECTION_LABEL: Record<ReportDef['section'], string> = {
  finance: 'Finance',
  operations: 'Operations',
  sales: 'Sales and payouts',
  spend: 'Spend and billing',
}

export const reportsForPersona = (persona: Persona): ReportDef[] => reportsFor(REPORTS, persona)

export const reportById = (id: string): ReportDef | undefined => REPORTS.find(r => r.id === id)

export * from './types'
export * from './framework'
