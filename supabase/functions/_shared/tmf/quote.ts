/* TMF648 mapping for writes, and the two state maps, mirroring the SQL
   functions tmf_quote_state, tmf_quote_patch_status and tmf_lifecycle. */

import { tmfError, type ErrorResponse } from './errors.ts'

export type EnquiryStatus = 'submitted' | 'quoted' | 'accepted' | 'declined' | 'withdrawn'
export type QuoteState = 'inProgress' | 'approved' | 'accepted' | 'rejected' | 'cancelled'

export const QUOTE_STATE: Record<EnquiryStatus, QuoteState> = {
  submitted: 'inProgress',
  quoted: 'approved',
  accepted: 'accepted',
  declined: 'rejected',
  withdrawn: 'cancelled',
}

/* An expired quoted quote stays approved (validFor in the past, expired: true). */
export function quoteState(status: string, _expired = false): QuoteState | null {
  return (QUOTE_STATE as Record<string, QuoteState>)[status] ?? null
}

/* PATCH state → enquiry status. Only these three move a quote. */
export const PATCH_STATUS: Record<string, EnquiryStatus> = {
  accepted: 'accepted',
  rejected: 'declined',
  cancelled: 'withdrawn',
}

export function patchStatus(state: string): EnquiryStatus | null {
  return PATCH_STATUS[state] ?? null
}

export const LIFECYCLE: Record<string, string> = {
  draft: 'In design',
  pending: 'In test',
  rejected: 'Rejected',
  scheduled: 'Approved',
  live: 'Launched',
  paused: 'Suspended',
  suspended: 'Suspended',
  retired: 'Retired',
}

export function lifecycle(status: string): string | null {
  return LIFECYCLE[status] ?? null
}

export const MAX_QUOTE_LINES = 100

export interface QuoteLineInput {
  product_id: string
  quantity: number
  target_unit_price?: number
}

export interface RaiseQuoteInput {
  subject: string
  lines: QuoteLineInput[]
  neededBy: string | null
  note: string | null
  externalId: string | null
  ignored: string[]
}

const POST_KEYS = new Set(['quoteItem', 'externalId', 'description', 'requestedQuoteCompletionDate', 'note', '@type', '@baseType', '@schemaLocation'])
const ITEM_KEYS = new Set(['productOffering', 'quantity', 'quoteItemPrice', 'action', 'id', '@type'])

function isObject(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
}

function amountOf(price: unknown): number | null {
  if (!isObject(price)) return null
  for (const key of ['taxIncludedAmount', 'dutyFreeAmount']) {
    const m = price[key]
    if (isObject(m) && typeof m.value === 'number' && Number.isFinite(m.value)) return m.value
  }
  return null
}

/* POST /quote → raise_quote's arguments. Everything not mapped is named in
   X-Ignored-Fields; routing, currency and the asker never come from here. */
export function mapQuoteCreate(body: unknown): { ok: true; value: RaiseQuoteInput } | { ok: false; error: ErrorResponse } {
  if (!isObject(body)) return { ok: false, error: tmfError(400, 'The body is a Quote object.') }
  const ignored: string[] = []
  for (const k of Object.keys(body)) if (!POST_KEYS.has(k)) ignored.push(k)

  const items = body.quoteItem
  if (!Array.isArray(items) || items.length === 0) {
    return { ok: false, error: tmfError(400, 'quoteItem is mandatory: at least one line, each with productOffering.id and quantity.') }
  }
  if (items.length > MAX_QUOTE_LINES) {
    return { ok: false, error: tmfError(400, `A quote can carry at most ${MAX_QUOTE_LINES} lines here.`) }
  }
  const lines: QuoteLineInput[] = []
  for (let i = 0; i < items.length; i++) {
    const it = items[i]
    if (!isObject(it)) return { ok: false, error: tmfError(400, `quoteItem[${i}] is not an object.`) }
    for (const k of Object.keys(it)) if (!ITEM_KEYS.has(k)) ignored.push(`quoteItem[${i}].${k}`)
    if (it.action !== undefined && it.action !== 'add') {
      return { ok: false, error: tmfError(400, `quoteItem[${i}].action can only be add.`) }
    }
    const po = it.productOffering
    const id = isObject(po) ? po.id : undefined
    if (typeof id !== 'string' || id.trim() === '') {
      return { ok: false, error: tmfError(400, `quoteItem[${i}].productOffering.id is mandatory.`) }
    }
    const qty = it.quantity
    if (typeof qty !== 'number' || !Number.isInteger(qty) || qty <= 0) {
      return { ok: false, error: tmfError(400, `quoteItem[${i}].quantity is a whole number above zero.`) }
    }
    const line: QuoteLineInput = { product_id: id.trim(), quantity: qty }
    if (it.quoteItemPrice !== undefined) {
      if (!Array.isArray(it.quoteItemPrice)) return { ok: false, error: tmfError(400, `quoteItem[${i}].quoteItemPrice is a list.`) }
      it.quoteItemPrice.forEach((p, j) => {
        if (isObject(p) && p.name === 'Target') {
          const v = amountOf(p.price)
          if (v !== null) line.target_unit_price = v
          else ignored.push(`quoteItem[${i}].quoteItemPrice[${j}]`)
        } else {
          ignored.push(`quoteItem[${i}].quoteItemPrice[${j}]`)
        }
      })
      if (line.target_unit_price !== undefined && line.target_unit_price < 0) {
        return { ok: false, error: tmfError(400, `quoteItem[${i}] has a target price below zero.`) }
      }
    }
    lines.push(line)
  }

  let neededBy: string | null = null
  const rq = body.requestedQuoteCompletionDate
  if (rq !== undefined && rq !== null) {
    if (typeof rq !== 'string' || !/^\d{4}-\d{2}-\d{2}/.test(rq)) {
      return { ok: false, error: tmfError(400, 'requestedQuoteCompletionDate is an ISO 8601 date-time.') }
    }
    neededBy = rq.slice(0, 10)
  }

  let note: string | null = null
  if (body.note !== undefined) {
    if (!Array.isArray(body.note)) return { ok: false, error: tmfError(400, 'note is a list.') }
    const first = body.note[0]
    if (isObject(first) && typeof first.text === 'string' && first.text.trim()) note = first.text.trim()
    body.note.forEach((_n, j) => { if (j > 0) ignored.push(`note[${j}]`) })
  }

  const ext = body.externalId
  if (ext !== undefined && ext !== null && (typeof ext !== 'string' || ext.trim() === '' || ext.length > 120)) {
    return { ok: false, error: tmfError(400, 'externalId is a string of 1 to 120 characters.') }
  }
  const desc = typeof body.description === 'string' && body.description.trim() ? body.description.trim() : null
  return {
    ok: true,
    value: {
      subject: (desc ?? 'Quote requested through the API').slice(0, 120),
      lines, neededBy, note,
      externalId: typeof ext === 'string' ? ext.trim() : null,
      ignored,
    },
  }
}

export type QuotePatch =
  | { kind: 'state'; status: EnquiryStatus; state: string; note: string | null }
  | { kind: 'note'; note: string }

export const PATCHABLE = ['state (accepted, rejected or cancelled)', 'note']

/* PATCH /quote/{id}, application/merge-patch+json. */
export function validateQuotePatch(contentType: string | null, body: unknown): { ok: true; value: QuotePatch } | { ok: false; error: ErrorResponse } {
  const ct = (contentType ?? '').split(';')[0].trim().toLowerCase()
  if (ct !== 'application/merge-patch+json' && ct !== 'application/json') {
    return { ok: false, error: tmfError(415, 'PATCH takes application/merge-patch+json.') }
  }
  const bad = (msg: string) => ({ ok: false as const, error: tmfError(400, `${msg} Only these can be patched: ${PATCHABLE.join('; ')}.`) })
  if (!isObject(body)) return bad('The body is a JSON object.')
  const keys = Object.keys(body).filter(k => k !== '@type')
  const other = keys.filter(k => k !== 'state' && k !== 'note')
  if (other.length) return bad(`${other.join(', ')} cannot be patched.`)

  let note: string | null = null
  if (body.note !== undefined) {
    const n = body.note
    const first = Array.isArray(n) ? n[n.length - 1] : n
    if (!isObject(first) || typeof first.text !== 'string' || !first.text.trim()) return bad('note needs a text.')
    note = first.text.trim()
  }
  if (body.state !== undefined) {
    if (typeof body.state !== 'string') return bad('state is a string.')
    const status = patchStatus(body.state)
    if (!status) return bad(`state ${body.state} cannot be set.`)
    if (status === 'declined' && !note) return bad('Rejecting needs a note, whose text becomes the reason.')
    return { ok: true, value: { kind: 'state', status, state: body.state, note } }
  }
  if (note) return { ok: true, value: { kind: 'note', note } }
  return bad('Nothing to patch.')
}
