/* Every report, for the Reports screens. Task 2 (spec 28) adds the operations
   set and the seller and business sets here; the page renders whatever is listed. */
import type { Persona } from '../../types/view'
import { FINANCE_REPORTS } from './finance'
import { reportsFor } from './framework'
import type { ReportDef } from './types'

export const REPORTS: readonly ReportDef[] = [...FINANCE_REPORTS]

export const SECTION_LABEL: Record<ReportDef['section'], string> = {
  finance: 'Finance',
  operations: 'Operations',
  sales: 'Sales',
  spend: 'Spend',
}

export const reportsForPersona = (persona: Persona): ReportDef[] => reportsFor(REPORTS, persona)

export const reportById = (id: string): ReportDef | undefined => REPORTS.find(r => r.id === id)

export * from './types'
export * from './framework'
