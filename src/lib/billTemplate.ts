/* The document a bill comes out as. No React and no Supabase, so the rules can
   be tested without a DOM or a network.

   Two kinds of rule live here and they are deliberately different in force.

   A REFUSAL is something the document cannot be. Four sections cannot come off,
   because a paper without both parties, the tax breakdown and a summary that
   reconciles is not a bill; a section written for one audience cannot be put on
   another's document, because a payment slip on a self-billing invoice asks the
   seller to pay us. Those are checked here so the screen can explain them, and
   again by `guard_invoice_template()` so the explanation cannot be skipped.

   A WARNING is something the document should not be, which is a different
   thing. An advert on an enterprise invoice is legal, buildable, and almost
   certainly a mistake — so it is said out loud and then allowed, because the
   operator knows their own contracts and this module does not. */

import { round2 } from './money'

export type Check = { ok: true; note?: string } | { ok: false; reason: string }
export type Audience = 'consumer' | 'enterprise' | 'partner'

/* How firmly a section is required (migration 20261128200000).
     statutory  — required by law on every template; never changed.
     mandatory  — the operator requires it on every template offered one of
                  its audiences.
     optional   — the template decides.
   `locked` is the database's mirror of `rule === 'statutory'`. */
export type SectionRule = 'statutory' | 'mandatory' | 'optional'

export interface Section {
  id: string
  label: string
  note: string
  locked: boolean
  /* Absent before 20261128200000 is applied; `ruleOf` falls back to `locked`. */
  rule?: SectionRule
  audiences: Audience[]
  /* The catalogue's own order. Only a starting position now — where a section
     actually sits on a document is `TemplateSection.sort_order`, which is per
     template, because one template's layout is not another's. */
  sort_order: number
  /* A heading and free text an operator wrote for one template. Every built-in
     section renders figures the marketplace computes; a custom one says
     something and calculates nothing, which is the whole distinction. */
  custom?: boolean
  owner_template?: string | null
  heading?: string | null
  body?: string | null
  /* Where it may sit. 'top' for the blocks that identify the document,
     'after' for the ones that refer back to the total, null for the rest. */
  anchor?: 'top' | 'after' | null
}

export interface Template {
  id: string
  name: string
  audience: Audience | 'any'
  doc_title: string
  accent: string
  note: string
  system: boolean
  numbering: string
  next_seq: number
  date_format: string
  /* No `currency`. The template used to carry one, left over from when every
     document was in dollars. It decided nothing — `BillFacts.currency` below is
     taken from the row being billed — so an operator could set a template to
     EUR and every bill under it still printed rupees. A template is a layout,
     and one layout renders a rupee bill and a dirham bill. */
  tax_label: string
  rounding: string
  language: string
  logo: boolean
  show_order_lines: boolean
  remittance: string
  footer: string
  updated_by: string | null
  updated_on: string | null
  sort_order: number
}

export interface TemplateSection {
  template_id: string
  section_id: string
  sort_order: number
}

export interface Assignment {
  id: string
  audience: Audience
  party_id: string | null
  template_id: string
  why: string
  updated_by: string | null
  updated_on: string | null
}

/* The half of a bill that is the same on every bill: who is issuing it, and
   who to ring when it is wrong. It belongs to the marketplace rather than to
   the template, which is why changing it changes every document at once. */
export interface Issuer {
  id: string
  legal_name: string
  trading_name: string
  lines: string[]
  tax_label: string
  tax_id: string
  company_no: string | null
  bank_name: string
  bank_detail: string
  support_phone: string
  support_hours: string
  support_email: string
  support_portal: string
  dispute_window: string
  dispute_note: string
  escalation: string
  terms: string[]
  updated_by: string | null
  updated_on: string | null
  /* The market this entity is registered in and issues for. One issuer per
     market, enforced by a unique index. */
  market?: string | null
}

/**
 * The entity that issues a document to a customer in a given market.
 *
 * There was one issuer row, `id = 'default'`, and every bill in every market
 * came from it — so the Kenyan customer's VAT bill was issued by an Indian
 * private limited company, quoted an Indian GSTIN against 16% Kenyan VAT, and
 * told her to pay into a rupee account in Bengaluru. The support number is what
 * somebody notices; the tax identifier is what makes the document unfileable,
 * and the bank details are what costs money if followed.
 *
 * There is no fallback to another country's entity. A market with no registered
 * issuer returns null and the caller shows no issuer at all, because a bill
 * from the wrong jurisdiction is worse than a bill with a gap in it — the first
 * looks correct.
 */
export function issuerFor(
  market: string | null | undefined, issuers: readonly Issuer[],
): Issuer | null {
  if (!market) return null
  return issuers.find(i => i.market === market) ?? null
}

/**
 * What the tax on a document is called where it is raised.
 *
 * GST in India, VAT in the UAE and Kenya. `invoice_templates.tax_label` names
 * it too, and cannot: one template renders documents in all three markets, so
 * the best it can manage is a hedge — the seeded seller template says
 * "GST / VAT" and the enterprise one "VAT / GST", which print on the document
 * exactly as written. A Kenyan invoice reading "VAT / GST at 16%" is a document
 * telling its reader the issuer is not sure which country they are in.
 *
 * The consumer bill already worked this out and read the market directly.
 * The seller statement and the enterprise invoice did not, so they are the two
 * documents still carrying the hedge — this is the same rule, in one place, for
 * all three.
 *
 * The template's label survives only as the fallback for a market that is not
 * on file, and 'Tax' behind that: an unnamed tax line is worse than a
 * generically named one.
 */
export function taxLabelFor(
  market: string | null | undefined,
  markets: readonly { code: string; tax_label: string }[],
  template?: { tax_label?: string | null } | null,
): string {
  return markets.find(m => m.code === market)?.tax_label
    || template?.tax_label
    || 'Tax'
}

/** Issuers in market order, for the operator's picker. */
export function issuersByMarket(
  issuers: readonly Issuer[], order: readonly { code: string; sort_order: number }[],
): Issuer[] {
  const rank = (code: string | null | undefined) =>
    order.find(m => m.code === code)?.sort_order ?? 999
  return [...issuers].sort((a, b) => rank(a.market) - rank(b.market))
}

/* ------------------------------------------------------------ what is on -- */

/**
 * The sections on this template, in the order this template prints them.
 *
 * `chosen` has carried a per-template `sort_order` since the table existed and
 * this sorted by the catalogue's global one instead — so every template on the
 * marketplace printed its blocks in one fixed order, and the column meant to
 * vary them was read by nothing and written by nothing.
 *
 * Falls back to the catalogue position where a template row has none, which is
 * what a section added before any of this looks like.
 */
export function sectionsOn(
  template: Template, all: readonly Section[], chosen: readonly TemplateSection[],
): Section[] {
  const at = new Map(
    chosen.filter(c => c.template_id === template.id).map(c => [c.section_id, c.sort_order]))
  return all
    .filter(s => at.has(s.id))
    .sort((a, b) => (at.get(a.id) ?? a.sort_order) - (at.get(b.id) ?? b.sort_order))
}

/* ---------------------------------------------------------------- ordering -- */

/**
 * Whether a section list is one a document can be printed from.
 *
 * The order is not free, and the reasons are on the sections themselves.
 * "Summary and total" says of itself that it *reconciles every block above it*
 * — put it above the charges and the document makes a false statement about
 * its own arithmetic. The masthead is the masthead because it is first. The
 * fiscal stamp stamps the total it follows.
 *
 * The database evaluates the same rule in `guard_section_order`. This one is so
 * the screen can grey out an arrow rather than accept a move and then relay a
 * trigger's exception.
 */
export function orderProblem(ids: readonly string[], all: readonly Section[]): string | null {
  const by = new Map(all.map(s => [s.id, s]))
  const anchorAt = (i: number) => by.get(ids[i])?.anchor ?? null

  const lastTop = ids.reduce((n, _, i) => (anchorAt(i) === 'top' ? i : n), -1)
  const firstFree = ids.findIndex((_, i) => anchorAt(i) !== 'top')
  if (lastTop >= 0 && firstFree >= 0 && lastTop > firstFree) {
    return `${by.get(ids[lastTop])?.label} opens the document and cannot sit below ${by.get(ids[firstFree])?.label}.`
  }

  const summary = ids.indexOf('summary')
  if (summary >= 0) {
    const early = ids.findIndex((id, i) => by.get(id)?.anchor === 'after' && i < summary)
    if (early >= 0) {
      return `${by.get(ids[early])?.label} refers back to the total, so it cannot sit above Summary and total.`
    }
  }
  return null
}

/**
 * The list with one section moved a place, or null where the move is one the
 * document could not be printed from.
 *
 * Null rather than a clamped list: an arrow that silently does nothing is
 * indistinguishable from a broken one, so the caller disables it instead.
 */
export function moved(
  ids: readonly string[], id: string, dir: -1 | 1, all: readonly Section[],
): string[] | null {
  const i = ids.indexOf(id)
  const j = i + dir
  if (i < 0 || j < 0 || j >= ids.length) return null
  const next = [...ids]
  ;[next[i], next[j]] = [next[j], next[i]]
  return orderProblem(next, all) ? null : next
}

export function has(ids: readonly string[], id: string): boolean {
  return ids.includes(id)
}

/** Whether a section can go on a template written for this audience at all. */
export function offeredTo(section: Section, audience: Template['audience']): boolean {
  if (audience === 'any') return true
  return section.audiences.includes(audience)
}

/* --------------------------------------------------------- the refusals -- */

/**
 * Whether a section can be taken off.
 *
 * The four locked ones are the difference between a bill and a letter about
 * money, and the refusal names which one rather than saying "required" — an
 * operator who has just been stopped wants to know what they were stopped from
 * doing.
 */
export function canRemove(section: Section, audience?: Template['audience']): Check {
  if (section.locked || ruleOf(section) === 'statutory') {
    return {
      ok: false,
      reason: `${section.label} cannot be switched off. A document without both parties, the tax breakdown and a summary that reconciles is not a bill.`,
    }
  }
  if (audience && mandatoryOn(section, audience)) {
    return { ok: false, reason: mandatoryReason(section, audience) }
  }
  return { ok: true }
}

export function canAdd(section: Section, audience: Template['audience']): Check {
  if (!offeredTo(section, audience)) {
    return {
      ok: false,
      reason: `${section.label} is not written for a ${audience} document. ${whyNot(section.id, audience)}`,
    }
  }
  return { ok: true }
}

function whyNot(sectionId: string, audience: Template['audience']): string {
  if (sectionId === 'slip' && audience === 'partner') {
    return 'A payment slip asks the reader to pay us, and on a self-billing invoice we pay them.'
  }
  if (sectionId === 'paylink' && audience === 'partner') {
    return 'The marketplace settles a seller on its own cycle; there is nothing for them to pay.'
  }
  if (sectionId === 'advert') {
    return 'A procurement team did not ask to be sold to on a tax document.'
  }
  if (sectionId === 'rewards' && audience === 'partner') {
    return 'Reward points are earned by buyers. A seller funds them.'
  }
  return 'It has no meaning on that document.'
}

/* --------------------------------------------------------- the warnings -- */

export interface Warning { level: 'warn' | 'info'; text: string }

/**
 * What is odd about this template, said out loud and then allowed.
 *
 * Each of these is a document somebody could genuinely want and probably does
 * not. The operator knows their own contracts and jurisdictions; this module
 * knows what usually goes wrong. So it says so and gets out of the way.
 */
export function warningsFor(
  { ids, audience, showOrderLines }: {
    ids: readonly string[]
    audience: Template['audience']
    showOrderLines: boolean
  },
): Warning[] {
  const out: Warning[] = []

  if (has(ids, 'advert') && audience !== 'consumer') {
    out.push({
      level: 'warn',
      text: 'An advertisement on an enterprise or seller document is unusual. A procurement team did not ask to be sold to on an invoice, and some contracts forbid it outright.',
    })
  }
  if (has(ids, 'slip') && audience === 'partner') {
    out.push({
      level: 'warn',
      text: 'A payment slip on a self-billing invoice is backwards — the marketplace pays the seller, not the reverse.',
    })
  }
  if (has(ids, 'slip') && !has(ids, 'howtopay')) {
    out.push({
      level: 'warn',
      text: 'A payment slip without payment instructions leaves the reader holding a reference and nowhere to send it.',
    })
  }
  if (has(ids, 'paylink') && !has(ids, 'hero')) {
    out.push({
      level: 'info',
      text: 'A payment link with no amount-due panel asks somebody to pay a figure they have to add up themselves.',
    })
  }
  if (!has(ids, 'support')) {
    out.push({
      level: 'warn',
      text: 'No support block. A bill is where people look when something is wrong with a bill, so leaving it off sends them to a search engine.',
    })
  }
  if (!has(ids, 'howtopay') && !has(ids, 'paylink') && audience !== 'partner') {
    out.push({
      level: 'warn',
      text: 'Neither payment instructions nor a payment link. The reader is told what they owe and not how to settle it.',
    })
  }
  if (!showOrderLines && (has(ids, 'subs') || has(ids, 'usage'))) {
    out.push({
      level: 'info',
      text: 'Line detail is suppressed, so the charge sections print a totals line rather than the items behind it.',
    })
  }
  if (has(ids, 'rewards') && audience === 'partner') {
    out.push({
      level: 'info',
      text: 'Reward points on a seller document show what the seller funded rather than what they earned.',
    })
  }

  return out
}

/** Whether this is a document somebody could actually be sent. */
export function validateTemplate(
  draft: { name: string; doc_title: string; numbering: string; audience: Template['audience'] },
  ids: readonly string[],
  all: readonly Section[],
): Check {
  if (!draft.name.trim()) {
    return { ok: false, reason: 'A template needs a name — it is what the assignment screen refers to.' }
  }
  if (!draft.doc_title.trim()) {
    return { ok: false, reason: 'A document needs a title. "Tax invoice" carries a legal meaning in some places, so choose it deliberately.' }
  }
  if (!draft.numbering.includes('{SEQ}')) {
    return {
      ok: false,
      reason: 'The numbering pattern needs {SEQ} in it. Without a sequence every document carries the same reference, which is the one thing a reference may not do.',
    }
  }

  const missing = all.filter(s => s.locked && !ids.includes(s.id))
  if (missing.length) {
    return { ok: false, reason: `${missing.map(s => s.label).join(' and ')} cannot be switched off.` }
  }
  /* Mandatory is the operator's rule rather than the law's, and it says so:
     the reader is sent to the Sections tab rather than told it is a bill. */
  const required = all.filter(s => !s.locked && mandatoryOn(s, draft.audience) && !ids.includes(s.id))
  if (required.length) {
    return { ok: false, reason: mandatoryReason(required[0], draft.audience) }
  }

  const wrong = all.filter(s => ids.includes(s.id) && !offeredTo(s, draft.audience))
  if (wrong.length) {
    return canAdd(wrong[0], draft.audience) as Check
  }

  const warnings = warningsFor({ ids, audience: draft.audience, showOrderLines: true })
  const serious = warnings.filter(w => w.level === 'warn')
  return {
    ok: true,
    note: serious.length
      ? `${ids.length} sections. ${serious.length} thing${serious.length === 1 ? '' : 's'} worth a second look before this goes out.`
      : `${ids.length} sections. A complete document for this audience.`,
  }
}

/* --------------------------------------------------------- the numbering -- */

/**
 * The reference this template would put on its next document.
 *
 * `{SEQ}` is the running number, `{YYYY}` the year, `{PARTNER}` the
 * counterparty — which is why a seller pattern can carry one and a consumer
 * pattern cannot sensibly.
 */
export function nextReference(
  t: Pick<Template, 'numbering' | 'next_seq'>,
  { year, party }: { year?: number; party?: string } = {},
): string {
  return t.numbering
    .replace(/\{YYYY\}/g, String(year ?? new Date().getFullYear()))
    .replace(/\{YY\}/g, String(year ?? new Date().getFullYear()).slice(-2))
    .replace(/\{PARTNER\}/g, party ? party.replace(/^\D+/, '') : '0000')
    .replace(/\{SEQ\}/g, String(t.next_seq))
}

/**
 * The reference shape, for when there is no counterparty to put in it.
 *
 * An audience default serves every seller, so `{PARTNER}` has no value — and
 * substituting a placeholder produces `SB-2026-0000-1042`, which reads as a
 * real reference and is not one. The token is left standing instead, so the
 * line reads as the pattern it is.
 */
export function referencePattern(
  t: Pick<Template, 'numbering' | 'next_seq'>, year?: number,
): string {
  return t.numbering
    .replace(/\{YYYY\}/g, String(year ?? new Date().getFullYear()))
    .replace(/\{YY\}/g, String(year ?? new Date().getFullYear()).slice(-2))
    .replace(/\{SEQ\}/g, String(t.next_seq))
}

/** Whether a pattern will produce distinguishable references. */
export function validateNumbering(pattern: string): Check {
  if (!pattern.trim()) return { ok: false, reason: 'A numbering pattern is required.' }
  if (!pattern.includes('{SEQ}')) {
    return { ok: false, reason: 'Include {SEQ} — without it every document carries the same reference.' }
  }
  const unknown = (pattern.match(/\{[A-Z]+\}/g) ?? [])
    .filter(t => !['{SEQ}', '{YYYY}', '{YY}', '{PARTNER}'].includes(t))
  if (unknown.length) {
    return { ok: false, reason: `${unknown.join(', ')} is not something this pattern understands. Use {SEQ}, {YYYY}, {YY} or {PARTNER}.` }
  }
  return { ok: true }
}

/* --------------------------------------------------------- the assignment -- */

/**
 * Which template a counterparty's bill comes out on.
 *
 * The override wins over the audience default. That ordering is the whole
 * point of having both: one seller in a jurisdiction that prescribes a format
 * must not change the document every other seller gets.
 */
export function templateFor(
  { audience, partyId }: { audience: Audience; partyId?: string | null },
  assignments: readonly Assignment[],
  templates: readonly Template[],
): Template | null {
  const exact = partyId
    ? assignments.find(a => a.audience === audience && a.party_id === partyId)
    : undefined
  const fallback = assignments.find(a => a.audience === audience && a.party_id === null)
  const chosen = exact ?? fallback
  return chosen ? templates.find(t => t.id === chosen.template_id) ?? null : null
}

/** Who is currently sent a document on this template. */
export function usedBy(templateId: string, assignments: readonly Assignment[]): string[] {
  return assignments
    .filter(a => a.template_id === templateId)
    .map(a => a.party_id ?? `every ${a.audience}`)
}

export function canDelete(t: Template, assignments: readonly Assignment[]): Check {
  if (t.system) {
    return {
      ok: false,
      reason: `${t.name} ships with the marketplace. It can be edited but not deleted — an audience with no template has no bill.`,
    }
  }
  const used = usedBy(t.id, assignments)
  if (used.length) {
    return { ok: false, reason: `${t.name} is still assigned to ${used.join(', ')}. Point them at another template first.` }
  }
  return {
    ok: true,
    note: 'It is assigned to nobody, so no bill changes. Documents already issued on it are unaffected — a bill is a snapshot, not a live render.',
  }
}

/* ------------------------------------------------------------ the preview -- */

/* What a rendered bill needs to know, independent of where the figures came
   from. The preview and a real issued document take the same shape, so the
   operator is looking at the thing rather than at an impression of it. */
export interface BillFacts {
  reference: string
  issued: string
  due: string
  /* `ref` is the counterparty's account or seller id. It goes in the parties
     block, it is what a payment slip asks them to quote, and it is what
     `{PARTNER}` in a numbering pattern resolves to. */
  billedTo: { name: string; ref: string | null; lines: string[]; contact: string; tax: string | null }
  /* `name` is the registered entity for the parties block; `mark` is the
     trading name for the masthead. A bill prints both, in different places. */
  billedFrom: { name: string; mark: string; lines: string[]; tax: string | null }
  /* `shown` prints in place of the amount, e.g. "Included" for a usage-only line at 0.00. */
  lines: { label: string; detail: string; amount: number; shown?: string }[]
  usage: { label: string; detail: string; amount: number }[]
  credits: number
  paid: number
  taxRate: number
  tax: number
  total: number
  rewards: { earned: number; balance: number; redeemed: number } | null
  /* The advert `pickAdvert` (and `pick_bill_advert` in the database) chose for
     this bill, or null. `image_url` and `alt` are the storefront banner's own. */
  advert: {
    title: string; subtitle: string | null; cta: string; accent: string
    image_url?: string | null; alt?: string | null
  } | null
  /* Why there is no advert on this bill, when the reason is the bill's own
     (an overdue balance, a dunning notice) rather than an empty schedule. */
  advertWhy?: string
  paid_already: boolean
  /* Null when the issuing entity has published no way to be reached. The
     section then renders nothing rather than an empty heading, and `suppressed`
     says why — an operator who ticked "Support" wants to know it came out
     blank. */
  support: { phone: string; hours: string; email: string; portal: string; window: string } | null
  howToPay: string
  terms: string[]
  /* What the counterparty quotes back at us. On the slip and in the payment
     instructions, so the two cannot disagree. */
  payRef: string
  /* The currency the document is denominated in, and the mark to print in
     front of each figure.
     
     On the bill rather than on the template, because the template is a layout
     the operator designed and the currency is a fact about the transaction.
     One template renders a rupee bill and a dirham bill; the row decides which.
     A bill of bare numbers is a bill whose amounts mean nothing — the reader
     has to know 757.28 is dirhams and not rupees to know what they owe. */
  currency: string
  currencyMark: string
  /* GST in India, VAT in the UAE and Kenya. The template used to name the tax,
     which made every bill say GST wherever it was raised. */
  taxLabel: string
  /* What the tax authority gave back for this document, already reduced to the
     labels its own jurisdiction uses — an IRN in India, a control unit number
     in Kenya, nothing in the Emirates. Empty is the ordinary answer in two of
     the three markets, and the section renders nothing rather than an empty
     heading when it is.

     Reduced here rather than in the renderer so the PDF and the on-screen
     document cannot print different stamps for one document. */
  clearance: { label: string; value: string; mono?: boolean }[]
  /* Where a reader checks the stamp themselves. Kenya publishes an iTax URL;
     India returns a signed QR and no link. Null in both other cases. */
  verifyUrl: string | null
}

/**
 * Which blocks actually render, given the sections chosen and the bill itself.
 *
 * Not the same question as which sections are ticked. A payment link on a bill
 * that is already settled is an invitation to pay twice; a reward block on a
 * customer with no points is an empty box. The template says what may appear
 * and the document says what does.
 */
export function blocksFor(ids: readonly string[], facts: BillFacts): string[] {
  return ids.filter(id => {
    if (id === 'paylink' && facts.paid_already) return false
    if (id === 'slip' && facts.paid_already) return false
    if (id === 'rewards' && !facts.rewards) return false
    if (id === 'advert' && !facts.advert) return false
    if (id === 'credits' && facts.credits === 0 && facts.paid === 0) return true  // shown at nil on purpose
    if (id === 'payments' && facts.paid === 0) return false
    if (id === 'support' && !facts.support) return false
    if (id === 'terms' && !facts.terms.length) return false
    if (id === 'howtopay' && !facts.howToPay.trim()) return false
    /* Two of the three markets clear nothing, so a locked section with nothing
       to print is the ordinary case rather than a fault. Dropping it here
       means `suppressed` explains the blank instead of the document carrying
       an empty heading. */
    if (id === 'fiscal' && facts.clearance.length === 0) return false
    return true
  })
}

/** Why a ticked section is not on this particular document. */
export function suppressed(ids: readonly string[], facts: BillFacts): { id: string; why: string }[] {
  const showing = new Set(blocksFor(ids, facts))
  const reasons: Record<string, string> = {
    paylink: 'this bill is already paid, and a payment link on a settled bill invites paying twice',
    slip: 'this bill is already paid',
    rewards: 'this customer is not on a rewards programme',
    advert: 'no banner is live for this audience right now',
    payments: 'nothing was paid during this period',
    support: 'the issuing entity has published no support contact — set one under Billing identity',
    terms: 'no terms have been written for the issuing entity',
    howtopay: 'this template carries no remittance instructions',
    fiscal: 'this document was raised in a market that requires no fiscal clearance, or has not been cleared yet',
  }
  if (facts.advertWhy) reasons.advert = facts.advertWhy
  return ids
    .filter(id => !showing.has(id))
    .map(id => ({ id, why: reasons[id] ?? 'it has nothing to show on this bill' }))
}

/**
 * An amount as it is printed on a document.
 *
 * The sign goes outside the currency symbol, because "$-1,893.44" is not how
 * anybody writes money, and a value that rounds to nothing prints as zero
 * rather than as minus zero — "-$0.00" on a bill reads as a defect, which it
 * would be.
 */
/**
 * A figure on a document, without a currency mark.
 *
 * It used to prefix a dollar sign, which was invisible while every document was
 * in dollars and produced "AED$757.28" the moment one was not. The mark belongs
 * to the bill — `BillFacts.currencyMark` — and is put in front by whoever is
 * drawing the line, because only they know whether there is room for it.
 */
export function money(n: number): string {
  const rounded = round2(n)
  const abs = Math.abs(rounded).toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
  return `${rounded < 0 ? '-' : ''}${abs}`
}

/* ------------------------------------------------ global section rules -- */

/* Spec 20. The section catalogue is global; these are the rules the Sections
   tab edits and `guard_invoice_section()` enforces (20261128200000). Each one
   here is the database's rule, so the screen can explain a refusal before it
   is made. */

export const ALL_AUDIENCES: readonly Audience[] = ['consumer', 'enterprise', 'partner']

export const RULE_LABEL: Record<SectionRule, string> = {
  statutory: 'Required by law',
  mandatory: 'Mandatory',
  optional: 'Optional',
}

export const AUDIENCE_LABEL: Record<Audience, string> = {
  consumer: 'Consumer',
  enterprise: 'Enterprise',
  partner: 'Seller',
}

/** The rule, falling back to `locked` where the migration is not applied. */
export function ruleOf(section: Pick<Section, 'locked' | 'rule'>): SectionRule {
  return section.rule ?? (section.locked ? 'statutory' : 'optional')
}

/**
 * Whether a template written for `audience` is one the section's rule applies
 * to. A template for one audience is in scope when the section is offered to
 * it; an 'any' template only when the section is offered to all three, because
 * it may be sent to any of them. So an advert made mandatory for consumers
 * never lands on the regulator format.
 */
export function inScope(audiences: readonly Audience[], audience: Template['audience']): boolean {
  if (audience === 'any') return ALL_AUDIENCES.every(a => audiences.includes(a))
  return audiences.includes(audience)
}

/** Mandatory (not statutory) on a template written for this audience. */
export function mandatoryOn(section: Section, audience: Template['audience']): boolean {
  return ruleOf(section) === 'mandatory' && !section.custom && inScope(section.audiences, audience)
}

/** Statutory or mandatory on a template written for this audience. */
export function requiredOn(section: Section, audience: Template['audience']): boolean {
  return ruleOf(section) === 'statutory' || mandatoryOn(section, audience)
}

function mandatoryReason(section: Section, audience: Template['audience']): string {
  const who = audience === 'any' ? 'every' : `every ${audience}`
  return `${section.label} is mandatory on ${who} template. Make it optional on the Sections tab first.`
}

/** The templates that carry this section. */
export function templatesUsing(
  section: Pick<Section, 'id'>, templates: readonly Template[], chosen: readonly TemplateSection[],
): Template[] {
  const on = new Set(chosen.filter(c => c.section_id === section.id).map(c => c.template_id))
  return templates.filter(t => on.has(t.id))
}

/** The templates in scope for these audiences that lack the section: the ones
    "Add to the N templates" adds it to. Mirrors `bill_section_missing_from`. */
export function templatesLacking(
  section: Pick<Section, 'id'>, audiences: readonly Audience[],
  templates: readonly Template[], chosen: readonly TemplateSection[],
): Template[] {
  const on = new Set(chosen.filter(c => c.section_id === section.id).map(c => c.template_id))
  return templates.filter(t => inScope(audiences, t.audience) && !on.has(t.id))
}

export interface SectionEdit {
  label: string
  note: string
  rule: SectionRule
  audiences: Audience[]
}

export type SectionVerdict =
  | { ok: true; lacking: Template[] }
  | { ok: false; reason: string }

/**
 * Whether an edit to a section can be saved, and which templates would have
 * to take it ("Add to the N templates") when it is made mandatory.
 *
 * Refused, as the database refuses: a statutory section's rule or audiences
 * changing, anything becoming statutory, an empty label or audience list, a
 * custom section made mandatory, and an audience taken away while templates
 * of that audience carry the section (named).
 */
export function checkSectionEdit(
  section: Section, edit: SectionEdit,
  templates: readonly Template[], chosen: readonly TemplateSection[],
): SectionVerdict {
  const was = ruleOf(section)
  if (!edit.label.trim()) {
    return { ok: false, reason: 'A section needs a label. It is what the template editor lists it by.' }
  }
  if (was === 'statutory') {
    if (edit.rule !== 'statutory') {
      return { ok: false, reason: `${section.label} is required by law. Its rule cannot be changed: a tax document without it is not a bill.` }
    }
    const same = edit.audiences.length === section.audiences.length
      && section.audiences.every(a => edit.audiences.includes(a))
    if (!same) {
      return { ok: false, reason: `${section.label} is required by law on every document, so who it is offered to cannot change.` }
    }
    return { ok: true, lacking: [] }
  }
  if (edit.rule === 'statutory') {
    return { ok: false, reason: `${section.label} cannot be made a legal requirement from configuration. Which sections the law requires is fixed in code.` }
  }
  if (!edit.audiences.length) {
    return { ok: false, reason: `${section.label} has to be offered to at least one audience.` }
  }
  if (section.custom && edit.rule === 'mandatory') {
    return { ok: false, reason: 'A section written for one template stays optional.' }
  }
  const gone = section.audiences.filter(a => !edit.audiences.includes(a))
  if (gone.length) {
    const users = templatesUsing(section, templates, chosen)
      .filter(t => t.audience !== 'any' && gone.includes(t.audience as Audience))
    if (users.length) {
      return {
        ok: false,
        reason: `${section.label} cannot stop being offered to ${gone.join(' and ')} while these templates carry it: ${users.map(t => t.name).join(', ')}. Take it off them first.`,
      }
    }
  }
  const lacking = edit.rule === 'mandatory'
    ? templatesLacking(section, edit.audiences, templates, chosen)
    : []
  return { ok: true, lacking }
}

/**
 * The catalogue order with one section moved a place among the built-ins, or
 * null where the database would refuse it (`move_bill_section`): nothing moves
 * past the top blocks, and the summary stays above what follows the total.
 */
export function catalogueMove(
  sections: readonly Section[], id: string, dir: -1 | 1,
): string[] | null {
  const ids = sections.filter(s => !s.custom)
    .sort((a, b) => a.sort_order - b.sort_order).map(s => s.id)
  const i = ids.indexOf(id)
  const j = i + dir
  if (i < 0 || j < 0 || j >= ids.length) return null
  const by = new Map(sections.map(s => [s.id, s]))
  const me = by.get(ids[i])!
  const other = by.get(ids[j])!
  if ((me.anchor === 'top') !== (other.anchor === 'top')) return null
  if ((me.anchor === 'after' && other.id === 'summary') || (other.anchor === 'after' && me.id === 'summary')) return null
  const next = [...ids]
  ;[next[i], next[j]] = [next[j], next[i]]
  return next
}

/* ------------------------------------------------------- adverts on bills -- */

/** One placement of a storefront banner on bills (`bill_adverts`). */
export interface BillAdvert {
  id: string
  banner_id: string
  /* Null: every market. */
  market: string | null
  audience: 'consumer' | 'enterprise'
  starts_on: string
  ends_on: string | null
  /* Higher wins. */
  priority: number
  enabled: boolean
  note: string
  created_by: string | null
  created_on: string | null
  edited_by: string | null
  edited_on: string | null
}

/** What a bill needs from a storefront banner (`operator_banners`). */
export interface AdvertBanner {
  id: string
  name?: string | null
  title: string
  subtitle: string | null
  cta: string
  accent: string | null
  image_url: string | null
  alt: string | null
  status: 'draft' | 'scheduled' | 'live' | 'paused' | 'ended'
  starts_at: string | null
  ends_at: string | null
}

export interface AdvertQuery {
  market: string | null
  audience: Audience
  /* 'YYYY-MM-DD'. */
  on: string
  /* 'bill' or 'invoice' may carry an advert; a dunning or final notice, or
     anything else, never does. */
  kind?: string
  overdue?: boolean
}

/** The kinds of document an advert may print on. Mirrors pick_bill_advert. */
export const ADVERT_KINDS: readonly string[] = ['bill', 'invoice']

/** Whether a banner is running on a date: live or scheduled, inside its own
    window. A paused, ended or draft banner drops out by itself. */
export function bannerRunning(b: AdvertBanner, on: string): boolean {
  if (b.status !== 'live' && b.status !== 'scheduled') return false
  if (b.starts_at && b.starts_at.slice(0, 10) > on) return false
  if (b.ends_at && b.ends_at.slice(0, 10) < on) return false
  return true
}

/** Whether a placement itself covers a date. */
export function placementLive(a: BillAdvert, on: string): boolean {
  return a.enabled && a.starts_on <= on && (!a.ends_on || a.ends_on >= on)
}

/**
 * The advert a bill carries, or null. The TypeScript mirror of
 * `pick_bill_advert` (20261128200000), which is the source of truth: the
 * highest-priority enabled placement live on the date, for the market (or
 * every market) and audience, whose banner is running. Ties go to the
 * placement for the bill's own market, then the latest start, then the id.
 *
 * Never on a dunning or final notice, never on a bill with an overdue
 * balance, never for a seller.
 */
export function pickAdvert(
  q: AdvertQuery, placements: readonly BillAdvert[], banners: readonly AdvertBanner[],
): { placement: BillAdvert; banner: AdvertBanner } | null {
  if (noAdvertBecause(q)) return null
  const by = new Map(banners.map(b => [b.id, b]))
  const live = placements
    .filter(a => a.audience === q.audience
      && (a.market === null || a.market === q.market)
      && placementLive(a, q.on))
    .filter(a => { const b = by.get(a.banner_id); return !!b && bannerRunning(b, q.on) })
    .sort((a, b) =>
      (b.priority - a.priority)
      || (Number(a.market === null) - Number(b.market === null))
      || (a.starts_on < b.starts_on ? 1 : a.starts_on > b.starts_on ? -1 : 0)
      || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
  const placement = live[0]
  return placement ? { placement, banner: by.get(placement.banner_id)! } : null
}

/** Why a bill of this kind carries no advert, when the reason is the bill
    rather than the schedule. Null when it may carry one. */
export function noAdvertBecause(q: AdvertQuery): string | null {
  if (q.overdue) return 'this bill carries an overdue balance, and an offer is never printed beside a debt'
  if (!ADVERT_KINDS.includes((q.kind ?? 'bill').toLowerCase())) return 'a dunning or final notice never carries an offer'
  if (q.audience !== 'consumer' && q.audience !== 'enterprise') return 'a seller statement never carries an offer'
  return null
}

/** The advert as a bill prints it. */
export function advertOnBill(b: AdvertBanner): NonNullable<BillFacts['advert']> {
  return {
    title: b.title, subtitle: b.subtitle ?? null, cta: b.cta, accent: b.accent || '#0D47A1',
    image_url: b.image_url, alt: b.alt,
  }
}

export interface AdvertDraft {
  banner_id: string
  market: string | null
  audience: 'consumer' | 'enterprise' | 'partner'
  starts_on: string
  ends_on: string | null
  /* Null while the field is empty: an empty box is not a priority of 0. */
  priority: number | null
  note: string
}

/** Whether a placement can be saved. Mirrors the table's constraints. */
export function validateAdvert(d: AdvertDraft): Check {
  if (!d.banner_id) return { ok: false, reason: 'Choose the storefront banner the bill prints.' }
  if (d.audience === 'partner') {
    return { ok: false, reason: 'A seller statement never carries an advert: the marketplace pays the seller and does not sell to them on it.' }
  }
  if (!/^\d{4}-\d{2}-\d{2}$/.test(d.starts_on)) return { ok: false, reason: 'A placement needs a start date.' }
  if (d.ends_on && d.ends_on < d.starts_on) return { ok: false, reason: 'The end date is before the start date.' }
  if (d.priority === null || !Number.isInteger(d.priority) || d.priority < 0 || d.priority > 100) {
    return { ok: false, reason: 'Priority is a whole number from 0 to 100. Higher wins.' }
  }
  if (d.audience === 'enterprise') {
    return {
      ok: true,
      note: 'An advertisement on an enterprise or seller document is unusual. A procurement team did not ask to be sold to on an invoice, and some contracts forbid it outright.',
    }
  }
  return { ok: true }
}

/** What a placement is doing on a date, in words. */
export function advertState(
  a: BillAdvert, banner: AdvertBanner | undefined, today: string,
): { label: string; tone: 'success' | 'warning' | 'info' | 'neutral' } {
  if (!a.enabled) return { label: 'Paused', tone: 'warning' }
  if (a.ends_on && a.ends_on < today) return { label: 'Ended', tone: 'neutral' }
  if (a.starts_on > today) return { label: 'Scheduled', tone: 'info' }
  if (!banner || !bannerRunning(banner, today)) return { label: 'Banner not running', tone: 'warning' }
  return { label: 'Running', tone: 'success' }
}

/** A document date ("01 Nov 2026" or ISO) as YYYY-MM-DD, or null. */
export function isoDate(s: string | null | undefined): string | null {
  if (!s) return null
  if (/^\d{4}-\d{2}-\d{2}/.test(s)) return s.slice(0, 10)
  const d = new Date(s)
  if (isNaN(d.getTime())) return null
  const p = (n: number) => String(n).padStart(2, '0')
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}`
}

/**
 * The question asked of `pick_bill_advert` for one document. One function for
 * the issued bill and the operator's preview of it, so the two cannot ask
 * different questions: the document's own market and issue date, and overdue
 * when it is marked overdue or unpaid past its due date.
 */
export function advertQueryFor(
  doc: { market?: string | null; issued?: string | null; due?: string | null; status?: string | null },
  audience: Audience, kind: 'bill' | 'invoice', today: string,
): AdvertQuery {
  const due = isoDate(doc.due)
  return {
    market: doc.market ?? null,
    audience,
    on: isoDate(doc.issued) ?? today,
    kind,
    overdue: doc.status === 'overdue' || (doc.status !== 'paid' && !!due && due < today),
  }
}
