import { describe, expect, it } from 'vitest'
import {
  linesFromOrder, linesFromRequisition, lineProblems, nameProblem, copyName, addSummary, addProductToLines, MAX_QUANTITY,
} from './reorderLists'
import type { AddResult } from './reorderLists'

describe('a list built from an order', () => {
  it('puts a product ordered twice on once, with both quantities, and carries the cost centre', () => {
    const r = linesFromOrder([
      { product_id: 'A', quantity: 2 }, { product_id: 'B', quantity: 5 }, { product_id: 'A', quantity: 3 },
    ], 'CC-1')
    expect(r.lines).toEqual([
      { product_id: 'A', quantity: 5, cost_centre: 'CC-1', note: null },
      { product_id: 'B', quantity: 5, cost_centre: 'CC-1', note: null },
    ])
    expect(r.leftOut).toBe(0)
  })

  it('leaves bundle parts off and says how many', () => {
    const r = linesFromOrder([
      { product_id: 'A', quantity: 1 }, { product_id: 'P1', quantity: 1, bundle_selection_id: 'S1' },
      { product_id: 'P2', quantity: 1, bundle_selection_id: 'S1' },
    ])
    expect(r.lines.map(l => l.product_id)).toEqual(['A'])
    expect(r.leftOut).toBe(2)
  })

  it('drops lines with no product or no quantity, and caps a quantity at the maximum', () => {
    const r = linesFromOrder([{ product_id: null, quantity: 1 }, { product_id: 'A', quantity: 0 }, { product_id: 'B', quantity: 999999 }])
    expect(r.lines).toEqual([{ product_id: 'B', quantity: MAX_QUANTITY, cost_centre: null, note: null }])
  })
})

describe('a list built from a requisition', () => {
  it('uses the requisition\'s cost centre on every line', () => {
    expect(linesFromRequisition([{ product_id: 'A', quantity: 4 }], 'CC-9').lines).toEqual([
      { product_id: 'A', quantity: 4, cost_centre: 'CC-9', note: null },
    ])
  })
  it('leaves bundle parts off, as an order does, and says how many', () => {
    const r = linesFromRequisition([
      { product_id: 'A', quantity: 1 }, { product_id: 'P1', quantity: 1, bundle_selection_id: 'S1' },
    ], null)
    expect(r.lines.map(l => l.product_id)).toEqual(['A'])
    expect(r.leftOut).toBe(1)
  })
})

describe('line validation', () => {
  const l = (product_id: string, quantity: number, note: string | null = null) => ({ product_id, quantity, cost_centre: null, note })
  it('accepts whole quantities of at least one', () => {
    expect(lineProblems([l('A', 1), l('B', MAX_QUANTITY)])).toEqual([])
  })
  it('refuses zero, fractions, huge quantities, repeats and long notes, naming the product', () => {
    const names: Record<string, string> = { A: 'Gateway', B: 'SIM pack' }
    const out = lineProblems([l('A', 0), l('B', 1.5), l('A', 2), l('B', 3, 'x'.repeat(201))], id => names[id] ?? id)
    expect(out.map(p => p.problem)).toEqual([
      'Ask for a whole number of Gateway, at least one and at most 100000.',
      'Ask for a whole number of SIM pack, at least one and at most 100000.',
      'Gateway is on the list twice. Put it on once, with the quantity you want.',
      'SIM pack is on the list twice. Put it on once, with the quantity you want.',
      'A note is at most 200 characters (SIM pack).',
    ])
    expect(lineProblems([l('A', MAX_QUANTITY + 1)])).toHaveLength(1)
  })
  it('refuses more than 200 lines', () => {
    const many = Array.from({ length: 201 }, (_, i) => l(`P${i}`, 1))
    expect(lineProblems(many).some(p => p.index === -1)).toBe(true)
  })
})

describe('names', () => {
  const others = [{ id: '1', name: 'Site consumables' }]
  it('is unique within the account, ignoring case, but a list may keep its own name', () => {
    expect(nameProblem('site CONSUMABLES', others)).toMatch(/already have a list called/)
    expect(nameProblem('Site consumables', others, '1')).toBeNull()
    expect(nameProblem('  ', others)).toMatch(/1 to 80/)
  })
  it('numbers copies until the name is free', () => {
    expect(copyName('Site consumables', [])).toBe('Site consumables (copy)')
    expect(copyName('Site consumables', [{ name: 'Site consumables (copy)' }])).toBe('Site consumables (copy 2)')
  })
})

describe('putting a product on a list', () => {
  it('adds a line, or adds to the quantity of one already there', () => {
    const one = addProductToLines([], 'A', 3)
    expect(one).toEqual([{ product_id: 'A', quantity: 3, cost_centre: null, note: null }])
    expect(addProductToLines(one, 'A', 2)[0].quantity).toBe(5)
  })
})

describe('what Add to requisition says', () => {
  const r = (over: Partial<AddResult>): AddResult => ({ added: [], skipped: [], capped: [], flagged: [], currency: 'INR', cost_centres: [], cost_centre: null, ...over })
  it('names every skipped line with its reason', () => {
    const s = addSummary('Monthly', r({
      added: [{ product_id: 'A', name: 'Gateway', quantity: 2 }],
      skipped: [{ product_id: 'B', name: 'Old SIM', reason: 'It is retired.' }],
    }))
    expect(s).toContain('Added 1 line from Monthly')
    expect(s).toContain('Left out: Old SIM (It is retired)')
  })
  it('says plainly when nothing could be added', () => {
    expect(addSummary('Monthly', r({}))).toBe('Nothing from Monthly could be added to your requisition.')
  })
  it('names a line held at the requisition ceiling', () => {
    expect(addSummary('M', r({ added: [{ product_id: 'A', name: 'Gloves', quantity: 5 }], capped: [{ product_id: 'A', name: 'Gloves', quantity: 100000 }] })))
      .toContain('Held at 100,000, the most a requisition takes: Gloves.')
  })
  it('mentions a stock flag', () => {
    expect(addSummary('M', r({ added: [{ product_id: 'A', name: 'G', quantity: 5 }], flagged: [{ product_id: 'A', name: 'G', note: 'Only 3 left' }] })))
      .toContain('Check stock: G, Only 3 left')
  })
})
