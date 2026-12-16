import { ReportsScreen } from '../reports/ReportsScreen'

/* Operator › Reports (spec 28 §2): the Finance and Operations sets. */
export function OperatorReports({ focus }: { focus?: string | null }) {
  return (
    <ReportsScreen persona="operator" focus={focus}
      description="Finance and operations reports with filters, totals per currency, a chart and a CSV export. Pick one to run it." />
  )
}
