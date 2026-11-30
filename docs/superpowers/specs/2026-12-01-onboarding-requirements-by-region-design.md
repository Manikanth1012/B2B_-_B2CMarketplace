# Spec 21: onboarding steps and documents by region, managed by the operator

The user asked for this on 2026-12-01:

> "There should be option of modifying/managing different onboarding steps/documents based on the regulatory requirement for the partners as well customers based on the region of business."

The user asked Claude to take the decisions, and they are recorded below.

## Today

- **Sellers:** one global ladder.
  - `onboarding_gate_ladder` holds seven gates, each with an owner, target days, dual control and a waivable flag.
  - `onboarding_task_ladder` holds the tasks per gate.
  - `application_document_kinds` holds the documents per gate, with required or optional and a `kind_of` of partner or business.
- **Business buyers:** `business_onboarding_ladder` holds the steps, and they share `application_document_kinds`.
- **Shoppers:** `consumer_documents` holds the documents a shopper has given. Nothing says which documents a market requires.
- **Gaps:** everything was seeded by migrations, so there is no screen to change it. Nothing varies by market: a seller in the UAE is asked what a seller in India is asked (GST, PAN and so on).

## Decisions

### 1. Requirement sets per audience and market, versioned

- **Sets.** A requirement set is an (audience, market) pair, with:
  - audience: seller, business or shopper;
  - market: IN, AE, KE or `default`.

  A market with no set of its own uses `default`.
- **Versions.** Each set has numbered versions with a state (draft, published or retired), `effective_from`, and who published it and when. Only one version is published per set at a time.
- **Steps.** A version has steps, which are gates for sellers and businesses. Each step has:
  - name and what it is for;
  - owner (the applicant or the marketplace);
  - target days;
  - dual control;
  - waivable (a waiver needs a reason and is audited, as today);
  - order;
  - for sellers, the tasks inside it.
- **Documents.** Each step has its documents. Each document has:
  - label and the note shown to the applicant;
  - **regulatory reference**, e.g. "GST registration (CGST Act 2017)", "Trade licence (UAE DED)", "KRA PIN certificate";
  - required, or conditional with a plain-words condition the desk applies, e.g. "only if claiming treaty relief". This stays a desk decision, not a rule engine, as the original design chose;
  - **validity in months**, which feeds the existing nightly `documents` job that lapses expired seller documents;
  - accepted file types and maximum size;
  - whether it is **sensitive**, which ties to GDPR masking later.
- **Shoppers.** Shopper sets list documents only, with no steps. Each one names what it unlocks, for example "national ID before an eSIM can be activated (KE)".

### 2. Who gets which version

- **New applications.** A new application or sign-up takes the published version of its market's set, falling back to `default`. The version is stamped on the application and kept.
- **In-progress applications.** These keep the version they started on. A change never moves the goalposts mid-application.
- **Approved sellers and businesses.** Publishing a version that adds or changes a **required** document asks: "Apply to everyone already approved in <market>?"
  - Yes creates a "Document needed" task for each one, with a deadline (default 30 days). Their status says what is missing.
  - Missing the deadline flags the account. It does not suspend it automatically; the operator decides.
- **Removing a step or document** never deletes evidence already given. It just stops being asked for.

### 3. The operator screen: Onboarding › Requirements (a new tab)

- **Pickers:** audience (Sellers, Businesses, Shoppers) and market (Default, India, UAE, Kenya).
- **The published version:**
  - steps as an ordered list, each with its documents;
  - badges for Required, Conditional, Sensitive, and Valid for N months;
  - the regulatory reference on each document.
- **Edit.** "Edit" opens a draft copy. Steps and documents are edited in drawers:
  - add, edit and remove;
  - reorder with Up/Down buttons;
  - a step cannot be removed while it is the only one.
- **Before publishing:**
  - a diff against the published version, and against `default` for a market set;
  - "What an applicant in <market> sees", which previews the application form.
- **Publish** gives the new version number, the effective date, the "apply to everyone already approved" choice, and an audited note. Retire is available too; delete is not.
- **Market inheritance.** A market set can start as "same as Default". "Create rules for this market" copies Default as a draft.
- **Design.** Shared design system only: PageHeader, Tabs, Table/Td, RowActions, Drawer, StatusBadge, FieldRow and tokens.

### 4. Seed (nothing changes on the day)

- **Default sets.** Today's seller ladder (gates, tasks, documents) becomes version 1 of the seller `default` set. Today's business ladder becomes version 1 of the business `default` set. Both are published.
- **Shoppers.** The shopper `default` set is version 1 with whatever the app requires today.
- **Markets.** No market set is created. Every market falls back to `default`, which is exactly today's behaviour.
- **Starting points.** As a suggestion only, the screen offers "start from a template" drafts for IN, AE and KE with typical documents, e.g. IN: GST, PAN, CIN; AE: trade licence, TRN, Emirates ID; KE: KRA PIN, certificate of incorporation. They stay **drafts, never published automatically**, and the operator must check them against current regulation.

### 5. Database rules (enforced, not just the form)

- **Writes.** Only the operator writes, and every change is audited to `operator_audit_log`.
- **Published versions are immutable.** A change is a new version.
- **Readers:**
  - the application and onboarding flows read the stamped version;
  - the nightly `documents` job reads each document kind's validity;
  - the desk's "missing documents" view compares an account's evidence against its version, and against the market's latest published version for accounts asked to re-paper.
- **Old ladders.** The global ladder tables stay, read-only, as version 1's source. Readers move to the new tables via views or functions, so existing screens keep working.

## Not changing

- The application flow's look.
- The desk's gate decisions.
- Dual control and waivers.
- Existing evidence and approvals.

## Tests

- **Migration self-check:**
  - the seed equals today's ladders;
  - a market falls back to `default`;
  - publishing makes a new immutable version;
  - an in-progress application keeps its version;
  - "apply to everyone already approved" creates tasks;
  - only the operator can write;
  - a dry run with ZZ999.
- **Unit tests:** set resolution, diff, and the "applicant sees" preview.
- **DOM tests:** the Requirements tab (edit, diff, publish) and graceful degradation before the migration.

## Order

On its own branch, `onboarding-requirements`, after spec 20 and the current operator screen group. The migration is for the user to apply.
