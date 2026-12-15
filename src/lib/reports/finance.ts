/* The operator's Finance reports (spec 28 §2, 1–6). Each reads its own
   `report_<id>(filters jsonb)` function (migration 20261215200000), which runs
   as the caller so RLS decides what comes back. Ids, sellers' business names
   and accounts' company names only: no person's name, email or address. */
import type { ReportDef } from './types'

const opts = (...values: string[]) => values.map(v => ({ value: v, label: v.replace(/[_-]/g, ' ') }))

export const REVENUE_BY_MARKET: ReportDef = {
  id: 'revenue_by_market',
  title: 'Revenue by market and month',
  answers: 'What sales grossed, and what the marketplace kept in commission and fees, per market, month and currency.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency', 'seller', 'category'],
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'market', label: 'Market', kind: 'id' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'lines', label: 'Lines', kind: 'int' },
    { key: 'gross', label: 'Gross', kind: 'money', kpi: true },
    { key: 'commission', label: 'Commission', kind: 'money', kpi: true },
    { key: 'fees', label: 'Fees', kind: 'money', kpi: true },
    { key: 'refunds', label: 'Refunds', kind: 'money' },
    { key: 'net', label: 'Net to sellers', kind: 'money', kpi: true },
  ],
  chart: { type: 'column', label: 'month', value: 'gross', title: 'Gross by month' },
}

export const COMMISSION_BY_SELLER: ReportDef = {
  id: 'commission_by_seller',
  title: 'Commission by seller and category',
  answers: 'What each seller paid in commission per category, the effective rate, and the plan agreed for that category.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency', 'seller', 'category'],
  columns: [
    { key: 'seller', label: 'Seller', kind: 'text' },
    { key: 'seller_id', label: 'Seller id', kind: 'id' },
    { key: 'category', label: 'Category', kind: 'text' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'lines', label: 'Lines', kind: 'int', kpi: true },
    { key: 'gross', label: 'Gross', kind: 'money', kpi: true },
    { key: 'commission', label: 'Commission', kind: 'money', kpi: true },
    { key: 'effective_rate', label: 'Effective rate', kind: 'percent' },
    { key: 'plan', label: 'Agreed plan', kind: 'text' },
    { key: 'plan_rate', label: 'Plan rate', kind: 'percent' },
  ],
  chart: { type: 'bar', label: 'seller', value: 'commission', title: 'Commission by seller' },
  defaultSort: { key: 'commission', dir: 'desc' },
}

export const SETTLEMENTS: ReportDef = {
  id: 'settlements',
  title: 'Settlement statements and payouts',
  answers: 'Statements by period and status, with what was withheld and what was paid out net, per currency.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency', 'seller', 'status'],
  statuses: opts('open', 'pending', 'approved', 'paid', 'disputed', 'void'),
  columns: [
    { key: 'period', label: 'Period', kind: 'text' },
    { key: 'period_end', label: 'Period end', kind: 'date' },
    { key: 'status', label: 'Status', kind: 'status' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'statements', label: 'Statements', kind: 'int', kpi: true },
    { key: 'gross', label: 'Gross', kind: 'money' },
    { key: 'commission', label: 'Commission', kind: 'money' },
    { key: 'fees', label: 'Fees', kind: 'money' },
    { key: 'refunds', label: 'Refunds', kind: 'money' },
    { key: 'withholding', label: 'Withholding', kind: 'money', kpi: true },
    { key: 'net', label: 'Net payout', kind: 'money', kpi: true },
  ],
  chart: { type: 'column', label: 'period', value: 'net', title: 'Net payout by period', reverse: true },
}

export const RECEIVABLES_AGEING: ReportDef = {
  id: 'receivables_ageing',
  title: 'Accounts receivable ageing',
  answers: 'Business invoices still owed on a day, by days since issue (0–30, 31–60, 61–90, 90+), per currency.',
  section: 'finance',
  personas: ['operator'],
  filters: ['asOf', 'market', 'currency', 'account'],
  columns: [
    { key: 'band', label: 'Age (days)', kind: 'text' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'invoices', label: 'Invoices', kind: 'int', kpi: true },
    { key: 'outstanding', label: 'Outstanding', kind: 'money', kpi: true },
    { key: 'overdue', label: 'Past due', kind: 'int', kpi: true },
    { key: 'oldest_days', label: 'Oldest (days)', kind: 'int' },
  ],
  chart: { type: 'column', label: 'band', value: 'outstanding', title: 'Outstanding by age' },
}

export const REFUNDS_DISPUTES: ReportDef = {
  id: 'refunds_disputes',
  title: 'Refunds and disputes',
  answers: 'How many refunds and disputes were raised, and for how much, by reason and outcome.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'currency', 'seller', 'account', 'category', 'status'],
  statusLabel: 'Outcome',
  statuses: opts(
    'requested', 'approved', 'refunded', 'partial', 'declined', 'escalated',
    'open', 'awaiting_seller', 'awaiting_marketplace', 'redelivered', 'upheld_seller', 'withdrawn',
  ),
  columns: [
    { key: 'kind', label: 'Type', kind: 'status' },
    { key: 'reason', label: 'Reason', kind: 'text' },
    { key: 'outcome', label: 'Outcome', kind: 'status' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'cases', label: 'Cases', kind: 'int', kpi: true },
    { key: 'value', label: 'Value', kind: 'money', kpi: true },
  ],
  chart: { type: 'bar', label: 'reason', value: 'cases', title: 'Cases by reason' },
  defaultSort: { key: 'cases', dir: 'desc' },
}

export const EINVOICE_CLEARANCE: ReportDef = {
  id: 'einvoice_clearance',
  title: 'Tax and e-invoicing clearance',
  answers: 'Documents sent to each market\'s tax authority, by clearance status.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'status'],
  statusLabel: 'Clearance',
  statuses: opts('pending', 'cleared', 'failed', 'cancelled', 'not-required'),
  columns: [
    { key: 'market', label: 'Market', kind: 'id' },
    { key: 'doc_kind', label: 'Document', kind: 'text' },
    { key: 'audience', label: 'Audience', kind: 'id' },
    { key: 'status', label: 'Clearance', kind: 'status' },
    { key: 'documents', label: 'Documents', kind: 'int', kpi: true },
    { key: 'attempts', label: 'Attempts', kind: 'int' },
    { key: 'failed', label: 'With a failure', kind: 'int', kpi: true },
  ],
  chart: { type: 'bar', label: 'status', value: 'documents', title: 'Documents by clearance status' },
}

export const FINANCE_REPORTS: readonly ReportDef[] = [
  REVENUE_BY_MARKET, COMMISSION_BY_SELLER, SETTLEMENTS, RECEIVABLES_AGEING, REFUNDS_DISPUTES, EINVOICE_CLEARANCE,
]
