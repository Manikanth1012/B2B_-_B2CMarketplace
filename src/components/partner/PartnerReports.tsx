import { ReportsScreen } from '../reports/ReportsScreen'

/* Seller › Reports (spec 28 §3): about this seller's business only, which
   row-level security enforces in every report. */
export function PartnerReports() {
  return (
    <ReportsScreen persona="partner"
      description="Your sales and commission, settlements and payouts, refunds and disputes, and fulfilment times. Only your own figures are ever shown." />
  )
}
