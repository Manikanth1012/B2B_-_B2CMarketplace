// tmf-api: TMF620 v5, TMF648 v4 and TMF668 v4, and the OAuth2 token
// endpoint (spec 34). Deployed with --no-verify-jwt: clients send the opaque
// TMF token, which this function checks itself on every call.
//
//   POST /oauth2/token                              client credentials
//   /productCatalogManagement/v5/{resource}[/{id}]  GET
//   /quoteManagement/v4/quote[/{id}]                GET, POST, PATCH
//   /partnershipManagement/v4/{resource}[/{id}]     GET
//   /{api}/hub  POST, /{api}/hub/{id}  DELETE
//
// The rules live in the database (RLS, the guards, the tmf_* functions); this
// file shapes HTTP. Client-supplied ids never decide authorisation: the token
// decides the application, and its integration user decides the rows.
// deno-lint-ignore-file no-explicit-any
import * as T from '../_shared/tmf/index.ts'
import { asOwner, asService, asUser } from '../_shared/tmf-deno/db.ts'
import { drainOutbox } from '../_shared/tmf-deno/dispatch.ts'

type Res = { status: number; body?: unknown; headers?: Record<string, string> }

function respond(r: Res): Response {
  const headers = new Headers(r.headers ?? {})
  if (r.body !== undefined && !headers.has('Content-Type')) headers.set('Content-Type', 'application/json')
  return new Response(r.body === undefined ? null : JSON.stringify(r.body), { status: r.status, headers })
}

const fromError = (e: T.ErrorResponse): Res => ({ status: e.status, body: e.body, headers: e.headers })

async function readBody(req: Request): Promise<{ ok: true; text: string } | { ok: false; res: Res }> {
  const declared = Number(req.headers.get('content-length') ?? '0')
  if (declared > T.MAX_BODY_BYTES) return { ok: false, res: fromError(T.tmfError(413, 'A request body is at most 64 KB.')) }
  const buf = new Uint8Array(await req.arrayBuffer())
  if (buf.byteLength > T.MAX_BODY_BYTES) return { ok: false, res: fromError(T.tmfError(413, 'A request body is at most 64 KB.')) }
  return { ok: true, text: new TextDecoder().decode(buf) }
}

function parseJson(text: string): { ok: true; value: unknown } | { ok: false; res: Res } {
  try { return { ok: true, value: JSON.parse(text) } } catch {
    return { ok: false, res: fromError(T.tmfError(400, 'The body is not valid JSON.')) }
  }
}

function randomSecret(bytes = 32): string {
  const b = crypto.getRandomValues(new Uint8Array(bytes))
  return [...b].map(x => x.toString(16).padStart(2, '0')).join('')
}

/* The integration user, made on the first token (decision 6): confirmed,
   banned from signing in, a random password never kept. The database binds
   it, refusing a login that already belongs to somebody. */
async function ensureIntegrationUser(applicationId: string, persona: string): Promise<void> {
  const url = Deno.env.get('SUPABASE_URL')
  const key = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')
  if (!url || !key) throw new Error('SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY is not set.')
  const email = `${applicationId.toLowerCase()}@integrations.invalid`
  const res = await fetch(`${url}/auth/v1/admin/users`, {
    method: 'POST',
    headers: { apikey: key, Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      email, password: randomSecret(), email_confirm: true, ban_duration: '876000h',
      app_metadata: { tmf_integration: applicationId }, user_metadata: {},
    }),
  })
  let userId: string | null = null
  if (res.ok) {
    userId = (await res.json()).id ?? null
  } else {
    await res.body?.cancel()
    // A retry after a bind that failed: the user exists; the bind still refuses
    // it if it has a profile, so this cannot take over a person.
    // Only a login the admin API marked for this application (app metadata
    // is set by the service role alone), never one somebody signed up with.
    const rows = await asOwner((tx: any) => tx`select id from auth.users
      where lower(email) = ${email} and raw_app_meta_data ->> 'tmf_integration' = ${applicationId}`)
    userId = rows[0]?.id ?? null
  }
  if (!userId) throw new Error(`The integration user for ${applicationId} could not be made (${res.status}).`)
  await asService((tx: any) => tx`select public.tmf_bind_integration_user(${applicationId}, ${userId}::uuid, ${persona})`)
}

async function token(req: Request): Promise<Res> {
  const body = await readBody(req)
  if (!body.ok) return body.res
  const parsed = T.parseTokenRequest(req.headers.get('authorization'), req.headers.get('content-type'), body.text)
  if (!parsed.ok) return { status: parsed.error.status, body: parsed.error.body, headers: parsed.error.headers }
  const { clientId, clientSecret, scopes } = parsed.value
  const issue = async () => (await asService((tx: any) =>
    tx`select public.tmf_issue_token(${clientId}, ${clientSecret}, ${scopes}::text[]) as r`))[0].r
  let result = await issue()
  if (result?.needs_binding) {
    await ensureIntegrationUser(String(result.application_id), String(result.persona))
    result = await issue()
  }
  const out = T.tokenResponse(result ?? {})
  return { status: out.status, body: out.body, headers: out.headers }
}

interface Caller {
  hash: string
  application_id: string
  environment: 'sandbox' | 'production'
  scopes: string[]
  integration_user_id: string
  owner_kind: 'partner' | 'account' | 'operator'
}

async function authenticate(req: Request): Promise<Caller | null> {
  const m = (req.headers.get('authorization') ?? '').match(/^Bearer\s+([0-9a-f]{64})\s*$/i)
  if (!m) return null
  const hash = await T.sha256Hex(m[1].toLowerCase())
  const rows = await asService((tx: any) => tx`select * from public.tmf_resolve_token(${hash})`)
  if (rows.length === 0) return null
  return { hash, ...rows[0] }
}

function functionBase(url: URL): string {
  const i = url.pathname.indexOf('/tmf-api')
  return url.origin + (i >= 0 ? url.pathname.slice(0, i + '/tmf-api'.length) : '')
}

async function serveRead(route: Extract<T.Route, { kind: 'collection' | 'item' }>, caller: Caller, url: URL): Promise<Res> {
  const href = `${functionBase(url)}${route.base.prefix}/${route.resource}`
  if (route.kind === 'item') {
    const unknown = [...url.searchParams.keys()].filter(k => k !== 'fields')
    if (unknown.length) return fromError(T.tmfError(400, `Only fields can be given when reading one ${route.resource}.`))
    const fields = url.searchParams.get('fields')?.split(',').map(s => s.trim()).filter(Boolean) ?? null
    const rows = await asUser(caller.integration_user_id, (tx: any) =>
      tx.unsafe(`select resource from public.${route.view} where id = $1`, [route.id]))
    if (rows.length === 0) return fromError(T.notFound(route.resource))
    return { status: 200, body: T.projectFields(T.withHref(rows[0].resource, href), fields) }
  }
  return await asUser(caller.integration_user_id, async (tx: any) => {
    const settings = (await tx`select page_default, page_max from public.tmf_settings where id`)[0]
    const page = settings ? { pageDefault: settings.page_default, pageMax: settings.page_max } : T.DEFAULT_PAGE
    const q = T.parseQuery(route.resource, url.searchParams, page)
    if (!q.ok) return fromError(q.error)
    const w = T.buildWhere(q.value.filters, 1)
    const n = w.params.length
    const total = (await tx.unsafe(`select count(*)::int as n from public.${route.view}${w.sql}`, w.params))[0].n as number
    const rows = await tx.unsafe(
      `select resource from public.${route.view}${w.sql} order by id offset $${n + 1} limit $${n + 2}`,
      [...w.params, q.value.offset, q.value.limit])
    const page2 = T.pageResult(total, rows.length, q.value.offset)
    return {
      status: page2.status,
      headers: page2.headers,
      body: rows.map((r: any) => T.projectFields(T.withHref(r.resource, href), q.value.fields)),
    }
  })
}

async function readQuote(tx: any, id: string, href: string) {
  const rows = await tx`select resource from public.tmf648_quote where id = ${id}`
  return rows.length ? T.withHref(rows[0].resource, href) : null
}

async function createQuote(req: Request, caller: Caller, url: URL, route: Extract<T.Route, { kind: 'collection' }>): Promise<Res> {
  if (caller.owner_kind !== 'account') return fromError(T.tmfError(403, "Only a business account's application raises quotes."))
  const body = await readBody(req)
  if (!body.ok) return body.res
  const json = parseJson(body.text)
  if (!json.ok) return json.res
  const mapped = T.mapQuoteCreate(json.value)
  if (!mapped.ok) return fromError(mapped.error)
  const v = mapped.value
  const href = `${functionBase(url)}${route.base.prefix}/quote`
  const sandbox = caller.environment === 'sandbox'
  const result = await asUser(caller.integration_user_id, async (tx: any) => {
    if (v.externalId) {
      const existing = (await tx`select public.tmf_set_quote_ref(${v.externalId}, null) as id`)[0].id as string | null
      if (existing) return { status: 200, quote: await readQuote(tx, existing, href) }
    }
    const id = (await tx`select public.raise_quote(${v.subject}, ${JSON.stringify(v.lines)}::jsonb, ${v.neededBy}::date, ${v.note}) as id`)[0].id as string
    if (v.externalId) await tx`select public.tmf_set_quote_ref(${v.externalId}, ${id})`
    return { status: 201, quote: await readQuote(tx, id, href) }
  }, { rollback: sandbox })
  const headers: Record<string, string> = {}
  if (v.ignored.length) headers['X-Ignored-Fields'] = v.ignored.join(', ').slice(0, 1000)
  if (sandbox) headers['X-Sandbox'] = 'rolled-back'
  if (result.quote && result.status === 201 && !sandbox) headers.Location = String((result.quote as any).href)
  return { status: result.status, body: result.quote, headers }
}

async function patchQuote(req: Request, caller: Caller, url: URL, route: Extract<T.Route, { kind: 'item' }>): Promise<Res> {
  if (caller.owner_kind !== 'account') return fromError(T.tmfError(403, "Only a business account's application changes quotes."))
  const body = await readBody(req)
  if (!body.ok) return body.res
  const json = parseJson(body.text)
  if (!json.ok) return json.res
  const patch = T.validateQuotePatch(req.headers.get('content-type'), json.value)
  if (!patch.ok) return fromError(patch.error)
  const p = patch.value
  const href = `${functionBase(url)}${route.base.prefix}/quote`
  const sandbox = caller.environment === 'sandbox'
  const out = await asUser(caller.integration_user_id, async (tx: any) => {
    if (!(await readQuote(tx, route.id!, href))) return null
    if (p.kind === 'state') {
      if (p.status === 'declined') {
        await tx`update public.enquiries set status = 'declined', decline_reason = ${p.note} where id = ${route.id!} and type = 'quote'`
      } else {
        await tx`update public.enquiries set status = ${p.status} where id = ${route.id!} and type = 'quote'`
        if (p.note) {
          await tx`insert into public.enquiry_messages (enquiry_id, author_role, author_name, body) values (${route.id!}, 'buyer', 'pending', ${p.note})`
        }
      }
    } else {
      await tx`insert into public.enquiry_messages (enquiry_id, author_role, author_name, body) values (${route.id!}, 'buyer', 'pending', ${p.note})`
    }
    return await readQuote(tx, route.id!, href)
  }, { rollback: sandbox })
  if (!out) return fromError(T.notFound('quote'))
  return { status: 200, body: out, headers: sandbox ? { 'X-Sandbox': 'rolled-back' } : {} }
}

async function hub(req: Request, caller: Caller, url: URL, route: Extract<T.Route, { kind: 'hub' }>): Promise<Res> {
  if (route.id) {
    const ok = (await asUser(caller.integration_user_id, (tx: any) => tx`select public.tmf_delete_hub(${route.id}) as ok`))[0].ok
    return ok ? { status: 204 } : fromError(T.notFound('listener'))
  }
  const body = await readBody(req)
  if (!body.ok) return body.res
  const json = parseJson(body.text)
  if (!json.ok) return json.res
  const input = json.value as Record<string, unknown>
  const problem = T.callbackProblem(input?.callback)
  if (problem) return fromError(T.tmfError(400, problem))
  const query = typeof input.query === 'string' ? input.query : null
  const parsed = T.parseHubQuery(route.base.api, query)
  if (!parsed.ok) return fromError(parsed.error)
  // Listeners are configuration, not data: they are kept in sandbox too.
  const r = (await asUser(caller.integration_user_id, (tx: any) =>
    tx`select public.tmf_register_hub(${route.base.api}, ${caller.environment}, ${String(input.callback)}, ${query},
                                      ${parsed.value.eventTypes}::text[], ${JSON.stringify(parsed.value.filters)}::jsonb) as r`))[0].r
  return {
    status: 201,
    body: { id: r.id, callback: r.callback, query: r.query ?? null, secret: r.secret },
    headers: { Location: `${functionBase(url)}${route.base.prefix}/hub/${r.id}`, 'Cache-Control': 'no-store' },
  }
}

async function handle(req: Request, reference: string, started: number): Promise<Response> {
  const url = new URL(req.url)
  const path = T.apiPath(url.pathname)
  const route = T.matchRoute(req.method, path)
  if (route.kind === 'token') return respond(await token(req))
  if (route.kind === 'notFound') return respond(fromError(T.notFound('path')))
  if (route.kind === 'badRequest') return respond(fromError(T.tmfError(400, route.message)))
  if (route.kind === 'notAllowed') return respond(fromError(T.methodNotAllowed(route.allow)))

  const caller = await authenticate(req)
  if (!caller) return respond(fromError(T.unauthorized()))
  if (!caller.scopes.includes(route.scope)) return respond(fromError(T.forbiddenScope(route.scope)))

  const verdict = (await asService((tx: any) =>
    tx`select public.tmf_log_call(${caller.hash}, ${route.base.versionId}, ${req.method}, ${path}, null, 0, null) as r`))[0].r
  if (verdict.verdict === 'limited' || verdict.verdict === 'quota') {
    return respond(fromError(T.tooMany(verdict.retry_after ?? 60, verdict.verdict === 'quota' ? 'Daily quota reached.' : 'Rate limit reached.')))
  }
  if (verdict.verdict !== 'ok') {
    return respond(fromError(T.tmfError(403, `This application holds no active ${caller.environment} subscription to ${route.base.versionId}.`)))
  }

  let res: Res
  try {
    if (route.kind === 'hub') res = await hub(req, caller, url, route)
    else if (route.kind === 'collection' && route.write) res = await createQuote(req, caller, url, route)
    else if (route.kind === 'item' && route.write) res = await patchQuote(req, caller, url, route)
    else res = await serveRead(route, caller, url)
  } catch (e) {
    const err = e as { code?: string; message?: string }
    if (T.statusForPgCode(err.code) === 500) console.error('tmf-api', reference, err.code ?? 'error', err.message ?? '')
    res = fromError(T.fromPgError(err, reference))
  }

  await asService((tx: any) =>
    tx`select public.tmf_log_call(${caller.hash}, ${route.base.versionId}, ${req.method}, ${path}, ${res.status}, ${Date.now() - started}, ${verdict.log_id})`)
    .catch((e: { code?: string; message?: string }) => console.error('tmf-api log', reference, e?.code ?? 'error', e?.message ?? ''))

  // Writes drain up to 20 due rows, after the answer is on its way.
  if (req.method !== 'GET' && res.status < 300 && caller.environment === 'production') {
    const job = drainOutbox(20).catch(e => console.error('tmf-api drain', e))
    ;(globalThis as any).EdgeRuntime?.waitUntil?.(job)
  }
  return respond(res)
}

Deno.serve(async (req: Request) => {
  const reference = crypto.randomUUID()
  const started = Date.now()
  try {
    return await handle(req, reference, started)
  } catch (e) {
    const err = e as { code?: string; message?: string }
    console.error('tmf-api', reference, err.code ?? 'error', err.message ?? '')
    return respond(fromError(T.fromPgError(err, reference)))
  }
})
