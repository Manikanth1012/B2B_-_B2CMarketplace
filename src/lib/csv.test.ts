import { describe, it, expect } from 'vitest'
import { csvCell, csvRows } from './csv'
import { toCsv } from './ledger'

/* Spec 38 part 9, SEC-29: no exported cell is run as a formula. */
describe('csvCell', () => {
  it.each([
    ['=HYPERLINK("https://evil.test","x")', `"'=HYPERLINK(""https://evil.test"",""x"")"`],
    ['+cmd|/C calc!A0', "'+cmd|/C calc!A0"],
    ['-2+3', "'-2+3"],
    ['@SUM(A1:A9)', "'@SUM(A1:A9)"],
    ['\tTAB', "'\tTAB"],
    ['\r=1', `"'\r=1"`],
    ['-', "'-"],
  ])('neutralises %j', (input, out) => {
    expect(csvCell(input)).toBe(out)
  })

  it.each(['-12.50', '-3', '0', '199.00', 'Nimbus Sensors', 'a=b', ''])('leaves %j alone', (v) => {
    expect(csvCell(v)).toBe(v)
  })

  it('still quotes commas, quotes and line breaks', () => {
    expect(csvCell('b,c')).toBe('"b,c"')
    expect(csvCell('say "hi"')).toBe('"say ""hi"""')
    expect(csvCell('two\nlines')).toBe('"two\nlines"')
  })
})

describe('toCsv and csvRows', () => {
  it('neutralise every cell of every row', () => {
    expect(toCsv([['Name', 'Amount'], ['=1+1', '-5.00']])).toBe("Name,Amount\n'=1+1,-5.00")
    expect(csvRows([['@x', 'ok']])).toBe("'@x,ok")
  })
})
