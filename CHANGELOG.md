## Unreleased

### Fixed

- A rejected final "done" write (the store returned a falsy value) is no longer silent: it emits `store_write_failed.idempotentable` (payload `key:`) and warns via the controller's `logger`. The claim is still left behind, so a retry after `lock_ttl:` re-runs the action.
- `self.idempotency_store = -> { Rails.cache }` on a controller now resolves the Proc, as `Idempotentable.store` already did.

### Changed

- When several rules list the same action, the most recently declared one now wins (it used to be the first). This lets a subclass re-declare an inherited action (`idempotent_actions :create, required: true`; the parent's rule was silently kept before). It also applies within one class: `idempotent_actions :create, :update, required: true` followed by `idempotent_actions :create, ttl: 3600` now gives `create` the second rule's options, which can turn OFF `required: true` for it. Declare overlapping actions in the order you want them to win.

## 0.1.0 (2026-11-27)
<!-- title: extracted from concerns_on_rails -->

Extracted from concerns_on_rails 1.36.3; behaviour unchanged.

### Upgrade notes

- **Error messages** now start with `Idempotentable:` (they used to name the concerns_on_rails module).
