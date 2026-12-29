/* Spec 34: the TM Forum layer the screens and tests use. The mapping, paging,
   filters, hub query, signing and error code live once, in
   supabase/functions/_shared/tmf (no Deno-only imports), and are re-exported
   here so Vitest tests them without Deno. The judgements the screens need
   are below. */
export * from '../../supabase/functions/_shared/tmf/index.ts'

export interface Listener {
  id: string
  application_id: string
  api_id: 'AP-CAT' | 'AP-QUO' | 'AP-PSH'
  environment: 'sandbox' | 'production'
  callback: string
  query: string | null
  owner_kind: 'partner' | 'account' | 'operator'
  partner_id: string | null
  account_id: string | null
  state: 'active' | 'disabled'
  disabled_reason: string | null
  created_at: string
  last_success_at: string | null
  last_failure_at: string | null
  failing_since: string | null
  last_error: string | null
}

export interface OutboxEntry {
  id: number
  hub_id: string
  event_type: string
  resource_kind: string
  resource_id: string
  state: 'pending' | 'sent' | 'failed' | 'dropped'
  attempts: number
  next_attempt_at: string
  last_http_status: number | null
  last_error: string | null
  created_at: string
  sent_at: string | null
}

export interface TokenAttempt {
  id: number
  client_id: string
  ok: boolean
  outcome: string
  attempted_at: string
}

export const TMF_API_LABEL: Record<string, string> = {
  'AP-CAT': 'Product Catalogue (TMF620 v5)',
  'AP-QUO': 'Quotes (TMF648 v4)',
  'AP-PSH': 'Partnerships (TMF668 v4)',
}

/* The TMF versions a business account's application may subscribe to. */
export const ACCOUNT_VERSIONS = ['AP-CAT@5.0.0', 'AP-QUO@4.0.0']

export const ACCOUNT_SCOPES: Record<string, string[]> = {
  'AP-CAT@5.0.0': ['catalogue:read'],
  'AP-QUO@4.0.0': ['quote:read', 'quote:write'],
}

/* What the Listeners table says about one listener: its state word, the last
   delivery, and how many sends have failed for good, with the last error. */
export function listenerSummary(l: Listener, outbox: OutboxEntry[]) {
  const mine = outbox.filter(o => o.hub_id === l.id)
  const failed = mine.filter(o => o.state === 'failed').length
  const lastDelivery = l.last_success_at ?? null
  const status = l.state === 'disabled' ? 'disabled' : l.failing_since ? 'failing' : 'active'
  return { status, failed, lastDelivery, lastError: l.last_error ?? null, pending: mine.filter(o => o.state === 'pending').length }
}

/* Five failures for a client id inside ten minutes lock it (decision 11). */
export function lockouts(attempts: TokenAttempt[], now: Date = new Date()): { client_id: string; failures: number; until: string }[] {
  const windowStart = now.getTime() - 10 * 60_000
  const byClient = new Map<string, TokenAttempt[]>()
  for (const a of attempts) {
    if (a.ok || new Date(a.attempted_at).getTime() <= windowStart) continue
    byClient.set(a.client_id, [...(byClient.get(a.client_id) ?? []), a])
  }
  const out: { client_id: string; failures: number; until: string }[] = []
  for (const [client_id, list] of byClient) {
    if (list.length < 5) continue
    const oldest = Math.min(...list.map(a => new Date(a.attempted_at).getTime()))
    out.push({ client_id, failures: list.length, until: new Date(oldest + 10 * 60_000).toISOString() })
  }
  return out.sort((a, b) => a.client_id.localeCompare(b.client_id))
}

/* A missing table or function before the migration is applied. */
export function isMissing(error: { code?: string; message?: string } | null | undefined): boolean {
  if (!error) return false
  return error.code === '42P01' || error.code === 'PGRST205' || error.code === 'PGRST202' || error.code === '42883'
    || /does not exist|could not find/i.test(error.message ?? '')
}
