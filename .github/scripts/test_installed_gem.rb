#!/usr/bin/env ruby
# frozen_string_literal: true

# Test script to verify the installed parsanol gem works correctly.
# This script runs AFTER installing the gem via `gem install`,
# NOT from the source directory.
#
# Usage:
#   ruby test_installed_gem.rb

require 'tempfile'
require 'fileutils'
require 'json'

def windows?
  RbConfig::CONFIG['host_os'] =~ /mswin|mingw|cygwin/
end

# Test 1: Verify the gem can be loaded
puts 'Test 1: Loading parsanol...'
begin
  require 'parsanol'
  puts '  PASS: parsanol loaded successfully'
rescue LoadError => e
  puts "  FAIL: Could not load parsanol: #{e.message}"
  exit 1
end

# Test 2: Verify native extension is available (if applicable)
#
# PARSANOL_REQUIRE_NATIVE=1: the leg asserts the MRI extension is the loaded
# tier. Every platform gem ships an extension for the Rubies it builds, and a
# Ruby whose extension is missing still installs the gem (the platform gems
# keep the gemspec's uncapped floor, so Bundler never falls back to the
# source gem) and silently runs the ffi cdylib tier. The Ruby 4.1 smoke legs
# set it: a platform gem with no lib/parsanol/4.1/parsanol_native must fail
# here instead of passing on the ffi tier (ruby#756).
require_native = ENV['PARSANOL_REQUIRE_NATIVE'] == '1'
puts 'Test 2: Checking native extension...'
begin
  if defined?(Parsanol::Native) && Parsanol::Native.available?
    if Parsanol::Native::Parser.extension_loaded?
      puts '  PASS: Native extension is available'
    elsif require_native
      puts '  FAIL: the ffi cdylib tier is loaded instead of the MRI extension'
      exit 1
    else
      puts '  INFO: the ffi cdylib tier is loaded (no MRI extension for this Ruby)'
    end
  elsif require_native
    puts '  FAIL: neither native tier is available'
    exit 1
  else
    puts '  INFO: Native extension not available (using pure Ruby)'
  end
rescue StandardError => e
  puts "  WARN: Could not check native extension: #{e.message}"
end

# Test 2b: A dynamic atom needs the MRI extension — the ffi tier cannot
# register callbacks and raises UnsupportedGrammar (ruby#701). This is the
# failure plurimath hit on Ruby 4.1 with a platform gem that carried no 4.1
# library (ruby#756): the parse ran on the ffi tier.
puts 'Test 2b: Parsing with a dynamic atom...'
begin
  if defined?(Parsanol::Native) && Parsanol::Native.available? &&
      Parsanol::Native::Parser.extension_loaded?
    grammar = Parsanol.str('K:') >> Parsanol.dynamic { |_ctx| 'lit' }
    result = Parsanol::Native.parse(grammar, 'K:lit')
    raise "the dynamic parse returned #{result.inspect}" unless result.to_s == 'K:lit'

    puts '  PASS: a dynamic atom parses through the native tier'
  elsif require_native
    puts '  FAIL: dynamic atoms need the MRI extension'
    exit 1
  else
    puts '  INFO: dynamic atoms need the MRI extension (ffi tier cannot register callbacks)'
  end
rescue StandardError => e
  puts "  FAIL: Dynamic atom error: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  exit 1
end

# Test 3: Test native and Ruby mode parity
puts 'Test 3: Testing native vs Ruby mode parity...'
begin
  # Define a parser that exercises both modes
  class TestParityParser < Parsanol::Parser
    rule(:digit) { match['0-9'] }
    rule(:number) { digit.repeat(1).as(:number) }
    rule(:space) { match[' \t'] }
    rule(:spaces) { space.repeat }
    rule(:operator) { match['+\\-*'] }
    rule(:expression) { number >> spaces >> operator >> spaces >> number }
    root :expression
  end

  parser = TestParityParser.new
  test_inputs = ['1 + 2', '123 * 456', '999 - 111']

  if Parsanol::Native.available?
    test_inputs.each do |input|
      ruby_result = parser.parse(input, mode: :ruby)
      native_result = parser.parse(input, mode: :native)

      # Both should produce equivalent results
      ruby_str = ruby_result.respond_to?(:to_s) ? ruby_result.to_s : ruby_result.inspect
      native_str = native_result.respond_to?(:to_s) ? native_result.to_s : native_result.inspect

      if ruby_str == native_str
        puts "  PASS: '#{input}' - Ruby and native modes match"
      else
        puts "  FAIL: '#{input}' - Ruby='#{ruby_str}' native='#{native_str}'"
        exit 1
      end
    end
    puts '  PASS: Native and Ruby modes produce identical results'
  else
    puts '  SKIP: Native extension not available'
  end
rescue StandardError => e
  puts "  FAIL: Parity test error: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  exit 1
end

# Test 4: Test basic parsing functionality
puts 'Test 4: Testing basic parsing...'
begin
  parser = TestParityParser.new

  # Test basic parse (Ruby mode)
  result = parser.parse('1 + 2')
  puts "  PASS: Basic parsing works: #{result.inspect}"
rescue StandardError => e
  puts "  FAIL: Basic parsing error: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  exit 1
end

# Test 5: Test native parser directly if available
puts 'Test 5: Testing native parser API (if available)...'
begin
  if Parsanol::Native.available?
    # Test grammar serialization
    grammar = Parsanol::Native.serialize_grammar(TestParityParser.new.root)
    puts '  PASS: Grammar serialization works'

    # Test native parse directly
    native_result = Parsanol::Native.parse(grammar, '1 + 2')
    puts "  PASS: Native parsing works: #{native_result.class}"
  else
    puts '  SKIP: Native parser not available'
  end
rescue StandardError => e
  puts "  WARN: Native parser test error: #{e.message}"
  # Don't fail - native is optional
end

# Test 6: Test JSON parsing
puts 'Test 6: Testing JSON parser...'
begin
  class TestJsonParser < Parsanol::Parser
    rule(:string) { str('"') >> ((str('\\') >> any) | (str('"').absent? >> any)).repeat >> str('"') }
    rule(:number) { match['0-9'].repeat(1) >> (str('.') >> match['0-9'].repeat(1)).maybe }
    rule(:value) { string | number | array | object | str('true') | str('false') | str('null') }
    rule(:array) { str('[') >> value >> (str(',') >> value).repeat >> str(']') }
    rule(:pair) { string >> str(':') >> value }
    rule(:object) { str('{') >> pair >> (str(',') >> pair).repeat >> str('}') }
    root :value
  end

  json_parser = TestJsonParser.new
  result = json_parser.parse('"hello"')
  puts '  PASS: JSON string parsing works'

  result = json_parser.parse('123')
  puts '  PASS: JSON number parsing works'
rescue StandardError => e
  puts "  FAIL: JSON parser error: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  exit 1
end

# Test 7: Test transform functionality
puts 'Test 7: Testing transform...'
begin
  class TestTransform < Parsanol::Transform
    rule(number: simple(:n)) { Integer(n) }
    rule(string: simple(:s)) { s.to_s }
  end

  transform = TestTransform.new
  result = transform.apply({ number: '42' })

  if result == 42
    puts '  PASS: Transform works correctly'
  else
    puts "  FAIL: Transform returned #{result.inspect} instead of 42"
    exit 1
  end
rescue StandardError => e
  puts "  FAIL: Transform error: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  exit 1
end

# Test 8: Memory and performance check
puts 'Test 8: Testing performance...'
begin
  start_time = Time.now
  iterations = 100

  iterations.times do
    TestParityParser.new.parse('123 + 456')
  end

  elapsed = Time.now - start_time
  ips = iterations / elapsed
  puts "  PASS: #{iterations} parses in #{elapsed.round(3)}s (#{ips.round(1)} IPS)"
rescue StandardError => e
  puts "  WARN: Performance test error: #{e.message}"
end

# Test 9: The packed artifact (format v2, engine >= 1.7.0). A platform
# gem carries the packed ABI in the cdylib it vendors, so the loader is
# reachable here and nowhere in the rake matrix (a source build has no
# cdylib): a packed artifact packs, loads and parses like its JSON.
puts 'Test 9: Testing the packed artifact...'
begin
  raise Parsanol::PARG::Packed::MISSING unless Parsanol::PARG::Packed.available?

  source = <<~PARG
    grammar InstalledGem version "1.0.0" {
      value = (1*%x30-39) as number
      entry main: value
    }
  PARG
  document = Parsanol::PARG::Parser.new(source).parse
  text = JSON.generate(Parsanol::PARG::Compiler.compile(document).envelope)
  bytes = Parsanol::PARG::Artifact.pack(text)
  packed = Parsanol::PARG::Artifact.from_bytes(bytes)
  reference = Parsanol::PARG::Artifact.from_json(text)
  raise 'a packed load does not report itself packed' unless packed.packed?
  raise 'the packed envelope differs from the JSON load' unless packed.envelope == reference.envelope

  expected = reference.parse('main', '12345')
  raise 'the packed parse differs from the JSON load' unless packed.parse('main', '12345') == expected
  puts '  PASS: a packed artifact packs, loads and parses like its JSON'
rescue StandardError => e
  puts "  FAIL: Packed artifact error: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  exit 1
end

# Test 10: The ffi-tier handle API (ruby#775). A Ruby whose prebuilt
# extension does not load (ruby-head, the first days of a new Ruby)
# runs on the cdylib tier the platform gem vendors: Parser.available?
# is true, so the handle API (Parser.grammar_handle,
# Native._parse_handle_with_compatibility) must be backed by the cdylib
# rather than raising NoMethodError, and the swallowed extension
# LoadError must be observable. Simulated in a subprocess whose require
# path shadows both extension files.
puts 'Test 10: Testing the ffi-tier handle API (extension load failure)...'
# The ffi gem is the cdylib tier's SOFT runtime dependency (the gemspec
# does not depend on it): without it the tier cannot load and this path
# cannot run. The Linux/macOS smoke legs install it; a leg without it
# (Windows) reports INFO instead of failing.
ffi_gem_present = begin
  require 'ffi'
  true
rescue LoadError
  false
end
if ffi_gem_present
  begin
    require 'open3'
    require 'tmpdir'
    require 'rbconfig'

    Dir.mktmpdir('parsanol-ext-shadow') do |shadow|
      versioned = File.join(shadow, 'parsanol', RUBY_VERSION.split('.').take(2).join('.'))
      FileUtils.mkdir_p(versioned)
      File.write(File.join(versioned, 'parsanol_native.rb'),
                 "raise LoadError, 'simulated ABI mismatch (ruby#775)'\n")
      File.write(File.join(shadow, 'parsanol', 'parsanol_native.rb'),
                 "raise LoadError, 'cannot load such file -- parsanol/parsanol_native (simulated)'\n")
      script = <<~RUBY
        require 'parsanol'
        abort 'the MRI extension loaded' if Parsanol::Native::Parser.extension_loaded?
        error = Parsanol::Native.native_load_error.to_s
        abort "load error not surfaced: \#{error.inspect}" unless error.include?('simulated ABI mismatch')
        abort 'the ffi cdylib tier is not available' unless Parsanol::Native::Ffi.available?
        parser = Class.new(Parsanol::Parser) do
          rule(:num) { match('[0-9]').repeat(1) }
          root(:num)
        end.new
        handle = Parsanol::Native::Parser.grammar_handle(parser.root, diagnostics_policy: :pending)
        raw = Parsanol::Native._parse_handle_with_compatibility(handle, '123', 'strict', 'pending')
        tree = Parsanol::Native::BatchDecoder.decode_and_flatten(raw, '123', Parsanol::Slice)
        abort "compat tree: \#{tree.inspect}" unless tree.to_s == '123'
        raw = Parsanol::Native._parse_handle(handle, '456')
        tree = Parsanol::Native::BatchDecoder.decode_and_flatten(raw, '456', Parsanol::Slice)
        abort "handle tree: \#{tree.inspect}" unless tree.to_s == '456'
        puts 'ok'
      RUBY
      out, status = Open3.capture2e(RbConfig.ruby, '-I', shadow, '-e', script)
      raise "ffi-tier handle subprocess failed:\n#{out}" unless status.success? && out.include?('ok')
    end
    puts '  PASS: the ffi handle API parses by handle when the extension cannot load'
  rescue StandardError => e
    puts "  FAIL: ffi-tier handle error: #{e.message}"
    puts e.backtrace.first(5).join("\n")
    exit 1
  end
else
  puts '  INFO: the ffi gem is not installed; the ffi cdylib tier needs it (soft runtime dependency) - not exercised'
end

puts ''
puts 'All tests passed!'
exit 0
