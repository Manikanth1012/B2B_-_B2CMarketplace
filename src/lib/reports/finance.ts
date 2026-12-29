/* The operator's Finance reports (spec 28 §2, 1–6). Each reads its own
   `report_<id>(filters jsonb)` function (migration 20261215200000), which runs
   as the caller so RLS decides what comes back, and its headline totals come
   from `report_totals` over every row. Ids, sellers' business names and
   accounts' company names only: no person's name, email or address. */
import type { ReportDef } from './types'

const opts = (...values: string[]) => values.map(v => ({ value: v, label: v.replace(/[_-]/g, ' ') }))

export const REVENUE_BY_MARKET: ReportDef = {
  id: 'revenue_by_market',
  title: 'Revenue by market and month',
  answers: 'What sales grossed, the tax in that, and what the marketplace kept in commission and fees, per market, month and currency.',
  note: 'From settlement lines: sales that have reached a seller statement, an open one included. Orders not yet on a statement are not counted.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency', 'seller', 'category'],
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'market', label: 'Market', kind: 'id' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'lines', label: 'Lines', kind: 'int' },
    { key: 'gross', label: 'Gross incl. tax', kind: 'money' },
    { key: 'tax', label: 'Tax', kind: 'money' },
    { key: 'net_sales', label: 'Net of tax', kind: 'money' },
    { key: 'commission', label: 'Commission', kind: 'money' },
    { key: 'fees', label: 'Fees', kind: 'money' },
    { key: 'refunds', label: 'Refunds', kind: 'money' },
    { key: 'net', label: 'Net to sellers', kind: 'money' },
  ],
  kpis: [
    { id: 'net_sales', label: 'Net of tax', key: 'net_sales' },
    { id: 'tax', label: 'Tax', key: 'tax' },
    { id: 'commission', label: 'Commission', key: 'commission' },
    { id: 'fees', label: 'Fees', key: 'fees' },
  ],
  chart: { type: 'column', label: 'month', value: 'net_sales', title: 'Net of tax by month' },
}

export const COMMISSION_BY_SELLER: ReportDef = {
  id: 'commission_by_seller',
  title: 'Commission by seller and category',
  answers: 'What each seller paid in commission per category, the effective rate, and the plan in force when the sales happened.',
  note: 'A seller whose plan changed in the range has one row per plan. Gross includes tax, as commission is worked on it.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency', 'seller', 'category'],
  columns: [
    { key: 'seller', label: 'Seller', kind: 'text' },
    { key: 'seller_id', label: 'Seller id', kind: 'id' },
    { key: 'category', label: 'Category', kind: 'text' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'lines', label: 'Lines', kind: 'int' },
    { key: 'gross', label: 'Gross incl. tax', kind: 'money' },
    { key: 'tax', label: 'Tax', kind: 'money' },
    { key: 'commission', label: 'Commission', kind: 'money' },
    { key: 'effective_rate', label: 'Effective rate', kind: 'percent' },
    { key: 'plan', label: 'Plan in force', kind: 'text' },
    { key: 'plan_rate', label: 'Plan base rate', kind: 'percent' },
  ],
  kpis: [
    { id: 'lines', label: 'Lines', key: 'lines' },
    { id: 'gross', label: 'Gross incl. tax', key: 'gross' },
    { id: 'commission', label: 'Commission', key: 'commission' },
  ],
  chart: { type: 'bar', label: 'seller', labelWith: 'seller_id', value: 'commission', title: 'Commission by seller' },
  defaultSort: { key: 'commission', dir: 'desc' },
}

const NOT_TOTALLED = ['open', 'void']
/* Paid out is what was paid; payable is what is agreed and not yet paid. */
const PAID = ['paid']
const PAYABLE = ['pending', 'approved']

export const SETTLEMENTS: ReportDef = {
  id: 'settlements',
  title: 'Settlement statements and payouts',
  answers: 'Statements by period and status, with what was withheld, and what was paid out in the currency each seller is paid in.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency', 'seller', 'status'],
  statuses: opts('open', 'pending', 'approved', 'paid', 'disputed', 'void'),
  columns: [
    { key: 'period', label: 'Period', kind: 'text' },
    { key: 'period_end', label: 'Period end', kind: 'date' },
    { key: 'status', label: 'Status', kind: 'status' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'statements', label: 'Statements', kind: 'int' },
    { key: 'gross', label: 'Gross', kind: 'money' },
    { key: 'commission', label: 'Commission', kind: 'money' },
    { key: 'fees', label: 'Fees', kind: 'money' },
    { key: 'refunds', label: 'Refunds', kind: 'money' },
    { key: 'withholding', label: 'Withholding', kind: 'money' },
    { key: 'net', label: 'Statement net (statement currency)', kind: 'money' },
    { key: 'payout_currency', label: 'Payout currency', kind: 'id' },
    { key: 'paid_out', label: 'Payout (payout currency)', kind: 'money', currencyKey: 'payout_currency' },
  ],
  kpis: [
    { id: 'statements', label: 'Statements', key: 'statements', exclude: { key: 'status', values: NOT_TOTALLED } },
    { id: 'withholding', label: 'Withholding', key: 'withholding', exclude: { key: 'status', values: NOT_TOTALLED } },
    { id: 'paid_out', label: 'Paid out', key: 'paid_out', only: { key: 'status', values: PAID } },
    { id: 'payable', label: 'Payable', key: 'paid_out', only: { key: 'status', values: PAYABLE } },
  ],
  kpiContext: {
    key: 'statements',
    only: { key: 'status', values: NOT_TOTALLED },
    text: n => `Leaves out ${n.toLocaleString('en-US')} open or void ${n === 1 ? 'statement' : 'statements'}.`,
  },
  chart: {
    type: 'line', label: 'period', value: 'paid_out', title: 'Paid out and payable by period', reverse: true,
    series: [
      { key: 'paid', label: 'Paid out', only: { key: 'status', values: PAID } },
      { key: 'payable', label: 'Payable', only: { key: 'status', values: PAYABLE } },
    ],
  },
}

export const RECEIVABLES_AGEING: ReportDef = {
  id: 'receivables_ageing',
  title: 'Accounts receivable ageing',
  answers: 'Business invoices still owed on a day, by days past due (Current, 1–30, 31–60, 61–90, 90+), per currency.',
  note: 'An invoice records no date it was credited, so a credited invoice is left out by its status today, whatever the date chosen.',
  section: 'finance',
  personas: ['operator'],
  filters: ['asOf', 'market', 'currency', 'account'],
  columns: [
    { key: 'band', label: 'Days past due', kind: 'text' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'invoices', label: 'Invoices', kind: 'int' },
    { key: 'outstanding', label: 'Outstanding', kind: 'money' },
    { key: 'past_due', label: 'Past due', kind: 'int' },
    { key: 'most_days_past_due', label: 'Most days past due', kind: 'int' },
  ],
  kpis: [
    { id: 'outstanding', label: 'Outstanding', key: 'outstanding' },
    { id: 'past_due_amount', label: 'Past due', key: 'outstanding', exclude: { key: 'band', values: ['Current'] } },
    { id: 'invoices', label: 'Invoices', key: 'invoices' },
  ],
  chart: { type: 'column', label: 'band', value: 'outstanding', title: 'Outstanding by days past due' },
}

export const REFUNDS_DISPUTES: ReportDef = {
  id: 'refunds_disputes',
  title: 'Refunds and disputes',
  answers: 'How many refunds and disputes were raised, what was asked for and what went back, by reason and outcome.',
  note: 'A dispute that ended partial counts as refunded in full: no refunded amount is recorded for a dispute.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency', 'seller', 'account', 'category', 'status'],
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
    { key: 'cases', label: 'Cases', kind: 'int' },
    { key: 'requested', label: 'Requested', kind: 'money' },
    { key: 'refunded', label: 'Refunded', kind: 'money' },
  ],
  kpis: [
    { id: 'cases', label: 'Cases', key: 'cases' },
    { id: 'refunded_refunds', label: 'Refunded on refunds', key: 'refunded', only: { key: 'kind', values: ['refund'] } },
    { id: 'refunded_disputes', label: 'Refunded on disputes', key: 'refunded', only: { key: 'kind', values: ['dispute'] } },
  ],
  chart: { type: 'bar', label: 'reason', value: 'cases', title: 'Cases by reason' },
  defaultSort: { key: 'cases', dir: 'desc' },
}

export const EINVOICE_CLEARANCE: ReportDef = {
  id: 'einvoice_clearance',
  title: 'Tax and e-invoicing clearance',
  answers: 'Documents sent to each market\'s tax authority, by clearance status.',
  note: 'A pending document never sent has no date, so it is counted in every date range until it is sent.',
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
    { key: 'documents', label: 'Documents', kind: 'int' },
    { key: 'attempts', label: 'Attempts', kind: 'int' },
    { key: 'failed', label: 'With a failure', kind: 'int' },
  ],
  kpis: [
    { id: 'documents', label: 'Documents', key: 'documents' },
    { id: 'failed', label: 'With a failure', key: 'failed' },
  ],
  chart: { type: 'bar', label: 'status', value: 'documents', title: 'Documents by clearance status' },
}

/* Spec 32: usage charges by month, account, subscription, meter and seller
   (report_usage, SECURITY INVOKER: RLS decides the rows). */
export const USAGE: ReportDef = {
  id: 'usage',
  title: 'Usage billing',
  answers: 'What metered subscriptions used each month, what was included and billable, what it was charged, and whether it is invoiced.',
  note: 'Quantity is the month as last rated; amount is every charge for it, adjustments included.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'currency', 'seller', 'status'],
  statusLabel: 'Invoiced',
  statuses: [{ value: 'invoiced', label: 'invoiced' }, { value: 'pending', label: 'pending' }],
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'account', label: 'Account', kind: 'text' },
    { key: 'subscription', label: 'Subscription', kind: 'text' },
    { key: 'meter', label: 'Meter', kind: 'text' },
    { key: 'seller', label: 'Seller', kind: 'text' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'quantity', label: 'Used', kind: 'number' },
    { key: 'included', label: 'Included', kind: 'number' },
    { key: 'billable', label: 'Billable', kind: 'number' },
    { key: 'amount', label: 'Amount', kind: 'money' },
    { key: 'invoiced', label: 'Invoiced', kind: 'status' },
  ],
  kpis: [
    { id: 'amount', label: 'Charged', key: 'amount' },
    { id: 'pending', label: 'Not yet invoiced', key: 'amount', only: { key: 'invoiced', values: ['false'] } },
  ],
  chart: { type: 'column', label: 'month', value: 'amount', title: 'Usage charged by month' },
}

/* Spec 35: commission the marketplace pays resellers, line by line
   (report_channel_sales: the operator reads every reseller, a reseller its own). */
export const CHANNEL_SALES: ReportDef = {
  id: 'channel_sales',
  title: 'Channel sales',
  answers: 'Which sales resellers brought, their value without tax, the commission paid on each and what was clawed back.',
  note: 'In USD. The marketplace pays the reseller out of its own commission; the seller’s figures are unchanged.',
  section: 'finance',
  personas: ['operator'],
  filters: ['dateRange', 'seller', 'category'],
  columns: [
    { key: 'sale_on', label: 'Date', kind: 'date' },
    { key: 'order_ref', label: 'Order', kind: 'id' },
    { key: 'reseller', label: 'Reseller', kind: 'text' },
    { key: 'customer', label: 'Customer', kind: 'text' },
    { key: 'product', label: 'Product', kind: 'text' },
    { key: 'category_id', label: 'Category', kind: 'id' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'sale_value', label: 'Sale value', kind: 'money' },
    { key: 'rate', label: 'Rate', kind: 'percent' },
    { key: 'commission', label: 'Commission', kind: 'money' },
    { key: 'clawed_back', label: 'Clawed back', kind: 'money' },
    { key: 'state', label: 'State', kind: 'status' },
  ],
  kpis: [
    { id: 'commission', label: 'Commission', key: 'commission' },
    { id: 'clawed_back', label: 'Clawed back', key: 'clawed_back' },
    { id: 'sale_value', label: 'Attributed sales', key: 'sale_value' },
  ],
  chart: { type: 'column', label: 'sale_on', value: 'commission', title: 'Channel commission by day' },
}

export const FINANCE_REPORTS: readonly ReportDef[] = [
  REVENUE_BY_MARKET, COMMISSION_BY_SELLER, SETTLEMENTS, RECEIVABLES_AGEING, REFUNDS_DISPUTES, EINVOICE_CLEARANCE, USAGE, CHANNEL_SALES,
]
