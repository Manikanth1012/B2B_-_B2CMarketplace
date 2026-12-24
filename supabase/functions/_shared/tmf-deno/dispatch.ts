// Deno only: sending the outbox to listeners (decision 9). Used by
// tmf-hub-dispatch every minute and by tmf-api after each write it makes.
// deno-lint-ignore-file no-explicit-any
import { asService, asUser } from './db.ts'
import { APIS, RESOURCE_VIEW, buildEnvelope, callbackProblem, ipProblem, matchesFilters, signBody, withHref } from '../tmf/index.ts'

const SEND_TIMEOUT_MS = 10_000

const RESOURCE_PATH: Record<string, string> = {
  productOffering: 'productOffering',
  productOfferingPrice: 'productOfferingPrice',
  quote: 'quote',
  partnership: 'partnership',
}

async function publicBase(): Promise<string> {
  const rows = await asService((tx: any) => tx`select public_base_url from public.tmf_settings where id`)
  return (rows[0]?.public_base_url as string | null) ?? `${Deno.env.get('SUPABASE_URL') ?? ''}/functions/v1/tmf-api`
}

async function record(id: number, outcome: 'sent' | 'failed' | 'dropped', status: number | null, error: string | null) {
  await asService((tx: any) => tx`select public.tmf_dispatch_result(${id}, ${outcome}, ${status}, ${error})`)
}

/* The callback, judged again at send time: the URL, then every address its
   host resolves to (review I3). What remains is DNS rebinding: the name can
   resolve again, differently, between this check and fetch's own lookup.
   Pinning the address would need a custom TLS connection; see the README. */
async function destinationProblem(callback: string): Promise<string | null> {
  const urlProblem = callbackProblem(callback)
  if (urlProblem) return urlProblem
  const host = new URL(callback).hostname.replace(/^\[|\]$/g, '')
  if (/^[0-9.]+$/.test(host) || host.includes(':')) return ipProblem(host)
  const answers: string[] = []
  for (const kind of ['A', 'AAAA'] as const) {
    try { answers.push(...await Deno.resolveDns(host, kind)) } catch { /* no records of this kind */ }
  }
  if (answers.length === 0) return `${host} does not resolve.`
  for (const ip of answers) {
    const p = ipProblem(ip)
    if (p) return `${host} resolves to ${ip}: ${p}`
  }
  return null
}

async function sendOne(row: any, base: string): Promise<'sent' | 'failed' | 'dropped'> {
  const view = RESOURCE_VIEW[row.resource_kind]
  if (!view || !row.integration_user_id) {
    await record(row.outbox_id, 'dropped', null, 'no longer visible to this listener')
    return 'dropped'
  }
  // The payload is read now, as the listener: RLS decides what it receives.
  const found = await asUser(row.integration_user_id, (tx: any) =>
    tx.unsafe(`select resource from public.${view} where id = $1`, [row.resource_id]))
  if (found.length === 0) {
    await record(row.outbox_id, 'dropped', null, 'no longer visible to this listener')
    return 'dropped'
  }
  const api = APIS.find(a => a.api === row.api_id)
  const resource = withHref(found[0].resource, `${base}${api?.prefix ?? ''}/${RESOURCE_PATH[row.resource_kind]}`)
  if (!matchesFilters(resource, row.filters ?? {})) {
    await record(row.outbox_id, 'dropped', null, "filtered out by the listener's query")
    return 'dropped'
  }
  const body = JSON.stringify(buildEnvelope(row, resource))
  if (!row.signing_secret) {
    await record(row.outbox_id, 'failed', null, 'the listener has no signing secret in Vault')
    return 'failed'
  }
  const problem = await destinationProblem(row.callback)
  if (problem) {
    await record(row.outbox_id, 'failed', null, `Not sent: ${problem}`.slice(0, 500))
    return 'failed'
  }
  const signature = await signBody(row.signing_secret, body)
  try {
    const res = await fetch(row.callback, {
      method: 'POST',
      redirect: 'manual',
      signal: AbortSignal.timeout(SEND_TIMEOUT_MS),
      headers: {
        'Content-Type': 'application/json',
        'User-Agent': 'aventa-tmf-hub/1',
        'X-Aventa-Signature': signature,
        'X-Aventa-Event-Id': String(row.event_id),
        'X-Aventa-Event-Type': String(row.event_type),
      },
      body,
    })
    await res.body?.cancel()
    if (res.status >= 200 && res.status < 300) {
      await record(row.outbox_id, 'sent', res.status, null)
      return 'sent'
    }
    await record(row.outbox_id, 'failed', res.status, `The listener answered ${res.status}.`)
    return 'failed'
  } catch (e) {
    await record(row.outbox_id, 'failed', null, `Not delivered: ${(e as Error).name === 'TimeoutError' ? 'timed out after 10 s' : (e as Error).message}`.slice(0, 500))
    return 'failed'
  }
}

/** Claims up to `limit` due rows and sends each. */
export async function drainOutbox(limit = 20): Promise<{ sent: number; failed: number; dropped: number }> {
  const rows = await asService((tx: any) => tx`select * from public.tmf_dispatch_claim(${limit})`)
  const counts = { sent: 0, failed: 0, dropped: 0 }
  if (rows.length === 0) return counts
  const base = await publicBase()
  for (const row of rows) {
    try {
      counts[await sendOne(row, base)]++
    } catch (e) {
      console.error('tmf dispatch', row.outbox_id, e)
      await record(row.outbox_id, 'failed', null, "Not delivered: the listener's resource could not be read.").catch(() => {})
      counts.failed++
    }
  }
  return counts
}

export async function purge(): Promise<Record<string, number>> {
  const rows = await asService((tx: any) => tx`select public.tmf_dispatch_purge() as r`)
  return rows[0]?.r ?? {}
}
