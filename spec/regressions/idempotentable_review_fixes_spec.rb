require "spec_helper"

RSpec.describe "Idempotentable review fixes" do
  # Hash-backed store; `fail_done: true` mimics Rails' Redis/memcached stores
  # swallowing a rejected write (e.g. an item over memcached's 1MB limit).
  class ReviewFixStore
    attr_reader :data

    def initialize(fail_done: false)
      @data = {}
      @fail_done = fail_done
    end

    def write(key, value, options = {}) # rubocop:disable Naming/PredicateMethod
      return false if options[:unless_exist] && @data.key?(key)
      return false if @fail_done && value["state"] == "done"

      @data[key] = value
      true
    end

    def read(key)
      @data[key]
    end

    def delete(key)
      @data.delete(key)
    end
  end

  ReviewFixReq = Struct.new(:headers) unless defined?(ReviewFixReq)

  def build_class(parent = FakeController, &declaration)
    Class.new(parent) do
      def self.around_action(*); end
      include Idempotentable unless self < Idempotentable

      class_eval(&declaration) if declaration
    end
  end

  def build(klass, key: "k-1")
    c = klass.new
    req = ReviewFixReq.new(key ? { "Idempotency-Key" => key } : {})
    c.define_singleton_method(:request) { req }
    c.define_singleton_method(:action_name) { "create" }
    c
  end

  def perform(controller)
    calls = 0
    controller.enforce_idempotency do
      calls += 1
      controller.response.status = 201
      controller.response.body = "{}"
    end
    calls
  end

  describe "a rejected DONE write" do
    let(:klass) do
      s = ReviewFixStore.new(fail_done: true)
      build_class do
        self.idempotency_store = s
        idempotent_actions :create
      end
    end

    def capture_events
      events = []
      sub = ActiveSupport::Notifications.subscribe("store_write_failed.idempotentable") { |*args| events << args.last }
      yield
      events
    ensure
      ActiveSupport::Notifications.unsubscribe(sub)
    end

    it "emits store_write_failed.idempotentable with the cache key and leaves the response unchanged" do
      c = build(klass)
      events = capture_events { expect(perform(c)).to eq(1) }

      expect(events.size).to eq(1)
      expect(events.first.keys).to eq([:key])
      expect(events.first[:key]).to start_with("idempotentable:")
      expect(c.response.status).to eq(201)
    end

    it "warns through the controller's logger when it has one" do
      logger = instance_double(Logger, warn: nil)
      c = build(klass)
      c.define_singleton_method(:logger) { logger }
      capture_events { perform(c) }

      expect(logger).to have_received(:warn).with(/could not store the response.*re-run the action/)
    end

    it "keeps the response unchanged when a subscriber or the logger raises" do
      c = build(klass)
      c.define_singleton_method(:logger) { raise IOError, "log down" }
      sub = ActiveSupport::Notifications.subscribe("store_write_failed.idempotentable") { raise IOError, "apm down" }

      begin
        expect(perform(c)).to eq(1)
      ensure
        ActiveSupport::Notifications.unsubscribe(sub)
      end
      expect(c.response.status).to eq(201)
      expect(c.rendered).to be_nil
    end

    it "does not fire when the write succeeds" do
      ok_class = build_class do
        self.idempotency_store = ReviewFixStore.new
        idempotent_actions :create
      end

      expect(capture_events { perform(build(ok_class)) }).to be_empty
    end
  end

  describe "rule precedence across inheritance" do
    it "lets a subclass re-declare an inherited action; the latest declaration wins" do
      s = ReviewFixStore.new
      parent = build_class do
        self.idempotency_store = s
        idempotent_actions :create
      end
      child = build_class(parent) { idempotent_actions :create, required: true }

      c = build(child, key: nil)
      expect(perform(c)).to eq(0)
      expect(c.rendered[:status]).to eq(:bad_request)
      expect(perform(build(parent, key: nil))).to eq(1)
    end
  end

  describe "rule precedence within one class" do
    it "lets a later overlapping declaration win, even turning off required: true" do
      klass = build_class do
        self.idempotency_store = ReviewFixStore.new
        idempotent_actions :create, :update, required: true
        idempotent_actions :create, ttl: 3600
      end

      expect(perform(build(klass, key: nil))).to eq(1)
    end
  end

  describe "a callable class-level store" do
    it "resolves a Proc set on the controller, like Idempotentable.store" do
      s = ReviewFixStore.new
      klass = build_class do
        self.idempotency_store = -> { s }
        idempotent_actions :create
      end

      expect(perform(build(klass))).to eq(1)
      expect(s.data.size).to eq(1)
    end
  end
end
