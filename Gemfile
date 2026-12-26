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

# The lutaml string-format bridge specs (runtime stays a soft-require
# of the consumer), with the XML adapter the bridge needs (moxml ->
# nokogiri). The cross-build container installs without this group
# (gem-build.yml / release.yml set `bundle config set --global without
# bridge`; rb-sys-dock mounts ~/.bundle/config), so a bridge gem without
# a platform gem for some Ruby — lutaml 0.12.48 ships no Ruby 4.1
# binary — is built from source on the CI runners only, never with a
# cross target inside the container (the 1.8.21 release attempt).
group :bridge do
  gem "lutaml", require: false
  gem "nokogiri", require: false
end

# For type checking
gem "rbs", "~> 3.0"
