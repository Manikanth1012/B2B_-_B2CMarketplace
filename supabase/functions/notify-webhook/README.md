# notify-webhook (spec 37, phase 1)

Delivery receipts: `POST /functions/v1/notify-webhook/<channel_id>/receipt`.

- Deploy: `supabase functions deploy notify-webhook --no-verify-jwt`.
- The signature is checked first, in constant time, with the gateway's adapter
  and `notify_<channel_id>_webhook` from Vault; a mismatch is 401 and only counted.

| Provider | Vault `_webhook` holds | Checked |
|---|---|---|
| Twilio | the auth token | `X-Twilio-Signature` (HMAC-SHA1 of URL + sorted form fields) |
| Meta WhatsApp | the app secret | `X-Hub-Signature-256`; GET `hub.verify_token` against `notify_<id>_verify` |
| SendGrid | the event webhook's public key (base64) | ECDSA over timestamp + body, 5 minutes |
| SES via SNS | the SNS topic ARN | the SNS signature, certificate only from `sns.<region>.amazonaws.com` |
| Route Mobile | a path token | `…/receipt?t=<token>` |
| FCM | — | no callback |

Answers 200 for applied, duplicate, stale, unmatched and unmapped; 500 only for an ingest error.
