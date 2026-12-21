import { ReportsScreen } from '../reports/ReportsScreen'

/* Business › Reports (spec 28 §4): about this account only, which row-level
   security enforces in every report. */
export function EnterpriseReports() {
  return (
    <ReportsScreen persona="enterprise"
      description="Spend against budget, invoices and ageing, and requisition approval times, in your account's own currencies." />
  )
}
