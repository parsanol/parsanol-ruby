# frozen_string_literal: true

# The two-tier guard of the cross-gem train: every platform gem carries the
# MRI extension for each Ruby the platform builds and the portable cdylib for
# the ffi tier, on every platform the matrix builds — not only the six the
# smoke jobs install. The source gem compiles the extension on install and
# the x64-mingw32 stub is lib-only by design; neither carries an engine.
# The same guard rides the logifos-ruby train (logifos-ruby#20), where it
# was added after a release shipped platform gems with no engine in them.
# With `--with-ruby41` it also requires the natively built Ruby 4.1 library
# (see RUBY41_PLATFORMS).

require "rubygems/package"

RUBY_VERSIONS = %w[3.2 3.3 3.4 4.0].freeze
ENGINELESS = %w[ruby x64-mingw32].freeze
# Windows ARM64 has no Ruby 3.2 or 3.3 build: rake-compiler finds no rbconfig
# for them and builds the extension for 3.4 and 4.0 alone. Those Rubies load
# the vendored cdylib through the ffi tier.
EXTENSION_VERSIONS = { "aarch64-mingw-ucrt" => %w[3.4 4.0] }.freeze
# The Ruby 4.1 library is not cross-built: the dock image's 4.1 is
# 4.1.0-preview1 (ABI 5), superseded by 4.1.0-preview2 and by the 4.1.0 final
# release (ABI 8), so the cross-gem step stops at 4.0 (ruby#701, ruby#736).
# A native ruby41 job compiles it on the four runners ruby/setup-ruby builds
# 4.1 on (Windows has no 4.1 build yet) and splices
# lib/parsanol/4.1/parsanol_native.{so,bundle} into the platform gem.
# `--with-ruby41` requires that library for those four platforms: the raw
# cross-gem artifact is guarded without it, the spliced gem, the Ruby 4.1
# smokes and the release set with it.
RUBY41_PLATFORMS = %w[x86_64-linux-gnu aarch64-linux-gnu arm64-darwin x86_64-darwin].freeze
# The extension takes the Ruby build's DLEXT (so on Linux and mingw, bundle
# on darwin); the cdylib keeps the name cargo gives it.
EXTENSION = {
  "linux" => ["so", "libparsanol.so"],
  "darwin" => ["bundle", "libparsanol.dylib"],
  "mingw" => ["so", "parsanol.dll"]
}.freeze

with_ruby41 = ARGV.include?("--with-ruby41")
patterns = ARGV.reject { |arg| arg == "--with-ruby41" }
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
  versions += ["4.1"] if with_ruby41 && RUBY41_PLATFORMS.include?(platform)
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
