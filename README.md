<p align="center">
  <a href="https://rubygems.org/gems/idempotentable"><img src="https://img.shields.io/gem/v/idempotentable.svg" alt="Gem Version"></a>
  <a href="https://github.com/VSN2015/idempotentable/actions/workflows/ci.yml"><img src="https://github.com/VSN2015/idempotentable/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://www.ruby-lang.org/"><img src="https://img.shields.io/badge/ruby-%E2%89%A5%203.2-CC342D.svg" alt="Ruby 3.2 or newer"></a>
  <a href="https://rubyonrails.org/"><img src="https://img.shields.io/badge/rails-6.0%20%E2%80%93%208.x-D30001.svg" alt="Rails 6.0 - 8.x"></a>
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
</p>

# Idempotentable

A store-agnostic, Stripe-style `Idempotency-Key` layer for mutating Rails controller actions. For declared actions it atomically claims the request's key, lets the action run, and caches the rendered response. A retry with the same key replays the cached status, body, content type and allow-listed headers instead of re-running the action; a concurrent duplicate while the first request is in flight is halted with HTTP 409. No middleware and no database table: any cache with `read` / `write(expires_in:, unless_exist:)` / `delete` (such as `Rails.cache` on Memcache or Redis) works.

Use it for payment or order creation endpoints, mobile clients with automatic retry policies, "submit once" forms, or any public API that offers the `Idempotency-Key` contract.

Depends on `actionpack` and `activesupport` only (>= 6.0, < 9); no ActiveRecord.

## Quick start

```ruby
# Gemfile
gem "idempotentable"
```

```ruby
class PaymentsController < ApplicationController
  include Idempotentable

  # Must be set before any keyed request is processed.
  self.idempotency_store = Rails.cache

  idempotent_actions :create, ttl: 24.hours, required: true
end
```

Or set one gem-wide fallback store (the class-level assignment wins):

```ruby
Idempotentable.store = -> { Rails.cache }   # a store, or a Proc called on every lookup
```

### Using it from concerns_on_rails

`ConcernsOnRails::Controllers::Idempotentable` is an alias of `Idempotentable`, so existing includes keep working, and `ConcernsOnRails.setup { |c| c.cache_store = ... }` still acts as the fallback store.

## Request lifecycle

```
no matching rule, or no key sent (required: false)   -> action runs untouched
required: true and key missing                       -> 400  code "idempotency_key_missing"
key blank, longer than 255 chars or with control chars -> 400  code "idempotency_key_invalid"
claim won (first request)                            -> action runs; 2xx-4xx cached for ttl;
                                                        5xx / raised exception releases the claim
retry of a completed request (same payload)          -> cached response replayed,
                                                        X-Idempotency-Replayed: true
duplicate while the first is still in flight         -> 409  code "idempotency_conflict",
                                                        Retry-After: <remaining lock time>
same key reused with a different payload             -> 422  code "idempotency_key_reuse"
store unreachable (on_store_unavailable: :reject)    -> 503  code "idempotency_store_unavailable",
                                                        Retry-After: 5; the action does not run
store unreachable (on_store_unavailable: :proceed)   -> action runs, no deduplication
```

Cache keys are scoped as `idempotentable:<controller>#<action>:<SHA256(key)>`, so the same client key on different endpoints never collides, and any validated key is safe in any backend.

Response headers: `X-Idempotency-Key` (the validated key, scrubbed of invalid UTF-8 and stripped, echoed on every request that passes key validation), `X-Idempotency-Replayed` (`"false"` on the original run, `"true"` on a replay), `Retry-After` (409: remaining lock time; 503: 5 seconds), plus the captured `headers:` on replay.

## Options

`idempotent_actions(*actions, ttl: 86_400, lock_ttl: 60, header: "Idempotency-Key", required: false, headers: Idempotentable::DEFAULT_REPLAY_HEADERS, on_store_unavailable: :reject)`

May be called multiple times to register rules with independent options; the first rule listing the current action wins. All arguments are validated at class-load time (`ArgumentError`, messages prefixed `Idempotentable:`).

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `*actions` | `Symbol`/`String` | required | Action names the rule applies to. Declare only mutating actions. |
| `ttl:` | Duration or Integer (seconds) | `24.hours` | Lifetime of a cached response. |
| `lock_ttl:` | Duration or Integer | `1.minute` | Lifetime of the in-flight claim; short so a crashed worker cannot wedge a key until `ttl`. |
| `header:` | `String` | `"Idempotency-Key"` | Request header carrying the key. |
| `required:` | `true`/`false` | `false` | `true` rejects a missing key with 400; `false` lets keyless requests through untouched. |
| `headers:` | `Array<String>` | `%w[Location Content-Location ETag Last-Modified Link]` | Response headers captured with the response and set again on replay, so a replayed `201` still carries its `Location`. Matched case-insensitively and stored under the allow-list's casing. `Set-Cookie`, `Date`, request ids and rate-limit headers describe the original exchange and are never replayed. `[]` disables capture. |
| `on_store_unavailable:` | `:reject` / `:proceed` | `:reject` | `:reject` answers 503 and does not run the action; `:proceed` runs it without deduplication. |

### Override points

| Method | Description |
|--------|-------------|
| `enforce_idempotency(&block)` | The `around_action` entry point. |
| `idempotency_key` | The raw key sent for the matched rule (`nil` when absent). |
| `idempotency_scope` | Cache-key namespace, `"<controller>#<action>"` by default. Override it to add the principal (see notes). |
| `idempotency_fingerprint` | SHA256 of the request params (deep-sorted, minus `controller`/`action`/`format`), used to detect key reuse with a different payload. For raw-body APIs: `Digest::SHA256.hexdigest(request.raw_post)`. |
| `replay_idempotent_response(record)` | Sets the captured headers, renders the cached response and restores its exact `Content-Type` (so `application/problem+json` is not replayed with Rails' default charset suffix). |
| `idempotency_error_response(message:, status:, code:)` | Single funnel for the 400/409/422/503 outcomes. |

### Rendering errors

Errors render through the controller's `render_error(message:, status:, code:)` when it has one (any gem's, public or private; `status` is a Symbol), else a built-in `{ success: false, error: { message, code } }` envelope.

## Store contract

| Method | Used for | Required semantics |
|--------|----------|--------------------|
| `write(key, hash, expires_in:, unless_exist: true)` | atomic in-flight claim | returns falsey when the key already exists (memcached `add` / Redis `SET NX`) |
| `write(key, hash, expires_in:)` | persisting the response | plain set with TTL (overwrites the claim) |
| `read(key)` | replay / conflict / fingerprint lookup | the stored `Hash` or `nil` |
| `delete(key)` | releasing the claim on exception or 5xx | none |

There is no in-process default on purpose: the first keyed request raises `ArgumentError` ("Idempotentable: no store configured") until a store is set.

## Notes and gotchas

- **The default scope is not per-user.** Cache keys contain no principal, so if clients choose their own keys, two users posting identical params under the same key collide: the second gets the first's cached response, including its `Location`. Override `idempotency_scope`: `def idempotency_scope = "#{super}:#{current_user&.id}"`.
- **Declare halting filters first.** Declare authentication/authorization `before_action`s (and any throttling) before including this concern. A filter running inside the around filter that halts with 401/403 has that response cached and replayed for the full `ttl:`.
- **`lock_ttl:` must exceed the slowest action.** If an action outlasts its claim, a concurrent retry can win the expired key and execute the action a second time (and the later finisher's response wins the cache).
- **Multipart endpoints need a custom fingerprint.** `ActionDispatch::Http::UploadedFile` stringifies with its object id, so a retried upload never matches and gets a spurious 422. Override `idempotency_fingerprint` to digest stable parts (e.g. `params[:file]&.original_filename`).
- **Atomic `unless_exist` is required for correctness.** With a non-atomic store (file store, plain memory store across processes) two concurrent firsts can both claim and execute. `ActiveSupport::Cache::NullStore` silently disables idempotency.
- **Store outages fail closed.** Rails' Redis and memcached stores swallow connection errors, which looks like "someone else holds the key". A lost claim with nothing to read back is retried once; only nil on both reads means the store is down, answered 503 `idempotency_store_unavailable`. A key claimed and released between the two reads still reads as an outage (a spurious, retry-safe 503 under `:reject`; under `:proceed` a concurrent duplicate is possible in that narrow window), and a stored value that cannot be deserialized gives 503 until its TTL expires. `:reject` is the default because a 503 costs only latency while running a possibly-already-run request risks a double charge; use `:proceed` where a duplicate is merely noise.
- **5xx responses and exceptions are retryable.** They release the claim and are never cached; only 2xx-4xx are replayed. `rescue_from` responses are never cached either.
- **Replayed headers are an allow-list.** Add app-specific ones (`headers: Idempotentable::DEFAULT_REPLAY_HEADERS + %w[X-Resource-Version]`) rather than widening to everything.
- **Response bodies live in your cache for `ttl`.** Large responses consume cache memory accordingly.
- **Rules are inherited but not shared.** `idempotency_rules` is a `class_attribute`; subclass declarations append copy-on-write and never mutate the parent.
- **Keys are validated, then hashed.** A key must be non-blank, at most 255 characters and free of control characters (else 400); the validated key is echoed in `X-Idempotency-Key`, so CR/LF would otherwise allow header injection on Rack 2.
- **A claim is owned by its request.** In-flight claims carry a per-request token; a request that raises, throws or ends 5xx releases the key only while it still holds its own claim, so a slow request whose `lock_ttl:` lapsed cannot wipe a retry's stored response. Ownership reads bypass Rails' request-local cache (reads go to the store itself, never through the local cache). When two requests with the same key but different payloads overlap, the first to finish owns the response and the other payload's later replays get 422. Known limit: read-then-delete and read-then-write are two store round trips.

## License

MIT. See [LICENSE.txt](LICENSE.txt).
