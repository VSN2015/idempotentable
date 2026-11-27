require_relative "lib/idempotentable/version"

Gem::Specification.new do |spec|
  spec.name          = "idempotentable"
  spec.version       = Idempotentable::VERSION
  spec.authors       = ["Ethan Nguyen"]
  spec.email         = ["doctorit@gmail.com"]

  spec.summary       = "Idempotency-Key replay for mutating Rails controller actions"
  spec.description   = "Replays the stored response when a client retries a mutating request with the same " \
                       "Idempotency-Key, rejects in-flight duplicates and payload mismatches, and works " \
                       "with any Rails cache store."
  spec.homepage      = "https://github.com/VSN2015/idempotentable"
  spec.license       = "MIT"

  spec.required_ruby_version = ">= 3.2.0"

  spec.files         = Dir["lib/**/*", "README.md", "LICENSE.txt", "CHANGELOG.md"]
  spec.require_paths = ["lib"]

  spec.add_runtime_dependency "actionpack", ">= 6.0", "< 9"
  spec.add_runtime_dependency "activesupport", ">= 6.0", "< 9"

  spec.metadata = {
    "license" => "MIT",
    "homepage_uri" => spec.homepage,
    "source_code_uri" => "https://github.com/VSN2015/idempotentable",
    "changelog_uri" => "https://github.com/VSN2015/idempotentable/blob/master/CHANGELOG.md"
  }
end
