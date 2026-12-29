# Spec 37: omnichannel notifications and customer care (M–L)

The user asked for this on 2026-11-13 (backlog line 104): "Omnichannel notifications and customer care (M–L, needs providers)". It was queued on 2026-12-23 after device financing, the ledger gap, escrow, the TMF APIs and reseller sales.

What is wanted:
- more kinds: USSD menus, Viber, RCS, Telegram and voice;
- real delivery through an Edge Function that holds the provider keys;
- inbound messages that open and answer tickets.

The user asked Claude to take the decisions. They are recorded below.

## Today

- **Kinds.** `notification_kinds` holds five rows: `inapp`, `email`, `push`, `sms` and `whatsapp`. Each has `max_chars` and `needs` (`email`, `phone`, `device` or `none`).
- **Gateways.** `operator_channels` holds six rows. Each carries one kind (`kind` column, added by 20260731220000):

  | id | Name | Provider | Kind |
  |---|---|---|---|
  | ch-001 | SMS Primary | Route Mobile, SMPP 3.4 | sms |
  | ch-002 | SMS Failover | Twilio, REST | sms |
  | ch-003 | Email Primary | AWS SES | email |
  | ch-004 | Email Failover | SendGrid | email |
  | ch-005 | Push Notifications | FCM HTTP v1 | push |
  | ch-006 | WhatsApp Business | Meta Graph API | whatsapp |

- **Integration records.** `channel_integration` (20260807110000) holds, per gateway:
  - the endpoint, port and auth mode;
  - `secret_hint`, `secret_hash` and `secret_set_on`, never the secret;
  - the sender registry (DLT, sender ID, 10DLC), `dlr_url`;
  - timeout, `retry_attempts`, `retry_backoff`, `retry_after_ms`;
  - `failover_id`, which must be another enabled gateway of the same kind, with no loops (`guard_channel_failover`);
  - status: `not_configured`, `configured`, `verified` or `failing`.
- **Rates.** `channel_rate` holds one live rate per gateway and destination market, in the carrier's currency, with segment lengths. `channel_cost` prices a message, and the trigger `z_price_notification` prices every `notification_log` row at write time.
- **The connection test.** `test_channel` checks that the record is complete (endpoint, credential, receipt URL, registered sender, a rate) and writes `channel_test`. It never contacts a carrier. Its latency is a hash of the channel id.
- **Rules, templates and preferences.**
  - `notification_rules` holds a persona, an event, kinds, a throttle, a severity, `enabled` and `mandatory`.
  - `notification_templates` holds one subject and body per rule and kind. `notification_step_templates` does the same per spec 19 reminder step.
  - `notification_preferences` holds a user or seller choice per rule: `enabled` and a subset of the rule's kinds. A mandatory rule can be moved between kinds but not switched off (`guard_preference`).
  - Spec 26 added `notification_placeholders` and `notification_fill`.
- **The log.** `notification_log` holds one row per message per kind. Columns: rule, kind, `channel_id`, persona, `recipient` (free text: a name, an email or a phone number), `user_id`, `partner_id`, subject, body, `sent_at`, state, detail, cost, `ref`, plus `destination`, `segments` and `cost_currency`.
  - The states are `queued`, `sent`, `delivered`, `failed` and `suppressed`. `failed` and `suppressed` need a detail.
- **Nothing is delivered.** Two functions write external kinds, and both write them as `suppressed` with the detail `No gateway is connected for <kind>`:
  - `enquiry_send` (20261105100000);
  - `run_reminders`, whose latest copy is in 20261214200000.

  Every other writer (baskets, the ledger gap, financing, the demo) writes `inapp` as `delivered`. The seeded `email`, `sms` and `push` rows are hand-written history. No server-side sender exists, and no Edge Function reads `operator_channels`.
- **Tickets.**
  - `support_tickets` (20260801200000) is the one queue for four personas. The thread is a `messages jsonb` array of `{who, when, text}`. `channel` is free text, for example "Self-care portal" or "AI assistant".
  - `guard_ticket` takes the SLA targets from `support_sla` on insert. A new message clears "waiting on the requester" and banks the paused minutes.
  - Spec 24 (20261205300000) added `ticket_sla`, `ticket_escalations` and `ticketing_outbox`. The trigger `support_tickets_sla_estimate` keeps the local estimate current on every ticket write.
  - Tickets are raised and answered in the app only.
- **Personal data (spec 25).**
  - `consumer_profile.msisdn` and `email`, `enterprise_users.phone` and `email`, `partner_users.email`, `partner_contacts.value`, `telco_identities.msisdn` and `support_tickets.opened_by` are tagged.
  - **`notification_log.recipient` is not tagged,** although it holds phone numbers and emails.
- **The house pattern for integrations (specs 34 and 36):**
  - secrets in Vault, with hints only in the table;
  - an outbox with retries at 1, 5, 30, 120 and 720 minutes;
  - payloads built at send time by a service-only function, so no personal data is stored in the queue;
  - a dispatch Edge Function called every minute with `x-dispatch-secret`;
  - a webhook Edge Function deployed with `--no-verify-jwt`, verifying a signature in constant time (`safeEqual`);
  - an ingest function that is idempotent and refuses stale events;
  - a sandbox that answers inside the database.
- **Screens.**
  - Operator › Channels (`OperatorChannels.tsx`) lists the gateways with rates, success and receipt flags.
  - Operator › Notifications has the tabs Rules, Wording, Placeholders, Channels (per kind: use, cost by gateway, "live but broken" gateways, test), Who chose what, and History (the log with filters).
  - Each persona's account area has a Notifications preferences page.

## Decisions

### 1. Three phases, three migrations; phase 1 is built first

The whole feature is too large for one migration and one review. It splits along what each part needs from the outside world.

| Phase | What | Migration | Edge Functions |
|---|---|---|---|
| 1 | Real delivery for the five existing kinds: the queue, routing, consent, quiet hours, dispatch, receipts, costs, a sandbox gateway per kind, and the Channels screen and delivery log | `20261224100000_notifications_are_delivered.sql` | `notify-dispatch`, `notify-webhook` (receipts) |
| 2 | New kinds: RCS, Viber, Telegram, voice and USSD menus; fallback between kinds; linked identities (Telegram, Viber) | `20261224200000_more_ways_to_reach_people.sql` | adapters added to both functions; `notify-webhook` gains the USSD route |
| 3 | Inbound to tickets: matching, triage, replies on the same channel, STOP handling on inbound | `20261224300000_messages_open_and_answer_tickets.sql` | `notify-webhook` gains the inbound routes |

- **Build phase 1 first.** It is the only phase with no new product surface, and without it phases 2 and 3 have nothing to send their messages through. It also fixes the one thing that is wrong today: messages are recorded as not sent, for a reason that stops being true once a gateway is connected.
- **Phase 3 before phase 2 is allowed.** Phase 3 depends on phase 1 only. If the user wants care before reach, phase 3 is built second and the inbound routes for the new kinds (Telegram, Viber, RCS) are added in phase 2 instead. The default order is 1, 2, 3.
- **One branch per phase:** `notify-delivery`, `notify-kinds`, `notify-care`. Each merges and is applied before the next is built, because each replaces functions the previous one wrote.
- **Timestamps.** The three stamps above apply after spec 34 (`20261222100000`) and spec 35 (`20261223100000`). As with every spec, each migration is re-stamped after the latest one on main at build time, and the functions it replaces are copied from the newest migration then.

### 2. The queue is `notification_log` itself

- **No separate outbox table.** A message for an external kind is written to `notification_log` as `queued`, and the log row is the work item. *Reason:* the log is already the record of what was sent, and a second table would hold the same message twice, with two states that can disagree. Spec 36's outbox is separate because a financier call is not a message.
- **New columns on `notification_log`** (phase 1):
  - `class`: `transactional`, `service` or `marketing` (section 7);
  - `not_before`: not sent earlier than this, set by quiet hours;
  - `expires_at`: not sent later than this (its time to live);
  - `attempts`, `next_attempt_at`, `lease_until`;
  - `dispatched_at`, `delivered_at`, `read_at`, `failed_at`;
  - `provider_message_id`, `provider_status`, `last_http_status`, `last_error`;
  - `provider_cost`, `provider_cost_currency` (section 8);
  - `address_hash` and `address_hint` (section 11);
  - `sandbox boolean`;
  - `fallback_of` (phase 2: the row this one replaced);
  - `ticket_id` (phase 3: the ticket a reply belongs to).
  - `sent_at` keeps its meaning (when the row was written). It is not renamed, because every screen and test reads it.
- **States.** The check is widened to: `queued`, `sending`, `sent`, `delivered`, `read`, `failed` and `suppressed`.
  - `sending` means claimed by a dispatcher under a lease.
  - `read` is reported by WhatsApp, and in phase 2 by RCS, Viber and Telegram.
  - A row that is never sent within its time to live becomes `failed` with "Not sent within its time to live (24 h)". There is no separate `expired` state. *Reason:* one fewer state for every filter and test.
- **Every attempt is kept** in `notification_attempts`: log id, attempt number, channel, at, ms, HTTP status, provider code, error, and whether it was permanent. *Reason:* the delivery log's drawer must show why a message took three tries and moved from Route Mobile to Twilio.

### 3. Routing: one trigger, so no sender is copied

- **The bridge.** `enquiry_send` and `run_reminders` are not copied or changed. *Reason:* they are long functions that other specs in flight copy, and a stale copy is the main risk of this codebase.
  - Instead, a new `BEFORE INSERT` trigger on `notification_log`, `notification_route`, runs before `z_price_notification`. Its name sorts first: `notification_route` < `z_price_notification`.
  - It takes every row whose kind is external (`inapp` is not), and whose state is either `queued`, or `suppressed` with the exact detail `No gateway is connected for <kind>`.
  - It decides the row's fate as the steps below describe.
  - Matching the legacy detail text is a transitional bridge. It is stated in the function's comment. A text check in the tests holds it to the exact wording the two senders write. When either sender is next replaced for another reason, it should write `queued` and the bridge clause can go.
- **What the trigger does, in order:**
  1. **Class.** `class` is taken from the rule (section 7), or is `transactional` when there is no rule.
  2. **Consent** (section 7): opt-outs, marketing opt-in and preferences. A refusal leaves the row `suppressed` with the reason.
  3. **The gateway.** Chosen by `notify_pick_channel(kind, destination)`:
     - in **sandbox mode**, the sandbox gateway for that kind;
     - in **live mode**: the enabled, primary, live gateway of that kind with a live rate for the destination (or `default`), whose status is `verified`; then any other gateway meeting the same conditions; otherwise none.
     - No gateway: `suppressed`, "No connected gateway for sms to KE". In phase 2, the row tries its kind's fallback first (section 9).
  4. **The address.** The recipient must have an address for the kind: a phone, an email or a device. `notify_has_address(kind, user, partner)` checks this without returning the address. No address: `suppressed`, "No phone number on file".
  5. **Quiet hours** set `not_before` (section 7).
  6. **Time to live.** `expires_at` is set from the class: 24 hours for transactional and service, 12 hours for marketing. Voice is 2 hours (phase 2).
  7. **The address hash and hint** are set (section 11).
  8. **The state.** The row is `queued`, and `detail` is cleared.
- **The global mode.** `notify_settings` is a single row: `mode` (`sandbox` or `live`), `updated_by`, `updated_at`.
  - It is seeded `sandbox`.
  - `save_notify_mode(mode)` is operator only and audited.
  - It refuses `live` while a kind used by an enabled rule has no verified live gateway. The refusal names each kind.
  - *Reason:* the demo must show delivery with no keys, and switching to live must not silently drop a kind.
- **In-app is untouched.** It is still written `delivered`, with no gateway.

### 4. Gateways, keys and Vault

- **New columns on `operator_channels`:**
  - `mode`: `sandbox` or `live`;
  - `adapter`: the Edge Function adapter id: `route_mobile`, `twilio`, `ses`, `sendgrid`, `fcm`, `meta_whatsapp` and `sandbox` in phase 1, more in phase 2;
  - `webhook_token_hint`.

  The six existing gateways become `live` with their adapters. They stay `enabled`, but none is `verified` until a real key and a passing test exist. In sandbox mode none of them is used.
- **The sandbox gateways.** One per kind is seeded: `ch-sbx-email`, `ch-sbx-sms`, `ch-sbx-push`, `ch-sbx-whatsapp`, and in phase 2 the new kinds.
  - Transport "Aventa Sandbox". Note: "Sandbox: simulated, nothing leaves the platform".
  - Each has a `channel_integration` row, status `verified`, and rates copied from the matching live gateway, so costs in the demo are realistic.
- **Keys live in Vault, never in a table or the client.**
  - The names are `notify_<channel_id>_api` and, where the provider signs callbacks, `notify_<channel_id>_webhook`. Hyphens are kept, for example `notify_ch-002_api`.
  - `notify_secret(p_name)` reads `vault.decrypted_secrets` for the service role only, with the same name check as `financing_secret`.
  - The table keeps `secret_hint` (the last four characters) and `secret_set_on`. `save_channel_integration` refuses a value that looks like a secret, longer than eight characters in a hint field, with the message: "Secrets are not saved here. Put them in Vault…".
  - **`secret_hash` is no longer written.** For live gateways, `channel_configured` now reads "a credential is set" from `notify_secret_present(name)`, a definer function that returns only a boolean. Existing hashes are left in place.
- **The connection test becomes real for live gateways.**
  - `test_channel` keeps its completeness checks.
  - For a live gateway it then enqueues a `ping` through the dispatcher: the adapter calls the provider's account or balance endpoint, which sends no message. The result comes back through `notify_mark_ping`.
  - The gateway is `verified` only after a passing ping. The latency shown is the measured one.
  - A sandbox gateway's test passes at once and says "Sandbox".
- **Test send.** `notify_test_send(channel, user)` writes a `transactional` log row with rule null and subject "Test message from Aventa". It is sent to the chosen demo or operator user through that gateway only, with no fallback. It is operator only, audited, and capped at 10 per gateway per hour.
- **Health.** `notify_channel_health` is a view per gateway. For the last 24 hours and 7 days it gives:
  - sent, delivered, failed;
  - the delivery rate;
  - the median time from sent to delivered;
  - the last receipt;
  - the last error;
  - the circuit state.
- **The circuit.** Ten consecutive failed attempts within five minutes set the gateway `failing` with "Circuit open". The dispatcher then skips it and fails over (section 5) for five minutes before trying it again. A passing attempt closes the circuit.

### 5. `notify-dispatch`

- **Deno, with JWT verification kept.** It is called two ways:
  - **By cron, every minute,** with `x-dispatch-secret: $NOTIFY_DISPATCH_SECRET`. It sends up to 200 due rows.
  - **On demand,** by an operator's session JWT with a body `{ "log_id": "…" }`. It checks `is_operator()` through the caller's own client, and sends that one row only. The Channels screen's Test send uses this, so a test does not wait for the next minute.
- **Claiming.** `notify_due(p_limit)` is service only.
  - It selects `queued` rows of live gateways where `not_before` and `next_attempt_at` have passed and `expires_at` has not, ordered by class (transactional first) and then age.
  - It uses `for update skip locked`, sets `sending` and `lease_until = now() + 2 minutes`, and returns the ids, adapter and channel.
  - A lease that lapses puts the row back to `queued`, through the database tick (section 6).
  - Two dispatchers can run at once without sending a row twice.
- **The payload is built at send time.** `notify_outbound_payload(log_id)` is service only. It returns:
  - the address, read through the `_protected` views as the service role, so it is unmasked;
  - the sender id, the subject and the body;
  - for WhatsApp, the approved template name, the language and the parameters (below);
  - the idempotency key, which is the log id.

  Nothing personal is added to the log. The address is never written back.
- **WhatsApp business-initiated messages need an approved template.**
  - `notification_templates` and `notification_step_templates` gain `wa_template` (the approved name), `wa_language` and `wa_params` (the placeholder keys, in order).
  - A WhatsApp row whose template has no `wa_template` is not sent free-form. It is `failed` with "No approved WhatsApp template". In phase 2 it falls back to SMS.
  - Free-form text is sent only inside the 24-hour customer-service window opened by an inbound message (phase 3).
- **Adapters.** They live in `supabase/functions/_shared/notify/`:
  - `adapter.ts` is the interface. It is pure TypeScript, so Vitest can test it.
  - There is one file per provider: `route_mobile.ts` (its HTTP API, not SMPP, because an Edge Function cannot hold an SMPP bind), `twilio.ts`, `ses.ts` (SES v2 API with SigV4), `sendgrid.ts`, `fcm.ts` (HTTP v1 with a service-account JWT) and `meta_whatsapp.ts`.
  - Calls out: `send(payload)` → `{ ok, httpStatus, providerMessageId, providerStatus, permanent, error, cost? }`, and `ping()`.
  - Calls in (section 6): `verify(headers, rawBody, url, secret)`, `mapReceipt(body)`, and in phase 3 `mapInbound(body)`.
  - `_shared/crypto.ts` holds `hmac`, `safeEqual` and `sha256`. The financing adapter keeps its own copies and is not touched. Pointing it at the shared file is a follow-up.
- **Recording.** `notify_mark_sent(log_id, ok, http, provider_message_id, provider_status, permanent, error, cost)` is service only. It writes the attempt row and then:
  - **Success:** `sent`, `dispatched_at`, the provider message id, and the provider cost if the provider returned one. FCM has no delivery receipt, so a push row is `delivered` on acceptance, with the detail "Accepted by FCM: no device receipt". This keeps the existing note on ch-005.
  - **Transient failure** (a timeout, 429 or 5xx): `queued`, with `next_attempt_at` at 1, 5, 30 and then 120 minutes. After the gateway's `retry_attempts` attempts on one gateway, the row moves to its `failover_id` gateway, if that is verified and the circuit is closed, and the count starts again there. The cap is 5 attempts in all. After that the row is `failed`.
  - **Permanent failure** (an invalid number, an unsubscribed recipient, a template refused): `failed` at once, with the provider's reason. Twilio's 21610 (the recipient replied STOP at the carrier) also writes an opt-out (section 7).
  - *Reason for the schedule:* it is the house schedule from spec 36 without the 720-minute step, which no message's time to live reaches.
- **Sandbox rows never reach the Edge Function.** `notify_due` reads live gateways only.

### 6. Delivery receipts: `notify-webhook`

- **Deno, deployed with `--no-verify-jwt`.** The route is `POST /functions/v1/notify-webhook/<channel_id>/receipt`.
  - It also accepts `GET` for providers that verify a URL with a challenge: Meta's `hub.challenge` with `hub.verify_token`, and SNS `SubscriptionConfirmation`.
- **The signature is checked before anything else is read,** in constant time (`safeEqual`). A mismatch answers 401 and writes nothing but a counter.

  | Provider | What is verified |
  |---|---|
  | Twilio (SMS, voice) | `X-Twilio-Signature`: HMAC-SHA1 of the full URL plus the sorted form fields, base64, with the auth token |
  | Meta WhatsApp | `X-Hub-Signature-256`: HMAC-SHA256 of the raw body with the app secret |
  | SendGrid event webhook | the signed event webhook's ECDSA signature over timestamp plus body, with the public key held in Vault; older than 5 minutes is refused |
  | AWS SES via SNS | the SNS message signature, checked against the signing certificate fetched only from an `sns.<region>.amazonaws.com` host |
  | Route Mobile (DLR) | no signature exists, so a per-gateway path token (`…/receipt?t=<token>`, the token held in Vault as `notify_<id>_webhook`) is compared in constant time |
  | FCM | no callback; nothing is received |
  | Sandbox | never called over HTTP |

  Phase 2 adds Viber (`X-Viber-Content-Signature`, HMAC-SHA256), RCS Business Messaging (`X-Goog-Signature`, HMAC-SHA512 with the client token), Telegram (`X-Telegram-Bot-Api-Secret-Token`) and USSD (a path token).
- **Ingest.** `notify_ingest_receipt(channel, receipt jsonb)` is service only. It applies one mapped receipt: provider message id, event id, status, at, cost, error.
  - `notification_receipts` is the inbound log, with `unique (channel_id, event_id)`. A repeat is `duplicate` and changes nothing.
  - **Ranks:** queued 0, sending 1, sent 2, delivered 3, read 4. A receipt that would move a row backwards is `stale` and changes nothing.
  - `failed` may follow `sent`, as an undeliverable receipt, but never `delivered` or `read`.
  - A receipt for an unknown provider message id is `unmatched`.
  - A provider status with no mapping in `notify_status_map` (channel adapter, provider status, our status) is `unmapped`, and the operator sees it on the health panel.
  - The answer is 200 for `applied`, `duplicate`, `stale` and `unmatched`, so providers do not retry them forever. It is 500 only for an ingest error.
- **The database tick.** `notify_tick()` is scheduled by the migration with `cron.schedule('notify-tick', '* * * * *', …)`. It:
  - returns lapsed leases to `queued`;
  - fails rows past `expires_at`;
  - runs due sandbox rows (section 7);
  - closes circuits after five minutes.

  It is idempotent and does nothing that needs a key. *Reason:* the demo then shows the whole lifecycle with no Edge Function deployed, and live expiry does not depend on the dashboard cron. The live sends still need `notify-dispatch`.

### 7. The sandbox, consent and quiet hours

**The sandbox runs in the database.** `notify_sandbox_run(log_id)` answers a sandbox row the way a provider would. It feeds synthetic receipts through `notify_ingest_receipt`, the same path the webhook uses. What happens depends on the last two digits of the address: the phone number, or the digits at the end of an email's local part (`demo13@…`). It reads the address through `notify_outbound_payload`, as the dispatcher does, so the outcome is deterministic per recipient and can be chosen for a demo:
- **`13`:** a permanent failure, "Sandbox: number not reachable". This shows the failure and, in phase 2, the fallback.
- **`77`:** two transient failures, then success. This shows the retry schedule, compressed in the sandbox to one tick each.
- **Anything else:** `sent` on the first tick, `delivered` on the next, and `read` on the one after for kinds that report reads.

Every sandbox row carries `sandbox = true`. Every screen shows a "Sandbox: simulated" badge on it, and its cost is labelled "estimate (sandbox)". *Reason:* nobody should mistake a simulated delivery for a real one, which is spec 36's rule.

**Classes.** `notification_rules.class` is added, with values `transactional`, `service` or `marketing`. It is seeded:
- **`transactional`:** every `mandatory` rule, plus `payment.failed`, `order.failed`, `invoice.due`, `sub.renewing` and `sub.pricechange`;
- **`marketing`:** `digest.weekly` and `basket.abandoned`;
- **`service`:** every other rule.

The operator edits the class on the rule drawer. A mandatory rule cannot be `marketing`; the guard says so.

**Consent rules, applied by `notification_route`:**
1. **Marketing needs an explicit opt-in.** A marketing row is sent on an external kind only when a preference row for that rule names that kind, saved by the recipient after this migration (`consented_at is not null`). The seeded preferences are not consent. *Reason:* in India, Kenya and the UAE, promotional messages need consent the platform can show, and a default is not consent.
2. **A preference** that switches the rule off, or leaves out the kind, suppresses a non-mandatory row. `run_reminders` already applies this, and the trigger applies it to every other writer. A mandatory row is never suppressed by a preference; it was already moved to the kinds the recipient chose.
3. **Opt-outs.** `notification_optouts` holds: `address_hash`, kind, scope, source, at, and the inbound message id in phase 3.
   - The scope is `marketing` or `all_non_mandatory`.
   - The source is `stop_keyword`, `provider` (for example Twilio 21610 or a WhatsApp block), `operator` or `recipient` (from the preferences page).
   - An opted-out address gets no non-mandatory row on that kind.
   - A mandatory row for an opted-out kind is moved to the recipient's next chosen kind. If there is none, it goes in-app, with the detail "SMS stopped by the recipient on 12 Dec; sent in-app instead". *Reason:* the existing rule that a mandatory message can be moved but not silenced.
4. **STOP keywords** (phase 3 receives them; the table is in phase 1):
   - `STOP`, `STOPALL`, `UNSUBSCRIBE`, `CANCEL`, `END` and `QUIT` write an `all_non_mandatory` opt-out for that address and kind.
   - `START` and `UNSTOP` remove it.
   - `HELP` gets the support contact from the `support_phone` and `support_email` placeholders.
   - Each gets one transactional confirmation.
   - `notify_keywords` holds the words per market and language, editable by the operator. It is seeded in English, plus `ROKO` for IN and `SIMAMA` for KE, and `إيقاف` for AE.
5. **Quiet hours.** `notify_quiet_hours` holds per market: start, end and the classes held. It is seeded as:

   | Market | Quiet | Held |
   |---|---|---|
   | IN | 21:00–09:00 | service, marketing |
   | AE | 21:00–08:00 | service, marketing |
   | KE | 20:00–08:00 | service, marketing |

   - The recipient's time zone is the IANA name at the start of `consumer_profile.time_zone` or `enterprise_users.timezone` (for example "Asia/Kolkata (IST)" → `Asia/Kolkata`). Failing that, it is the market's new `markets.time_zone` column, seeded `Asia/Kolkata`, `Asia/Dubai` and `Africa/Nairobi`.
   - A held row gets `not_before` set to the end of the quiet period. The log shows "Held for quiet hours until 09:00".
   - Transactional rows are never held, except voice (phase 2), which is always held.
   - Email is not held, because it does not wake anybody.

### 8. Costs

- **The estimate.** `z_price_notification` keeps pricing every row from `channel_rate` at write time, against the gateway the router chose.
- **SMS segments.** They now follow the encoding. `notify_sms_segments(body)` counts GSM-7 characters at 160 and 153, and switches to UCS-2 at 70 and 67 when any character is outside GSM-7, for example Arabic or emoji. *Reason:* an Arabic SMS in AE costs more than twice what the current count says.
- **The billed figure.** It is recorded when the provider reports it: Twilio's price on the status callback, Meta's pricing object on the conversation. It goes in `provider_cost` and `provider_cost_currency`, and it is never converted.
- **Fallbacks and retries.** A fallback row carries its own estimate. A retry is billed once, because providers do not bill a refused attempt.
- **Reports.** The view `notify_cost_by_provider` gives the totals per gateway, kind, destination, currency and month: the estimate, the billed figure and the count. The Channels screen and the Notifications › Channels tab read it. No currency is converted.

### 9. New kinds (phase 2)

- **The kinds catalogue gains:**
  - `fallback_kind`: the kind tried when this one cannot carry the message;
  - `outbound boolean`: whether a rule may send on it;
  - `session boolean`: whether a reply is only allowed inside a window.

  | Kind | max_chars | needs | Fallback | Notes |
  |---|---|---|---|---|
  | `rcs` | 1024 | phone | `sms` | RCS Business Messaging agent. A handset that is not RCS-capable is reported by the provider and falls back. Reads are reported. |
  | `viber` | 1000 | phone | `sms` | Viber Business Messages through a provider partner. A number not on Viber falls back. |
  | `telegram` | 4096 | `identity` | `email` | A bot. It can only message a user who has started it, so it needs a linked identity, not a phone. |
  | `voice` | 400 | phone | `sms` | Text-to-speech in the recipient's language, or a recorded prompt (`voice_prompts`: id, language, audio URL in storage, transcript). Repeated once. DTMF 1 repeats; DTMF 9 asks for a call back (phase 3 opens a ticket). For `high` severity rules only. Always held in quiet hours. |
  | `ussd` | 182 per screen | phone | none | Inbound sessions only (`outbound = false`). Rules cannot pick it. |
  | existing `whatsapp` | | | `sms` | When there is no approved template, the number is not on WhatsApp, or the recipient blocked the business. |
  | existing `push` | | | `inapp` | When there is no device token. |
  | existing `sms` and `email` | | | none | |

- **`needs`** is widened with `identity`.
- **`channel_identities`** holds: user or partner, kind (`telegram` or `viber`), `external_id` (the chat or user id), `display_hint`, `linked_at`, `verified`, `unlinked_at`.
  - **Linking.** The recipient presses "Connect Telegram" on their preferences page. They get a deep link with a one-time token (`t.me/<bot>?start=<token>`, valid 15 minutes). The bot's `/start <token>` message comes in through `notify-webhook` and links the chat. Viber uses the same flow through its `context` parameter.
  - **Unlinking.** Either side can unlink. A Telegram "blocked" update unlinks.
- **Fallback.**
  - The trigger tries the fallback when the kind has no gateway, or the recipient has no address or identity for it.
  - The dispatcher tries it when the provider says the kind cannot reach this recipient (RCS not capable, not on Viber or WhatsApp), or the row fails permanently.
  - The fallback is a new log row with `fallback_of` set. The original is `failed` or `suppressed` with "Fell back to SMS".
  - **No duplicates.** A fallback is skipped when the same rule and ref already have a row on the fallback kind for the same recipient: "Already sent by SMS".
  - A chain stops after two hops.
  - A mandatory row whose chain ends with nothing goes in-app.
- **The existing failover is unchanged in meaning.** Failover is the same kind through another gateway; fallback is another kind. Both are shown on the delivery log's timeline.
- **New adapters:**
  - `google_rbm`;
  - `viber_partner`, the Infobip-style partner API, behind one adapter id that the operator configures;
  - `telegram_bot`;
  - `twilio_voice`;
  - `route_mobile_voice`, for outbound dialling;
  - `ussd_gateway`, an Africa's Talking-style callback;
  - a sandbox gateway for each new kind.

  No live gateway is seeded for the new kinds. *Reason:* the same as spec 36's: naming a provider with no integration claims a connection that does not exist. The operator adds one on the Channels screen.
- **Templates.** Rules may now name the new outbound kinds. The template editor checks `max_chars`. For voice it shows the spoken length (at 150 words a minute) and offers "recorded prompt" instead of text.
- **USSD menus.**
  - `ussd_menus` holds per market: `short_code` (for example `*384*21#`), `root_node` and `enabled`.
  - `ussd_nodes` holds: id, menu, text (182 characters at most, checked), and `options jsonb`. Each option is `[{key, label, next_node | action}]`.
  - **Actions** are a fixed set: `order_status` (the last three orders), `recent_notices` (the last three log rows for this number), `balance_due` (the next bill or invoice), `talk_to_us` (phase 3: opens a call-back ticket), and `end`.
  - **`ussd_sessions` is the state machine:**
    - session id (the gateway's), msisdn hash, hint, menu, `current_node`, the input path, `started_at`, `last_at`;
    - state: `active`, `completed`, `timed_out` or `failed`.
    - The timeout is 180 seconds of inactivity, which the tick enforces.
    - **Moves:** `active` → `active` (next node), → `completed` (an action or `end` answers with `END …`), → `timed_out`, → `failed` (an unknown input twice, or an action error).
  - **The step.** `ussd_step(channel, session_id, msisdn, text)` is service only. It answers `CON <screen>` or `END <screen>` within the gateway's deadline. It reads only the caller's own data, matched by MSISDN, so an unknown number sees the public menu only. `notify-webhook` routes `…/<channel_id>/ussd` to it synchronously.
  - **Reaching people by USSD.** A USSD session does not authenticate anyone more strongly than caller ID. Order details are limited to the status and the last four characters of the order id.
  - **The seed.** One menu per market on a sandbox gateway, and an operator "Try the menu" simulator on the Channels screen.

### 10. Inbound to tickets (phase 3)

- **Routes.** `POST notify-webhook/<channel_id>/inbound` for SMS (Twilio and Route Mobile MO), WhatsApp, Telegram, Viber, RCS and email.
  - Email arrives through SES inbound (an SNS notification) or SendGrid Inbound Parse. Inbound Parse has no signature, so it uses the path token.
  - The adapter's `mapInbound` returns: provider message id, from address, to address, body text, `reply_to_provider_id` (WhatsApp context, Telegram `reply_to_message`), the email `In-Reply-To`, `References` and the plus-addressed `To`, and the attachment count.
- **`inbound_messages`** holds:
  - id, channel, kind, `provider_message_id` (with `unique (channel_id, provider_message_id)`, so repeats are `duplicate`);
  - `from_address`, `from_hash`, `from_hint`, body, `received_at`;
  - the matched user, partner or account, the ticket and the message index;
  - state: `appended`, `opened`, `triage`, `consent`, `duplicate`, `throttled`, `blocked` or `ignored`;
  - `triage_note`, `decided_by`, `decided_at`.
- **`notify_ingest_inbound(channel, msg jsonb)`** is service only. In order:
  1. **Duplicate** check.
  2. **Blocklist:** an address the operator blocked is `blocked`.
  3. **Throttle:** more than 20 messages an hour from one address is `throttled`, with one auto-reply per hour.
  4. **Keywords:** an exact STOP, START or HELP word (section 7) is `consent`. It writes the opt-out and is not a ticket.
  5. **Thread match.** Each of these points to a ticket:
     - an email `To` of `care+<token>@<reply domain>`, where the token is the first 16 hex characters of an HMAC of the ticket id with the Vault secret `notify_reply_token`, so tickets cannot be guessed;
     - an `In-Reply-To` or `References` header naming a message id we sent;
     - a reply-to provider id that is one of our log rows with a `ticket_id`.
  6. **Contact match.** `notify_match_contact(kind, address)` is service only.
     - It normalises the address: E.164 from the market's dialling code for phones, lower case for emails.
     - It compares hashes against `consumer_profile`, `enterprise_users`, `partner_users`, `partner_contacts`, `telco_identities` and `channel_identities`. It reads them through their `_protected` views as the service role, never the base tables.
     - Exactly one subject is a match.
     - Two or more is `triage`, with "Matches 2 contacts".
  7. **Append or open.** For a matched subject, the message is appended to their newest ticket that is `new`, `open`, `inprogress`, waiting on them, or `resolved` inside its confirmation window, with activity in the last 14 days.
     - Otherwise a new ticket is opened: category General, priority P3, subject = the first 80 characters, `channel` = the kind's label (for example "WhatsApp"), persona and owner from the subject.
     - The insert and the append go through the existing `guard_ticket` with no change. So the SLA targets come from `support_sla`, a reply clears "waiting on the requester", and spec 24's `support_tickets_sla_estimate` keeps the clocks.
     - A reply to a `resolved` ticket is appended and does not reopen it. The desk decides, as today.
  8. **Unknown sender:** `triage`.
- **The message in the thread.** Each message is a `messages` element. The existing keys are kept, and optional ones are added:
  - `channel` (the kind);
  - `direction` (`in` or `out`);
  - `inbound_id` or `log_id`;
  - `from_hint`.

  Old messages have none of them and render as today. *Reason:* the thread stays one jsonb array, and no screen that reads it breaks.
- **Not authentication.** A message from a phone number on file is not a signed-in customer, because SMS senders can be spoofed. The ticket shows "Received by SMS from a number on file: not signed in".
  - The agent's composer warns before a reply that names an amount, an address or an account change.
  - Account changes requested by message get a sign-in link, never an action.
- **Triage inbox.** It is the new "Unmatched messages" tab on Operator › Tickets & SLA, with a count. The actions are:
  - **Link to a customer:** search by name or ticket. It writes a `channel_identities` row (or, for a phone or email, a `care_contact_links` row) with `verified = false`. Later messages from that address match it and carry "unverified link".
  - **Open a guest ticket:** persona `operator`, `opened_by` = the hint. Replies go back to the inbound address.
  - **Reply without a ticket:** refused. *Reason:* every outbound care message belongs to a ticket, so it is measured.
  - **Ignore** or **Block:** with a note, audited.

  Triage rows older than 7 days that nobody decided are `ignored` by the tick, with "No decision in 7 days".
- **Replies go back on the same channel.**
  - The composer on the ticket has "Reply on": the channel of the last inbound message (the default), "In-app only", or the requester's other kinds.
  - An `AFTER UPDATE OF messages` trigger on `support_tickets`, `support_tickets_reply_out`, sees a new desk message with an external `channel`. It writes a `transactional` log row with `ticket_id`, rule null, and the body. Its id is written back into the message as `log_id`.
  - **Per kind:**
    - **WhatsApp:** free-form inside 24 hours of the last inbound message. Outside the window, the approved template `ticket_reply_notice` ("There is a reply on your ticket {ticket}: {link}").
    - **Telegram and Viber:** free-form while the identity is linked.
    - **SMS:** at most 3 segments, with a link to the full reply when it is longer.
    - **Email:** the full reply, with `Reply-To: care+<token>@…` and `In-Reply-To` set.
    - **RCS:** free-form, falling back to SMS.
  - The delivery state of each outbound message shows on its bubble. A `failed` reply shows "Not delivered" with "Retry", or "Send another way".
- **Voice and USSD into care.** DTMF 9 on a voice call and `talk_to_us` on USSD open a ticket "Call back requested", with the hint. The reply goes by SMS.
- **Email content.** Quoted history is stripped: everything after an "On … wrote:" line or a run of `>` lines, and signatures after `-- `. Attachments are not carried. The message says "[2 attachments not carried. Ask the sender to upload them in the portal]". *Reason:* storage of unscanned files from unknown senders is a separate decision.

### 11. Personal data (spec 25)

- **Tagged in phase 1:**
  - `notification_log.recipient`: `pi`, `free_text`, `redact`, because it can be a name, a phone or an email;
  - then `pii_build_view('notification_log')`. Operator screens read `notification_log_protected`.
- **Not tagged, because they are already masked:** `address_hint` is written at route time as `pii_mask('phone', 'partial_phone', …)` or `pii_mask('email', 'partial_email', …)`. `address_hash` is a salted SHA-256 (the salt in Vault, `notify_address_salt`), which matches without revealing.
- **Tagged in phase 2:**
  - `channel_identities.external_id`: `pi`, `free_text`, `hash`;
  - `ussd_sessions` holds only a hash and a hint.
- **Tagged in phase 3:**
  - `inbound_messages.from_address`: `pi`, `free_text`, `redact`;
  - `inbound_messages.body`: `pi`, `free_text`, `redact`;
  - `care_contact_links.address`: `pi`, `free_text`, `redact`.

  The Support role holds `pii.view_pi` and sees them. A read-only analyst sees the hints only.
- **Retention.** `inbound_messages.from_address` and `body` are cleared after 90 days, once the message is on a ticket or decided. The ticket keeps its copy of the text. This is done by `notify_tick` once a day.
- **No new function reads a tagged column from a base table.** Payloads and matching read the `_protected` views as the service role.
- **Placeholders.** `notification_log.body` is not tagged. A template may still use a placeholder whose `personal` is `pi` or `pii` (spec 26); the editor already flags it. *Reason:* tagging every body would hide the whole delivery log from analysts, and a tag cannot apply to some rows only. A per-row body mask for such templates is a follow-up, listed under the risks.

### 12. Screens (shared 6D design system only)

Every screen uses PageHeader, KpiRow/KpiCard, Tabs, Table/Td kinds, StatusBadge/StatusPill, Drawer, ConfirmDialog, FilterBar, DateRangeFilter, SectionCard, Callout and the tokens. Nothing is styled one-off. Each screen degrades to today's behaviour before its migration, as every spec does.

- **Operator › Channels** (`OperatorChannels.tsx`, reworked).
  - **Page head:** the mode (a "Sandbox" or "Live" StatusBadge, with "Switch to live" through ConfirmDialog, which lists what would block it), and a KpiRow: sent today, delivery rate (24 h), failed, held for quiet hours, cost this month per currency.
  - **Gateway table:** name, kind, provider and adapter, mode badge, key status, webhook, health, rates, status, actions.
    - **Key status** reads "Set in Vault · ends 4821 · 12 Dec 2026", or "Not set". The key is never shown. There is no reveal and no field to paste it into.
    - **Webhook** shows the URL to copy, for example `https://<project>.functions.supabase.co/notify-webhook/ch-002/receipt`, and whether a receipt has arrived.
    - **Health** shows the 24 h delivery rate, the median latency and the circuit.
  - **Actions:** Edit (a Drawer with the integration record and hints), Test connection, Test send (pick a recipient), Enable or Disable.
  - **Phase 2** adds the USSD menu editor (tree view, 182-character counter) and its simulator.
- **Operator › Notifications › Delivery log.** The History tab is renamed and extended.
  - **Columns:** time, rule, kind, gateway (with the Sandbox badge), recipient (the hint), class, state, attempts, cost (the estimate, plus the billed figure when known).
  - **Filters:** the existing ones, plus gateway, class, "fallbacks only" and "held".
  - **Row drawer:** the timeline (queued, held until, each attempt with HTTP status and ms, failover, sent, receipts, fallback chain), the provider message id, and the ticket link.
  - "Retry now" on a `failed` row re-queues it once, audited.
- **Operator › Notifications › Channels tab.** It stays the per-kind summary. It now reads the health and cost views, and links to Operator › Channels for gateways and keys, so the key status is shown in one place only.
- **Operator › Tickets & SLA › Unmatched messages** (phase 3): the triage inbox above. Each row shows the kind chip, the hint, the first line, received, and suggested matches.
- **Ticket thread** (operator, and each requester's ticket view):
  - each message shows a channel chip (WhatsApp, SMS, Email, Telegram and so on) and, for outbound messages, the delivery state;
  - the composer has "Reply on";
  - the provenance line says "Opened by WhatsApp from •••• ••27".
- **Preferences** (each persona's existing Notifications page):
  - the new kinds appear where a rule uses them;
  - marketing rules show an explicit consent switch per kind, with the date it was given;
  - "Connected apps" holds Connect or Disconnect for Telegram and Viber;
  - a stopped kind shows "SMS stopped on 12 Dec because you replied STOP", with Resume;
  - the quiet hours are stated, read-only: "We don't send non-urgent messages between 21:00 and 09:00 India time".

### 13. Access and grants

- **Operator only, audited under a new `Messaging` audit category:**
  - `save_notify_mode`, `save_channel_integration`, `notify_test_send`, `test_channel`;
  - `save_quiet_hours`, `save_notify_keyword`, `save_ussd_node`;
  - the triage decisions and `retry_notification`.
- **Service role or scheduler only:**
  - `notify_due`, `notify_outbound_payload`, `notify_mark_sent`, `notify_mark_ping`;
  - `notify_ingest_receipt`, `notify_ingest_inbound`, `notify_match_contact`;
  - `ussd_step`, `notify_secret`, `notify_tick`, `notify_sandbox_run`.
- **Recipients:**
  - `save_my_marketing_consent`, `save_my_optout` and `link_my_identity` (start and unlink) act on the caller's own rows only.
  - Requesters read their own tickets' message states through the existing ticket policies, plus a narrow function `my_ticket_delivery(ticket)` that returns the state per `log_id`, with no provider detail.
- **New tables** have RLS. There are no insert, update or delete grants to `anon` or `authenticated`; writes go through the functions.

### Recorded by the controller (2026-12-24)

- **Three phases;** phase 1 (delivery for the existing five kinds) is built first. Phase 3 may jump ahead of phase 2 if the user wants care before reach.
- **The log is the queue.** There is no separate outbox, and a routing trigger bridges the two existing senders without copying them.
- **The sandbox is the default mode.** A sandbox gateway per kind runs in the database under a one-minute `pg_cron` tick, so the demo shows delivery, retries and receipts with no keys or Edge Functions. Live mode is refused until every kind in use has a verified live gateway.
- **Keys only in Vault.** `secret_hash` is no longer written. "Verified" now means a passing provider ping, not a complete form.
- **Consent.** Marketing needs explicit, dated opt-in. STOP stops every non-mandatory message on that kind. A mandatory message is moved, never silenced. Quiet hours are per market and hold service and marketing (and all voice), not transactional.
- **Fallback is between kinds; failover is between gateways.** RCS, Viber, WhatsApp and voice fall back to SMS, Telegram to email and push to in-app, at most two hops, never duplicating a kind already sent.
- **USSD is inbound only.** It is a session menu with a 180-second state machine, not an outbound kind.
- **Test sends are capped per operator, not per gateway** (controller decision, 2026-12-29, fix round 2): 10 an hour for each operator, counted under a lock on their own profile row, and only to the listed operator and demo recipients. The operator is the abuse unit; a per-gateway cap let one operator send 10 through every gateway.
- **Inbound opens or appends to tickets** through the unchanged `guard_ticket`, so spec 24's clocks apply as they are. Unknown or ambiguous senders go to triage. A message from a number on file is not authentication.
- **No live provider is seeded for the new kinds.**

## Not changing

- `enquiry_send` and `run_reminders`. Their rows are routed by the trigger.
- `notification_fill`, `notification_placeholders` and the placeholder editor.
- `guard_preference`, `guard_channel_failover`, `channel_cost` and `rate_for`.
- `guard_ticket`, `support_sla`, `ticket_sla`, `ticket_escalations`, `ticketing_outbox`, `ingest_ticket_sla` and the SLA panel.
- The ticket `messages` shape: keys are only added.
- `run_nightly` and its jobs. The new work runs on its own `notify-tick` cron, not as a nightly job.
- In-app delivery.
- `supabase/functions/financing-*` and `_shared/financing/`.
- `pii_mask`, the masking rules and the unmask grants.
- The TMF hubs (spec 34) and seller endpoints (`publish_event`). They are not notifications to people.

## Migration (for the user to apply)

Each phase is one transaction, idempotent, with its self-check last inside a savepoint rolled back with `ZZ999`.

**Rules for every self-check:**
- Only a defect in the migration's own objects raises. On live data it NOTICEs and skips.
- **Init-plan rule:** no IF calls a writing function together with scalar subqueries that read what it wrote. The writing functions are:
  - phase 1: `notify_mark_sent`, `notify_ingest_receipt`, `notify_sandbox_run`, `notify_tick`, `notify_test_send`, `save_notify_mode`;
  - phase 2: `ussd_step`;
  - phase 3: `notify_ingest_inbound` and the triage decisions.

  Each call is made in its own statement into a variable, and its effects are read in the next statement.
- **No `= any ((select f()))`.** Lists are read into a `text[]` variable first, or cast `::text[]`.

### Phase 1: `20261224100000_notifications_are_delivered.sql`

**Preflight.** It raises "apply … first" if any of these is missing:
- `notification_placeholders` (spec 26);
- `pii_build_view` (spec 25);
- `ticket_sla` (spec 24);
- `tmf_settings` (spec 34);
- `reseller_links` (spec 35);
- `vault.create_secret`;
- the `cron` schema.

**Contents:**
- **Settings and markets:** `notify_settings` (seeded `sandbox`), and `markets.time_zone` with its seed.
- **Columns:**
  - `notification_rules.class` with its seed and guard;
  - the `notification_log` columns and the widened state check;
  - `operator_channels.mode`, `adapter` and `webhook_token_hint`;
  - `notification_templates` and `notification_step_templates` gain `wa_template`, `wa_language` and `wa_params`;
  - `notification_preferences.consented_at`.
- **Tables:** `notification_attempts`, `notification_receipts`, `notify_status_map`, `notification_optouts`, `notify_keywords` and `notify_quiet_hours`, each with RLS and narrowed grants.
- **The seed:** four sandbox gateways with integrations and rates; the adapters on the six live gateways; the status maps for the six live adapters and the sandbox; the keywords; the quiet hours.
- **Functions:**
  - routing: `notification_route` (trigger), `notify_pick_channel`, `notify_has_address`, `notify_sms_segments`;
  - secrets and settings: `notify_secret`, `notify_secret_present`, `save_notify_mode`, `save_channel_integration`;
  - `channel_configured` and `test_channel`, replaced (latest copies, from 20260807120000, with only the stated changes);
  - testing: `notify_test_send`, `notify_mark_ping`;
  - dispatch: `notify_due`, `notify_outbound_payload`, `notify_mark_sent`;
  - receipts and the tick: `notify_ingest_receipt`, `notify_sandbox_run`, `notify_tick`, `retry_notification`;
  - `save_quiet_hours`, `save_notify_keyword`, `save_my_marketing_consent`, `save_my_optout`.
- **Views:** `notify_channel_health` and `notify_cost_by_provider`.
- **Cron:** `cron.schedule('notify-tick', '* * * * *', 'select public.notify_tick()')`, unscheduled first if present.
- **Personal data:** the `pii_columns` row for `notification_log.recipient`, then `pii_build_view('notification_log')`.
- **Help:** the help article "How messages are delivered".

**Self-check** (a ZZ shopper with a phone and an email, in sandbox mode):
1. A row written the way `enquiry_send` writes it (`suppressed`, "No gateway is connected for sms") becomes `queued` on `ch-sbx-sms`, with class, hint, hash, expiry and cost. An `inapp` row is untouched.
2. Sandbox lifecycle: three ticks move an ordinary row to `sent`, then `delivered`; a WhatsApp row also reaches `read`. A `13` address is `failed` (permanent). A `77` address has two attempts and then `sent`.
3. Receipts: the same receipt twice gives `applied` then `duplicate`. `delivered` after `read` is `stale`. An unknown status is `unmapped`. An unknown message id is `unmatched`.
4. Consent: a marketing row without dated consent is `suppressed`. An opted-out SMS address gets no service row. A mandatory row to it moves to email, with the detail.
5. Quiet hours: a service SMS at 22:00 IST gets `not_before` 09:00 IST. A transactional one is not held. An email is not held.
6. Retries: `notify_mark_sent` with transient failures walks 1, 5, 30 and 120 minutes, fails over after `retry_attempts` on one gateway, and is `failed` after 5 attempts. A permanent failure is `failed` at once.
7. Leases: a `sending` row whose lease lapsed is `queued` again after a tick. Two concurrent `notify_due` calls never return the same row (checked with two claims in sequence under `skip locked`).
8. Mode: `save_notify_mode('live')` is refused while sms has no verified live gateway, and names it.
9. Secrets: `notify_secret` refuses a non-service caller with 42501 and a bad name. `save_channel_integration` refuses a secret-looking hint.
10. Personal data: `notification_log_protected` masks `recipient` for a role without `pii.view_pi`. No new function reads a tagged base column. `notify_outbound_payload` is executable by `service_role` only.
11. Segments: a 70-character Arabic body is 1 segment and a 71-character one is 2. A 160-character GSM body is 1.
12. `enquiry_send` and `run_reminders` are unchanged (md5 of `pg_get_functiondef` before and after). `run_nightly` is unchanged.

### Phase 2: `20261224200000_more_ways_to_reach_people.sql`

**Preflight:** phase 1's `notify_settings`.

**Contents:**
- the five kinds;
- `notification_kinds.fallback_kind`, `outbound`, `session`, and `needs` widened;
- the sandbox gateways for `rcs`, `viber`, `telegram`, `voice` and `ussd`;
- `channel_identities` and its link tokens;
- `voice_prompts`;
- `ussd_menus`, `ussd_nodes` and `ussd_sessions`, with one sandbox menu per market;
- the fallback logic in `notification_route` and `notify_mark_sent` (replaced from phase 1);
- `link_my_identity`, `ussd_step` and `save_ussd_node`;
- the tick gains USSD timeouts;
- the status maps;
- the `pii_columns` row for `channel_identities.external_id`.

**Self-check:**
- RCS to a sandbox non-capable number falls back to one SMS row with `fallback_of`, and a second fallback is not written when SMS was already sent.
- Telegram without an identity falls back to email.
- Voice is held in quiet hours even when transactional.
- A rule cannot name `ussd`.
- `ussd_step` walks root → order status → `END`, refuses an input that is not on the menu, and times out after 180 s.
- A node over 182 characters is refused.
- A two-hop chain stops.

### Phase 3: `20261224300000_messages_open_and_answer_tickets.sql`

**Preflight:** phase 1 (and phase 2 if it is applied; it is optional for this phase).

**Contents:**
- `inbound_messages` and `care_contact_links`;
- `notify_ingest_inbound`, `notify_match_contact` and the reply-token functions;
- the triage functions (link, guest ticket, ignore, block);
- the `support_tickets_reply_out` trigger and `my_ticket_delivery`;
- the `ticket_reply_notice` template;
- the keyword handling;
- retention in the tick;
- the `pii_columns` rows and `pii_build_view('inbound_messages')`.

**Self-check:**
1. An SMS from the ZZ shopper's number with no open ticket opens one, at P3, with SLA targets from `support_sla` and a `ticket_sla` row as `local_estimate`.
2. A second SMS appends to it and clears "waiting on the requester".
3. An email to the ticket's `care+<token>` appends to that ticket even from another address. A forged token goes to triage.
4. An unknown number goes to `triage`. A number on two accounts goes to triage with "Matches 2 contacts".
5. `STOP` writes an opt-out and opens no ticket. `START` removes it.
6. A desk reply with `channel = 'sms'` writes one transactional log row with `ticket_id`, and the message gets its `log_id`. A WhatsApp reply outside 24 hours uses `ticket_reply_notice`.
7. The same inbound message twice is `duplicate`, and the ticket has one new message.
8. `guard_ticket` and `support_tickets_refresh_sla` are unchanged (md5).
9. `inbound_messages_protected` masks `from_address` and `body` for a role without `pii.view_pi`.

## Edge Functions and deployment (for the user to do by hand)

The demo works without any of this, in sandbox mode. These steps are needed for real delivery. Do them after phase 1 is applied, and again for phase 2 and phase 3 as each adds adapters and routes.

1. **Deploy the functions.**
   - `supabase functions deploy notify-dispatch` (JWT verification kept).
   - `supabase functions deploy notify-webhook --no-verify-jwt`.
2. **Set the dispatch secret** as a function secret: `supabase secrets set NOTIFY_DISPATCH_SECRET=<random 32+ characters>`.
3. **Schedule the dispatcher.** In the dashboard, under Integrations › Cron, add a job every minute that POSTs to `/functions/v1/notify-dispatch` with the header `x-dispatch-secret`. The `notify-tick` database job is scheduled by the migration and needs nothing.
4. **Put each provider's keys in Vault.** Use `select vault.create_secret('<secret>', 'notify_<channel_id>_api')` and, where the provider signs callbacks, `…_webhook`. For example:
   - **Route Mobile:** the API password, plus a path token;
   - **Twilio:** the auth token;
   - **SES:** the access key id and secret as `id:secret`;
   - **SendGrid:** the API key, plus the event webhook's public key;
   - **FCM:** the service-account JSON;
   - **Meta:** the system-user token, plus the app secret.

   Also create `notify_address_salt` and `notify_reply_token` (phase 3), each 32 or more random characters. Then enter only the last four characters as hints on the Channels screen.
5. **Register the webhook URLs with each provider:**
   - `https://<project>.functions.supabase.co/notify-webhook/<channel_id>/receipt`, and in phase 3 `…/inbound`;
   - **Twilio:** the status callback and the messaging webhook;
   - **Meta:** the webhook, with its verify token;
   - **SendGrid:** the event webhook (signed) and Inbound Parse, with `?t=<token>`;
   - **SES:** an SNS topic subscribed over HTTPS;
   - **Route Mobile:** the DLR and MO URLs, with `?t=<token>`;
   - **phase 2:** Telegram `setWebhook` with a `secret_token`, the Viber webhook, the RBM webhook with its client token, and the USSD callback URL `…/ussd?t=<token>`.
6. **Register senders and templates where the market requires it:** DLT headers and templates in India, a sender ID in Kenya, and WhatsApp template approval. Then enter `wa_template` on each WhatsApp template.
7. **Email replies (phase 3):** set the reply domain's MX to SES inbound or SendGrid Inbound Parse.
8. On the Channels screen, **Test connection** for each live gateway, then **Test send**. When every kind in use is verified, **Switch to live**.

## Tests

- **Unit** (`src/lib/notify.ts` and `supabase/functions/_shared/notify/`):
  - the segment count for GSM-7 and UCS-2;
  - the quiet-hours window across midnight and per time zone, and the IANA name parsed from "Asia/Kolkata (IST)";
  - the class and consent decision table;
  - the retry schedule and the failover step;
  - the fallback chain (two hops, no duplicate kind);
  - the state ranks;
  - each adapter's request shape and `mapReceipt`, from recorded provider bodies;
  - each signature check, with a known good and a known bad vector per provider, and `safeEqual`;
  - email quote stripping;
  - the keyword matcher (case, spaces, per market);
  - the reply-token format;
  - the USSD screen length and the `CON`/`END` rendering.
- **DOM:**
  - Channels: the mode badge, switch-to-live refused with the list, key status that never shows a key, test send, health;
  - the delivery log's filters and drawer timeline, with the Sandbox badge;
  - the Notifications Channels tab linking to Channels;
  - the triage tab's actions;
  - the ticket thread's channel chips, delivery states and "Reply on";
  - preferences: marketing consent, STOP resume, Connect Telegram, the quiet-hours line;
  - each screen degrading before its migration.
- **Migration (text checks):**
  - `enquiry_send`, `run_reminders`, `guard_ticket` and `run_nightly` are not in any phase file;
  - the bridge matches the exact detail `No gateway is connected for ` that both senders write, checked against their latest definitions;
  - each replaced function is the latest copy, with only the stated changes;
  - the init-plan rule;
  - no `= any ((select`;
  - no personal column added to `notification_log` except the hash and the hint;
  - the self-check is wrapped in `ZZ999`.
- **After apply (live, read only):**
  - a sandbox reminder from the demo moves through `queued`, `sent` and `delivered` within three minutes;
  - `notification_log_protected` masks for the analyst role;
  - re-run `nightly.integration`, which must be unchanged;
  - after phase 3, a simulated inbound WhatsApp message from the demo shopper opens a ticket with an SLA.

## Order

- **Phase 1** on branch `notify-delivery`:
  1. the columns, settings and routing trigger;
  2. the sandbox and the tick;
  3. consent and quiet hours;
  4. dispatch and receipts in SQL;
  5. the Edge Functions and the six live adapters;
  6. the Channels screen and the delivery log;
  7. preferences (marketing consent, STOP).
- **Phase 2** on `notify-kinds`, after phase 1 is applied.
- **Phase 3** on `notify-care`, after phase 1 is applied.
- **On each merge:** README ("What changed recently"; the nightly table gains a note that `notify-tick` runs every minute outside the nightly run), `backlog.md` and memory, in the same push. List the migration to apply and the deployment steps.

### Risks to watch

- **The bridge matches text.** If anyone rewrites the "No gateway is connected for" detail in a sender, those rows stop being routed and silently stay `suppressed`. The text check guards the files; the delivery log's "suppressed by reason" count shows it live.
- **Live mode has real cost.** A rule switched to SMS for every order event in three markets is a bill. The cost KPI and the per-month view are the only brake. A spend cap per gateway is a follow-up.
- **Spoofed senders.** Inbound matching by phone trusts caller ID. The "not signed in" line and the composer warning are the defence, not a control.
- **Regulatory registrations** (DLT in India, sender IDs in Kenya, WhatsApp templates) take weeks and are outside the code. Until they exist, live SMS in IN fails at the carrier. The adapters report the carrier's code, so the cause is readable.
- **Quiet hours and time zones.** Business users with no time zone fall back to their market, which is wrong for a buyer travelling. This is accepted.
- **Personal placeholders in bodies.** A template that puts an address or a name into the body shows it in the delivery log to every operator who can read the log. Keep such placeholders out of templates until the per-row mask exists.
- **The one-minute database tick runs forever.** It is cheap when idle (indexed on state and `not_before`), but it is one more cron job to know about. The README says so.
