/* SMS segments by encoding, the same rule as notify_sms_segments in the
   database: GSM-7 at 160 and 153 (an extension character counts twice); any
   character outside GSM-7 makes the message UCS-2 at 70 and 67, counted in
   UTF-16 units. */

const BASIC = '@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&\'()*+,-./0123456789:;<=>?'
  + '¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà'
const EXT = '^{}\\[~]|€\f'

export function isGsm7(text: string): boolean {
  for (const c of text) if (!BASIC.includes(c) && !EXT.includes(c)) return false
  return true
}

export function smsSegments(text: string): { encoding: 'GSM-7' | 'UCS-2'; units: number; segments: number } {
  if (!text) return { encoding: 'GSM-7', units: 0, segments: 1 }
  if (!isGsm7(text)) {
    const units = text.length // UTF-16 code units: an emoji is two
    return { encoding: 'UCS-2', units, segments: units <= 70 ? 1 : Math.ceil(units / 67) }
  }
  let septets = 0
  for (const c of text) septets += EXT.includes(c) ? 2 : 1
  return { encoding: 'GSM-7', units: septets, segments: septets <= 160 ? 1 : Math.ceil(septets / 153) }
}

/** An ISO time, or undefined when the provider sent something that is not one. */
export function isoOrUndefined(v: string | number | undefined | null, unixSeconds = false): string | undefined {
  if (v === undefined || v === null || v === '') return undefined
  const d = unixSeconds ? new Date(Number(v) * 1000) : new Date(v)
  return Number.isNaN(d.getTime()) ? undefined : d.toISOString()
}
