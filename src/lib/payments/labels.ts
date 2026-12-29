/* Payment labels (spec 38, SEC-30) and the PAN-shaped guard (SEC-13).

   The server builds the label it stores (`payment_instrument_label` in
   20261229200000); these are the same rules, for what the page shows before
   the server's label arrives. labels.test.ts pins both to one table. */

/** Twelve or more digits in a row: the shape of a card number. The same
    pattern as the database's check constraints (`!~ '[0-9]{12,}'`). */
export const PAN_SHAPED = /[0-9]{12,}/

export function looksLikePan(s: string | null | undefined): boolean {
  return PAN_SHAPED.test(s ?? '')
}

/** "priya@okhdfcbank" as "pri…@okhdfcbank": enough to recognise, not to reuse. */
export function maskUpi(vpa: string | null | undefined): string {
  const v = (vpa ?? '').trim()
  if (!v.includes('@')) return '…'
  const parts = v.split('@')
  return `${parts[0].slice(0, 3)}…@${parts[1] ?? ''}`
}

/** "0722 000 123" as "•••• 0123". */
export function maskMsisdn(n: string | null | undefined): string {
  const d = (n ?? '').replace(/\D/g, '')
  return d.length < 4 ? '••••' : `•••• ${d.slice(-4)}`
}

export interface LabelParts {
  brand?: string | null
  last4?: string | null
  /* The UPI ID, the mobile number or the bank's name, depending on the rail. */
  handle?: string | null
}

const four = (s: string | null | undefined) => /^[0-9]{4}$/.test(s ?? '')

/** The instrument label, as `payment_instrument_label(kind, label, brand, last4, handle)`. */
export function instrumentLabelFor(kind: string, methodLabel: string | null, p: LabelParts): string {
  const handle = p.handle ?? null
  let out: string
  switch (kind) {
    case 'card': out = four(p.last4) ? `card ending ${p.last4}` : 'card'; break
    case 'emi': out = four(p.last4) ? `EMI on the card ending ${p.last4}` : 'EMI'; break
    case 'upi': out = `UPI ${maskUpi(handle)}`; break
    case 'mobile_money': out = `M-Pesa ${maskMsisdn(handle)}`; break
    case 'netbanking': out = `${(handle ?? '').trim() || 'your bank'} net banking`; break
    case 'bank_transfer': out = four(p.last4) ? `bank transfer from ${p.last4}` : 'bank transfer'; break
    case 'mobile_wallet': out = `${(p.brand ?? '').trim() || (methodLabel ?? 'mobile')} wallet ${maskMsisdn(handle)}`; break
    case 'carrier_billing': out = `the Aventa bill for ${maskMsisdn(handle)}`; break
    case 'bnpl': out = `instalments on ${maskMsisdn(handle)}`; break
    case 'financing': out = 'a device plan with the financier'; break
    default: out = (methodLabel ?? '').trim() || 'the provider'
  }
  return out.replace(/[0-9]{12,}/g, '••••')
}
