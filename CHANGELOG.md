## Unreleased

### Fixed

- A rejected final "done" write (the store returned a falsy value) is no longer silent: it emits `store_write_failed.idempotentable` (payload `key:`) and warns via the controller's `logger`. The claim is still left behind, so a retry after `lock_ttl:` re-runs the action.
- `self.idempotency_store = -> { Rails.cache }` on a controller now resolves the Proc, as `Idempotentable.store` already did.
- An app `render_error` with another signature (e.g. `render_error(message, status = :bad_request)`) is no longer called with our keywords, which turned every 409/422/503 into a 400. Only a `render_error` accepting `message:`, `status:` and `code:` (or `**opts`) is used; otherwise the built-in envelope renders. The status it receives is now the Rack-renderable symbol (`:unprocessable_content` on Rack >= 3.1), as in the built-in envelope.
- A `ActionController::Live` action that only writes `response.stream` (already drained) is no longer cached as an empty 200 (`render`/`head`/`redirect_to`/`send_*` in a Live controller are cached normally, and no longer read `response.body` out of the Live queue the server thread drains): the claim is released and `store_write_failed.idempotentable` fires, so a retry re-runs the action.
- A store that raises during the final "done" write no longer turns a completed action into a 500 (which told the client to retry and re-execute); it is reported like a rejected write and the rendered response stands.
- Array header values (Rack 3, e.g. several `Link` entries) are stored and replayed as arrays instead of a Ruby inspect string.
- A replayed `redirect_to` no longer gets `Content-Type: text/plain`; it carries the same default as the original.
- The concern's public override points (`enforce_idempotency`, `idempotency_key`, `idempotency_fingerprint`, `idempotency_scope`, `replay_idempotent_response`, `idempotency_error_response`) are no longer routable actions: they are excluded from `action_methods`, and stay public.
- `Retry-After` on a 409 is clamped to `1..lock_ttl`, so clock skew cannot advertise more than the lock lasts.

### Changed

- `Content-Disposition` is now in the default `headers:` allow-list, so a replayed `send_data`/`send_file` keeps its filename. Pass an explicit `headers:` to opt out.
- When several rules list the same action, the most recently declared one now wins (it used to be the first). This lets a subclass re-declare an inherited action (`idempotent_actions :create, required: true`; the parent's rule was silently kept before). It also applies within one class: `idempotent_actions :create, :update, required: true` followed by `idempotent_actions :create, ttl: 3600` now gives `create` the second rule's options, which can turn OFF `required: true` for it. Declare overlapping actions in the order you want them to win.

## 0.1.0 (2026-11-27)
<!-- title: extracted from concerns_on_rails -->

Extracted from concerns_on_rails 1.36.3; behaviour unchanged.

### Upgrade notes

- **Error messages** now start with `Idempotentable:` (they used to name the concerns_on_rails module).
