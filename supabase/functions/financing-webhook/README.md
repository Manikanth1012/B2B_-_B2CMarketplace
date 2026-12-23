# financing-webhook

Receives a financier's webhooks for device plans (spec 36):
`POST /functions/v1/financing-webhook/<provider>/<market>`, for example
`.../financing-webhook/acme_finance/IN`. The demo does not need it: the sandbox
financier runs inside the database.

## Deploy

After migration `20261220200000_device_financing.sql` is applied:

```
supabase functions deploy financing-webhook --no-verify-jwt
```

`--no-verify-jwt` because the financier calls it with its own signature, not
a Supabase login. It is still closed to anybody without the secret: a body
whose `x-financing-signature` (`t=<unix seconds>,v1=<hex HMAC-SHA256 of "t.body">`)
does not match is answered 401.

## Secrets

- `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY`: set by Supabase for every function.
- Each connection's webhook secret, in Vault, named
  `financing_<provider>_<market>_webhook` with the market in lower case
  (for example `financing_acme_finance_in_webhook`). Add it in the dashboard
  under Project Settings > Vault, or with
  `select vault.create_secret('<secret>', 'financing_acme_finance_in_webhook');`.
  Only its last characters are kept on the connection (Operator > Finance >
  Financing > Connections), which also shows the URL to give the financier.

## Answers

200 for `applied`, `duplicate` and `stale`; 422 for `unmapped` and `failed`
(the event is kept either way and shows on the Integration health tab);
401 for a bad signature; 404 for an unknown financier or path.

No cron step: the financier calls this function.
