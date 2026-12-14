# Spec 26: notification placeholders the operator manages

User, 2026-11-27: "no page to configure the placeholders". The user asked Claude to take the decisions; they are recorded below.

## Today

- The template editor checks placeholders against a fixed list, `PLACEHOLDERS`, in `src/lib/notifications.ts`. It holds 13 keys, including `recipient`, `order`, `amount`, `due`, `link`, `marketplace`, `anchor_date` and `days_left`.
- The preview fills them from a fixed `SAMPLE`.
- The database fills them in `reminder_fill(text, fields)`, which replaces `{key}` with whatever the sender passes. A key nobody passes stays as written.
- Nothing says which event can fill which placeholder, so a template can name `{order}` on an event that has no order.
- Fixed values such as the marketplace name are hard-coded in each sender.

## Decisions

### 1. A placeholder catalogue in the database

`notification_placeholders` holds one row per key:

| column | meaning |
|---|---|
| `key` | lower_snake, unique; the template writes `{key}` |
| `label`, `description` | what it is, shown in the editor's picker |
| `source` | `event` (the sender passes it), `recipient` (filled from the person being told), or `fixed` (a value the operator sets) |
| `fixed_value` | for `fixed` only, e.g. the marketplace name or the support phone number |
| `format` | `text`, `date`, `money`, `number` or `link`, so the editor shows the right sample and the preview formats it |
| `sample` | what the preview shows |
| `events` | the notification events that provide it (ids from `notification_events`); empty means every event |
| `personal` | `none`, `pi` or `pii`. Placeholders that carry personal data are flagged in the editor ("contains personal data"); GDPR masking (spec 25) reads it for previews and logs |
| `retired_at`, `updated_by`, `updated_at` | |

- **Seed.** The 13 current keys, each with its real events: for example `order` on the `order.*` events, and `anchor_date`, `days_left` and `items` on the scheduled steps. `marketplace` is `fixed` with value 'Aventa'; `recipient` is `recipient`. Two new fixed keys are added as examples: `support_email` and `support_phone`.
- **Writes.** Only the operator writes, through `save_notification_placeholder(p jsonb)` and `retire_notification_placeholder(key, note)`. Both are audited.
  - A retired key cannot be used in a new template.
  - Retiring is refused while a live template still uses the key; the refusal names the templates.
  - A key never changes once created, because templates hold it as text.

### 2. Filling

- **Fixed and recipient values.** `notification_fill(text, fields, event)` replaces the latest copy of `reminder_fill` and becomes the one fill function:
  - it adds the fixed values from the catalogue;
  - it adds the recipient's name when the sender didn't pass it;
  - a key passed by the sender always wins.
  - Every sender that called `reminder_fill` now calls it (only `run_reminders` does today, so its latest copy is updated).
  - The old `reminder_fill` stays as a thin wrapper, so nothing else breaks.
- **Unknown keys.** A key that is in no live catalogue row, or that the event doesn't provide, is still left as written. That is the existing rule: blanking it would hide a broken template. The editor stops this happening before it is saved (section 3).

### 3. The editor and the new screen

- **Notifications › Placeholders.** A new tab listing the catalogue with:
  - the key as `{key}`, the label and the source;
  - the events (as chips, or "Every event");
  - a personal-data badge and the sample.
  - Add, Edit and Retire use the shared Drawer and ConfirmDialog. Retire is shown disabled, with the reason, while templates use the key.
- **Template editor.**
  - The "insert placeholder" picker lists only live keys that the rule's event provides.
  - Validation reads the catalogue instead of `PLACEHOLDERS`.
  - An unknown key is an error, as today.
  - A key that the rule's event doesn't provide is a warning: "{order} is not provided by 'A seller goes live'; it would be sent as written". The template can still be saved, because some senders pass extra fields.
- **Preview.** It uses each placeholder's sample and format.
- **Before the migration.** The screens fall back to today's `PLACEHOLDERS` and `SAMPLE`.

## Not changing

- How rules, channels, steps or the log work.
- The `{key}` syntax.

## Migration (for the user to apply)

`20261214200000_notification_placeholders.sql`. It is one transaction, idempotent, with a self-check last that is rolled back. The self-check confirms that:

- the seed covers every key used by any live template;
- `notification_fill` fills fixed and recipient keys and the sender's key wins;
- retiring a key in use is refused;
- a non-operator can't write;
- `run_reminders` still renders today's reminder templates the same, compared before and after on the seeded templates.

## Tests

- **Unit:** catalogue-based validation (error for an unknown key, warning for a key the event doesn't provide), and preview formatting.
- **DOM:**
  - the Placeholders tab: add, edit, and retire refused while in use;
  - the editor picker filtered by event;
  - the fallback before the migration.
- **Migration:** text checks.

## Order

Branch `notification-placeholders`, after spec 25 starts; it runs alongside it, as they touch different files. The migration is for the user to apply.
