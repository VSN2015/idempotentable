require "bundler/setup"
require "simplecov"
SimpleCov.start { skip "/spec/" }

require "idempotentable"
require_relative "support/fake_controller"

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed
end
