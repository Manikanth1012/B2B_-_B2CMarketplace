/**
 * Reorder lists (spec 29): a named list of products and quantities that a
 * business account buys again and again. The rules that do not need a database
 * live here and are tested here; the database repeats them (save_reorder_list).
 *
 * A list keeps no prices. A price is the account's price on the day the list
 * is used, which is why "Add to requisition" goes through the requisition
 * basket and its checks rather than around them.
 */

export const MAX_LINES = 200
export const MAX_QUANTITY = 100000
export const MAX_NOTE = 200
export const MAX_NAME = 80

export interface ReorderLine {
  product_id: string
  quantity: number
  cost_centre: string | null
  note: string | null
}

export interface ReorderList {
  id: string
  account_id: string
  name: string
  created_by_name: string | null
  updated_by_name: string | null
  updated_at: string
  last_used_at: string | null
  lines: ReorderLine[]
}

/** What "Add to requisition" answers. */
export interface AddResult {
  added: { product_id: string; name: string; quantity: number }[]
  skipped: { product_id: string; name: string; reason: string }[]
  /** Lines whose merged quantity was held at the panel's ceiling. */
  capped: { product_id: string; name: string; quantity: number }[]
  flagged: { product_id: string; name: string; note: string }[]
  currency: string
  /** The cost centres of the lines that went in, by name. */
  cost_centres: { id: string; name: string }[]
  /** The one cost centre every added line names, when there is exactly one: the panel pre-selects it. */
  cost_centre: string | null
  /** Lines added without their cost centre because it is outside the caller's units (spec 31). */
  cost_centre_dropped?: { product_id: string; name: string; cost_centre: string }[]
}

interface OrderItemLike { product_id: string | null; quantity: number; bundle_selection_id?: string | null }
interface ReqLineLike { product_id: string | null; quantity: number; bundle_selection_id?: string | null }

/* A product ordered on two lines is one line on the list, with both quantities. */
function gather(rows: { product_id: string | null; quantity: number }[], costCentre: string | null): ReorderLine[] {
  const byProduct = new Map<string, ReorderLine>()
  for (const r of rows) {
    if (!r.product_id || !(r.quantity > 0)) continue
    const have = byProduct.get(r.product_id)
    if (have) have.quantity = Math.min(MAX_QUANTITY, have.quantity + Math.floor(r.quantity))
    else byProduct.set(r.product_id, {
      product_id: r.product_id, quantity: Math.min(MAX_QUANTITY, Math.floor(r.quantity)),
      cost_centre: costCentre, note: null,
    })
  }
  return [...byProduct.values()]
}

/**
 * The lines of a list made from a past order. A part of a configured bundle is
 * left out: a bundle is configured as a whole and is bought again from the
 * bundle's own screen. `leftOut` says how many, so the screen can say so.
 */
export function linesFromOrder(items: readonly OrderItemLike[], costCentre: string | null = null):
  { lines: ReorderLine[]; leftOut: number } {
  const ordinary = items.filter(i => !i.bundle_selection_id)
  return { lines: gather(ordinary, costCentre), leftOut: items.length - ordinary.length }
}

/**
 * The lines of a list made from a requisition, every line on the requisition's cost centre.
 * Bundle parts are left off, as they are from an order; `leftOut` says how many.
 */
export function linesFromRequisition(lines: readonly ReqLineLike[], costCentre: string | null):
  { lines: ReorderLine[]; leftOut: number } {
  const ordinary = lines.filter(l => !l.bundle_selection_id)
  return { lines: gather(ordinary, costCentre), leftOut: lines.length - ordinary.length }
}

export interface LineProblem { index: number; problem: string }

/** What is wrong with a draft's lines, in the database's words where it has them. */
export function lineProblems(lines: readonly ReorderLine[], nameOf: (id: string) => string = id => id): LineProblem[] {
  const out: LineProblem[] = []
  const seen = new Set<string>()
  lines.forEach((l, index) => {
    const name = nameOf(l.product_id)
    if (!Number.isInteger(l.quantity) || l.quantity < 1 || l.quantity > MAX_QUANTITY) {
      out.push({ index, problem: `Ask for a whole number of ${name}, at least one and at most ${MAX_QUANTITY}.` })
    }
    if (seen.has(l.product_id)) {
      out.push({ index, problem: `${name} is on the list twice. Put it on once, with the quantity you want.` })
    }
    seen.add(l.product_id)
    if (l.note && l.note.length > MAX_NOTE) {
      out.push({ index, problem: `A note is at most ${MAX_NOTE} characters (${name}).` })
    }
  })
  if (lines.length > MAX_LINES) {
    out.push({ index: -1, problem: `A reorder list holds at most ${MAX_LINES} lines, not ${lines.length}.` })
  }
  return out
}

/** Why a name cannot be used, or null. Names are unique within the account, case aside. */
export function nameProblem(name: string, others: readonly { id: string; name: string }[], selfId: string | null = null): string | null {
  const n = name.trim()
  if (n.length < 1 || n.length > MAX_NAME) return `A list needs a name of 1 to ${MAX_NAME} characters.`
  if (others.some(o => o.id !== selfId && o.name.trim().toLowerCase() === n.toLowerCase())) {
    return `You already have a list called ${n}. Choose another name.`
  }
  return null
}

/** "Site consumables (copy)", then "(copy 2)", and so on, until the name is free. */
export function copyName(name: string, others: readonly { name: string }[]): string {
  const taken = new Set(others.map(o => o.name.trim().toLowerCase()))
  const base = name.trim().slice(0, MAX_NAME - 10)
  let candidate = `${base} (copy)`
  for (let n = 2; taken.has(candidate.toLowerCase()); n++) candidate = `${base} (copy ${n})`
  return candidate
}

/** The sentence a screen says after "Add to requisition". Skipped lines are always named. */
export function addSummary(listName: string, r: AddResult): string {
  const parts: string[] = []
  parts.push(r.added.length === 0
    ? `Nothing from ${listName} could be added to your requisition.`
    : `Added ${r.added.length} ${r.added.length === 1 ? 'line' : 'lines'} from ${listName} to your requisition.`)
  if (r.skipped.length) {
    parts.push(`Left out: ${r.skipped.map(s => `${s.name} (${s.reason.replace(/\.$/, '')})`).join('; ')}.`)
  }
  if (r.capped.length) {
    parts.push(`Held at ${MAX_QUANTITY.toLocaleString('en-US')}, the most a requisition takes: ${r.capped.map(c => c.name).join(', ')}.`)
  }
  if (r.flagged.length) {
    parts.push(`Check stock: ${r.flagged.map(f => `${f.name}, ${f.note}`).join('; ')}.`)
  }
  if (r.cost_centre_dropped?.length) {
    parts.push(`Added without their cost centre, which is outside your units: ${r.cost_centre_dropped.map(d => `${d.name} (${d.cost_centre})`).join('; ')}. Choose one of yours on the requisition.`)
  }
  return parts.join(' ')
}

/** A product put on a list: a new line, or more of one already there. */
export function addProductToLines(lines: readonly ReorderLine[], productId: string, quantity: number): ReorderLine[] {
  const q = Math.max(1, Math.min(MAX_QUANTITY, Math.floor(quantity) || 1))
  if (lines.some(l => l.product_id === productId)) {
    return lines.map(l => l.product_id === productId ? { ...l, quantity: Math.min(MAX_QUANTITY, l.quantity + q) } : l)
  }
  return [...lines, { product_id: productId, quantity: q, cost_centre: null, note: null }]
}
