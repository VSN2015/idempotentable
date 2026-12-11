require "active_support/concern"
require "active_support/notifications"
require "active_support/core_ext/class/attribute"
require "digest"
require "json"
require "securerandom"

# Stripe-style `Idempotency-Key` support for mutating endpoints, with a
# store-agnostic, injectable backend. The first request with a key executes
# the action and caches the rendered response; a retry with the same key
# replays the cached response instead of re-running the action; a concurrent
# duplicate while the first is still in flight is halted with 409.
#
#   class PaymentsController < ApplicationController
#     include Idempotentable
#
#     self.idempotency_store = Rails.cache    # must support #read / #write(expires_in:, unless_exist:) / #delete
#
#     idempotent_actions :create, ttl: 24.hours, required: true
#   end
#
# Lifecycle per key (scoped to controller#action, so the same client key on
# different endpoints never collides):
#   * claim won  -> action runs; 2xx-4xx responses are cached for `ttl:`;
#                   5xx responses and raised exceptions release the claim so
#                   the client can retry.
#   * done       -> the cached status/body/content type is replayed with
#                   `X-Idempotency-Replayed: true`, along with the
#                   allow-listed response headers captured from the original
#                   (`headers:`, default Location / Content-Location / ETag /
#                   Last-Modified / Link / Content-Disposition — so a replayed
#                   201 still says where the resource lives and a replayed
#                   download keeps its filename; `headers: []` disables capture).
#   * in flight  -> 409 with code "idempotency_conflict" and `Retry-After`.
#   * same key, different request payload -> 422 "idempotency_key_reuse"
#     (override `idempotency_fingerprint` to customize payload matching).
#   * store unreachable -> 503 "idempotency_store_unavailable" with
#     `Retry-After`, and the action does NOT run (fail closed; see
#     `on_store_unavailable:`).
#
# The claim is taken atomically via `write(..., unless_exist: true)`
# (memcached `add` / Redis `SET NX` through Rails.cache); a store without
# that atomicity is best-effort under concurrency. There is no in-process
# default store on purpose — configure one explicitly (per controller as
# above, or once for the whole app via `Idempotentable.store = -> { Rails.cache }`) or the first keyed request raises
# ArgumentError. Note that responses rendered by
# `rescue_from` handlers bypass the around filter's success path and are
# never cached.
#
# IMPORTANT — callback ordering: declare halting filters (authentication,
# authorization, rate limiting) BEFORE including this module. A
# before_action that runs *inside* the around filter and halts (401/403)
# has its response cached and replayed for the full `ttl:` — the client
# cannot fix credentials and retry until it expires. Rails offers no
# reliable way for the around filter to detect a halted inner chain.
# Likewise set `lock_ttl:` above the worst-case duration of the slowest
# declared action — if the action outlasts the claim, a concurrent retry
# can win the expired key and execute the action a second time. Likewise,
# if the store rejects the final "done" write (Rails' Redis and memcached
# stores swallow errors and return false; memcached refuses items over 1MB),
# the claim is left in place and a retry after `lock_ttl:` re-runs the action:
# subscribe to "store_write_failed.idempotentable" (payload: key) to alert on it.
# An action that only writes `response.stream` (ActionController::Live) is
# never cached: its body is already gone, so the claim is released and the
# same notification fires. render/head/redirect_to/send_* in a Live controller
# are cached as usual.
# A body that is not a String (e.g. `self.response_body = Enumerator.new {}`
# on Rails 8) is not cached either: the claim is released and the same
# notification fires. Outside Live, `response.stream.write` is buffered and cached.
# A store that RAISES (rather than returning false/nil) before the action runs is
# treated as unavailable (503, or `on_store_unavailable: :proceed`) and logged.
module Idempotentable
  extend ActiveSupport::Concern

  DEFAULT_HEADER = "Idempotency-Key".freeze
  MAX_KEY_LENGTH = 255
  # Response headers captured with the cached response and set again on
  # replay. Deliberately an allow-list: Set-Cookie, Date, request ids and
  # rate-limit headers describe the ORIGINAL exchange and must not be
  # replayed.
  DEFAULT_REPLAY_HEADERS = %w[Location Content-Location ETag Last-Modified Link Content-Disposition].freeze
  IGNORED_FINGERPRINT_KEYS = %w[controller action format].freeze
  STORE_UNAVAILABLE_POLICIES = %i[reject proceed].freeze
  # Seconds a client is told to wait after a 503 idempotency_store_unavailable.
  STORE_UNAVAILABLE_RETRY_AFTER = 5

  # Rack 3.1+ renamed these status phrases (422 became "Unprocessable
  # Content"), and `Rack::Utils.status_code` warns "Status code
  # :unprocessable_entity is deprecated" on EVERY call for the old names.
  # Rails >= 8.1 rewrites them before calling Rack for exactly that reason;
  # `idempotency_renderable_status` mirrors it for Rails 7.1-8.0 on Rack >= 3.1.
  # (Rack's own obsolete-symbol table is private_constant, so it cannot be consulted.)
  IDEMPOTENCY_RENAMED_STATUS_SYMBOLS = {
    unprocessable_entity: :unprocessable_content,
    request_entity_too_large: :content_too_large,
    payload_too_large: :content_too_large,
    request_uri_too_long: :uri_too_long
  }.freeze

  included do
    class_attribute :idempotency_rules, instance_accessor: false, default: []
    class_attribute :idempotency_store, instance_accessor: false, default: nil
    around_action :enforce_idempotency
    # The public override points below would otherwise be routable actions.
    extend NonRoutable if respond_to?(:action_methods)
  end

  # Hides the concern's public override points from `action_methods` (they must
  # stay public: apps override them and specs call them directly).
  module NonRoutable
    def action_methods
      methods = super
      @idempotency_action_methods = [methods, methods - Idempotentable.public_instance_methods(false).map(&:to_s)] \
        unless @idempotency_action_methods&.first.equal?(methods) # Rails memoizes `methods`; so do we
      @idempotency_action_methods.last.freeze
    end
  end

  module ClassMethods
    # Declare idempotent actions. `ttl:` is the cached-response lifetime,
    # `lock_ttl:` the in-flight claim lifetime (kept short so a crashed
    # worker cannot wedge a key), `header:` the request header to read,
    # `required:` whether a missing key is a 400, and `headers:` the
    # response headers captured and replayed with the cached response
    # (default DEFAULT_REPLAY_HEADERS; `[]` to capture none), and
    # `on_store_unavailable:` what to do when the store cannot be reached:
    # `:reject` (default) answers 503 "idempotency_store_unavailable"
    # without running the action; `:proceed` runs it WITHOUT
    # deduplication. Each call appends a rule; the most recently declared
    # rule listing the current action wins, so a subclass can re-declare an
    # inherited action.
    #
    # Why fail closed by default: this concern guards the requests a
    # client retries precisely because a duplicate is harmful — charges,
    # transfers, orders. With the store down there is no way to know
    # whether a retry's original already ran, so running it risks a
    # double charge; a 503 the client retries later costs only latency.
    # Opt into :proceed for endpoints where a duplicate is merely noise.
    def idempotent_actions(*actions, ttl: 86_400, lock_ttl: 60, header: DEFAULT_HEADER, required: false,
                           headers: DEFAULT_REPLAY_HEADERS, on_store_unavailable: :reject)
      actions = actions.flatten.map(&:to_s)
      validate_idempotent!(actions, ttl: ttl, lock_ttl: lock_ttl, header: header, required: required, headers: headers,
                                    on_store_unavailable: on_store_unavailable)

      rule = { actions: actions, ttl: ttl.to_i, lock_ttl: lock_ttl.to_i, header: header.to_s, required: required,
               headers: headers.map(&:to_s), on_store_unavailable: on_store_unavailable }
      self.idempotency_rules = idempotency_rules + [rule]
    end

    private

    def validate_idempotent!(actions, ttl:, lock_ttl:, header:, required:, headers:, on_store_unavailable:)
      prefix = "Idempotentable"
      validate_idempotent_store_policy!(prefix, on_store_unavailable)
      raise ArgumentError, "#{prefix}: pass at least one action" if actions.empty?
      raise ArgumentError, "#{prefix}: :ttl must be a positive duration" unless ttl.to_i.positive?
      raise ArgumentError, "#{prefix}: :lock_ttl must be a positive duration" unless lock_ttl.to_i.positive?
      raise ArgumentError, "#{prefix}: :header must be a non-blank String" if header.to_s.strip.empty?
      raise ArgumentError, "#{prefix}: :required must be true or false" unless [true, false].include?(required)

      validate_idempotent_headers!(prefix, headers)
    end

    def validate_idempotent_store_policy!(prefix, policy)
      return if STORE_UNAVAILABLE_POLICIES.include?(policy)

      raise ArgumentError, "#{prefix}: :on_store_unavailable must be one of " \
                           "#{STORE_UNAVAILABLE_POLICIES.map(&:inspect).join(', ')}"
    end

    def validate_idempotent_headers!(prefix, headers)
      return if headers.is_a?(Array) && headers.all? { |name| !name.to_s.strip.empty? }

      raise ArgumentError, "#{prefix}: :headers must be an Array of non-blank header names"
    end
  end

  # around_action entry point. Public so subclasses can override and specs
  # can drive it directly with a block standing in for the action.
  def enforce_idempotency(&)
    rule = idempotency_rule_for_action
    return yield unless rule

    raw = read_idempotency_header(rule)
    return idempotency_handle_missing_key(rule, &) if raw.nil?

    key = raw.to_s.scrub.strip
    unless valid_idempotency_key?(key)
      return idempotency_error_response(message: "#{rule[:header]} is invalid (expected 1-#{MAX_KEY_LENGTH} characters).",
                                        status: :bad_request, code: "idempotency_key_invalid")
    end

    @idempotency_key = key
    run_with_idempotency(rule, key, &)
  end

  # The raw key sent for the matched rule (nil when absent). Handy for logging.
  def idempotency_key
    @idempotency_key
  end

  # Digest of the request payload, used to reject reusing one key for a
  # different request. Public override point — e.g. for raw-body APIs:
  #   def idempotency_fingerprint = Digest::SHA256.hexdigest(request.raw_post)
  # Override it for multipart endpoints too: an uploaded file stringifies
  # with its object id, so retried uploads never match and 422 — digest
  # stable parts instead (e.g. params[:file]&.original_filename).
  def idempotency_fingerprint
    raw = params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h
    filtered = raw.reject { |k, _| IGNORED_FINGERPRINT_KEYS.include?(k.to_s) }
    Digest::SHA256.hexdigest(JSON.generate(idempotency_deep_sort(filtered)))
  end

  # The cache-key namespace, `controller#action` by default. Public
  # override point, and one to reach for whenever keys are client-chosen:
  # the default carries NO per-principal component, so two users sending
  # the same key with the same payload to the same endpoint share one
  # record — the second is served the first's cached response, INCLUDING
  # its captured `Location`. Namespace by the authenticated principal:
  #   def idempotency_scope = "#{super}:#{current_user&.id}"
  def idempotency_scope
    controller = respond_to?(:controller_path) ? controller_path : self.class.name || "anonymous"
    action = respond_to?(:action_name) ? action_name.to_s : ""
    "#{controller}##{action}"
  end

  # Public override point for how a cached response is replayed. Captured
  # headers (`record["headers"]`, absent on records written before the
  # feature) are set before the body renders.
  def replay_idempotent_response(record)
    return unless respond_to?(:response) && response

    emit_idempotency_replayed_header(true)
    (record["headers"] || {}).each { |name, value| response.set_header(name, value) }
    options = { body: record["body"], status: record["status"] }
    options[:content_type] = record["content_type"] if record["content_type"]
    result = render(options)
    restore_idempotency_content_type_header(record)
    result
  end

  # Single funnel for all error outcomes. Uses the controller's render_error
  # when present, otherwise an inline `{ success: false, error: { message, code } }` body.
  def idempotency_error_response(message:, status:, code:)
    return unless respond_to?(:response) && response

    if idempotency_render_error_delegate?
      send(:render_error, message: message, code: code, status: idempotency_renderable_status(status))
    else
      error = { message: message }
      error[:code] = code if code
      render(json: { success: false, error: error }, status: idempotency_renderable_status(status))
    end
  end

  private

  # respond_to?(..., true) because render_error is very often private (the
  # idiomatic way to keep a helper from becoming a routable action) or a
  # helper_method; a public-only check would silently skip it. A same-named
  # helper with another signature (`render_error(message, status = :bad_request)`)
  # would take our kwargs as its `message` and answer 400 for everything, so
  # delegate only when it accepts message:, status: and code:.
  def idempotency_render_error_delegate?
    return false unless respond_to?(:render_error, true)

    parameters = method(:render_error).parameters
    types = parameters.map(&:first)
    # a bare *args (method_missing, forwarding wrappers) is passed through untouched
    return true if types.include?(:keyrest) || types == [:rest]

    %i[message status code].all? { |name| parameters.include?([:key, name]) || parameters.include?([:keyreq, name]) }
  end

  # The status to hand to `render`: a renamed symbol the running Rack no longer
  # lists becomes its new name; everything else (an Integer, a symbol Rack
  # knows -- all of them on Rack < 3.1, where the NEW name would raise) is
  # returned untouched.
  def idempotency_renderable_status(status)
    return status unless status.is_a?(Symbol) && IDEMPOTENCY_RENAMED_STATUS_SYMBOLS.key?(status)
    return status unless defined?(::Rack::Utils::SYMBOL_TO_STATUS_CODE)
    return status if ::Rack::Utils::SYMBOL_TO_STATUS_CODE.key?(status)

    IDEMPOTENCY_RENAMED_STATUS_SYMBOLS.fetch(status)
  end

  # Reads a store key from the store itself, never from Rails' request-local cache.
  # With ActiveSupport::Cache::Strategy::LocalCache active (the LocalCache middleware
  # wraps every request over Rails.cache on Redis/Memcache) a claim this request wrote
  # with `unless_exist:` can sit in that cache; reading it back after its TTL expired
  # remotely evicts the entry via `delete_entry`, which deletes the REMOTE key — a newer
  # request's record. A temporary local store makes the read miss locally and hit the remote.
  def idempotency_fresh_read(store, key)
    return store.read(key) unless store.respond_to?(:with_local_cache)

    store.with_local_cache { store.read(key) }
  end

  def idempotency_rule_for_action
    action = respond_to?(:action_name) ? action_name.to_s : nil
    return nil unless action

    self.class.idempotency_rules.reverse_each.find { |rule| rule[:actions].include?(action) }
  end

  def idempotency_handle_missing_key(rule, &)
    return yield unless rule[:required]

    idempotency_error_response(message: "#{rule[:header]} header is required for this action.",
                               status: :bad_request, code: "idempotency_key_missing")
  end

  def valid_idempotency_key?(key)
    # Control characters are rejected because the raw key is echoed in the
    # X-Idempotency-Key response header — CR/LF would enable header
    # injection on servers that don't validate header values (Rack 2).
    !key.empty? && key.length <= MAX_KEY_LENGTH && !key.match?(/[[:cntrl:]]/)
  end

  def run_with_idempotency(rule, key, &)
    store = idempotency_store!
    cache_key = idempotency_cache_key(key)
    fingerprint = idempotency_fingerprint
    emit_idempotency_key_header(key)

    # A store that raises (instead of returning false/nil like Rails' stores) is an outage too.
    # Only this phase is guarded; the action runs after the rescue, so its own
    # exceptions never carry the store error as `cause`.
    token, record, store_error = begin
      idempotency_acquire(store, cache_key, rule, fingerprint)
    rescue NameError, ArgumentError, TypeError
      raise # a store with the wrong API is a bug to surface, not an outage
    rescue StandardError => e
      [nil, nil, e]
    end
    idempotency_report_store_error(store_error) if store_error
    return idempotency_execute_and_store(store, cache_key, rule, fingerprint, token, &) if token
    return idempotency_resolve_existing(record, rule, fingerprint) unless record.nil?

    idempotency_store_unavailable(rule, &)
  end

  # Returns [token, nil] when this request won the claim, [nil, record] when
  # the key already holds a record, [nil, nil] when the store looks dead.
  def idempotency_acquire(store, cache_key, rule, fingerprint)
    token = idempotency_claim(store, cache_key, rule, fingerprint)
    return [token, nil] if token

    record = idempotency_fresh_read(store, cache_key)
    return [nil, record] unless record.nil?

    # A lost claim with nothing to read back: either the holder's lock
    # expired in between (rare), or the store is unreachable — Rails'
    # Redis and memcached stores swallow connection errors, returning
    # false from #write and nil from #read. Previously both answered 409,
    # so a cache outage turned every keyed request into a permanent
    # "in progress". Claim once more to tell the two apart: a freed key
    # is won, a dead store fails again.
    token = idempotency_claim(store, cache_key, rule, fingerprint)
    return [token, nil] if token

    # ...unless someone else re-claimed the freed key in between: read
    # again, and only nil on BOTH reads counts as an outage. Residual
    # window: a key claimed AND released again between our two reads
    # still reads as an outage — a spurious, retry-safe 503 under
    # :reject, a run without a claim under :proceed.
    [nil, idempotency_fresh_read(store, cache_key)]
  end

  def idempotency_report_store_error(error)
    return unless respond_to?(:logger, true) && logger

    logger.warn("Idempotentable: store raised #{error.class}: #{error.message}; treating it as unavailable")
  rescue StandardError
    nil # a raising logger must not turn the outage response into a 500
  end

  # Returns this request's claim token, or nil when the key is already held.
  def idempotency_claim(store, cache_key, rule, fingerprint)
    token = SecureRandom.hex(8)
    claim = { "state" => "in_flight", "fingerprint" => fingerprint, "claimed_at" => Time.now.to_i,
              "token" => token }
    token if store.write(cache_key, claim, expires_in: rule[:lock_ttl], unless_exist: true)
  end

  # Whether the key still holds THIS request's claim. After lock_ttl a retry
  # may have re-claimed it or finished it; its record must never be touched.
  # shortcut: read-then-write/delete is not atomic (one store round trip);
  # upgrade if a store offers compare-and-delete.
  def idempotency_claim_held?(store, cache_key, token)
    record = idempotency_fresh_read(store, cache_key)
    record.is_a?(Hash) && record["token"] == token
  end

  def idempotency_release(store, cache_key, token)
    store.delete(cache_key) if idempotency_claim_held?(store, cache_key, token)
  rescue StandardError
    # Runs in an ensure: a raising store must not mask the action's own exception.
    idempotency_report_write_failure(cache_key, "could not release the claim; retries get 409 until lock_ttl")
  end

  # on_store_unavailable: :reject (default) — fail closed with a 503 and
  # Retry-After; :proceed — run the action with no deduplication.
  def idempotency_store_unavailable(rule)
    return yield if rule[:on_store_unavailable] == :proceed

    response.set_header("Retry-After", STORE_UNAVAILABLE_RETRY_AFTER.to_s) if respond_to?(:response) && response
    idempotency_error_response(message: "The #{rule[:header]} store is unavailable; retry later.",
                               status: :service_unavailable, code: "idempotency_store_unavailable")
  end

  def idempotency_execute_and_store(store, cache_key, rule, fingerprint, token)
    emit_idempotency_replayed_header(false)
    record = reason = nil
    begin
      yield
      record, reason = idempotency_cacheable_record(rule, fingerprint)
    ensure
      # Covers raise and throw alike (including a raise while reading the response),
      # so a retry can re-execute. Anything not cached is released.
      idempotency_release(store, cache_key, token) unless record
    end

    idempotency_report_write_failure(cache_key, reason) if reason
    idempotency_store_done(store, cache_key, record, rule[:ttl]) if record
  end

  # [record, nil] to cache, [nil, reason] to release and report, nil to release silently (5xx).
  def idempotency_cacheable_record(rule, fingerprint)
    status = idempotency_response_status
    return nil if status >= 500

    # An action that only wrote response.stream has already drained its body to
    # the client; caching it would replay an empty 200.
    return [nil, "the response was streamed, so it is not cached"] if idempotency_response_streamed?

    body = idempotency_response_body
    # Rails 8 hands back the stream object itself; it can't be serialized and must not be consumed.
    return [nil, "the response body is not a String, so it is not cached"] unless body.nil? || body.is_a?(String)

    record = { "state" => "done", "status" => status, "body" => body,
               "content_type" => idempotency_response_content_type, "fingerprint" => fingerprint }
    content_type_header = idempotency_response_content_type_header
    record["content_type_header"] = content_type_header if content_type_header
    headers = idempotency_response_headers(rule)
    record["headers"] = headers unless headers.empty?
    [record, nil]
  end

  # A retry's DONE record (our claim expired and it completed first) must not be
  # overwritten; a free key or another request's in-flight claim is still ours to fill
  # (that request then fails to release it: its token no longer matches).
  def idempotency_store_done(store, cache_key, record, ttl)
    current = idempotency_fresh_read(store, cache_key)
    return if current.is_a?(Hash) && current["state"] == "done"

    idempotency_report_write_failure(cache_key) unless store.write(cache_key, record, expires_in: ttl)
  rescue StandardError
    # The action already ran and rendered; a raise here would 500 it and tell the client to re-execute.
    idempotency_report_write_failure(cache_key)
  end

  # Falsy write = the store dropped the record (see the header comment). The
  # client's response is unchanged; this only makes the loss observable.
  def idempotency_report_write_failure(cache_key, outcome = "a retry after lock_ttl will re-run the action")
    ActiveSupport::Notifications.instrument("store_write_failed.idempotentable", key: cache_key)
    return unless respond_to?(:logger, true) && logger

    logger.warn("Idempotentable: could not store the response for #{cache_key}; #{outcome}")
  rescue StandardError
    nil # a raising subscriber or logger must not turn the rendered response into a 500
  end

  # The rule's allow-listed headers that the action actually set, as a
  # plain name => value Hash (store-serializable).
  def idempotency_response_headers(rule)
    return {} unless respond_to?(:response) && response.respond_to?(:headers)

    rule[:headers].each_with_object({}) do |name, captured|
      value = idempotency_header_value(name)
      captured[name] = value.is_a?(Array) ? value.map(&:to_s) : value.to_s unless value.nil? # Rack 3 allows Array values
    end
  end

  # `response.headers` is a case-SENSITIVE Hash wrapper before Rails 7.1
  # and case-insensitive (Rack::Headers) from 7.1 on, so an action setting
  # the Rack-3-style "content-location" would capture nothing on 6.1 and
  # everything after an upgrade. Fall back to a case-insensitive scan so
  # capture behaves identically on every supported Rails; the allow-list's
  # own casing is what gets stored and replayed.
  def idempotency_header_value(name)
    headers = response.headers
    value = headers[name]
    return value unless value.nil?
    return nil unless headers.respond_to?(:find)

    downcased = name.to_s.downcase
    _, found = headers.find { |header, _| header.to_s.downcase == downcased }
    found
  end

  def idempotency_resolve_existing(record, rule, fingerprint)
    if record["fingerprint"] != fingerprint
      return idempotency_error_response(message: "#{rule[:header]} was already used with a different request payload.",
                                        status: :unprocessable_entity, code: "idempotency_key_reuse")
    end

    return replay_idempotent_response(record) if record["state"] == "done"

    idempotency_conflict_response(rule, record)
  end

  def idempotency_conflict_response(rule, record = nil)
    response.set_header("Retry-After", idempotency_retry_after(rule, record).to_s) if respond_to?(:response) && response
    idempotency_error_response(message: "A request with this #{rule[:header]} is already in progress.",
                               status: :conflict, code: "idempotency_conflict")
  end

  # Remaining lock time (floored at 1s), not the full lock TTL — the claim
  # record carries when it was taken, so clients don't back off for a lock
  # that is about to expire.
  def idempotency_retry_after(rule, record)
    claimed_at = record.is_a?(Hash) ? record["claimed_at"] : nil
    return rule[:lock_ttl] unless claimed_at

    (rule[:lock_ttl] - (Time.now.to_i - claimed_at.to_i)).clamp(1, rule[:lock_ttl]) # skew must not exceed the lock
  end

  def read_idempotency_header(rule)
    return nil unless respond_to?(:request) && request.respond_to?(:headers) && request.headers

    request.headers[rule[:header]]
  end

  def idempotency_cache_key(key)
    # The user key is hashed so any validated key is safe in any backend
    # (memcached limits key length and bans whitespace/control characters).
    "idempotentable:#{idempotency_scope}:#{Digest::SHA256.hexdigest(key)}"
  end

  def idempotency_store!
    store = self.class.idempotency_store
    store = store.call if store.respond_to?(:call)
    store ||= Idempotentable.resolved_store
    return store if store

    raise ArgumentError,
          "Idempotentable: no store configured. " \
          "Set `self.idempotency_store = Rails.cache` on the controller, or the global " \
          "fallback: Idempotentable.store = -> { Rails.cache } " \
          "(must support #read, #write(expires_in:, unless_exist:) and #delete)."
  end

  def idempotency_response_status
    return 200 unless respond_to?(:response) && response.respond_to?(:status)

    response.status.to_i
  end

  # Live only: committed with no controller-level body: the action wrote response.stream
  # itself. Outside Live the stream is buffered and response.body still reads it.
  # In Live, render/head/redirect_to also commit, but they set
  # `response_body`, so they stay cacheable; send_file commits without one,
  # but its FileBody (`to_path`) re-reads the file, unlike a drained Live buffer.
  def idempotency_response_streamed?
    idempotency_live? && response.respond_to?(:committed?) && response.committed? &&
      respond_to?(:response_body) && response_body.nil? &&
      !(response.respond_to?(:stream) && response.stream.respond_to?(:to_path))
  end

  def idempotency_live?
    defined?(ActionController::Live) ? is_a?(ActionController::Live) : false
  end

  def idempotency_response_body
    return nil unless respond_to?(:response) && response.respond_to?(:body)
    # response.body pops the Live queue the server thread is draining; the
    # controller's own body parts are untouched by that.
    return idempotency_controller_body if response.respond_to?(:committed?) && response.committed? && response_body.respond_to?(:each)

    response.body
  end

  def idempotency_controller_body
    response_body.enum_for(:each).to_a.join
  end

  def idempotency_response_content_type
    return nil unless respond_to?(:response) && response

    # media_type (real Rails) excludes the charset; the harness only has content_type.
    if response.respond_to?(:media_type) && response.media_type
      response.media_type
    elsif response.respond_to?(:content_type)
      response.content_type
    end
  end

  # The exact Content-Type header the original carried, parameters and
  # all. "content_type" alone (the media type) is not enough to replay it:
  # render(content_type:) re-appends Rails' default "; charset=utf-8", so
  # an RFC 9457 document — which Respondable renders WITHOUT a charset,
  # the registration defines no parameters — came back as
  # "application/problem+json; charset=utf-8". nil outside a real
  # ActionDispatch::Response (records then replay the media type only,
  # exactly as records written before this key existed do).
  def idempotency_response_content_type_header
    return nil unless respond_to?(:response) && response.respond_to?(:get_header)

    response.get_header("Content-Type")
  end

  # Put the recorded header back after render set its own. Rails only
  # fills in a default Content-Type at commit when none is set, so the
  # exact original survives to the wire. A record with no Content-Type at all
  # (a redirect: Rails fills it in at commit) must not keep the text/plain
  # that `render(body:)` just invented, so drop it and let the commit default apply.
  def restore_idempotency_content_type_header(record)
    header = record["content_type_header"]
    if header.nil? || header.to_s.empty?
      response.delete_header("Content-Type") if record["content_type"].nil? && response.respond_to?(:delete_header)
    elsif response.respond_to?(:set_header)
      response.set_header("Content-Type", header.to_s)
    end
  end

  def emit_idempotency_key_header(key)
    response.set_header("X-Idempotency-Key", key) if respond_to?(:response) && response
  end

  def emit_idempotency_replayed_header(replayed)
    response.set_header("X-Idempotency-Replayed", replayed.to_s) if respond_to?(:response) && response
  end

  # Deterministic JSON regardless of param insertion order: hashes become
  # sorted [key, value] pairs, arrays keep their (significant) order but are
  # wrapped in a one-key object (a JSON array of pairs would otherwise equal
  # a Hash, and [] equal {}), and non-JSON-primitive leaves are stringified
  # so nothing can raise.
  def idempotency_deep_sort(value)
    case value
    when Hash then value.map { |k, v| [k.to_s, idempotency_deep_sort(v)] }.sort_by(&:first)
    when Array then { "array" => value.map { |v| idempotency_deep_sort(v) } }
    else idempotency_scalar(value)
    end
  end

  def idempotency_scalar(value)
    case value
    when Float then value.finite? ? value : value.to_s # JSON.generate raises on NaN/Infinity
    when nil, true, false, Integer, String then value
    else value.to_s
    end
  end
end
