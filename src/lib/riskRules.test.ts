/* Custom risk rules, without a database (spec 22): which comparisons a signal
   takes, how a value is read, the plain-words sentence, and the drawer's checks. */
import { describe, expect, it } from 'vitest'
import {
  COMPARATORS, changeLine, comparatorsFor, parseRuleValue, readRuleForm, rulePreview, ruleValueText,
} from './risk'
import type { RiskSignal, RuleForm } from './risk'

const sig = (over: Partial<RiskSignal>): RiskSignal => ({
  id: 'order_total_usd', applies: 'order', type: 'number', counts: false, label: 'the order total in USD',
  meaning: '', hint: null, sort_order: 1, ...over,
})
const TOTAL = sig({})
const SIM = sig({ id: 'has_sim_line', type: 'boolean', label: 'the order has a SIM or eSIM line' })
const METHOD = sig({ id: 'payment_method', type: 'text', label: 'the payment method' })
const REFUNDS = sig({ id: 'refunds_90d', applies: 'account', counts: true, label: 'refunds requested in 90 days' })
const SIGNALS = [TOTAL, SIM, METHOD, REFUNDS]

const form = (over: Partial<RuleForm>): RuleForm => ({
  applies: 'order', label: 'Big order', signal: 'order_total_usd', comparator: '>=', value: '500', points: '20',
  per_each: false, cap: '', enabled: true, ...over,
})

describe('comparisons a signal takes', () => {
  it('offers at least, more than, at most, less than and is for a number', () => {
    expect(comparatorsFor('number')).toEqual(['>=', '>', '<=', '<', '='])
  })
  it('offers only "is true" for yes or no, and "is" or "is one of" for text', () => {
    expect(comparatorsFor('boolean')).toEqual(['true'])
    expect(comparatorsFor('text')).toEqual(['=', 'in'])
    expect(COMPARATORS.text).not.toContain('>=')
  })
})

describe('reading a value', () => {
  it('reads a number, and refuses an empty or a non-number', () => {
    expect(parseRuleValue('number', '>=', ' 500 ')).toEqual({ ok: true, value: 500 })
    expect(parseRuleValue('number', '>=', '')).toEqual({ ok: false, error: 'Give a number to compare with.' })
    expect(parseRuleValue('number', '>=', 'lots')).toEqual({ ok: false, error: 'The value must be a number.' })
  })
  it('reads text as a trimmed comma list, once each, and "is" takes one', () => {
    expect(parseRuleValue('text', 'in', ' card, wallet ,, card ')).toEqual({ ok: true, value: ['card', 'wallet'] })
    expect(parseRuleValue('text', '=', 'card, wallet').ok).toBe(false)
    expect(parseRuleValue('text', 'in', ' , ')).toEqual({ ok: false, error: 'Give at least one value.' })
  })
  it('takes no value for yes or no, and shows a stored value back for editing', () => {
    expect(parseRuleValue('boolean', 'true', 'anything')).toEqual({ ok: true, value: null })
    expect(ruleValueText(['card', 'wallet'])).toBe('card, wallet')
    expect(ruleValueText(500)).toBe('500')
    expect(ruleValueText(null)).toBe('')
  })
})

describe('the sentence', () => {
  it('says what a number rule adds and when', () => {
    expect(rulePreview({ points: 20, comparator: '>=', value: 500, per_each: false, threshold: null }, TOTAL))
      .toBe('Adds 20 points when the order total in USD is at least 500')
  })
  it('says a negative rule takes points off, and a yes-or-no rule needs no value', () => {
    expect(rulePreview({ points: -1, comparator: 'true', value: null, per_each: false, threshold: null }, SIM))
      .toBe('Takes 1 point off when the order has a SIM or eSIM line')
  })
  it('lists text values', () => {
    expect(rulePreview({ points: 10, comparator: 'in', value: ['card', 'wallet'], per_each: false, threshold: null }, METHOD))
      .toBe('Adds 10 points when the payment method is one of card, wallet')
  })
  it('counts each one, with the cap', () => {
    expect(rulePreview({ points: 10, comparator: '>=', value: 2, per_each: true, threshold: 30 }, REFUNDS))
      .toBe('Adds 10 points for each one of the refunds requested in 90 days, when there are at least 2, 30 points at most')
  })
  it('fills what is missing with an ellipsis', () => {
    expect(rulePreview({ points: null, comparator: '', value: undefined, per_each: false, threshold: null }, TOTAL))
      .toBe('Adds … points when the order total in USD … …')
    expect(rulePreview({ points: 5, comparator: '', value: undefined, per_each: false, threshold: null }, undefined))
      .toBe('Adds 5 points when …')
  })
})

describe('the drawer\'s checks', () => {
  it('reads a good form into a rule', () => {
    expect(readRuleForm(form({}), SIGNALS, [])).toEqual({
      ok: true,
      draft: {
        applies: 'order', label: 'Big order', signal: 'order_total_usd', comparator: '>=', value: 500,
        points: 20, per_each: false, threshold: null, enabled: true,
      },
    })
  })
  it('needs a label no other live rule has', () => {
    expect(readRuleForm(form({ label: '  ' }), SIGNALS, [])).toEqual({ ok: false, error: 'Give the rule a label.' })
    expect(readRuleForm(form({ label: 'big ORDER' }), SIGNALS, ['Big order']))
      .toEqual({ ok: false, error: 'Another order rule is already called big ORDER.' })
  })
  it('refuses a comparison the signal does not take, and a signal of the other kind', () => {
    const r = readRuleForm(form({ signal: 'has_sim_line', comparator: '>=' }), SIGNALS, [])
    expect(r).toEqual({ ok: false, error: 'Choose how to compare the order has a SIM or eSIM line, which is yes or no.' })
    expect(readRuleForm(form({ signal: 'refunds_90d' }), SIGNALS, [])).toEqual({ ok: false, error: 'Choose a signal.' })
  })
  it('checks points as the row does, and a cap only with "for each"', () => {
    expect(readRuleForm(form({ points: '150' }), SIGNALS, [])).toEqual({ ok: false, error: 'Points must be between −50 and 100.' })
    const each = readRuleForm(form({ applies: 'account', signal: 'refunds_90d', value: '1', per_each: true, cap: '30' }), SIGNALS, [])
    expect(each.ok && each.draft.per_each && each.draft.threshold).toBe(30)
    const notCount = readRuleForm(form({ per_each: true, cap: '30' }), SIGNALS, [])
    expect(notCount.ok && [notCount.draft.per_each, notCount.draft.threshold]).toEqual([false, null])
    const capped = (cap: string) =>
      readRuleForm(form({ applies: 'account', signal: 'refunds_90d', value: '1', per_each: true, cap }), SIGNALS, [])
    for (const bad of ['0', '2.5', '10001', 'lots']) {
      expect(capped(bad)).toEqual({ ok: false, error: 'A cap must be a whole number from 1 to 10000.' })
    }
    const top = capped('10000')
    expect(top.ok && top.draft.threshold).toBe(10000)
  })
  it('refuses a signal not recorded yet, unless an edited rule already has it', () => {
    const channel = sig({ id: 'channel', type: 'text', label: 'the channel', available: false })
    const f = form({ signal: 'channel', comparator: '=', value: 'app' })
    expect(readRuleForm(f, [...SIGNALS, channel], []))
      .toEqual({ ok: false, error: 'The channel is not recorded yet, so a rule on it would never fire.' })
    expect(readRuleForm(f, [...SIGNALS, channel], [], 'channel').ok).toBe(true)
  })
})

describe('the change log', () => {
  const c = { rule_id: 'o-c-big', was: null, now: null, by_name: 'Anika' }
  it('says who added, retired and restored a rule, by its label', () => {
    const name = () => 'Big order'
    expect(changeLine({ ...c, field: 'created', now: 'Big order' }, name)).toBe('Anika added Big order')
    expect(changeLine({ ...c, field: 'retired', was: 'false', now: 'true', note: 'Too noisy' }, name)).toBe('Anika retired Big order: Too noisy')
    expect(changeLine({ ...c, field: 'retired', was: 'true', now: 'false' }, name)).toBe('Anika restored Big order')
  })
  it('says what changed from what to what otherwise', () => {
    expect(changeLine({ ...c, field: 'per_each', was: 'false', now: 'true' })).toBe('Anika changed o-c-big per each from false to true')
  })
})
