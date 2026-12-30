/* Spec 34: what the TM Forum screens read and write. RLS decides every row;
   each write is a database function. Before the migration the tables are
   missing, and every loader answers `available: false` instead of failing. */
import { supabase } from './supabase'
import { isMissing } from './tmf'
import { refusedByBrowser } from './endpoints'
import type { Listener, OutboxEntry, TokenAttempt } from './tmf'
import { loadPublishedApis, selectApplications } from './devPortalRepo'
import type { Application, Credential, Subscription, Version, Environment } from './devPortal'

export type Outcome<T> = { ok: true; data: T } | { ok: false; reason: string }

async function callFn<T>(name: string, args: Record<string, unknown>): Promise<Outcome<T>> {
  const { data, error } = await supabase.rpc(name, args)
  if (error) return { ok: false, reason: error.message.replace(/^.*?:\s*/, '') }
  return { ok: true, data: data as T }
}

export interface ListenerView {
  available: boolean
  listeners: Listener[]
  outbox: OutboxEntry[]
  loadError?: string
}

const NOT_YET: ListenerView = { available: false, listeners: [], outbox: [] }

/* The caller's own listeners (RLS), and recent deliveries to them. */
export async function loadListeners(): Promise<ListenerView> {
  const hubs = await supabase.from('tmf_hubs')
    .select('id, application_id, api_id, environment, callback, query, owner_kind, partner_id, account_id, state, disabled_reason, created_at, last_success_at, last_failure_at, failing_since, last_error')
    .order('created_at', { ascending: false })
  if (hubs.error) return isMissing(hubs.error) ? NOT_YET : { ...NOT_YET, available: true, loadError: hubs.error.message }
  const outbox = await supabase.from('tmf_outbox')
    .select('id, hub_id, event_type, resource_kind, resource_id, state, attempts, next_attempt_at, last_http_status, last_error, created_at, sent_at')
    .in('state', ['pending', 'failed', 'dropped']).order('id', { ascending: false }).limit(500)
  return {
    available: true,
    listeners: (hubs.data ?? []) as Listener[],
    outbox: (outbox.data ?? []) as OutboxEntry[],
    loadError: outbox.error?.message,
  }
}

export const deleteListener = (hubId: string) => callFn<boolean>('tmf_delete_hub', { p_hub_id: hubId })

export const retryDelivery = (outboxId: number) => callFn<string>('tmf_retry_outbox', { p_outbox_id: outboxId })

export interface VaultLeftover {
  secret_id: string
  secret_name: string
  hub_id: string
  last_error: string | null
  attempts: number
  last_tried_at: string
}

export interface TmfOps extends ListenerView {
  attempts: TokenAttempt[]
  leftovers: VaultLeftover[]
}

/* The operator's TM Forum tab: every listener, the outbox, token failures. */
export async function loadTmfOps(): Promise<TmfOps> {
  const base = await loadListeners()
  if (!base.available) return { ...base, attempts: [], leftovers: [] }
  const since = new Date(Date.now() - 24 * 3600_000).toISOString()
  const att = await supabase.from('tmf_token_attempts').select('id, client_id, ok, outcome, attempted_at')
    .eq('ok', false).gte('attempted_at', since).order('attempted_at', { ascending: false }).limit(500)
  const left = await supabase.from('tmf_vault_leftovers').select('secret_id, secret_name, hub_id, last_error, attempts, last_tried_at')
    .order('noted_at').limit(100)
  return {
    ...base, attempts: (att.data ?? []) as TokenAttempt[], leftovers: (left.data ?? []) as VaultLeftover[],
    loadError: base.loadError ?? att.error?.message,
  }
}

export interface AccountApplication extends Application {
  account_id: string | null
  owner_kind: 'partner' | 'account' | 'operator'
  integration_user_id: string | null
  integration_can_raise: boolean
}

export interface AccountIntegrations {
  available: boolean
  applications: AccountApplication[]
  credentials: Credential[]
  subscriptions: Subscription[]
  versions: Version[]
  listeners: ListenerView
  loadError?: string
}

/* A business account's applications, keys, subscriptions and listeners. */
export async function loadAccountIntegrations(accountId: string): Promise<AccountIntegrations> {
  const [apps, creds, subs, versions, listeners] = await Promise.all([
    selectApplications(table => supabase.from(table).select('*').eq('account_id', accountId).order('created_at')),
    supabase.from('api_credential_state').select('*').order('issued_at', { ascending: false }),
    supabase.from('operator_api_subscriptions').select('*').order('sort_order'),
    loadPublishedApis(),
    loadListeners(),
  ])
  if (apps.error) {
    const missing = /account_id|owner_kind/.test(apps.error.message) || isMissing(apps.error as { message: string })
    return { available: !missing, applications: [], credentials: [], subscriptions: [], versions, listeners,
             loadError: missing ? undefined : apps.error.message }
  }
  const applications = (apps.data ?? []) as AccountApplication[]
  const mine = new Set(applications.map(a => a.id))
  const subRows = ((subs.data ?? []) as Record<string, unknown>[]).filter(s => mine.has(String(s.application_id)))
  return {
    available: listeners.available,
    applications,
    credentials: ((creds.data ?? []) as Credential[]).filter(c => mine.has(c.application_id)),
    subscriptions: subRows.map(s => ({
      id: String(s.id), api_id: String(s.api_id),
      api_name: versions.find(v => v.id === s.version_id)?.api_name ?? String(s.api_id),
      application_id: (s.application_id as string | null) ?? null, version_id: (s.version_id as string | null) ?? null,
      version: String(s.version ?? ''), environment: String(s.environment) as Environment,
      scopes: (s.scopes ?? []) as string[], volume: Number(s.volume ?? 0),
      state: String(s.state ?? 'active') as Subscription['state'], use_case: (s.use_case as string | null) ?? null,
      requested_at: (s.requested_at as string | null) ?? null, decided_at: (s.decided_at as string | null) ?? null,
      decided_by: (s.decided_by as string | null) ?? null, decision_note: (s.decision_note as string | null) ?? null,
      rate_limit_per_min: Number(s.rate_limit_per_min ?? 60), quota_per_day: Number(s.quota_per_day ?? 10_000),
      consumer_name: String(s.consumer_name ?? ''), partner_id: (s.partner_id as string | null) ?? null,
    })),
    versions,
    listeners: { ...listeners, listeners: listeners.listeners.filter(l => mine.has(l.application_id)) },
    loadError: creds.error?.message ?? subs.error?.message,
  }
}

export interface IssuedKey {
  application_id: string
  credential_id: string
  client_id: string
  client_secret: string
  note: string
}

export const registerAccountApplication = (name: string, description: string, contactName: string, contactEmail: string, canRaise: boolean) =>
  callFn<IssuedKey>('register_account_application', {
    p_name: name, p_description: description, p_contact_name: contactName, p_contact_email: contactEmail, p_can_raise: canRaise,
  })

export const setIntegrationCanRaise = (applicationId: string, canRaise: boolean) =>
  callFn<{ can_raise: boolean }>('set_integration_can_raise', { p_application_id: applicationId, p_can_raise: canRaise })

/* "Not deployed yet": the token endpoint does not answer. An opaque
   (no-cors) request resolves when anything answers and rejects when nothing
   does, which is all this needs to know.
   When the browser itself refuses the request (the site's CSP allows only the
   marketplace's own hosts, spec 38 part 9, I2), nothing is known about the
   API: `blocked` is set and the screen says neither "deployed" nor "not
   deployed". */
export async function tokenEndpointAnswers(): Promise<{ base: string | null; answers: boolean; blocked?: boolean }> {
  const { data, error } = await supabase.from('tmf_settings').select('public_base_url').maybeSingle()
  const base = error ? null : ((data as { public_base_url: string | null } | null)?.public_base_url ?? null)
  if (!base) return { base: null, answers: false }
  try {
    await fetch(`${base}/oauth2/token`, { method: 'POST', mode: 'no-cors', body: 'grant_type=client_credentials' })
    return { base, answers: true }
  } catch (e) {
    if (refusedByBrowser(e, false)) return { base, answers: false, blocked: true }
    return { base, answers: false }
  }
}
