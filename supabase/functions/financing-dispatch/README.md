# financing-dispatch

Sends the queued calls to live financiers for device plans (spec 36):
applications, offer acceptances, cancellations, fulfilment notices, refunds,
pay-off quotes and connection tests. The demo does not need it: calls to the
sandbox financier are answered inside the database and never wait here.

## Deploy

After migration `20261220200000_device_financing.sql` is applied:

```
supabase functions deploy financing-dispatch
```

JWT verification stays on. The caller must also send
`x-dispatch-secret: <FINANCING_DISPATCH_SECRET>`.

## Secrets

- `FINANCING_DISPATCH_SECRET`: a long random string.
  `supabase secrets set FINANCING_DISPATCH_SECRET=<value>`
- `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY`: set by Supabase.
- Each live connection's API secret, in Vault, named
  `financing_<provider>_<market>_api` with the market in lower case
  (for example `financing_acme_finance_in_api`).

## Cron (dashboard)

Integrations > Cron > Create job: every minute (`* * * * *`), type HTTP
request, `POST https://<project>.supabase.co/functions/v1/financing-dispatch`,
headers `Authorization: Bearer <anon or service key>` and
`x-dispatch-secret: <FINANCING_DISPATCH_SECRET>`, empty body.

## What it does

Reads `financing_due_calls` (pending rows of live, unpaused connections
whose time has come and that have not expired), builds each payload with
`financing_outbound_payload` (the buyer's name, email, mobile and city are
read at send time and never stored in the queue), sends it through the
connection's adapter with the row id as the idempotency key, and records the
answer with `financing_mark_sent`. A failure is retried at 1, 5, 30, 120 and
720 minutes, then failed; the operator can Retry or Drop it on the
Integration health tab.
