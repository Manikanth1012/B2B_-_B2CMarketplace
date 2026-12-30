/* Password rules, pure. No React and no Supabase, so the policy can be tested
   without a network — and so there is one place that decides what "strong enough"
   means rather than a chain of ifs inside a modal. */

/* The seeded demo accounts are *shared*: every visitor to the demo signs in as
   the same Priya, so one person changing her password locks everybody else out,
   the integration suite included. The change is refused for those accounts, and
   the refusal says why. Everything else about the flow is real.

   Always on, whatever VITE_DEMO_LOGINS says (spec 38 part 9, fix I5): a hosted
   demo built without the flag still has the seeded accounts and their
   published passwords. The addresses are not secret, but they are kept here as
   FNV-1a hashes so a production bundle names no demo account (`check:demo`).
   `src/demo/accounts.ts` holds the addresses, and a test keeps the two in step. */
const DEMO_ACCOUNT_HASHES: ReadonlySet<string> = new Set([
  '7927fed0', '4254add7', '38e09a29', '8614c7fe', '1f180a41', '34becc06', '5a65c3d0',
])

/** FNV-1a, 32 bits, over the UTF-8 bytes, as 8 hex digits. Not for secrets: a lookup key. */
export function fnv1a32(text: string): string {
  let h = 0x811c9dc5
  for (const c of new TextEncoder().encode(text)) {
    h ^= c
    h = Math.imul(h, 0x01000193) >>> 0
  }
  return h.toString(16).padStart(8, '0')
}

/** `accounts` (plain addresses) is for the tests; by default the hashes decide. */
export function isDemoAccount(email: string, accounts?: ReadonlySet<string>): boolean {
  const e = email.trim().toLowerCase()
  return accounts ? accounts.has(e) : DEMO_ACCOUNT_HASHES.has(fnv1a32(e))
}

export interface PasswordCheck {
  ok: boolean
  reason?: string
}

/* Twelve, not eight. The prototype documents a 12-character minimum and the account
   holds payment methods and an order history. Length beats composition rules for
   real-world strength, so there is no "must contain a symbol" here — a long
   passphrase should pass. */
export const MIN_LENGTH = 12

export function checkNewPassword(
  current: string,
  next: string,
  confirm: string,
): PasswordCheck {
  if (!current) return { ok: false, reason: 'Enter your current password.' }
  if (next.length < MIN_LENGTH) {
    return { ok: false, reason: `New password must be at least ${MIN_LENGTH} characters.` }
  }
  if (next !== confirm) return { ok: false, reason: 'The two new passwords do not match.' }
  if (next === current) {
    return { ok: false, reason: 'New password must be different from the current one.' }
  }
  return { ok: true }
}

/** A rough strength read for the meter. Deliberately about length and variety rather
    than a score anyone should trust — it guides, it does not gate. */
export function strengthOf(password: string): { level: 0 | 1 | 2 | 3; label: string } {
  if (password.length === 0) return { level: 0, label: '' }
  const variety =
    (/[a-z]/.test(password) ? 1 : 0) +
    (/[A-Z]/.test(password) ? 1 : 0) +
    (/[0-9]/.test(password) ? 1 : 0) +
    (/[^a-zA-Z0-9]/.test(password) ? 1 : 0)

  if (password.length < MIN_LENGTH) return { level: 1, label: 'Too short' }
  if (password.length >= 20 || variety >= 3) return { level: 3, label: 'Strong' }
  return { level: 2, label: 'Fair' }
}

/** Is this something we can send a reset link to? Deliberately loose — the server
    decides whether the account exists, and we never say. */
export function looksLikeEmail(value: string): boolean {
  const v = value.trim()
  return v.length > 3 && v.includes('@') && !v.startsWith('@') && !v.endsWith('@')
}

/* Whatever happens, the reset screen says the same thing. Confirming which addresses
   have accounts is an enumeration weakness, and it is the message a real service
   shows for exactly that reason. */
export const RESET_SENT_MESSAGE =
  'If an account exists for that address, a reset link is on its way. Check your inbox and spam folder.'
