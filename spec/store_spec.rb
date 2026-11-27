RSpec.describe Idempotentable do
  after { described_class.store = nil }

  it "has no fallback store by default" do
    expect(described_class.store).to be_nil
    expect(described_class.resolved_store).to be_nil
  end

  it "returns a plain store object as is" do
    obj = Object.new
    described_class.store = obj
    expect(described_class.resolved_store).to be(obj)
  end

  it "calls a Proc on every lookup" do
    calls = 0
    described_class.store = -> { calls += 1 }
    2.times { described_class.resolved_store }
    expect(calls).to eq(2)
  end

  it "resolves a Proc returning nil to nil" do
    described_class.store = -> {}
    expect(described_class.resolved_store).to be_nil
  end

  it "exposes the version" do
    expect(Idempotentable::VERSION).to eq("0.1.0")
  end
end
