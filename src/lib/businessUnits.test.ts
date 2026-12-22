import { describe, expect, it } from 'vitest'
import {
  buildTree, treeOrder, isUnder, subtreeIds, effectiveRules, effectivePolicy, minimumNeed, needCovers,
  unitBudget, tighterProblem, moveProblem, addProblem, decideScopeProblem, raiseScopeProblem, scopedCheck,
  unitPolicyFor, tighteningUnits, narrowing, unitsWithoutApprover, rulesSummary, unitRulesImpact, pathLabel, atRoot,
} from './businessUnits'
import type { BusinessUnit, UnitRules } from './businessUnits'
import { canDecide, needFor, policyNoteFor } from './enterprise'
import type { Member, Policy, Requisition } from './enterprise'

/* SmartBuild › South › Karnataka › Hubli depot, and a sibling site. */
const rows = [
  { id: 'R', account_id: 'A', parent_id: null, name: 'SmartBuild', code: null, sort_order: 0 },
  { id: 'S', account_id: 'A', parent_id: 'R', name: 'South', code: null, sort_order: 0 },
  { id: 'K', account_id: 'A', parent_id: 'S', name: 'Karnataka', code: null, sort_order: 0 },
  { id: 'H', account_id: 'A', parent_id: 'K', name: 'Hubli depot', code: null, sort_order: 1 },
  { id: 'B', account_id: 'A', parent_id: 'K', name: 'Belgaum depot', code: null, sort_order: 0 },
  { id: 'N', account_id: 'A', parent_id: 'R', name: 'North', code: null, sort_order: 1 },
]
const units: BusinessUnit[] = buildTree(rows).units
const policy: Policy = {
  account_id: 'A', threshold: 2000, security_signoff: false, duplicate_flag: true, auto_approve_renewals: false,
  self_approve: true, note: '', updated_by: null, updated_on: null,
}
const rule = (unit_id: string, r: Partial<UnitRules>): UnitRules => ({
  unit_id, account_id: 'A', threshold: null, security_signoff: null, self_approve: null, off_contract: null, note: null, ...r,
})
const centres = [
  { id: 'CC-H', unit_id: 'H', name: 'Hubli', cap_quarter: 1000, spent_quarter: 200 },
  { id: 'CC-B', unit_id: 'B', name: 'Belgaum', cap_quarter: 500, spent_quarter: 100 },
  { id: 'CC-K', unit_id: 'K', name: 'Karnataka office', cap_quarter: 250, spent_quarter: 0 },
  { id: 'CC-N', unit_id: 'N', name: 'North', cap_quarter: 999, spent_quarter: 0 },
]
const member = (id: string, unit_id: string, over: Partial<Member> = {}): Member => ({
  id, account_id: 'A', user_id: null, name: id, email: '', title: '', role: 'r', can_raise: true,
  approves_finance: true, approves_it: true, approve_limit: null, cost_centre: null, phone: null, mfa: true,
  status: 'active', sort_order: 0, unit_id, ...over,
})
const req = (over: Partial<Requisition> = {}): Requisition => ({
  id: 'REQ-1', account_id: 'A', raised_by: 'X', raised_on: '2026-12-01', raised_at: '', title: 't', vertical: 'iot',
  cost_centre: 'CC-H', amount: 1500, currency: 'INR', model: 'oneoff', reason: 'r', need: 'finance', policy_note: '',
  state: 'pending', decided_by: null, decided_on: null, decision_note: null, order_ref: null, po_ref: null, sort_order: 0, ...over,
})

describe('the tree', () => {
  it('builds paths and depths, and orders depth first', () => {
    expect(units.find(u => u.id === 'H')).toMatchObject({ path: ['R', 'S', 'K', 'H'], depth: 3 })
    expect(treeOrder(units).map(u => u.id)).toEqual(['R', 'S', 'K', 'B', 'H', 'N'])
    expect(pathLabel(units, 'H')).toBe('SmartBuild › South › Karnataka › Hubli depot')
  })

  it('refuses a loop, a missing parent and a fifth level', () => {
    const t = buildTree([
      ...rows,
      { id: 'X', account_id: 'A', parent_id: 'H', name: 'Too deep', code: null, sort_order: 0 },
      { id: 'L1', account_id: 'A', parent_id: 'L2', name: 'Loop one', code: null, sort_order: 0 },
      { id: 'L2', account_id: 'A', parent_id: 'L1', name: 'Loop two', code: null, sort_order: 0 },
      { id: 'M', account_id: 'A', parent_id: 'gone', name: 'Orphan', code: null, sort_order: 0 },
    ])
    expect(t.units.map(u => u.id)).not.toContain('X')
    expect(t.problems.join(' ')).toMatch(/Too deep is below the fourth level/)
    expect(t.problems.join(' ')).toMatch(/own units/)
    expect(t.problems.join(' ')).toMatch(/does not exist/)
  })

  it('checks a move: a cycle, depth, the root', () => {
    expect(moveProblem(units, 'S', 'H')).toMatch(/loop/)
    expect(moveProblem(units, 'K', 'N')).toBeNull()
    expect(moveProblem(units, 'S', 'N')).toMatch(/past the fourth level/)
    expect(moveProblem(units, 'R', 'N')).toMatch(/stays at the top/)
    expect(addProblem(units, 'H', 'Yard')).toMatch(/fourth level/)
    expect(addProblem(units, 'K', 'hubli DEPOT')).toMatch(/already a unit/)
    expect(addProblem(units, 'K', 'Dharwad')).toBeNull()
  })

  it('answers the subtree test and the scope list', () => {
    expect(isUnder(units, 'H', 'S')).toBe(true)
    expect(isUnder(units, 'H', 'N')).toBe(false)
    expect(isUnder(units, 'S', 'H')).toBe(false)
    expect(subtreeIds(units, 'K').sort()).toEqual(['B', 'H', 'K'])
    expect(atRoot(member('m', 'R'), units)).toBe(true)
    expect(atRoot(member('m', 'K'), units)).toBe(false)
    expect(atRoot(member('m', 'K'), null)).toBe(true)
  })

  it('sums a unit budget from the caps in its subtree', () => {
    expect(unitBudget(centres, units, 'K')).toEqual({ cap: 1750, spent: 300, count: 3 })
    expect(unitBudget(centres, units, 'H')).toEqual({ cap: 1000, spent: 200, count: 1 })
  })
})

describe('effective rules', () => {
  const rules = [
    rule('S', { security_signoff: true, off_contract: 'reason' }),
    rule('K', { threshold: 1000, self_approve: false, off_contract: 'approval' }),
    rule('H', { threshold: 3000, off_contract: 'allow' }),
  ]

  it('takes the lowest threshold, ignores a higher one, and names who set it', () => {
    const e = effectiveRules('H', units, rules, policy, 'allow')
    expect(e.threshold).toBe(1000)
    expect(e.threshold_set_by).toBe('K')
    expect(effectiveRules('S', units, rules, policy, 'allow')).toMatchObject({ threshold: 2000, threshold_set_by: 'account' })
  })

  it('turns security sign-off on below where it is set', () => {
    expect(effectiveRules('H', units, rules, policy, 'allow')).toMatchObject({ security_signoff: true, security_set_by: 'S' })
    expect(effectiveRules('N', units, rules, policy, 'allow')).toMatchObject({ security_signoff: false, security_set_by: 'account' })
  })

  it('turns self-approval off and never on', () => {
    expect(effectiveRules('B', units, rules, policy, 'allow')).toMatchObject({ self_approve: false, self_approve_set_by: 'K' })
    const off = { ...policy, self_approve: false }
    expect(effectiveRules('B', units, [rule('K', { self_approve: true })], off, 'allow')).toMatchObject({ self_approve: false, self_approve_set_by: 'account' })
  })

  it('takes the strictest off-contract rule on the path', () => {
    expect(effectiveRules('H', units, rules, policy, 'allow')).toMatchObject({ off_contract: 'approval', off_contract_set_by: 'K' })
    expect(effectiveRules('S', units, rules, policy, 'allow')).toMatchObject({ off_contract: 'reason', off_contract_set_by: 'S' })
    expect(effectiveRules('S', units, rules, policy, 'approval')).toMatchObject({ off_contract: 'approval', off_contract_set_by: 'account' })
  })

  it('judges need at the panel’s rounding, the same fixture as need_minimum', () => {
    const fixture: [number, string, number | null, boolean, string][] = [
      [1000, 'iot', 1000, false, 'finance'],
      [999.995, 'iot', 1000, false, 'finance'],
      [999.99, 'iot', 1000, false, 'none'],
      [10, 'security', 1000, true, 'it'],
      [1000, 'security', 1000, true, 'both'],
      [5000, 'iot', null, false, 'none'],
    ]
    for (const [amount, vertical, threshold, security, want] of fixture) {
      expect(minimumNeed(amount, vertical, threshold, security)).toBe(want)
    }
    expect(needCovers('both', 'finance')).toBe(true)
    expect(needCovers('it', 'finance')).toBe(false)
    expect(needCovers('none', 'none')).toBe(true)
  })

  it('feeds needFor and policyNoteFor, naming the unit that tightened the threshold', () => {
    const scoped = unitPolicyFor(policy, 'allow', units, rules, centres, 'CC-H')
    expect(scoped.policy.threshold).toBe(1000)
    expect(scoped.rule).toBe('approval')
    expect(scoped.setFor.threshold).toBe('Karnataka')
    const need = needFor({ amount: 1500, vertical: 'iot' }, scoped.policy)
    expect(need).toBe('finance')
    expect(policyNoteFor(need, 1500, scoped.policy, 'INR', null, (n, c) => `${c} ${n}`, false, scoped.setFor))
      .toBe('At or above the INR 1000 threshold set for Karnataka — finance approval required')
    expect(policyNoteFor('finance', 2500, policy, 'INR', null, (n, c) => `${c} ${n}`))
      .toBe('At or above the INR 2000 threshold — finance approval required')
  })

  it('is the account’s policy exactly without units', () => {
    expect(unitPolicyFor(policy, 'reason', null, [], centres, 'CC-H')).toEqual({ policy, rule: 'reason', unit: null, setFor: {} })
    expect(effectivePolicy(policy, effectiveRules('R', units, [], policy, 'allow'))).toEqual(policy)
  })

  it('offers only tighter values in the editor', () => {
    const inherited = effectiveRules('K', units, rules, policy, 'allow')
    const fmt = (n: number) => `₹${n}`
    expect(tighterProblem('threshold', 1500, inherited, fmt)).toMatch(/above the ₹1000 this unit already inherits/)
    expect(tighterProblem('threshold', 800, inherited, fmt)).toBeNull()
    expect(tighterProblem('off_contract', 'reason', inherited, fmt)).toMatch(/stricter/)
    expect(tighterProblem('self_approve', true, inherited, fmt)).toMatch(/only turn self-approval off/)
    expect(tighterProblem('threshold', null, inherited, fmt)).toBeNull()
  })

  it('counts the units that tighten, and summarises a row', () => {
    expect(tighteningUnits(rules, policy, 'allow')).toEqual({ approval: 2, offContract: 2 })
    expect(rulesSummary(undefined, String)).toBe('as account')
    expect(rulesSummary(rules[1], n => `₹${n}`)).toBe('threshold ₹1000 · no self-approval · off price book: approval')
  })

  it('says what a rules change does to pending requisitions', () => {
    const before = effectiveRules('H', units, [], policy, 'allow')
    const after = effectiveRules('H', units, [rule('H', { threshold: 1000 })], policy, 'allow')
    const out = unitRulesImpact(before, after, [{ amount: 1500, vertical: 'iot', raised_by: 'x', need: 'none' }], 'Hubli depot')
    expect(out[0]).toBe('1 of the 1 pending requisitions in Hubli depot and below would need finance approval, against 0 today.')
    expect(out.at(-1)).toMatch(/keep what they needed on the day/)
  })
})

describe('who may decide and raise', () => {
  it('refuses a sibling approver in a sentence, before anything else', () => {
    const sibling = member('A2', 'B')
    const reason = decideScopeProblem(req(), sibling, units, centres)
    expect(reason).toBe('REQ-1 is for Hubli depot, which is outside Belgaum depot — your approvals cover Belgaum depot and the units below it.')
    const check = scopedCheck(reason, () => canDecide(req(), sibling, policy))
    expect(check).toEqual({ ok: false, reason })
  })

  it('lets the parent and the root decide', () => {
    expect(decideScopeProblem(req(), member('Q', 'K'), units, centres)).toBeNull()
    expect(decideScopeProblem(req(), member('P', 'R'), units, centres)).toBeNull()
    expect(scopedCheck(null, () => canDecide(req(), member('P', 'R'), policy)).ok).toBe(true)
  })

  it('uses the unit’s self-approval: the raiser cannot sign where it is off', () => {
    const scoped = unitPolicyFor(policy, 'allow', units, [rule('K', { self_approve: false })], centres, 'CC-H')
    const me = member('X', 'K')
    expect(canDecide(req({ raised_by: 'X' }), me, policy).ok).toBe(true)
    expect(canDecide(req({ raised_by: 'X' }), me, scoped.policy)).toMatchObject({ ok: false })
  })

  it('refuses a raise outside scope, and one with no cost centre below the root', () => {
    expect(raiseScopeProblem('CC-N', member('B', 'H'), units, centres)).toBe('North is outside Hubli depot — you raise for Hubli depot and the units below it.')
    expect(raiseScopeProblem(null, member('B', 'H'), units, centres)).toMatch(/no cost centre/)
    expect(raiseScopeProblem('CC-H', member('B', 'H'), units, centres)).toBeNull()
    expect(raiseScopeProblem(null, member('P', 'R'), units, centres)).toBeNull()
    expect(raiseScopeProblem('CC-N', member('B', 'H'), null, centres)).toBeNull()
  })
})

describe('moving people, and the operator warning', () => {
  it('counts what a person stops seeing', () => {
    const reqs = [
      { cost_centre: 'CC-B', raised_by: 'z' }, { cost_centre: 'CC-H', raised_by: 'z' },
      { cost_centre: 'CC-B', raised_by: 'anita' }, { cost_centre: 'CC-N', raised_by: 'z' },
    ]
    const orders = [{ cost_centre: 'CC-B', ordered_by: null }, { cost_centre: 'CC-H', ordered_by: 'z' }]
    expect(narrowing({ id: 'anita', unit_id: 'K' }, 'H', units, centres, reqs, orders)).toEqual({ requisitions: 1, orders: 1 })
    expect(narrowing({ id: 'anita', unit_id: 'H' }, 'K', units, centres, reqs, orders)).toEqual({ requisitions: 0, orders: 0 })
  })

  it('names units with cost centres and no approver of their own', () => {
    const people = [
      { unit_id: 'R', status: 'active' as const, approves_finance: true, approves_it: true },
      { unit_id: 'K', status: 'active' as const, approves_finance: true, approves_it: false },
    ]
    expect(unitsWithoutApprover(units, centres, people).map(u => u.id)).toEqual(['N'])
  })
})
