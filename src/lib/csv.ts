/**
 * One CSV cell, safe to open in a spreadsheet (spec 38 part 9, SEC-29).
 *
 * Sellers and buyers write some of what is exported (a product name, a line
 * description, a cost centre). A cell that starts with `=`, `+`, `-`, `@`, a
 * tab or a carriage return is read by Excel, Sheets and LibreOffice as a
 * formula, which can run a command or send the sheet's contents away. Such a
 * cell gets a leading `'`, which those programs show as text.
 *
 * A plain number (`-12.50`, a refund or a credit) is left alone: it cannot be
 * a formula, and prefixing it would turn every negative amount into text.
 *
 * Then the usual quoting: a cell with a quote, comma, CR or LF is quoted and
 * its quotes doubled. Pure.
 */
const FORMULA = /^[=+\-@\t\r]/
const PLAIN_NUMBER = /^-?\d+(\.\d+)?$/

export function csvCell(value: string): string {
  let c = value
  if (FORMULA.test(c) && !PLAIN_NUMBER.test(c)) c = `'${c}`
  return /[",\r\n]/.test(c) ? `"${c.replace(/"/g, '""')}"` : c
}

export function csvRows(rows: readonly (readonly string[])[]): string {
  return rows.map(r => r.map(csvCell).join(',')).join('\n')
}
