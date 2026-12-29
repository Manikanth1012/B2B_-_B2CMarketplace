// notify-webhook (spec 37, phase 1). Deno, deployed with --no-verify-jwt.
//
// POST /functions/v1/notify-webhook/<channel_id>/receipt: the provider's
// signature is checked first, in constant time, with the gateway's adapter
// and its Vault secret (notify_<id>_webhook); a Route Mobile path token is
// checked before the body is read. A mismatch is 401 and only counts the
// refusal. Each mapped receipt goes to notify_ingest_receipt as the service
// role: 200 for applied, duplicate, stale, unmatched and unmapped, 500 only
// for an ingest error. GET is Meta's hub.challenge (notify_<id>_verify).
// The logic is in _shared/notify/handlers.ts, where it is tested.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.4'
import { handleWebhook } from '../_shared/notify/handlers.ts'

Deno.serve(async (req: Request) => {
  const base = Deno.env.get('SUPABASE_URL')!
  const db = createClient(base, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } })
  return handleWebhook(req, {
    gateway: async c => {
      const { data } = await db.from('operator_channels').select('adapter,mode').eq('id', c).maybeSingle()
      return data ? { adapter: data.adapter as string | null, mode: String(data.mode) } : null
    },
    secret: async n => {
      const { data } = await db.rpc('notify_secret', { p_name: n })
      return data ? String(data) : null
    },
    rejected: async c => { await db.rpc('notify_webhook_rejected', { p_channel: c }) },
    ingest: async (c, r) => {
      const { data, error } = await db.rpc('notify_ingest_receipt', { p_channel: c, p_receipt: r })
      return { state: data ? String(data) : null, error: !!error }
    },
    publicUrl: (c, search) => `${base}/functions/v1/notify-webhook/${c}/receipt${search}`,
  })
})
