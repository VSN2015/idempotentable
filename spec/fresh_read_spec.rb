RSpec.describe Idempotentable::FreshRead do
  it "reads straight from a store without a local cache" do
    store = Class.new { def read(key) = "v:#{key}" }.new

    expect(described_class.read(store, "k")).to eq("v:k")
  end

  it "reads inside with_local_cache when the store has one" do
    store = Class.new do
      attr_reader :inside_on_read

      def with_local_cache
        @inside = true
        yield
      ensure
        @inside = false
      end

      def read(_key)
        @inside_on_read = @inside
        "fresh"
      end
    end.new

    expect(described_class.read(store, "k")).to eq("fresh")
    expect(store.inside_on_read).to be(true)
  end

  it "returns nil for a missing key" do
    store = Class.new { def read(_key) = nil }.new

    expect(described_class.read(store, "missing")).to be_nil
  end
end
