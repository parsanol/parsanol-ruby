#!/usr/bin/env ruby
# frozen_string_literal: true

# Label glibc-built Linux gems as -linux-gnu so musl RubyGems/Bundler
# cannot match them through the generic linux platform. Prints the path
# of the gem to publish (the relabeled gem, or the input unchanged).

require "rubygems/package"
require "tmpdir"

GLIBC_PLATFORMS = {
  "x86_64-linux" => "x86_64-linux-gnu",
  "aarch64-linux" => "aarch64-linux-gnu",
  "arm-linux" => "arm-linux-gnu"
}.freeze

gem_file = ARGV[0]
abort "usage: relabel_platform_gem.rb GEM_FILE" unless gem_file && File.file?(gem_file)

gem = Gem::Package.new(gem_file)
spec = gem.spec
target = GLIBC_PLATFORMS[spec.platform.to_s]
if target.nil?
  puts gem_file
  exit 0
end

spec.platform = Gem::Platform.new(target)
output = File.expand_path(File.join(File.dirname(gem_file), "#{spec.name}-#{spec.version}-#{target}.gem"))
Dir.mktmpdir do |dir|
  gem.extract_files(dir)
  Dir.chdir(dir) do
    Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
      Gem::Package.build(spec, true, false, output)
    end
  end
end
puts output.start_with?("#{Dir.pwd}/") ? output.delete_prefix("#{Dir.pwd}/") : output
