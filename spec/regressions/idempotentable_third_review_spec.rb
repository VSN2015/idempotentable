require "spec_helper"
require "support/integration_harness"
require "active_support/cache"
require "logger"
require "stringio"

RSpec.describe "Idempotentable third review fixes" do
  # Hash-backed store whose named operations raise (custom Redis/memcached
  # wrappers raise instead of returning false/nil like Rails' stores).
  class ThirdReviewStore
    attr_reader :data

    attr_writer :raise_on

    # `held: true` makes every claim lose, as if another request owned the key.
    def initialize(raise_on: [], held: false)
      @data = {}
      @raise_on = raise_on
      @held = held
    end

    def write(key, value, options = {}) # rubocop:disable Naming/PredicateMethod
      raise IOError, "write down" if @raise_on.include?(:write)
      return false if options[:unless_exist] && (@held || @data.key?(key))

      @data[key] = value
      true
    end

    def read(key)
      raise IOError, "read down" if @raise_on.include?(:read)

      @data[key]
    end

    def delete(key)
      raise IOError, "delete down" if @raise_on.include?(:delete)

      @data.delete(key)
    end
  end

  ThirdReviewReq = Struct.new(:headers) unless defined?(ThirdReviewReq)

  def build_class(&declaration)
    Class.new(FakeController) do
      def self.around_action(*); end
      include Idempotentable

      class_eval(&declaration) if declaration
    end
  end

  def build(klass, key: "k-1")
    c = klass.new
    req = ThirdReviewReq.new({ "Idempotency-Key" => key })
    c.define_singleton_method(:request) { req }
    c.define_singleton_method(:action_name) { "create" }
    c
  end

  def post(klass, action, key)
    IntegrationHarness.dispatch(klass, action, method: "POST", headers: { "Idempotency-Key" => key })
  end

  def capture_events
    events = []
    sub = ActiveSupport::Notifications.subscribe("store_write_failed.idempotentable") { |*args| events << args.last }
    yield
    events
  ensure
    ActiveSupport::Notifications.unsubscribe(sub)
  end

  def in_flight?(store)
    store.instance_variable_get(:@data).values.any? { |e| e.value.to_s.include?("in_flight") }
  end

  describe "a non-String response body (bug 1)" do
    let(:store) { ActiveSupport::Cache::MemoryStore.new }
    let(:runs) { [] }

    let(:klass) do
      runs = self.runs
      store = self.store
      IntegrationHarness.build_controller do
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create
        define_method(:create) do
          runs << :ran
          self.response_body = Enumerator.new { |y| y << "a" }
        end
      end
    end

    it "does not leave the key stuck in flight: a retry is never a 409" do
      post(klass, :create, "enum-1")
      expect(in_flight?(store)).to be(false)
      expect(post(klass, :create, "enum-1").status).to eq(200)
    end
  end

  describe "an exception while building the record after the action completed (bug 2)" do
    it "releases the claim so a retry can re-execute" do
      store = ThirdReviewStore.new
      klass = build_class do
        self.idempotency_store = store
        idempotent_actions :create
      end
      c = build(klass)
      c.response.define_singleton_method(:body) { raise "body exploded" }

      expect { c.enforce_idempotency { c.response.status = 201 } }.to raise_error("body exploded")
      expect(store.data).to be_empty
    end
  end

  describe "a store that raises before the action runs (bug 3)" do
    def perform(controller, ran)
      controller.enforce_idempotency do
        ran << :ran
        controller.response.status = 201
        controller.response.body = "{}"
      end
    end

    { write: false, read: true }.each do |op, held|
      it "answers 503 idempotency_store_unavailable and skips the action when #{op} raises" do
        store = ThirdReviewStore.new(raise_on: [op], held: held)
        klass = build_class do
          self.idempotency_store = store
          idempotent_actions :create
        end
        c = build(klass)
        ran = []

        perform(c, ran)

        expect(ran).to be_empty
        expect(c.rendered[:json][:error][:code]).to eq("idempotency_store_unavailable")
        expect(c.rendered[:status]).to eq(:service_unavailable)
      end
    end

    it "runs the action without deduplication under on_store_unavailable: :proceed" do
      store = ThirdReviewStore.new(raise_on: [:write])
      klass = build_class do
        self.idempotency_store = store
        idempotent_actions :create, on_store_unavailable: :proceed
      end
      c = build(klass)
      ran = []

      perform(c, ran)

      expect(ran).to eq([:ran])
      expect(c.response.status).to eq(201)
    end

    it "logs the exception class and message when a logger is available" do
      io = StringIO.new
      store = ThirdReviewStore.new(raise_on: [:write])
      klass = build_class do
        self.idempotency_store = store
        idempotent_actions :create
      end
      c = build(klass)
      c.define_singleton_method(:logger) { Logger.new(io) }

      perform(c, [])

      expect(io.string).to include("IOError", "write down")
    end

    it "still answers 503 when the logger itself raises" do
      store = ThirdReviewStore.new(raise_on: [:write])
      klass = build_class do
        self.idempotency_store = store
        idempotent_actions :create
      end
      c = build(klass)
      c.define_singleton_method(:logger) { raise "logger down" }

      perform(c, [])

      expect(c.rendered[:json][:error][:code]).to eq("idempotency_store_unavailable")
    end

    it "runs the :proceed action outside the rescue, so its exception has no store-error cause" do
      klass = build_class do
        self.idempotency_store = ThirdReviewStore.new(raise_on: [:write])
        idempotent_actions :create, on_store_unavailable: :proceed
      end
      c = build(klass)

      expect { c.enforce_idempotency { raise ArgumentError, "action bug" } }
        .to raise_error(ArgumentError, "action bug") { |e| expect(e.cause).to be_nil }
    end

    it "re-raises a store with the wrong API instead of treating it as an outage" do
      klass = build_class do
        self.idempotency_store = Object.new
        idempotent_actions :create, on_store_unavailable: :proceed
      end
      c = build(klass)
      ran = []

      expect { perform(c, ran) }.to raise_error(NoMethodError, /write/)
      expect(ran).to be_empty
    end

    it "does not swallow an exception raised by the action itself" do
      klass = build_class do
        self.idempotency_store = ThirdReviewStore.new
        idempotent_actions :create
      end
      c = build(klass)

      expect { c.enforce_idempotency { raise ArgumentError, "action bug" } }.to raise_error(ArgumentError, "action bug")
    end

    it "does not let a raising release mask the action's own exception, and reports it" do
      store = ThirdReviewStore.new
      klass = build_class do
        self.idempotency_store = store
        idempotent_actions :create
      end
      c = build(klass)

      events = capture_events do
        expect do
          c.enforce_idempotency do
            store.raise_on = [:read]
            raise ArgumentError, "action bug"
          end
        end.to raise_error(ArgumentError, "action bug")
      end

      expect(events.size).to eq(1)
    end
  end

  describe "response.stream written outside ActionController::Live (bug 4)" do
    it "caches the buffered body instead of treating it as streamed, so a retry replays" do
      store = ActiveSupport::Cache::MemoryStore.new
      runs = []
      klass = IntegrationHarness.build_controller do
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create
        define_method(:create) do
          runs << :ran
          response.stream.write("x")
        end
      end

      first = post(klass, :create, "stream-1")
      second = post(klass, :create, "stream-1")

      expect(runs.size).to eq(1)
      expect(second.header("X-Idempotency-Replayed")).to eq("true")
      expect(second.body).to eq(first.body)
    end
  end
end
