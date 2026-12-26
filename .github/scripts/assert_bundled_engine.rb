# frozen_string_literal: true

# The two-tier guard of the cross-gem train: every platform gem carries the
# MRI extension for each Ruby the platform builds and the portable cdylib for
# the ffi tier, on every platform the matrix builds — not only the six the
# smoke jobs install. The source gem compiles the extension on install and
# the x64-mingw32 stub is lib-only by design; neither carries an engine.
# The same guard rides the logifos-ruby train (logifos-ruby#20), where it
# was added after a release shipped platform gems with no engine in them.
# The Linux and macOS gems carry the cross-built Ruby 4.1 library.

require "rubygems/package"

RUBY_VERSIONS = %w[3.2 3.3 3.4 4.0 4.1].freeze
ENGINELESS = %w[ruby x64-mingw32].freeze
# The Windows platforms carry no Ruby 4.1 extension: Ruby 4.1 makes rb_len_t
# 64-bit there (NEWS Feature #22400) and magnus passes c_long for lengths, so
# the mingw 4.1 builds do not compile; Ruby 4.1 on Windows loads the vendored
# cdylib through the ffi tier. Windows ARM64 also has no Ruby 3.2 or 3.3
# build: rake-compiler finds no rbconfig for them and builds the extension
# for 3.4 and 4.0 alone.
EXTENSION_VERSIONS = {
  "aarch64-mingw-ucrt" => %w[3.4 4.0],
  "x64-mingw-ucrt" => %w[3.2 3.3 3.4 4.0]
}.freeze
# The Linux and macOS gems carry the Ruby 4.1 library cross-built on the
# rake-compiler-dock 1.13.0 base (4.1.0 final cross rubies, ABI 8;
# ruby#736): lib/parsanol/4.1/parsanol_native.{so,bundle} on every platform
# that builds an extension.
# The extension takes the Ruby build's DLEXT (so on Linux and mingw, bundle
# on darwin); the cdylib keeps the name cargo gives it.
EXTENSION = {
  "linux" => ["so", "libparsanol.so"],
  "darwin" => ["bundle", "libparsanol.dylib"],
  "mingw" => ["so", "parsanol.dll"]
}.freeze

patterns = ARGV
gems = patterns.flat_map do |pattern|
  File.directory?(pattern) ? Dir.glob(File.join(pattern, "*.gem")) : Dir.glob(pattern)
end
abort "guard: no gem matches #{patterns.join(" ")}" if gems.empty?

failures = gems.flat_map do |gem|
  spec = Gem::Package.new(gem).spec
  platform = spec.platform.to_s
  next [] if ENGINELESS.include?(platform)

  family = EXTENSION.find { |name, _| platform.include?(name) }
  abort "guard: #{File.basename(gem)} has an unknown platform #{platform}" unless family

  extension, cdylib = family[1]
  versions = EXTENSION_VERSIONS.fetch(platform, RUBY_VERSIONS)
  expected = versions.map { |version| "lib/parsanol/#{version}/parsanol_native.#{extension}" }
  expected << "lib/parsanol/native/#{cdylib}"
  missing = expected.reject { |path| spec.files.include?(path) }
  if missing.empty?
    versions = versions.join(", ")
    puts "guard: #{File.basename(gem)} carries parsanol_native.#{extension} for Ruby #{versions} and #{cdylib}"
    next []
  end

  carried = spec.files.grep(/parsanol_native|libparsanol|parsanol\.dll/).join(" ")
  carried = "no native files" if carried.empty?
  missing.map do |path|
    "::error file=#{gem}::#{File.basename(gem)} lacks #{path}; carried: #{carried}"
  end
end

puts failures
exit(failures.empty? ? 0 : 1)
