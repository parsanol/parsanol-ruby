# frozen_string_literal: true

source "https://rubygems.org"

gemspec

# Development dependencies live here, not in the gemspec: consumers of the
# published gem should never resolve or install dev-only gems.
gem "rake", "~> 13.0"
gem "rake-compiler", "~> 1.2.0"
gem "rdoc", "~> 6.0"
gem "rspec", "~> 3.0"

# For code style checking
gem "rubocop", "~> 1.0"
gem "rubocop-performance"
gem "rubocop-rake"
gem "rubocop-rspec"

# For Parslet compatibility verification
gem "parslet", "~> 2.0.0"

# For benchmarking
gem "benchmark-ips", "~> 2.0"

# For the ffi-tier specs (runtime stays a soft-require)
gem "ffi"

# For the lutaml string-format bridge specs (runtime stays a
# soft-require of the consumer). Pinned: lutaml 0.12.48's platform gems
# cap required_ruby_version at "< 4.1.dev" (0.12.47: "< 4.2.dev"), so a
# Ruby 4.1 bundle builds the gem from source — and inside the
# cross-build container that is a cross-compile for the target
# platform, which rb-sys refuses (the 1.8.21 release attempt). Lift the
# pin once lutaml ships Ruby 4.1-capable platform gems again.
gem "lutaml", "= 0.12.47", require: false
# The lutaml bridge specs need a working XML adapter (moxml -> nokogiri)
gem "nokogiri", require: false

# For type checking
gem "rbs", "~> 3.0"
