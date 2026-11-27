require "rack"

RSpec.describe Idempotentable::ErrorEnvelope do
  # Minimal stand-ins: the envelope only ever calls #render_error or #render.
  def controller_class(&body)
    Class.new do
      attr_reader :rendered, :delegated

      def render(options)
        @rendered = options
      end

      class_eval(&body) if body
    end
  end

  def render_on(controller, details: nil)
    described_class.render(controller, message: "nope", status: :forbidden,
                                       code: "forbidden", details: details)
  end

  context "with no render_error at all" do
    it "renders the inline envelope" do
      c = controller_class.new

      render_on(c)

      expect(c.rendered).to eq(
        json: { success: false, error: { message: "nope", code: "forbidden" } },
        status: :forbidden
      )
    end

    it "includes details when given" do
      c = controller_class.new

      render_on(c, details: { field: ["bad"] })

      expect(c.rendered[:json][:error][:details]).to eq(field: ["bad"])
    end
  end

  context "with a public render_error" do
    it "delegates to it" do
      c = controller_class do
        def render_error(**kwargs)
          @delegated = kwargs
        end
      end.new

      render_on(c)

      expect(c.delegated).to eq(message: "nope", code: "forbidden", status: :forbidden)
      expect(c.rendered).to be_nil
    end
  end

  # `private def render_error` is the idiomatic way to keep a controller helper
  # from becoming a routable action, and helper_method has the same effect on
  # respond_to?. The public-only check missed both and silently fell back to the
  # gem's own body — so an app rendering RFC 9457 problem+json got a
  # non-conforming shape for every 401/403/429/400 the concerns emit.
  context "with a PRIVATE render_error" do
    let(:controller) do
      controller_class do
        private

        def render_error(**kwargs)
          @delegated = kwargs
        end
      end.new
    end

    it "still delegates to it" do
      render_on(controller)

      expect(controller.delegated).to eq(message: "nope", code: "forbidden", status: :forbidden)
    end

    it "does not fall back to the inline envelope" do
      render_on(controller)

      expect(controller.rendered).to be_nil
    end

    it "passes errors: through when details are given" do
      render_on(controller, details: { field: ["bad"] })

      expect(controller.delegated[:errors]).to eq(field: ["bad"])
    end
  end

  context "with a protected render_error" do
    it "still delegates to it" do
      c = controller_class do
        protected

        def render_error(**kwargs)
          @delegated = kwargs
        end
      end.new

      render_on(c)

      expect(c.delegated).to include(code: "forbidden")
    end
  end

  it "omits errors: entirely when there are no details" do
    c = controller_class do
      # The documented three-kwarg contract: an unconditional errors: would
      # raise ArgumentError against implementations shaped like this.
      def render_error(message:, status:, code: nil)
        @delegated = { message: message, status: status, code: code }
      end
    end.new

    expect { render_on(c) }.not_to raise_error
    expect(c.delegated).to eq(message: "nope", status: :forbidden, code: "forbidden")
  end

  it "omits errors: for a three-kwarg override even when there ARE details" do
    # Guarding on `details` alone only covered the empty case — i.e. the one
    # that was never broken. With details present this used to raise
    # `ArgumentError: unknown keyword: :errors` at request time, turning
    # ErrorHandleable's 422 into a 500 on exactly the path that has something
    # to report.
    c = controller_class do
      def render_error(message:, status:, code: nil)
        @delegated = { message: message, status: status, code: code }
      end
    end.new

    expect { render_on(c, details: ["Name can't be blank"]) }.not_to raise_error
    expect(c.delegated).to eq(message: "nope", status: :forbidden, code: "forbidden")
  end

  it "passes errors: to an override that declares it" do
    c = controller_class do
      def render_error(message:, status:, code: nil, errors: nil)
        @delegated = { message: message, status: status, code: code, errors: errors }
      end
    end.new

    render_on(c, details: ["Name can't be blank"])

    expect(c.delegated[:errors]).to eq(["Name can't be blank"])
  end

  it "passes errors: to an override that takes **kwargs" do
    c = controller_class do
      def render_error(**kwargs)
        @delegated = kwargs
      end
    end.new

    render_on(c, details: ["Name can't be blank"])

    expect(c.delegated[:errors]).to eq(["Name can't be blank"])
  end

  # What `render` was handed must be something the running Rack lists without
  # a deprecation: an Integer, or a symbol that is a key of SYMBOL_TO_STATUS_CODE.
  def rack_clean?(status)
    status.is_a?(Integer) || Rack::Utils::SYMBOL_TO_STATUS_CODE.key?(status)
  end

  describe ".renderable_status" do
    it "renames the Rack 3.1+ renamed symbols and leaves every other status alone" do
      # A Rack 3.1+-shaped table, so the example reads the same on every Rack line.
      stub_const("Rack::Utils::SYMBOL_TO_STATUS_CODE",
                 { bad_request: 400, not_found: 404, conflict: 409, unprocessable_content: 422,
                   content_too_large: 413, uri_too_long: 414 }.freeze)

      expect(described_class.renderable_status(:unprocessable_entity)).to eq(:unprocessable_content)
      expect(described_class.renderable_status(:payload_too_large)).to eq(:content_too_large)
      expect(described_class.renderable_status(:request_entity_too_large)).to eq(:content_too_large)
      expect(described_class.renderable_status(:request_uri_too_long)).to eq(:uri_too_long)
      [:bad_request, :conflict, :not_found, 422, "422", :unprocessable_content].each do |status|
        expect(described_class.renderable_status(status)).to eq(status)
      end
    end

    it "keeps the old symbol while the running Rack still lists it (Rack < 3.1 would raise on the new name)" do
      stub_const("Rack::Utils::SYMBOL_TO_STATUS_CODE", { unprocessable_entity: 422, bad_request: 400 }.freeze)

      expect(described_class.renderable_status(:unprocessable_entity)).to eq(:unprocessable_entity)
    end
  end

  it "hands render a Rack-clean status from the inline branch (no render_error on the controller)" do
    c = FakeController.new
    described_class.render(c, message: "nope", status: :unprocessable_entity, code: "x")

    expect(rack_clean?(c.rendered[:status])).to be(true)
    expect(c.rendered[:json]).to eq(success: false, error: { message: "nope", code: "x" })
  end
end
