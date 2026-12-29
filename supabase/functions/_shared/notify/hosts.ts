/* The hosts each adapter may call, as notify_endpoint_ok says in the
   database: https only, an exact host or a dot-suffix of the provider's
   registered domain. A key is sent nowhere else, so an endpoint changed on
   the console cannot carry it away. */
const EXACT: Record<string, string[]> = {
  twilio: ['api.twilio.com'],
  meta_whatsapp: ['graph.facebook.com'],
  sendgrid: ['api.sendgrid.com'],
  fcm: ['fcm.googleapis.com', 'oauth2.googleapis.com'],
}
const SUFFIX: Record<string, string[]> = { route_mobile: ['rmlconnect.net', 'routemobile.com'] }

export function hostAllowed(adapter: string, endpoint: string | null | undefined): boolean {
  let u: URL
  try { u = new URL(endpoint ?? '') } catch { return false }
  if (u.protocol !== 'https:' || u.username || u.password) return false
  const h = u.hostname.toLowerCase()
  if (adapter === 'ses') return /^email\.[a-z0-9-]+\.amazonaws\.com$/.test(h)
  if (EXACT[adapter]?.includes(h)) return true
  return (SUFFIX[adapter] ?? []).some(d => h === d || h.endsWith('.' + d))
}
