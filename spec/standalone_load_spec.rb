require "spec_helper"
require "open3"
require "rbconfig"

RSpec.describe "standalone load" do
  let(:lib_dir) { File.expand_path("../lib", __dir__) }
  let(:code) do
    <<~RUBY
      require "action_controller"; require "idempotentable"
      c = Class.new(ActionController::Base) { include Idempotentable; idempotent_actions :create }
      abort "AR loaded" if defined?(ActiveRecord)
      abort "rules" unless c.idempotency_rules.size == 1
      puts defined?(ConcernsOnRails).inspect
      puts "ok"
    RUBY
  end
  let(:result) { Open3.capture2e(RbConfig.ruby, "-I", lib_dir, "-e", code) }

  it "loads with only ActionController and no ActiveRecord" do
    out, status = result
    expect(status).to be_success, out
    expect(out).to include("ok")
  end

  it "has no concerns_on_rails dependency" do
    expect(result.first.lines.map(&:strip)).to include("nil")
  end
end
