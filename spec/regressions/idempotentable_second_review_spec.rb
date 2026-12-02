require "spec_helper"
require "support/integration_harness"
require "active_support/cache"

RSpec.describe "Idempotentable second review fixes" do
  # Hash-backed store; `raise_on:` makes the named operation blow up so a
  # store outage during the final "done" step can be simulated.
  class SecondReviewStore
    attr_reader :data

    def initialize(raise_on_done_write: false, raise_on_read: false)
      @data = {}
      @raise_on_done_write = raise_on_done_write
      @raise_on_read = raise_on_read
      @claimed = false
    end

    def write(key, value, options = {}) # rubocop:disable Naming/PredicateMethod
      raise IOError, "store down" if @raise_on_done_write && value["state"] == "done"
      return false if options[:unless_exist] && @data.key?(key)

      @claimed = true
      @data[key] = value
      true
    end

    def read(key)
      raise IOError, "store down" if @raise_on_read && @claimed

      @data[key]
    end

    def delete(key)
      @data.delete(key)
    end
  end

  SecondReviewReq = Struct.new(:headers) unless defined?(SecondReviewReq)

  def build_class(&declaration)
    Class.new(FakeController) do
      def self.around_action(*); end
      include Idempotentable

      class_eval(&declaration) if declaration
    end
  end

  def build(klass, key: "k-1")
    c = klass.new
    req = SecondReviewReq.new(key ? { "Idempotency-Key" => key } : {})
    c.define_singleton_method(:request) { req }
    c.define_singleton_method(:action_name) { "create" }
    c
  end

  def perform(controller)
    controller.enforce_idempotency do
      controller.response.status = 201
      controller.response.body = "{}"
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

  # Parks a claim held by "another request" with the same payload, so a real
  # dispatch with the same key hits the in-flight (409) path.
  def seed_in_flight(store, klass, key)
    probe = klass.new
    probe.define_singleton_method(:params) { ActionController::Parameters.new({}) }
    cache_key = "idempotentable:integration_harness#create:#{Digest::SHA256.hexdigest(key)}"
    store.write(cache_key, { "state" => "in_flight", "fingerprint" => probe.idempotency_fingerprint,
                             "claimed_at" => Time.now.to_i, "token" => "other" }, expires_in: 60)
  end

  def post(klass, action, key)
    IntegrationHarness.dispatch(klass, action, method: "POST", headers: { "Idempotency-Key" => key })
  end

  describe "an app render_error with another signature (bug 1)" do
    let(:store) { ActiveSupport::Cache::MemoryStore.new }

    def conflicting_controller(store, &helper)
      klass = IntegrationHarness.build_controller do
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create
        define_method(:create) { render(json: { ok: 1 }, status: 201) }
        class_eval(&helper)
      end
      seed_in_flight(store, klass, "k1")
      klass
    end

    it "does not hand its keyword arguments to a positional render_error(message, status)" do
      klass = conflicting_controller(store) do
        private

        def render_error(message, status = :bad_request)
          render json: { error: message }, status: status
        end
      end

      result = post(klass, :create, "k1")

      expect(result.status).to eq(409)
      expect(JSON.parse(result.body)["error"]["code"]).to eq("idempotency_conflict")
    end

    it "does not delegate to a render_error that lacks a code: keyword" do
      klass = conflicting_controller(store) do
        private

        def render_error(message:, status:)
          render json: { error: message }, status: status
        end
      end

      expect(post(klass, :create, "k1").status).to eq(409)
    end

    it "still delegates to a private render_error(message:, status:, code:)" do
      klass = conflicting_controller(store) do
        private

        def render_error(message:, status:, code:)
          render json: { custom: code, message: message }, status: status
        end
      end

      result = post(klass, :create, "k1")

      expect(result.status).to eq(409)
      expect(JSON.parse(result.body)["custom"]).to eq("idempotency_conflict")
    end

    it "still delegates to a bare forwarding render_error(*args)" do
      klass = conflicting_controller(store) do
        private

        def render_error(*args)
          render json: { custom: args.last[:code] }, status: args.last[:status]
        end
      end

      expect(JSON.parse(post(klass, :create, "k1").body)["custom"]).to eq("idempotency_conflict")
    end

    it "still delegates to a render_error(**options)" do
      klass = conflicting_controller(store) do
        private

        def render_error(**options)
          render json: { custom: options[:code] }, status: options[:status]
        end
      end

      expect(JSON.parse(post(klass, :create, "k1").body)["custom"]).to eq("idempotency_conflict")
    end
  end

  describe "the status handed to render_error (bug 9)" do
    it "is the renderable symbol, not the raw renamed one" do
      store = SecondReviewStore.new
      seen = nil
      klass = build_class do
        self.idempotency_store = store
        idempotent_actions :create
        define_method(:render_error) { |message:, status:, code:| seen = [message, code, status] }
      end
      perform(build(klass, key: "reuse"))
      different = build(klass, key: "reuse")
      different.params = { "amount" => 1 }
      perform(different)

      expected = Rack::Utils::SYMBOL_TO_STATUS_CODE.key?(:unprocessable_entity) ? :unprocessable_entity : :unprocessable_content
      expect(seen.last).to eq(expected)
    end
  end

  describe "a streamed (ActionController::Live) response (bug 2)" do
    let(:store) { ActiveSupport::Cache::MemoryStore.new }
    let(:runs) { [] }

    let(:live_class) do
      runs = self.runs
      store = self.store
      IntegrationHarness.build_controller do
        include ActionController::Live
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create

        define_method(:create) do
          runs << :ran
          response.headers["Content-Type"] = "text/event-stream"
          3.times { |i| response.stream.write("data: #{i}\n\n") }
        ensure
          response.stream.close
        end
      end
    end

    it "is not cached as an empty body: the claim is released, the failure reported, and a retry re-executes" do
      events = Queue.new
      sub = ActiveSupport::Notifications.subscribe("store_write_failed.idempotentable") { |*args| events << args.last }

      first = post(live_class, :create, "live-1")
      expect(events.pop(timeout: 5)).to include(key: start_with("idempotentable:"))
      second = post(live_class, :create, "live-1")
      events.pop(timeout: 5)

      expect(first.body).to eq("data: 0\n\ndata: 1\n\ndata: 2\n\n")
      expect(second.header("X-Idempotency-Replayed")).to eq("false")
      expect(second.body).to eq("data: 0\n\ndata: 1\n\ndata: 2\n\n")
      expect(runs.size).to eq(2)
      expect(store.instance_variable_get(:@data)).to be_empty
    ensure
      ActiveSupport::Notifications.unsubscribe(sub)
    end

    it "caches render, head and redirect_to in a Live controller and replays the real body" do
      runs = self.runs
      store = self.store
      klass = IntegrationHarness.build_controller do
        include ActionController::Live
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :json, :slow, :redir
        # runs inside the around filter, so the server thread has drained the buffer before the read
        after_action(only: :slow) { sleep 0.2 }
        define_method(:json) do
          runs << :json
          render(json: { ok: 1 }, status: 201)
        end
        define_method(:slow) do
          runs << :slow
          render(json: { ok: 2 }, status: 201)
        end
        define_method(:redir) do
          runs << :redir
          redirect_to("http://example.test/x")
        end
      end

      # redirect body is "" on Rails >= 7.1 and an HTML stub before; the replay must match either way
      { json: '{"ok":1}', slow: '{"ok":2}', redir: nil }.each do |action, body|
        first = post(klass, action, "live-#{action}")
        # Live dispatch returns once committed; the around filter finishes (and stores) on its own thread.
        Timeout.timeout(5) do
          sleep 0.01 until store.instance_variable_get(:@data).any? { |k, e| k.include?("##{action}:") && e.value.to_s.include?("done") }
        end
        replay = post(klass, action, "live-#{action}")

        expect(first.body).to eq(body) if body
        expect(replay.header("X-Idempotency-Replayed")).to eq("true")
        expect(replay.status).to eq(first.status)
        expect(replay.body).to eq(first.body)
      end
      expect(runs).to eq(%i[json slow redir])
    end

    it "still caches a send_file response (committed, but file-backed and re-readable)" do
      path = File.expand_path("../support/fake_controller.rb", __dir__)
      store = self.store
      klass = IntegrationHarness.build_controller do
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create
        define_method(:create) { send_file path, type: "text/plain", disposition: "attachment" }
      end

      first = post(klass, :create, "file-1")
      second = post(klass, :create, "file-1")

      expect(second.header("X-Idempotency-Replayed")).to eq("true")
      expect(second.body).to eq(first.body)
      expect(second.body).not_to be_empty
    end
  end

  describe "a store that raises during the done write (bug 4)" do
    it "keeps the rendered response and reports instead of raising" do
      klass = build_class do
        self.idempotency_store = SecondReviewStore.new(raise_on_done_write: true)
        idempotent_actions :create
      end
      c = build(klass)

      events = capture_events { expect { perform(c) }.not_to raise_error }

      expect(events.size).to eq(1)
      expect(c.response.status).to eq(201)
    end

    it "keeps the rendered response when the pre-write read raises" do
      klass = build_class do
        self.idempotency_store = SecondReviewStore.new(raise_on_read: true)
        idempotent_actions :create
      end
      c = build(klass)

      events = capture_events { expect { perform(c) }.not_to raise_error }

      expect(events.size).to eq(1)
      expect(c.response.status).to eq(201)
    end
  end

  describe "array header values (bug 5)" do
    it "stores them as arrays of strings and replays them as arrays" do
      store = ActiveSupport::Cache::MemoryStore.new
      klass = IntegrationHarness.build_controller do
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create
        def create
          response.headers["Link"] = ["</a>; rel=next", "</b>; rel=prev"]
          render json: { ok: 1 }, status: 201
        end
      end

      post(klass, :create, "link-1")
      replay = post(klass, :create, "link-1")

      expect(replay.header("X-Idempotency-Replayed")).to eq("true")
      expect(replay.header("Link")).to eq(["</a>; rel=next", "</b>; rel=prev"])
      record = store.read(store.instance_variable_get(:@data).keys.first)
      expect(record.fetch("headers")["Link"]).to eq(["</a>; rel=next", "</b>; rel=prev"])
    end

    it "keeps scalar values as strings" do
      store = ActiveSupport::Cache::MemoryStore.new
      klass = IntegrationHarness.build_controller do
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create
        def create = head(:created, location: "/x/1")
      end

      post(klass, :create, "loc-1")

      expect(post(klass, :create, "loc-1").header("Location")).to eq("/x/1")
    end
  end

  describe "Content-Disposition (bug 6)" do
    it "is replayed by default so a replayed download keeps its filename" do
      expect(Idempotentable::DEFAULT_REPLAY_HEADERS).to include("Content-Disposition")

      store = ActiveSupport::Cache::MemoryStore.new
      klass = IntegrationHarness.build_controller do
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create
        def create = send_data("pdf".b, type: "application/pdf", filename: "a.pdf")
      end

      first = post(klass, :create, "dl-1")
      replay = post(klass, :create, "dl-1")

      expect(replay.header("X-Idempotency-Replayed")).to eq("true")
      expect(replay.header("Content-Disposition")).to eq(first.header("Content-Disposition"))
      expect(replay.header("Content-Disposition")).to include('filename="a.pdf"')
    end
  end

  describe "a replayed redirect_to (bug 7)" do
    it "carries the same Content-Type as the original, not an invented text/plain" do
      store = ActiveSupport::Cache::MemoryStore.new
      klass = IntegrationHarness.build_controller do
        include Idempotentable

        self.idempotency_store = store
        idempotent_actions :create
        def create = redirect_to("http://example.test/x/1")
      end

      first = post(klass, :create, "redir-1")
      replay = post(klass, :create, "redir-1")

      expect(replay.header("X-Idempotency-Replayed")).to eq("true")
      expect(replay.status).to eq(302)
      expect(replay.header("Location")).to eq("http://example.test/x/1")
      expect(replay.header("Content-Type")).to eq(first.header("Content-Type"))
    end
  end

  describe "the concern's public override points (bug 8)" do
    it "are not routable actions, but stay public" do
      klass = IntegrationHarness.build_controller do
        include Idempotentable

        def create = head(:ok)
      end

      expect(klass.action_methods).to include("create")
      expect(klass.action_methods).not_to include(*Idempotentable.public_instance_methods(false).map(&:to_s))
      expect(klass.new).to respond_to(:enforce_idempotency, :idempotency_scope, :replay_idempotent_response)
    end

    it "stay hidden when the app overrides one, and across subclasses" do
      parent = IntegrationHarness.build_controller do
        include Idempotentable

        def create = head(:ok)

        def idempotency_scope = "#{super}:tenant"
      end
      child = Class.new(parent) { def update = head(:ok) }

      expect(parent.action_methods).not_to include("idempotency_scope")
      expect(child.action_methods).to include("create", "update")
      expect(child.action_methods).not_to include("idempotency_scope")
    end

    it "is skipped for hosts without action_methods (the FakeController harness)" do
      expect(build_class.respond_to?(:action_methods)).to be(false)
    end
  end

  describe "Retry-After under clock skew (bug 10)" do
    it "never exceeds lock_ttl when the claim is stamped in the future" do
      store = SecondReviewStore.new
      klass = build_class do
        self.idempotency_store = store
        idempotent_actions :create, lock_ttl: 45
      end
      holder = build(klass, key: "skew")
      waiter = build(klass, key: "skew")

      travel_to Time.utc(2026, 1, 1, 12, 0, 0) do
        holder.enforce_idempotency do
          claim = store.data.values.first
          claim["claimed_at"] = Time.now.to_i + 3600
          perform(waiter)
        end
      end

      expect(waiter.response.headers["Retry-After"]).to eq("45")
    end
  end
end
