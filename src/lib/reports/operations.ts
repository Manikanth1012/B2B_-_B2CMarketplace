/* The operator's Operations reports (spec 28 §2, 7–10), each reading its
   `report_<id>(filters jsonb)` function (migration 20261216200000). Ids,
   statuses, times and amounts only: no person's name, email or address. */
import type { ReportDef } from './types'

const opts = (...values: string[]) => values.map(v => ({ value: v, label: v.replace(/[_-]/g, ' ') }))

export const ORDERS_BY_STATUS: ReportDef = {
  id: 'orders_by_status',
  title: 'Orders by status and stage',
  answers: 'How many orders were placed, where each stands, and how long they took to fulfil, by month, market and currency.',
  note: 'An order is fulfilled when every part of it is delivered or active. Time to fulfil runs from placing it to the last delivery, so it counts only orders with a delivery date; an order of digital parts only has no days. An order with no currency is shown with none.',
  section: 'operations',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency', 'seller', 'status'],
  statuses: opts('awaiting_payment', 'held', 'placed', 'packed', 'in transit', 'delivered', 'activating', 'active', 'failed', 'cancelled', 'refunded'),
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'market', label: 'Market', kind: 'id' },
    { key: 'status', label: 'Status', kind: 'status' },
    { key: 'stage', label: 'Stage', kind: 'text' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'orders', label: 'Orders', kind: 'int' },
    { key: 'value', label: 'Value', kind: 'money' },
    { key: 'fulfilled', label: 'Fulfilled', kind: 'int' },
    { key: 'median_days_to_fulfil', label: 'Median days to fulfil (delivered)', kind: 'number' },
    { key: 'most_days_to_fulfil', label: 'Most days to fulfil', kind: 'int' },
  ],
  kpis: [
    { id: 'orders', label: 'Orders', key: 'orders' },
    { id: 'value', label: 'Value', key: 'value' },
    { id: 'fulfilled', label: 'Fulfilled', key: 'fulfilled' },
  ],
  chart: { type: 'column', label: 'month', value: 'orders', title: 'Orders by month' },
}

export const TICKET_SLA: ReportDef = {
  id: 'ticket_sla',
  title: 'Ticket SLA',
  answers: 'How many tickets met or breached their SLA, and how many are at risk, by priority and month, with the median first response.',
  note: 'The SLA state is the central ticketing system\'s; a ticket it never reported on counts by whether it was marked breached or closed.',
  section: 'operations',
  personas: ['operator'],
  filters: ['dateRange', 'status'],
  statusLabel: 'Priority',
  statuses: opts('P1', 'P2', 'P3', 'P4'),
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'priority', label: 'Priority', kind: 'status' },
    { key: 'tickets', label: 'Tickets', kind: 'int' },
    { key: 'met', label: 'Met', kind: 'int' },
    { key: 'breached', label: 'Breached', kind: 'int' },
    { key: 'at_risk', label: 'At risk', kind: 'int' },
    { key: 'still_open', label: 'Open', kind: 'int' },
    { key: 'median_first_response_mins', label: 'Median first response (mins)', kind: 'number' },
  ],
  kpis: [
    { id: 'tickets', label: 'Tickets', key: 'tickets' },
    { id: 'met', label: 'Met', key: 'met' },
    { id: 'breached', label: 'Breached', key: 'breached' },
    { id: 'at_risk', label: 'At risk', key: 'at_risk' },
  ],
  chart: {
    type: 'line', label: 'month', value: 'tickets', title: 'Met and breached by month',
    series: [
      { key: 'met', label: 'Met', value: 'met' },
      { key: 'breached', label: 'Breached', value: 'breached' },
    ],
  },
}

export const ONBOARDING_FUNNEL: ReportDef = {
  id: 'onboarding_funnel',
  title: 'Onboarding funnel',
  answers: 'How many applications and sellers stand at each stage of onboarding, by market, and how many days they spend there.',
  note: 'Days in an application run from starting it to submitting it; days in a gate from submitting it to its review (to today while waiting). A gate never submitted is counted in every date range.',
  section: 'operations',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'status'],
  statuses: opts('draft', 'submitted', 'accepted', 'withdrawn', 'pending', 'current', 'cleared', 'failed'),
  columns: [
    { key: 'stage', label: 'Stage', kind: 'text' },
    { key: 'kind', label: 'Applicant', kind: 'id' },
    { key: 'market', label: 'Market', kind: 'id' },
    { key: 'status', label: 'Status', kind: 'status' },
    { key: 'cases', label: 'Cases', kind: 'int' },
    { key: 'median_days', label: 'Median days', kind: 'number' },
    { key: 'most_days', label: 'Most days', kind: 'int' },
  ],
  kpis: [
    { id: 'applications', label: 'Applications', key: 'cases', only: { key: 'stage', values: ['Application'] } },
    { id: 'gates', label: 'Gates', key: 'cases', exclude: { key: 'stage', values: ['Application'] } },
  ],
  chart: { type: 'bar', label: 'stage', value: 'cases', title: 'Cases by stage', sort: false },
}

export const RISK: ReportDef = {
  id: 'risk',
  title: 'Risk',
  answers: 'Which orders were held or flagged and what was decided, and how accounts are banded, by month.',
  note: 'An account keeps only its latest score, so it appears in the month it was last scored; earlier bands are not kept.',
  section: 'operations',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'status'],
  statusLabel: 'Band',
  statuses: opts('review', 'hold', 'low', 'high'),
  columns: [
    { key: 'month', label: 'Last scored', kind: 'month' },
    { key: 'subject', label: 'Subject', kind: 'id' },
    { key: 'band', label: 'Band', kind: 'status' },
    { key: 'outcome', label: 'Outcome', kind: 'status' },
    { key: 'currency', label: 'Currency', kind: 'id' },
    { key: 'cases', label: 'Cases', kind: 'int' },
    { key: 'value', label: 'Order value', kind: 'money' },
  ],
  kpis: [
    { id: 'held', label: 'Held orders', key: 'cases', only: { key: 'band', values: ['hold'] } },
    { id: 'flagged', label: 'Flagged orders', key: 'cases', only: { key: 'band', values: ['review'] } },
    { id: 'high', label: 'High-risk accounts', key: 'cases', only: { key: 'band', values: ['high'] } },
    { id: 'held_value', label: 'Held value', key: 'value', only: { key: 'band', values: ['hold'] } },
  ],
  chart: {
    type: 'line', label: 'month', value: 'cases', title: 'Held and flagged orders by month',
    series: [
      { key: 'held', label: 'Held', only: { key: 'band', values: ['hold'] } },
      { key: 'flagged', label: 'Flagged', only: { key: 'band', values: ['review'] } },
    ],
  },
}

export const OPERATIONS_REPORTS: readonly ReportDef[] = [ORDERS_BY_STATUS, TICKET_SLA, ONBOARDING_FUNNEL, RISK]
