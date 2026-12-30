// payment-webhook (spec 38 part 2). Deno, deployed with --no-verify-jwt.
//
// POST /functions/v1/payment-webhook/<psp>
// Verifies the payment provider's signature with its adapter and the
// provider's webhook secret (Vault: payment_webhook_<psp>, read through
// payment_secret), maps the event (no card number, no personal data), and
// hands it to ingest_payment_event as the service role. Only this and the
// sandbox (payment_sandbox_simulate, sandbox mode) decide a payment.
// Answers are generic with a request id; the detail is in the function log.
// The logic is in _shared/payments/handler.ts, where it is tested.
import { createClient } from 'npm:@supabase/supabase-js@2.110.9'
import { handlePaymentWebhook } from '../_shared/payments/handler.ts'

Deno.serve(async (req: Request) => {
  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false },
  })
  return handlePaymentWebhook(req, {
    secret: async name => {
      const { data } = await db.rpc('payment_secret', { p_name: name })
      return data ? String(data) : null
    },
    ingest: async event => {
      const { data, error } = await db.rpc('ingest_payment_event', { p: event })
      return {
        result: data && typeof data === 'object' ? String((data as { result?: string }).result ?? '') || null : null,
        error: error ? { code: error.code, message: error.message } : null,
      }
    },
  })
})
