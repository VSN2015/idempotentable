require "idempotentable/version"
require "idempotentable/error_envelope"
require "idempotentable/fresh_read"

module Idempotentable
  class << self
    # Fallback cache store for hosts that do not pass `store:` per declaration.
    # A store object, or a Proc called on every lookup (e.g. `-> { Rails.cache }`).
    attr_accessor :store

    def resolved_store
      store.respond_to?(:call) ? store.call : store
    end
  end
end
require "idempotentable/controller"
