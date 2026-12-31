// erase-customer (spec 38 part 8). Deno, JWT verification kept.
//
// Called from Operator › Data protection › Requests (Erase) with the
// operator's session JWT and { user_id, request_id }. The operator's own
// session asks erase_customer, so the database decides: compliance in full
// and an approved erasure request for that customer, or 42501. Only then the
// service role closes the login (erase_customer_auth: sessions, refresh
// tokens and factors deleted, e-mail replaced, banned). Answers are fixed
// sentences or a generic error with a request id; the detail is logged, with
// ids and counts only. CORS only for APP_ORIGIN. The logic is in
// _shared/erase/handler.ts, where it is tested.
import { createClient } from 'npm:@supabase/supabase-js@2.110.9'
import { newRequestId } from '../_shared/errors.ts'
import { corsHeaders, handleErase } from '../_shared/erase/handler.ts'

Deno.serve(async (req: Request) => {
  const cors = corsHeaders(req.headers.get('origin'), Deno.env.get('APP_ORIGIN'))
  const json = (status: number, body: unknown) =>
    new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', ...cors } })
  if (req.method === 'OPTIONS') return new Response(null, { status: cors['access-control-allow-origin'] ? 204 : 403, headers: cors })
  if (req.method !== 'POST') return json(405, { error: 'POST only' })

  const authz = req.headers.get('authorization') ?? ''
  if (!/^Bearer\s+\S+$/.test(authz)) return json(401, { error: 'Sign in first.' })
  let input: unknown
  try {
    const text = await req.text()
    if (text.length > 4096) return json(413, { error: 'Too large.' })
    input = JSON.parse(text)
  } catch {
    return json(400, { error: 'Send JSON.' })
  }

  const url = Deno.env.get('SUPABASE_URL')!
  const caller = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
    auth: { persistSession: false }, global: { headers: { Authorization: authz } },
  })
  const service = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } })

  const out = await handleErase(input, {
    eraseAsCaller: async (user, request) => {
      const { data, error } = await caller.rpc('erase_customer', { p_user: user, p_request: request })
      return { data: data as Record<string, unknown> | null, error }
    },
    closeLogin: async (user, request) => {
      const { data, error } = await service.rpc('erase_customer_auth', { p_user: user, p_request: request })
      return { data: data as Record<string, unknown> | null, error }
    },
    requestId: newRequestId,
    log: line => console.log(line),
  })
  return json(out.status, out.body)
})
