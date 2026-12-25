#!/usr/bin/env ruby
# frozen_string_literal: true

# Replace one file inside a prebuilt platform gem with a freshly compiled
# artifact and write the rebuilt gem to OUTPUT_DIR.
#
# Usage: inject_native.rb GEM_FILE SOURCE_FILE RELATIVE_PATH OUTPUT_DIR
#
# Both build trains use it to add the Ruby 4.1 library to a platform gem the
# cross-gem step produced. That step stops at Ruby 4.0 because the dock
# image's newest 4.1 cross ruby is 4.1.0-preview1 (ABI 5), superseded by
# 4.1.0-preview2 and by the 4.1.0 final release (ABI 8) — a preview1 binary
# is rejected by preview2 and loads silently, against a superseded ABI, on a
# released Ruby (ruby#701, ruby#736). The 4.1 extension is therefore compiled
# natively on a Ruby 4.1 runner (the ruby41 job) and spliced in at the
# versioned path lib/parsanol/native.rb probes first:
# `parsanol/#{RUBY_VERSION major.minor}/parsanol_native`.
#
# The semalume-ruby train splices its 4.1 library the same way.

require "fileutils"
require "rubygems/package"
require "tmpdir"

gem_file, source_file, relative_path, output_dir = ARGV
unless gem_file && source_file && relative_path && output_dir
  abort "usage: inject_native.rb GEM_FILE SOURCE_FILE RELATIVE_PATH OUTPUT_DIR"
end
abort "inject_native: #{source_file} does not exist" unless File.file?(source_file)

gem = Gem::Package.new(gem_file)
spec = gem.spec
output_gem = File.expand_path(File.join(output_dir, File.basename(gem_file)))

Dir.mktmpdir do |dir|
  gem.extract_files(dir)
  dest = File.join(dir, relative_path)
  FileUtils.mkdir_p(File.dirname(dest))
  FileUtils.cp(source_file, dest)
  spec.files = (spec.files + [relative_path]).uniq.sort
  FileUtils.mkdir_p(File.dirname(output_gem))
  Dir.chdir(dir) do
    Gem::Package.build(spec, true, false, output_gem)
  end
end

puts "inject_native: wrote #{output_gem} with #{relative_path}"
