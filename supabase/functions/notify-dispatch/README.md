# notify-dispatch (spec 37, phase 1)

Sends the due notification rows of **live** gateways and the provider pings a
connection test queued. Sandbox rows never come here: the `notify-tick`
pg_cron job answers them inside the database.

- Deploy: `supabase functions deploy notify-dispatch` (JWT verification kept).
- Secret: `supabase secrets set NOTIFY_DISPATCH_SECRET=<32+ random characters>`.
- Schedule: Dashboard › Integrations › Cron, every minute, `POST /functions/v1/notify-dispatch`
  with header `x-dispatch-secret: <NOTIFY_DISPATCH_SECRET>`.
- On demand: an operator's session JWT with `{ "log_id": "…" }` (the Channels screen's Test send).
- Keys: Vault, `notify_<channel_id>_api` (for example `notify_ch-002_api`). Never logged.

Flow per row: `notify_due` (claims under a two-minute lease, skip locked) →
`notify_outbound_payload` (built at send time) → adapter `send` →
`notify_mark_sent` (retries at 1, 5, 30 and 120 minutes, failover, five attempts).
