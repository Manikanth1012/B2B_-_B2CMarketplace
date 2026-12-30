# Project memory

## Product intent & audience

- Web app built with Vite + React; served via an automatically managed preview dev server.
- User initially expected a manual restart workflow; may be accustomed to traditional dev servers.

## Brand personality & voice

- No explicit brand context yet.

## Visual design & UX direction

- No design details established yet.

## Decisions, constraints & rationale

- The preview server starts fresh with the preview panel; a refresh or reopen acts as a "restart." No manual restart process exists.
- Environment/connection settings are applied only when the preview server starts; changing them requires a preview refresh to take effect.

## Open questions & assumptions

- Unresolved: user may be experiencing a stale/blank preview or an error after "restart" — cause unknown.
- Assumed: the app relies on environment/connection settings read at server start.