/* The seller's and the business buyer's reports (spec 28 §3 and §4). Row-level
   security gives each only their own rows: a seller their own lines,
   statements, refunds, disputes and parts; a business account its own orders,
   invoices and requisitions. Three reuse a task 1 function through `rpc`, with
   the filters a seller or a buyer has no use for (seller, account, market)
   left out. */
import { CHANNEL_SALES, RECEIVABLES_AGEING, REFUNDS_DISPUTES, SETTLEMENTS, USAGE } from './finance'
import type { ReportDef } from './types'

const opts = (...values: string[]) => values.map(v => ({ value: v, label: v.replace(/[_-]/g, ' ') }))

/* ----------------------------------------------------------- the seller -- */

export const SALES_BY_CATEGORY: ReportDef = {
  id: 'sales_by_category',
  title: 'Sales and commission by category',
  answers: 'What your sales grossed, the tax in that, and the commission you paid, by category, month and currency.',
  note: 'From your settlement lines: sales that have reached a statement, an open one included.',
  section: 'sales',
  personas: ['partner'],
  filters: ['dateRange', 'currency', 'category'],
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'category', label: 'Category', kind: 'text' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'lines', label: 'Lines', kind: 'int' },
    { key: 'gross', label: 'Gross incl. tax', kind: 'money' },
    { key: 'tax', label: 'Tax', kind: 'money' },
    { key: 'net_sales', label: 'Net of tax', kind: 'money' },
    { key: 'commission', label: 'Commission', kind: 'money' },
    { key: 'effective_rate', label: 'Effective rate', kind: 'percent' },
  ],
  kpis: [
    { id: 'net_sales', label: 'Net of tax', key: 'net_sales' },
    { id: 'commission', label: 'Commission', key: 'commission' },
    { id: 'lines', label: 'Lines', key: 'lines' },
  ],
  chart: { type: 'column', label: 'month', value: 'net_sales', title: 'Net of tax by month' },
}

const notSeller = (d: ReportDef) => d.filters.filter(f => f !== 'seller' && f !== 'market' && f !== 'account')

export const SELLER_SETTLEMENTS: ReportDef = {
  ...SETTLEMENTS,
  id: 'seller_settlements',
  title: 'Settlements and payouts',
  answers: 'Your statements by period and status, what was withheld, and what you were paid in the currency you are paid in.',
  section: 'sales',
  personas: ['partner'],
  filters: notSeller(SETTLEMENTS),
  rpc: 'report_settlements',
}

export const SELLER_REFUNDS_DISPUTES: ReportDef = {
  ...REFUNDS_DISPUTES,
  id: 'seller_refunds_disputes',
  title: 'Refunds and disputes',
  answers: 'Refunds and disputes raised about your sales: how many, what was asked for and what went back, by reason and outcome.',
  section: 'sales',
  personas: ['partner'],
  filters: notSeller(REFUNDS_DISPUTES),
  rpc: 'report_refunds_disputes',
}

export const FULFILMENT_TIMES: ReportDef = {
  id: 'fulfilment_times',
  title: 'Fulfilment times',
  answers: 'How long your parts of orders take to despatch and to deliver, by month, kind and state.',
  note: 'Days run from the day the order was placed. Only parcels have despatch and delivery dates.',
  section: 'sales',
  personas: ['partner'],
  filters: ['dateRange', 'status'],
  statuses: opts('placed', 'packed', 'in transit', 'delivered', 'activating', 'active', 'failed', 'refunded'),
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'kind', label: 'Kind', kind: 'id' },
    { key: 'state', label: 'State', kind: 'status' },
    { key: 'parts', label: 'Parts', kind: 'int' },
    { key: 'delivered', label: 'Delivered', kind: 'int' },
    { key: 'median_days_to_despatch', label: 'Median days to despatch', kind: 'number' },
    { key: 'median_days_to_deliver', label: 'Median days to deliver', kind: 'number' },
    { key: 'most_days_to_deliver', label: 'Most days to deliver', kind: 'int' },
  ],
  kpis: [
    { id: 'parts', label: 'Parts', key: 'parts' },
    { id: 'delivered', label: 'Delivered', key: 'delivered' },
  ],
  chart: { type: 'column', label: 'month', value: 'parts', title: 'Parts by month' },
}

/* Spec 32: the usage report, your own subscriptions only. */
export const SELLER_USAGE: ReportDef = {
  ...USAGE, id: 'seller_usage', rpc: 'report_usage', section: 'sales', personas: ['partner'],
  answers: 'What your metered subscriptions used each month, what was billable and charged, and whether it is invoiced.',
  filters: notSeller(USAGE),
}

/* Spec 35: a reseller's own channel commission (the function reads only its own). */
export const SELLER_CHANNEL_SALES: ReportDef = {
  ...CHANNEL_SALES, id: 'seller_channel_sales', rpc: 'report_channel_sales', section: 'sales', personas: ['partner'],
  answers: 'The sales you brought as a reseller, the commission on each and what was clawed back.',
  filters: notSeller(CHANNEL_SALES),
  columns: CHANNEL_SALES.columns.filter(c => c.key !== 'reseller'),
}

export const SELLER_REPORTS: readonly ReportDef[] = [SALES_BY_CATEGORY, SELLER_SETTLEMENTS, SELLER_REFUNDS_DISPUTES, FULFILMENT_TIMES, SELLER_USAGE, SELLER_CHANNEL_SALES]

/* ------------------------------------------------------- the business -- */

export const SPEND_AGAINST_BUDGET: ReportDef = {
  id: 'spend_against_budget',
  title: 'Spend against budget',
  answers: 'What your account spent by cost centre, category and seller in the range, and how each cost centre stands against its budget for the budget\'s own quarter, in your account\'s currency.',
  note: 'A budget is a cost centre\'s cap for one quarter, so it is set against that cost centre\'s spend in that quarter alone, whatever date range you choose. Quarter, budget, quarter spend and share are the cost centre\'s and repeat on each of its rows: do not add them up. Spend in another currency, and orders with no cost centre, are shown apart with no budget and never added to it. A quarter whose dates are not known (a label the system cannot place) shows its budget but no quarter spend or share. Orders held for a risk review are not counted.',
  section: 'spend',
  personas: ['enterprise'],
  filters: ['dateRange', 'currency', 'category', 'unit'],
  columns: [
    { key: 'cost_centre', label: 'Cost centre', kind: 'text' },
    { key: 'unit', label: 'Unit', kind: 'text', optional: true },
    { key: 'category', label: 'Category', kind: 'text' },
    { key: 'seller', label: 'Seller', kind: 'text' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'lines', label: 'Lines', kind: 'int' },
    { key: 'spend', label: 'Spend', kind: 'money' },
    { key: 'budget_currency', label: 'Budget currency', kind: 'id' },
    { key: 'quarter', label: 'Budget quarter (repeats)', kind: 'id' },
    { key: 'budget', label: 'Cost centre budget (repeats)', kind: 'money', currencyKey: 'budget_currency' },
    { key: 'quarter_spend', label: 'Cost centre spend in the quarter (repeats)', kind: 'money', currencyKey: 'budget_currency' },
    { key: 'share_of_budget', label: 'Share of budget (repeats)', kind: 'percent' },
  ],
  kpis: [
    { id: 'spend', label: 'Spend', key: 'spend' },
    { id: 'lines', label: 'Lines', key: 'lines' },
  ],
  chart: { type: 'bar', label: 'cost_centre', value: 'spend', title: 'Spend by cost centre' },
  defaultSort: { key: 'spend', dir: 'desc' },
}

export const BUSINESS_AGEING: ReportDef = {
  ...RECEIVABLES_AGEING,
  id: 'business_ageing',
  title: 'Invoices and ageing',
  answers: 'The invoices your account still owes on a day, by days past due, per currency.',
  section: 'spend',
  personas: ['enterprise'],
  filters: RECEIVABLES_AGEING.filters.filter(f => f !== 'account' && f !== 'market'),
  rpc: 'report_receivables_ageing',
}

export const REQUISITION_APPROVALS: ReportDef = {
  id: 'requisition_approvals',
  title: 'Requisition approval times',
  answers: 'How many requisitions were raised and decided, for how much, and how many days a decision took, by month and cost centre.',
  section: 'spend',
  personas: ['enterprise'],
  filters: ['dateRange', 'currency', 'status', 'unit'],
  statusLabel: 'State',
  statuses: opts('pending', 'approved', 'declined', 'withdrawn'),
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'cost_centre', label: 'Cost centre', kind: 'text' },
    { key: 'unit', label: 'Unit', kind: 'text', optional: true },
    { key: 'approval', label: 'Approval needed', kind: 'id' },
    { key: 'state', label: 'State', kind: 'status' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'requisitions', label: 'Requisitions', kind: 'int' },
    { key: 'value', label: 'Value', kind: 'money' },
    { key: 'decided', label: 'Decided', kind: 'int' },
    { key: 'median_days_to_decide', label: 'Median days to decide', kind: 'number' },
    { key: 'most_days_to_decide', label: 'Most days to decide', kind: 'int' },
  ],
  kpis: [
    { id: 'requisitions', label: 'Requisitions', key: 'requisitions' },
    { id: 'pending', label: 'Waiting', key: 'requisitions', only: { key: 'state', values: ['pending'] } },
    { id: 'value', label: 'Value', key: 'value' },
  ],
  chart: { type: 'column', label: 'month', value: 'requisitions', title: 'Requisitions by month' },
}

/* Spec 32: usage on the subscriptions your units can read. */
export const BUSINESS_USAGE: ReportDef = {
  ...USAGE, id: 'business_usage', rpc: 'report_usage', section: 'spend', personas: ['enterprise'],
  answers: 'What your metered subscriptions used each month, what was included and billable, and what it was charged.',
  filters: ['dateRange', 'currency', 'status'],
  columns: USAGE.columns.filter(c => c.key !== 'account'),
}

export const BUSINESS_REPORTS: readonly ReportDef[] = [SPEND_AGAINST_BUDGET, BUSINESS_AGEING, REQUISITION_APPROVALS, BUSINESS_USAGE]
