require "bundler/setup"
require "simplecov"
SimpleCov.start { skip "/spec/" }

require "active_support"
require "active_support/testing/time_helpers"
require "idempotentable"
require_relative "support/fake_controller"

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.include ActiveSupport::Testing::TimeHelpers
  config.order = :random
  Kernel.srand config.seed
end
