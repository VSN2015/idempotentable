source "https://rubygems.org"

gemspec

gem "rake"

# json 3 breaks `render json:` through ActiveSupport's encoder on every supported Rails.
gem "json", "< 3"
gem "rspec", "~> 3.12"
gem "simplecov", "~> 1.2"

group :development, :test do
  gem "rubocop", "~> 1.92", require: false
end
