# Spec 34: TM Forum Open APIs for the catalogue, quotes and partnerships

On 2026-12-22 the user asked for TMF620 Product Catalogue, TMF648 Quote Management and "TMF650 Partnership Management", so that telecom operators and enterprise IT can integrate without custom work. The user left the decisions to Claude. They are recorded below, each with its reason.

## Today

**Nothing serves an API.** There is no `supabase/functions` folder and no Edge Function. There is a developer portal that describes APIs no server answers:

- **The register.** `operator_apis` lists seven APIs. `api_versions` gives each a lifecycle and a base path. `api_endpoints` documents the operations with worked examples, and `api_spec()` turns those rows into OpenAPI.
  - `api_specs` records the TM Forum files kept in `public/specs`.
  - The TMF620 file is **v5.0.0**. `AP-CAT@5.0.0` is current, at `/tmf-api/productCatalogManagement/v5`. `AP-CAT@4.0.0` is deprecated, with a sunset of 2026-12-31.
  - The documented TMF620 examples are not TMF shapes. For example, `GET /productOffering` answers `{"totalCount", "items"}`.
  - The token URL in the generated spec is `https://api.aventa.com/oauth2/token`, which does not exist.
  - `tmf_standard` is the TM Forum register. TMF648 is in it. TMF668 and TMF650 are not.
- **Applications and keys** (`20260806350000`, `…360000`, `…520000`):
  - `api_applications` belong to a seller only (`partner_id not null`).
  - `api_credentials` holds a client id per environment, with the secret bcrypt-hashed and shown once. Rotation has a grace window, and revocation needs a reason. `api_credential_state` says whether a key works right now.
  - `operator_api_subscriptions` ties an application to an API version, with scopes, `rate_limit_per_min` (default 60) and `quota_per_day` (default 10,000). Production needs the desk's approval.
  - `api_call_log` counts calls.
  - `sandbox_call()` is the portal's "Try it". It checks the key, subscription and scope, returns the seller's real rows, and echoes writes without saving them.
- **Events.** `event_topics` holds nine marketplace topics. `partner_endpoints` are seller webhooks, with topic names checked against the catalogue. `event_subscribers` is the hub listing view. `publish_event()` **simulates** delivery into `event_deliveries`; nothing makes an HTTP call. `pg_net` is not used anywhere. Spec 24's `ticketing_outbox` is the only outbox, with states pending, sent, confirmed and failed.
- **Catalogue:**
  - `categories`;
  - `products`, with status `draft | pending | rejected | scheduled | live | paused | suspended | retired`, model, `billing_period`, `audiences`, `specs` jsonb, `go_live_on`, `paused_reason`, `retired_on` and so on;
  - `product_prices`, one row per currency, with floor and list;
  - `product_markets` and `markets`, where a market selects its currency;
  - `bundle_templates` / `bundle_slots` / `bundle_options` (spec 7);
  - `account_prices` (spec 9).
- **Quotes (spec 6, with 9 and 10 on top):**
  - `enquiries` of type `quote`, with status `submitted | quoted | accepted | declined | withdrawn` and expiry judged on read;
  - `enquiry_lines`, `enquiry_messages` and `enquiry_events`;
  - `raise_quote()` and `send_quote()`;
  - the buyer's accept, decline and withdraw are status updates checked by `guard_enquiry`;
  - routing to one seller, or to the desk when a quote has several sellers;
  - on desk quotes, sellers price through `propose_line_price` and never read the desk's price;
  - after acceptance, "Add to requisition" in the business console moves the lines, a separate step from accepting.
- **Partnership:**
  - `applications` (renamed from `partner_applications`; `kind_of` seller or business), with state `draft | submitted | accepted | withdrawn` and a stamped requirement version (spec 21);
  - `onboarding_gates` per partner;
  - `onboarding_requirement_sets` and `onboarding_requirement_versions` per audience and market;
  - `partner_markets`;
  - `partner_category_plans` (spec 23: one accepted plan per category) over `commission_plans`.
- **Personal data (spec 25).** `partners.contact` and `email`, `applications.contact_name`, `email` and `phone`, `enterprise_users` and others are tagged. They are read through `<table>_protected`, and API grants on the tagged base columns are revoked. `api_applications.contact_name` and `contact_email` are **not** tagged, though they name a person.
- **Identity.** `current_persona()`, `current_partner_id()` and `current_account_id()` all read `profiles` by `auth.uid()`. `enquiry_buyer()` needs an active `enterprise_users` row whose `user_id` is the caller.

## Decisions

### 1. Which standards: TMF620 v5, TMF648 v4 and TMF668 v4 (not TMF650)

- **TMF668 Partnership Management, not TMF650.** TM Forum's TMF650 is *Onboarding Management* (R16, no current version). Partnership Management is **TMF668**, whose v4.0 has `partnershipSpecification` and `partnership` as its resources and a CTK. Reason: the user named the resource model they want, and TMF668 is where it lives. The open risks below ask the user to confirm this.
- **TMF620 at v5.0.0.** Reason: the portal already publishes the v5 file as current, and v4 is deprecated with a sunset of 2026-12-31. Building a version nine days before its sunset is wasted work.
- **TMF648 and TMF668 at v4.0.0.** Reason: v4 is the version with published conformance profiles and CTKs for both, and the version operators run today. A later v5 is a new base path beside this one, not a break.
- `tmf_standard` gains `TMF668 Partnership Management (Party)`. `operator_apis` gains `AP-QUO` (TMF648, "Quotes") and `AP-PSH` (TMF668, "Partnerships"). `api_versions` gains `AP-QUO@4.0.0` at `/tmf-api/quoteManagement/v4` and `AP-PSH@4.0.0` at `/tmf-api/partnershipManagement/v4`. The two official OpenAPI files go into `public/specs`, with `api_specs` rows, as was done for the other seven. They are Apache-2.0, from TM Forum's GitHub.

### 2. Phasing: one branch, built in three parts, deployed once

- **One branch, `tmf-open-apis`, built in this order:**
  1. the shared layer (token, auth, errors, paging, hubs, outbox) with TMF620;
  2. TMF648;
  3. TMF668.

  Reason: the shared layer is most of the work and all three need it. Splitting into branches would review it three times.
- **TMF620 is read-only and comes first.** Reason: it touches no state, so it proves the auth and RLS path with nothing at stake.
- Each part is usable once the function is deployed. If the branch has to stop early, it stops after a complete part.

### 3. Scope per API

| API | Resources | Operations | Who |
|---|---|---|---|
| TMF620 v5 | `catalog`, `category`, `productOffering`, `productSpecification`, `productOfferingPrice` | GET list and GET by id, with filtering, `fields` and paging. No POST, PATCH or DELETE. | seller, business account, operator clients |
| TMF648 v4 | `quote` | GET list and GET by id. POST (business account). PATCH `state` and `note` (business account). No DELETE. | business account (read and write), seller (read, quotes routed to it) |
| TMF668 v4 | `partnershipSpecification`, `partnership` | GET list and GET by id only | seller (its own), operator (all) |
| all three | `hub` | POST `/hub` and DELETE `/hub/{id}` | any client with the API's read scope |

- **No catalogue writes.** A listing change goes through the seller console's review flow and the floor and market guards. An API path would need all of them again. The documented `POST` and `PATCH /productOffering` rows on `AP-CAT@5.0.0` are removed from the reference, and a subscription that already holds `catalogue:write` keeps it harmlessly.
- **Sellers do not answer quotes through the API in this branch.** `send_quote` and desk proposals stay in the console. Reason: the buyer side is what enterprise IT asked for, and seller pricing has the floor warnings and desk privacy rules of specs 10 and 10a. This is listed as a follow-up.
- **TMF668 is read-only.** Applying to sell stays the access-code flow. Reason: an application holds bank and tax details, and there is no safe external party to create one on behalf of an applicant yet.
- **Not built:**
  - TMF669 Party Role: roles are carried inside `partnership.partner[].role`;
  - TMF651 Agreement: the commission agreement is shown as a reference and an extension;
  - TMF622 ordering of an accepted quote.

  These are recorded as later items.
- **Demo and sales enquiries** are never TMF648 quotes. The quote view selects `type = 'quote'` only.

### 4. Mapping

TMF names are on the left. "Left out" means the marketplace has no home for the field, and the field is omitted rather than sent empty. Every resource carries `@type`. Marketplace extensions use `@type: "Marketplace<Resource>"` with `@baseType` set to the TMF name, which is TM Forum's own extension pattern.

**TMF620: catalog.** There is one catalog per market (`CAT-IN`, `CAT-AE` and `CAT-KE`). Reason: price and availability are per market, so a market is the unit a buyer's system can load.

| TMF | From |
|---|---|
| id, name | `CAT-<markets.code>`, "Aventa <markets.name>" |
| category[] | every category with at least one live offering in that market |
| lifecycleStatus | `Launched` |
| relatedParty | the marketplace (organisation) |
| validFor, version, lastUpdate | left out |

**TMF620: category.**

| TMF | From |
|---|---|
| id, name, description | `categories.id`, `name` and `blurb` |
| isRoot | `true`. `products.sub_category` is free text with no table, so there are no subcategories |
| productOffering[] | refs to the visible offerings |
| lifecycleStatus | `Launched` |

**TMF620: productOffering** (from `products`, plus `bundle_templates`).

| TMF | From |
|---|---|
| id, name, description | `products.id`, `name` and `description` |
| lifecycleStatus | draft → `In design`, pending → `In test`, rejected → `Rejected`, scheduled → `Approved`, live → `Launched`, paused → `Suspended`, suspended → `Suspended`, retired → `Retired`. This is one immutable function, `tmf_lifecycle(text)` |
| statusReason | `paused_reason` or `retired_reason` |
| validFor | start `go_live_on`, end `retired_on` |
| isSellable | `status = 'live'` |
| isBundle | false. A `bundle_templates` row is an offering with `isBundle: true` |
| bundledProductOffering[] | for a template, each option's product, with `bundledProductOfferingOption` lower and upper from the slot's `min_pick` and `max_pick` |
| category[] | `category_id` |
| place[] | `product_markets` |
| marketSegment[] | `audiences` (consumer or enterprise) |
| productSpecification | ref `PS-<product id>` |
| productOfferingPrice[] | refs, below |
| lastUpdate, version, channel, agreement, attachment, SLA, terms | left out (no column) |
| never sent | `cost`, `floor_price`, `comm`, `was_price`, `stock`, rating and reviews, `tags` |

**TMF620: productSpecification**, one per product.

| TMF | From |
|---|---|
| id, name, productNumber | `PS-<id>`, `name`, `id` |
| brand | the seller's `partners.name` |
| relatedParty[] | the seller organisation, role `seller`. Never the contact person |
| productSpecCharacteristic[] | each key of `products.specs`, with `valueType: string` and one value |
| lifecycleStatus | same as the offering |

**TMF620: productOfferingPrice.**

| TMF | From |
|---|---|
| id | `POP-<product>-<currency>` per `product_prices` row |
| priceType | `oneTime` for `oneoff`; `recurring` otherwise, with `recurringChargePeriodType` and `Length` from `billing_period` |
| price | `{unit: currency, value: price}` |
| place[] | the markets whose currency it is |
| tax[] | `{taxCategory: markets.tax_label, taxRate: products.tax_rate}` |
| extension `priceIncludesTax` | `products.price_includes_tax` |
| account price | `POP-AP-<account_prices.id>`, named "Account price", with `validFor` from `starts_on`/`ends_on`. Only an account's own client sees it, because `account_prices` RLS decides |
| bundle discount | `POP-BT-<id>`, `priceType: discount`, `percentage: discount_pct` |
| left out | `was_price`, `list_price`, `floor_price`. Spec 32's usage meters come later, as `priceType: usage` once spec 32 is merged |

**TMF648: quote** (from `enquiries` of type `quote`).

| TMF | From |
|---|---|
| id | `enquiries.id` |
| externalId | `tmf_quote_refs.external_id` (new; see Migration) |
| description | `subject` |
| state | submitted → `inProgress`, quoted → `approved`, accepted → `accepted`, declined → `rejected`, withdrawn → `cancelled`. `pending` is not used. An expired `quoted` quote stays `approved`, with `validFor.endDateTime` in the past and the extension `expired: true`. This is `tmf_quote_state(status, expired)` |
| quoteDate | `created_at` |
| requestedQuoteCompletionDate | `needed_by` |
| effectiveQuoteCompletionDate | the latest `enquiry_events` move to `quoted` |
| validFor.endDateTime | the end of `valid_until`, in UTC |
| version | the number of times it was quoted (re-quotes count) |
| note[] | `enquiry_messages`, with `author` as the role word (buyer, seller or marketplace), never the person's name |
| relatedParty[] | the account (organisation, role `customer`), and the routed seller (role `seller`) or the marketplace desk (role `marketplace`). No individual |
| quoteItem[] | `enquiry_lines`: `id`, `quantity`, `action: add`, `state` (the quote's), and `productOffering {id, name}` |
| quoteItem.quoteItemPrice[] | once quoted, one entry, "Quoted price": the line total `quoted_unit_price × quantity` as `taxIncludedAmount` or `dutyFreeAmount` per `price_includes_tax`, in the quote's currency. On a POST, an entry named "Target" sets `target_unit_price` |
| quoteTotalPrice[] | the sum, only when every line is priced (`quoteTotals`) |
| left out | `category`, `contactMedium`, `agreement`, `billingAccount`, `productOfferingQualification`, `authorization`, `expectedFulfillmentStartDate`, `instantSyncQuote` (always false) |

**TMF648 writes:**

- **POST:** `quoteItem[].productOffering.id`, `quantity`, the optional target price, `requestedQuoteCompletionDate`, `description` and `note[0].text` go to `raise_quote()`. Routing, currency and the asker come from the catalogue and the integration user, as spec 6 requires. Anything else in the body is ignored and named in an `X-Ignored-Fields` header.
- **PATCH** (`application/merge-patch+json`), as the integration user:
  - `state: accepted` means accept;
  - `state: rejected` means decline, and needs a `note` whose text becomes `decline_reason`;
  - `state: cancelled` means withdraw;
  - a `note` alone appends a message.

  Anything else is a 400 that lists what can be patched. `guard_enquiry` stays the only judge: `can_raise`, expiry and the allowed transitions.
- **Accepting does not add to a requisition.** The buyer uses "Add to requisition" in the console, as it does today. Reason: spec 6 deliberately keeps accepting and the requisition separate, and the requisition has its own price, stock and budget checks.

**TMF668: partnershipSpecification**, one per published seller requirement version (spec 21).

| TMF | From |
|---|---|
| id, name | `PSP-<market>-v<version>`, "Selling on Aventa: <market or Default>" |
| validFor.startDateTime | `effective_from` |
| roleSpecification[] | `seller` and `marketplace`. The seller role's `agreementSpecification[]` lists refs to the live `commission_plans` (name, category) |
| extension `onboardingStep[]` | each step's name, owner and target days, and each document's label and regulatory reference |
| left out | retired versions, drafts, business and shopper sets |

**TMF668: partnership**, one per seller.

| TMF | From |
|---|---|
| id | the partner id once accepted. Otherwise, the id of a submitted seller application. Drafts and withdrawn applications are never shown |
| name | `partners_protected.name` or `applications_protected.company` |
| specification | ref to the application's stamped requirement version |
| partner[] | `{role: seller, engagedParty: {id, name, @referredType: Organization}}` and `{role: marketplace}` |
| extension `onboardingState` | `submitted`, `onboarding`, `live` or `suspended`, from the application state and `partners.status` |
| extension `gate[]` | gate name, status and `reviewed_at`. No reviewer or submitter names |
| extension `market[]` | `partner_markets` code and state |
| extension `categoryAgreement[]` | `partner_category_plans` with state `proposed` or `accepted`: category, plan name, state and `effective_from`. No `accepted_by` |
| left out | contact person, email, phone, bank and tax, documents |

Spec 25 applies to every view: partner and application rows are read through `partners_protected` and `applications_protected`, and no TMF view reads a tagged column from a base table. The self-check proves this.

### 5. Hosting: one Edge Function for the APIs, one for delivery

- **`tmf-api`** serves all three APIs and the token endpoint. Supabase prefixes a function's name, so the public paths read like TM Forum's:
  - `https://<ref>.supabase.co/functions/v1/tmf-api/productCatalogManagement/v5/…`
  - `…/functions/v1/tmf-api/quoteManagement/v4/…`
  - `…/functions/v1/tmf-api/partnershipManagement/v4/…`
  - `…/functions/v1/tmf-api/oauth2/token`

  Reason: one deploy, one shared layer, and the TM Forum path shape without a proxy. A custom domain can later drop the prefix without any code change.
- **`tmf-hub-dispatch`** sends outbox rows to listeners (decision 9).
- **Why not PostgREST alone.** TMF needs things PostgREST cannot give: the token endpoint, `href`, TMF errors, `X-Total-Count` and 206 paging, merge-patch, hub callbacks and signed delivery. Reason: the shape lives in the function and the rules in the database.
- **The resource JSON is built in SQL views**, `security_invoker = on`, one per resource. Examples: `tmf620_product_offering`, `tmf648_quote`, `tmf668_partnership`. Each view has the filter columns beside a `resource jsonb`. The function adds `href` and applies `fields` and paging. Reason: RLS runs inside the view, the dispatcher and the self-check reuse the same mapping, and the function stays thin.
- The pure TypeScript (filter parsing, paging, errors, merge-patch checking, `fields` projection) lives in `supabase/functions/_shared/tmf/`, with no Deno-only imports, so Vitest can test it.
- **The user deploys by hand** (see Edge Functions). This is the repo's first function: it adds `supabase/config.toml`, with `verify_jwt = false` for `tmf-api` only.

### 6. Auth: OAuth2 client credentials over the existing keys, with RLS deciding rows

- **Token.** `POST /oauth2/token` takes `grant_type=client_credentials` and the client id and secret (HTTP Basic or form), with an optional `scope`.
  - The function calls `tmf_issue_token(client_id, secret, scopes)`, which is executable by `service_role` only. It checks the secret with `crypt()` against `secret_hash`. The credential must be `active` or `retiring`, its application `active`, and the subscription for that API version `active` in that environment. The scopes asked for must be a subset of the subscription's.
  - The token is **opaque**: 32 random bytes. Only its sha256 is stored, in `tmf_access_tokens`, with the credential, scopes, environment and a one-hour expiry.
  - Reason: a Supabase JWT handed out would also open PostgREST directly, past the scope checks.
- **Per request.** The function resolves the token hash through `tmf_resolve_token()`, checks the scope for the route, and checks the rate (decision 11). Then, **in one database transaction**, it connects with `SUPABASE_DB_URL` through the transaction pooler, runs `set local role authenticated`, sets `request.jwt.claims` to the application's integration user, and reads the view or calls the RPC. `auth.uid()`, `current_persona()` and RLS then behave exactly as for a person signed in as that user.
  - Reason: RLS decides every row. No signing secret has to be copied into the function, and this works with Supabase's asymmetric JWT keys, where self-signing does not.
- **One integration user per application.** On the first token, the function (service role) creates an auth user `<application id>@integrations.invalid`. The user is confirmed, banned from sign-in, and has a random password that is never kept. `tmf_bind_integration_user(app, user)` then writes its identity:

  | Application owner | Persona | Also written |
  |---|---|---|
  | seller (`partner_id`) | `partner` with that partner id | (nothing else) |
  | business account (`account_id`, new) | `enterprise` with that account | an `enterprise_users` row "Integration: <app name>", role `buyer`, `can_raise` as the procurement lead chose. It shows on the account's Users list, can be suspended there, and is the actor in `enquiry_events` |
  | operator (new) | `operator` | an `operator_users` row on the **read-only analyst** role, so every tagged column is masked |

  The binding refuses an auth user that already has a profile, so it cannot take over a person. It also refuses a persona that does not match the application's owner.
- **Applications for business accounts and the desk.** `api_applications` gains `account_id` and `owner_kind` (`partner | account | operator`, exactly one owner), and `partner_id` becomes nullable. There are two new functions:
  - `register_account_application()` (procurement lead only);
  - `register_operator_application()` (operator only).

  `subscribe_application()` is replaced (its latest copy) to accept all three owners. Sandbox keys stay immediate, and production stays a desk decision.
- **Scopes:**
  - `catalogue:read` for TMF620 (the existing name);
  - `quote:read` and `quote:write` for TMF648;
  - `partnership:read` for TMF668.

  A hub registration needs the read scope of its API. Who may hold which:
  - account applications may subscribe to TMF620 and TMF648;
  - seller applications to all three, with TMF648 read only;
  - operator applications to all three, read only.

  `subscribe_application` enforces this.
- **Sandbox and production.** Reads return what the persona can see in both. A sandbox write runs, and then the transaction is **rolled back**. The response is what would have been created, with `X-Sandbox: rolled-back`. Reason: this is the same promise as `sandbox_call`, which is real checks and nothing saved, and it is how the CTK can run against sandbox.
- **Personal data.** `api_applications.contact_name` and `contact_email` are tagged `pi` in `pii_columns`, and `api_applications_protected` is generated by spec 25's builder. The operator Developer screen moves to the protected view. The owner's own screen reads its rows as the data subject.

### 7. Filtering and paging

- `offset` (default 0) and `limit` (default 50, maximum 200, both in `tmf_settings`).
- The response is `200` when it is complete, and `206` when more rows exist. It carries `X-Total-Count` and `X-Result-Count`.
- `fields=` is a comma list of top-level attributes. `id`, `href` and `@type` are always kept.
- Attribute filters are equality, with comma-separated values meaning OR, on a whitelist per resource:
  - offering: `lifecycleStatus`, `name`, `category.id`, `place.id`, `marketSegment`, `isBundle`;
  - price: `priceType`, `place.id`;
  - quote: `state`, `externalId`, `quoteDate.gt` / `.lt`;
  - partnership: `onboardingState`.

  An unknown filter is a **400 naming the supported ones**, not ignored. Reason: a filter that is silently dropped returns the wrong rows with a 200.
- Sorting is by `id` only, which keeps paging stable.

### 8. Errors: the TMF error format

Every failure is `{"code", "reason", "message", "status", "referenceError", "@type": "Error"}`, with `application/json`.

| Case | Status |
|---|---|
| bad filter, body, field or merge-patch | 400 |
| missing, expired or revoked token | 401, with `WWW-Authenticate: Bearer` |
| scope not held | 403, naming the scope |
| not found **or not visible** | 404 (the same answer for both) |
| operation not offered (for example, DELETE on a quote) | 405, with `Allow` |
| transition refused by `guard_enquiry` or `raise_quote` | 422, with the database's sentence passed through as `message` (as `devPortalRepo` does) |
| a second POST with the same `externalId` | 200 with the existing quote, not a duplicate |
| rate or quota | 429, with `Retry-After` |
| anything else | 500 with a reference id. No SQL text, which goes only to `api_call_log` |

Postgres `P0001` maps to 422, `42501` to 403, `23505` to 409 and `22P02` to 400.

### 9. Notifications: TMF hubs over an outbox

- **Registering.** `POST /hub {callback, query}` registers a listener for that API. The callback must be `https`, with at most 10 hubs per application.
  - `query` takes the same filter whitelist (for example `eventType=QuoteStateChangeEvent`).
  - The response returns, **once**, a signing secret. The secret is stored in Supabase Vault and referenced by id on `tmf_hubs`.
  - `DELETE /hub/{id}` removes it.
- **Events:**
  - TMF620: `ProductOfferingCreateEvent`, `ProductOfferingStateChangeEvent` and `ProductOfferingAttributeValueChangeEvent` (name or price), and `ProductOfferingPriceAttributeValueChangeEvent`;
  - TMF648: `QuoteCreateEvent` and `QuoteStateChangeEvent`;
  - TMF668: `PartnershipCreateEvent` and `PartnershipAttributeValueChangeEvent` (onboarding state, a gate, a market or a category agreement).
- **Enqueuing.** Triggers enqueue a row into `tmf_outbox` for each hub whose owner may see the resource:
  - triggers on `enquiries`, `products`, `product_prices`, `bundle_templates`, `applications`, `partners`, `onboarding_gates`, `partner_markets` and `partner_category_plans`;
  - for quotes, the account's hubs and the routed seller's hubs. A desk quote goes to no seller;
  - for offerings, every catalogue hub when the offering is live or was just live; otherwise only the owner and operator hubs;
  - for partnerships, the seller's own hubs and operator hubs.

  This is the spec 24 pattern: `pending → sent | failed | dropped`, with `attempts`, `next_attempt_at`, `last_http_status` and `last_error`. Writes come only from definer functions, and the operator reads.
- **The payload is read at send time, as the listener.** The dispatcher reads the resource through the same view, as the hub's integration user. So RLS decides what a listener receives, even if visibility changed after the event. A resource that is no longer visible marks the row `dropped`, with "no longer visible to this listener".
  - The envelope is `{eventId, eventTime, eventType, correlationId, domain, event: {<resource>: {...}}}`.
  - It is signed with `X-Aventa-Signature: sha256=<HMAC of body>`.
- **Retries:** after 1, 5, 30, 120 and 720 minutes, then `failed`. A hub failing for 24 hours without a success is disabled, with the reason, and its owner sees it.
- **`event_subscribers`.** The view is replaced: its existing columns stay in order, and `source` (`endpoint | tmf_hub`), `application_id` and `account_id` are appended, with a union of `tmf_hubs`. The Integrations screens therefore list both kinds.
  - TMF topics are rows in `event_topics`, with the domain check widened by `sales` and `partnership`.
  - `guard_endpoint_topics` refuses a TMF topic on a `partner_endpoints` row. Reason: one delivery path per event.
  - `publish_event()` and its simulated deliveries are left as they are.
- **Running the dispatcher.**
  - `tmf-api` drains up to 20 due rows after every write it makes.
  - A schedule calls `tmf-hub-dispatch` every minute. The user creates it in the dashboard (Integrations › Cron › Edge Function), because the migration does not add `pg_net`.
  - The dispatcher also purges expired tokens and outbox rows sent more than 30 days ago. Reason: no thirteenth or fourteenth nightly job is needed.

### 10. Versioning

- The version is in the path (`/v5`, `/v4`), as TM Forum does. A breaking change is a new `api_versions` row and base path. The old one is deprecated with a date and a note, under the rules the table already has.
- Non-breaking additions (new extension fields or filters) ship in place.
- `api_spec()` is replaced (latest copy) so that `servers` and the token URL come from `tmf_settings.public_base_url`, and no longer the made-up `api.aventa.com`.
- The `AP-CAT@5.0.0` endpoint rows get TMF-shaped examples. The v4 row and its sunset are untouched.

### 11. Rate limits

- **Per subscription.** These are the existing `rate_limit_per_min` and `quota_per_day`. Every call is written to `api_call_log` by `tmf_log_call()`, which returns the verdict from the counts in the last minute and the UTC day (the existing `(application_id, called_at)` index serves both).
- **Token endpoint.** Five failed attempts for a client id in 10 minutes lock it for 10 minutes (`tmf_token_attempts`).
- **Size.** A request body is at most 64 KB, and a POST quote has at most 100 lines (`raise_quote`'s own limits stand beneath that).

### 12. Conformance

- **The CTK.** TM Forum's CTKs for TMF620 v5, TMF648 v4 and TMF668 v4 come from TM Forum's GitHub. They are run by hand against the **sandbox** with an operator token for 620 and 668, and a business-account token for 648. Sandbox writes roll back, so the run leaves nothing behind.
- **Expected failures** are the operations not offered. They return 405 and are listed in the merge note:
  - POST, PATCH and DELETE on the TMF620 resources;
  - DELETE quote;
  - every TMF668 write.

  A pass on everything else is the bar for merging.
- **Repeatable checks.** A contract test checks each resource's mandatory attributes, as listed in the conformance profiles, against the views' JSON. This uses no new dependency.
- **Out of scope:** formal TM Forum certification (membership and fees), the TMF630 guidelines in full (for example, `expand`), and TMF688-style event query over HTTP.

### 13. Screens (shared design system only)

- **Seller › Developer.** The TMF APIs appear from `api_versions` as today. Each application gets a **Listeners** table (callback, API, created, last delivery, state), with Delete in `RowActions` and a confirm `Dialog`. It also shows a failed-delivery count with the last error.
- **Business console › Integrations** (new; procurement lead edits, others view):
  - applications, keys (sandbox at once; production through the request form) and subscriptions to TMF620 and TMF648;
  - the integration user's "Can raise quotes" switch;
  - listeners.

  It is built from the same components as the seller Developer screen: `PageHeader`, `Table`/`Td`, `RowActions`, `Drawer`, `StatusBadge`, `FieldRow`, `Dialog` and the secret-shown-once panel.
- **Operator › Developer** gains a **TM Forum** tab: listeners across owners, the outbox (pending, failed and dropped, with Retry on failed), and token failures and lockouts. The production queue now shows account and operator applications.
- New status words (`retiring`, `dropped`, `disabled`) are added to `statusTone`, with tests.
- Help articles: `op-tmf`, `pt-tmf` and `en-tmf`.

### Recorded by the controller (2026-12-22)

- **TMF668, not TMF650.** The backlog item said "TMF650 partnership"; that was the controller's error. TMF650 is the old R16 Onboarding Management API; seller partnership is TMF668 Partnership Management. The user asked for partnership, so TMF668 v4 is built. Told to the user on 2026-12-22.
- **Deployment is the user's.** The two Edge Functions (`tmf-api`, `tmf-hub-dispatch`), the one-minute dispatch cron in the dashboard and the Vault secret are listed for the user to set up by hand after the migration; nothing is deployed for them.

## Not changing

- Spec 6's rules, routing, statuses and expiry. Desk privacy (specs 10 and 10a). How a quote reaches a requisition.
- Listing review, floors, markets, price books and bundles.
- Onboarding gates, requirement versions, commission agreements and the application flow.
- `sandbox_call`, `partner_endpoints`, `publish_event` and the TMF622, 637, 687 and 688 reference rows.
- The nightly jobs (none added).
- Spec 25's masking. The integration users are ordinary subjects and roles under it.

## Migration (for the user to apply)

`20261222100000_tmf_open_apis.sql`. It applies after spec 33 (`20261221100000`), and needs specs 6, 9, 21, 23, 24 and 25. A preflight raises with "apply … first" if `applications_protected`, `partners_protected`, `onboarding_requirement_versions`, `partner_category_plans` or `vault.create_secret` is missing. It is one transaction and idempotent, and it copies the latest version of every function it replaces.

**Contents:**

- **Tables:**
  - `tmf_settings` (one row: `public_base_url`, token minutes, page sizes);
  - `tmf_access_tokens` (hash only);
  - `tmf_token_attempts`;
  - `tmf_quote_refs` (`enquiry_id` primary key, `application_id`, `external_id`, unique per application);
  - `tmf_hubs`;
  - `tmf_outbox`.

  Each has RLS: owners read their own hubs, and the operator reads hubs, outbox and attempts. Grants are explicit. Nobody but `service_role` reads tokens.
- **Columns:** `api_applications.account_id`, `owner_kind` and `integration_user_id`, with `partner_id` made nullable and a one-owner check. RLS policies for account owners.
- **Register rows:**
  - `tmf_standard` TMF668;
  - `operator_apis` `AP-QUO` and `AP-PSH`;
  - `api_versions` for both;
  - `api_endpoints` with TMF examples for all three, the `AP-CAT@5.0.0` write rows removed;
  - `api_specs` for the two new files;
  - `event_topics` for the TMF events;
  - `pii_columns` for `api_applications.contact_name` and `contact_email`, with `api_applications_protected` built.
- **Functions, new:**
  - `tmf_lifecycle`, `tmf_quote_state` (both immutable);
  - `tmf_issue_token`, `tmf_resolve_token`, `tmf_log_call`, `tmf_bind_integration_user` (service role only);
  - `register_account_application`, `register_operator_application`;
  - `tmf_set_quote_ref`;
  - `tmf_register_hub`, `tmf_delete_hub`;
  - `tmf_dispatch_claim` (`for update skip locked`), `tmf_dispatch_result`, `tmf_dispatch_purge`;
  - `tmf_retry_outbox` (operator);
  - the enqueue triggers on the nine tables in decision 9.
- **Functions, replaced** (latest copies, only the stated changes):
  - `subscribe_application` (owners and the scope matrix);
  - `api_spec` (servers and token URL);
  - `guard_endpoint_topics` (refuses TMF topics);
  - the `event_subscribers` view (columns appended).
- **Views (security invoker):** `tmf620_catalog`, `tmf620_category`, `tmf620_product_offering`, `tmf620_product_specification`, `tmf620_product_offering_price`, `tmf648_quote`, `tmf668_partnership_specification` and `tmf668_partnership`.
- **Help articles:** `op-tmf`, `pt-tmf` and `en-tmf`.

**Self-check, last, inside a savepoint rolled back, with `ZZ999` ids.** Personas are set with `set_config('request.jwt.claims', …, true)` inside the savepoint, on `ZZ` auth users, profiles, a seller, an account and applications:

1. **Token:** the right secret issues a token, and only its hash is stored. A wrong secret is refused and counted, and the sixth failure in 10 minutes is locked. A revoked credential is refused. A `retiring` one works. A scope not on the subscription is refused. A sandbox credential's token says sandbox.
2. **Resolve:** an expired token resolves to nothing. A token for a suspended application resolves to nothing.
3. **Rate:** with `rate_limit_per_min` call rows in the last minute, `tmf_log_call` answers `limited` with a retry time.
4. **Binding:** `tmf_bind_integration_user` refuses an auth user that already has a profile, and refuses a persona that does not match the owner. For an account app it writes one `enterprise_users` row; for an operator app it writes the analyst role.
5. **Lifecycle:** `tmf_lifecycle` returns a value for every status in `products_status_check`, read from the constraint itself.
6. **Catalogue RLS:** as the `ZZ` seller's integration user, its own draft offering shows as `In design`, and another seller's draft does not show. As the `ZZ` account, a live offering shows its account price, and another account's price never shows. No `resource` in any `tmf620_*` view has a key `cost`, `floor_price`, `comm` or `was_price`.
7. **Quote, buyer side:**
   - `raise_quote` plus `tmf_set_quote_ref` gives `inProgress`, and the same external id answers with the same id;
   - `send_quote` as the `ZZ` seller gives `approved`, with `validFor` and `version` 1;
   - accept gives `accepted`;
   - an expired quote's accept is refused with the trigger's sentence;
   - a `can_raise = false` integration user is refused;
   - another account's client reads no row.
8. **State map:** the five quote statuses map one to one onto five TMF states. The PATCH map accepts only `accepted`, `rejected` and `cancelled`.
9. **Outbox:**
   - a quote state change enqueues one row for the account's hub and one for the routed seller's hub, and none for another account's hub;
   - a desk quote enqueues none for any seller hub;
   - a live offering's price change enqueues for every catalogue hub;
   - a draft offering's change enqueues only for its owner and the operator.
10. **Partnership:** the `ZZ` seller reads only its own partnership. Gates carry no names. A draft application is invisible to everyone.
11. **Personal data:** no `tmf*` view depends, by `pg_depend`, on a tagged `(table, column)` of a base table. `partners` and `applications` are read only through `_protected`.
12. **Grants:** `anon` can execute nothing new. `tmf_issue_token`, `tmf_resolve_token`, `tmf_bind_integration_user` and the dispatch functions are executable by `service_role` only. `authenticated` cannot select `tmf_access_tokens`.
13. **Subscribers view:** `event_subscribers` returns its original columns in their original order, and lists a `ZZ` hub with `source = 'tmf_hub'`.
14. **Spec:** `api_spec('AP-QUO@4.0.0')` has the servers and token URL from `tmf_settings`.

**On live data, the self-check NOTICEs and skips, and never aborts.** These cases are named in a NOTICE and the check goes on:

- no seller with an approved market and a live listing to build case 7 on (case 7's seller step is skipped);
- no published seller requirement version (the specification part of case 10 is skipped);
- a product status present in the data but not in the constraint;
- an existing subscription holding `catalogue:write` on `AP-CAT@5.0.0` (now unused);
- an existing `partner_endpoints` row naming a topic that collides with a new TMF topic name;
- `tmf_settings.public_base_url` not set yet (case 14 checks the placeholder instead).

Only a defect in the migration's own objects raises.

**Init-plan rule.** No IF ever calls a writing function (`tmf_issue_token`, `tmf_log_call`, `tmf_bind_integration_user`, `raise_quote`, `send_quote`, `tmf_set_quote_ref`, `tmf_register_hub`, `tmf_dispatch_claim`) together with scalar subqueries that read what it wrote. Each call is made on its own statement into a variable, and its effects are read in the next statement.

## Edge Functions (for the user to deploy)

These are the repo's first functions. They go under `supabase/functions/`, with `_shared/tmf/` holding the pure code.

1. Set the public base URL once, in the SQL editor:

   ```sql
   update tmf_settings set public_base_url = 'https://<ref>.supabase.co/functions/v1/tmf-api';
   ```

2. Set the dispatcher's secret:

   ```
   supabase secrets set TMF_DISPATCH_SECRET=<random>
   ```

   `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` and `SUPABASE_DB_URL` are provided by Supabase. `SUPABASE_DB_URL` must be the **transaction pooler** URL (port 6543). If the project's default is the direct URL, set `TMF_DB_URL` to the pooler URL as well.

3. Deploy the API function:

   ```
   supabase functions deploy tmf-api --no-verify-jwt --project-ref <ref>
   ```

   `--no-verify-jwt` is required because clients send the opaque TMF token, which the function checks itself. `config.toml` says the same.

4. Deploy the dispatcher:

   ```
   supabase functions deploy tmf-hub-dispatch --project-ref <ref>
   ```

   JWT verification stays on, and the function also requires `TMF_DISPATCH_SECRET` in an `x-dispatch-secret` header.

5. In the dashboard, under Integrations › Cron, add a job every minute that calls `tmf-hub-dispatch` with the service-role key and the `x-dispatch-secret` header.

The order is: migration first, then steps 1 to 5. Until the functions are deployed, the portal keeps documenting the APIs as it does today. The new screens degrade: the Integrations screen shows "Not deployed yet" when the token endpoint does not answer.

## Tests

- **Unit (Vitest, `supabase/functions/_shared/tmf/`):**
  - filter parsing and the whitelist 400;
  - paging and the 206 headers;
  - `fields` projection;
  - the error mapping from Postgres codes;
  - merge-patch validation;
  - the quote state map both ways;
  - the lifecycle map;
  - the hub `query` parser;
  - HMAC signing;
  - the retry schedule;
  - the token request parser (Basic and form).
- **DOM:**
  - the business Integrations screen (register, secret shown once, production request, Can raise switch, listeners);
  - seller Listeners;
  - the operator TM Forum tab (Retry on failed);
  - graceful degradation before the migration and before deployment.
- **Contract:** each view's JSON for seeded rows has the mandatory attributes from the conformance profiles and `@type` everywhere.
- **Integration (`src/lib/tmf.integration.test.ts`):** this skips until the migration is applied and `TMF_BASE_URL` is set. It covers:
  - token, then GET offerings as a seller and as an account (the account price is shown only to its own account);
  - POST quote, then a repeat with the same `externalId`;
  - the seller quotes in the console, then PATCH accept;
  - 401, 403, 404, 405 and 429;
  - a hub receiving a signed `QuoteStateChangeEvent`.

  Everything it creates is deleted.
- **CTK:** run by hand against sandbox (decision 12), with the results and the expected 405s in the merge note.
- **Migration:** text checks (one transaction, idempotent guards, no IF mixing writes and reads).

## Order

- **Branch:** `tmf-open-apis`, after spec 33 (escrow) merges.
- **Build order:**
  1. the shared layer and TMF620;
  2. TMF648;
  3. TMF668;
  4. the screens;
  5. the CTK run.
- The migration goes to the user after the merge, then the Edge Functions steps.
- In the same push: README (What changed recently; the nightly table is unchanged), `backlog.md` and memory.
- **Later items to record in the backlog:**
  - sellers answering quotes over TMF648;
  - TMF668 writes (an external partner system submitting an application);
  - TMF622 from an accepted quote;
  - TMF669 and TMF651;
  - spec 32's usage prices as `priceType: usage`.

### Risks to watch

- **TMF650 versus TMF668.** The user wrote TMF650, which TM Forum assigns to Onboarding Management. This spec builds TMF668. If an operator's RFP really says TMF650, that is a different, older API.
- **Mixed majors.** TMF620 is at v5 while TMF648 and TMF668 are at v4. Clients that assume one major across a vendor's APIs need telling, and the portal shows each version.
- **Pooler connections.** Each request holds one pooled connection for one transaction. Heavy listing pulls at `limit=200` should be watched against the pool size.
- **Partial conformance.** The CTKs will fail on the operations not offered. Operators asking for "certified" will need the full write set.
- **Integration users as seats.** The account integration user appears on the account's Users list and in audit trails, which is intended. Spec 31's business units, being built, will decide which unit it belongs to. Until then it is account-wide.
- **The schedule is manual.** Without the dashboard cron job, events from console actions wait until the next API write drains the outbox.
