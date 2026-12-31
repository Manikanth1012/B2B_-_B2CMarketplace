/* What a role may do, the way the database decides it (spec 38 part 5).
 *
 * `has_capability(capability, level)` in 20261229100000 is the rule: a
 * signed-in operator whose role holds the capability at the level or above,
 * none < read < scoped < full. A level that is not one of the four is never
 * met. The screens use the same ranks so that an action the server will refuse
 * is shown disabled with the reason, rather than offered and then refused.
 * The server still decides: this only says so sooner.
 */
import type { OperatorView } from '../types/view'
import type { Capabilities } from './operatorAccess'

export type Level = 'none' | 'read' | 'scoped' | 'full'

const RANK: Record<Level, number> = { none: 0, read: 1, scoped: 2, full: 3 }

/** The rank of a level, or null for anything that is not a level. */
export function rankOf(level: unknown): number | null {
  return typeof level === 'string' && level in RANK ? RANK[level as Level] : null
}

/**
 * Whether a role holding `held` meets `needed`. Mirrors has_capability: an
 * unknown held level counts as none, an unknown needed level is never met,
 * and `none` is always met.
 */
export function meets(held: unknown, needed: unknown): boolean {
  const want = rankOf(needed ?? 'full')
  if (want === null) return false
  return (rankOf(held) ?? 0) >= want
}

/** Whether a role's capabilities meet `capability` at `level`. No role (not
    an operator) meets nothing, as has_capability answers false for them. */
export function can(caps: Capabilities | null | undefined, capability: string, level: Level = 'full'): boolean {
  if (!caps) return false
  return meets(caps[capability], level)
}

export interface Need { capability: string; level: Level; label: string }

/**
 * What changing something on each operator screen needs. These follow the
 * write map in operator_write_capability (20261231400000) for the tables the
 * screen writes, and the definer functions it calls. A screen absent here
 * writes nothing an operator role is checked for (the dashboard, reports,
 * the audit trail, or the operator's own details).
 */
export const SCREEN_NEEDS: Partial<Record<OperatorView, Need>> = {
  'op-onboarding':     { capability: 'onboarding', level: 'full', label: 'Onboarding' },
  'op-accounts':       { capability: 'onboarding', level: 'full', label: 'Onboarding' },
  'op-partners':       { capability: 'onboarding', level: 'full', label: 'Onboarding' },
  'op-catalogue':      { capability: 'catalogue', level: 'full', label: 'Catalogue' },
  'op-orders':         { capability: 'support', level: 'full', label: 'Support' },
  'op-baskets':        { capability: 'catalogue', level: 'full', label: 'Catalogue' },
  'op-inventory':      { capability: 'inventory', level: 'full', label: 'Inventory' },
  'op-numbers':        { capability: 'inventory', level: 'full', label: 'Inventory' },
  'op-refunds':        { capability: 'billing', level: 'full', label: 'Billing' },
  'op-rewards':        { capability: 'promotions', level: 'full', label: 'Promotions' },
  'op-settlement':     { capability: 'settlement', level: 'full', label: 'Settlement' },
  'op-revshare':       { capability: 'settlement', level: 'full', label: 'Settlement' },
  'op-credit':         { capability: 'billing', level: 'full', label: 'Billing' },
  'op-dunning':        { capability: 'dunning', level: 'full', label: 'Dunning' },
  'op-wallets':        { capability: 'billing', level: 'full', label: 'Billing' },
  'op-financing':      { capability: 'integrations', level: 'full', label: 'Integrations' },
  'op-notes':          { capability: 'settlement', level: 'full', label: 'Settlement' },
  'op-ledger':         { capability: 'ledger', level: 'full', label: 'Ledger' },
  'op-billtemplates':  { capability: 'billing', level: 'full', label: 'Billing' },
  'op-markets':        { capability: 'mor', level: 'full', label: 'Merchant of record' },
  'op-tickets':        { capability: 'tickets', level: 'full', label: 'Ticket actions' },
  'op-enquiries':      { capability: 'support', level: 'full', label: 'Support' },
  'op-disputes':       { capability: 'billing', level: 'full', label: 'Billing' },
  'op-contracts':      { capability: 'billing', level: 'full', label: 'Billing' },
  'op-pricebooks':     { capability: 'catalogue', level: 'full', label: 'Catalogue' },
  'op-developer':      { capability: 'developer_portal', level: 'full', label: 'Developer portal' },
  'op-promotions':     { capability: 'promotions', level: 'full', label: 'Promotions' },
  'op-banners':        { capability: 'banners', level: 'full', label: 'Banners' },
  'op-notifications':  { capability: 'integrations', level: 'full', label: 'Integrations' },
  'op-channels':       { capability: 'integrations', level: 'full', label: 'Integrations' },
  'op-shelves':        { capability: 'listings', level: 'full', label: 'Seller listings' },
  'op-reviews':        { capability: 'catalogue', level: 'full', label: 'Catalogue' },
  'op-feedback':       { capability: 'support', level: 'full', label: 'Support' },
  'op-roles':          { capability: 'access', level: 'full', label: 'Access' },
  'op-kb':             { capability: 'support', level: 'full', label: 'Support' },
}

/** "Changes here need Settlement in full." */
export function needLine(n: Need): string {
  return `Changes here need ${n.label} ${n.level === 'full' ? 'in full' : `at ${n.level}`}.`
}
