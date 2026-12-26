# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

# ruby#775: a Ruby whose prebuilt extension does not load (ruby-head,
# the first days of a new Ruby) runs on the ffi cdylib tier, where
# Parser.available? is true. The handle API (Parser.grammar_handle,
# Native._parse_handle_with_compatibility, the PARG engine path) must be
# backed there instead of raising NoMethodError from a half-supported
# tier, and the LoadError the load probe swallows must stay observable.
# The probe runs in a subprocess whose require path shadows the
# extension files: the spec suite itself always has the extension
# loaded, which hides the tier.
RSpec.describe "ffi tier handle API and the extension load error" do
  def libdir
    File.expand_path("../../../lib", __dir__)
  end

  # A directory that shadows both extension require paths with files
  # that raise LoadError, so the process takes the ffi tier.
  def shadowed_extension
    Dir.mktmpdir("parsanol-ext-shadow") do |shadow|
      versioned = File.join(shadow, "parsanol", RUBY_VERSION.split(".").take(2).join("."))
      FileUtils.mkdir_p(versioned)
      File.write(File.join(versioned, "parsanol_native.rb"),
                 %(raise LoadError, "simulated ABI mismatch (ruby#775)"\n))
      File.write(File.join(shadow, "parsanol", "parsanol_native.rb"),
                 %(raise LoadError, "cannot load such file -- parsanol/parsanol_native (simulated)"\n))
      yield shadow
    end
  end

  it "runs the handle API on the ffi tier when the extension cannot load" do
    script = <<~RUBY
      require "parsanol"
      abort "the MRI extension loaded" if Parsanol::Native::Parser.extension_loaded?
      error = Parsanol::Native.native_load_error.to_s
      abort "load error not surfaced: \#{error.inspect}" unless error.include?("simulated ABI mismatch")
      unless Parsanol::Native::Ffi.available?
        puts "ok no-cdylib"
        exit 0
      end
      abort "ffi tier unavailable" unless Parsanol::Native.available?

      parser = Class.new(Parsanol::Parser) do
        rule(:num) { match("[0-9]").repeat(1) }
        root(:num)
      end.new
      handle = Parsanol::Native::Parser.grammar_handle(parser.root, diagnostics_policy: :pending)
      raw = Parsanol::Native._parse_handle_with_compatibility(handle, "123", "strict", "pending")
      tree = Parsanol::Native::BatchDecoder.decode_and_flatten(raw, "123", Parsanol::Slice)
      abort "compat tree: \#{tree.inspect}" unless tree.to_s == "123"
      raw = Parsanol::Native._parse_handle(handle, "456")
      tree = Parsanol::Native::BatchDecoder.decode_and_flatten(raw, "456", Parsanol::Slice)
      abort "handle tree: \#{tree.inspect}" unless tree.to_s == "456"
      abort "native parse tree" unless Parsanol::Native.parse(parser.root, "789").to_s == "789"
      puts "ok handle"
    RUBY
    text, status = shadowed_extension do |shadow|
      Open3.capture2e(RbConfig.ruby, "-I", shadow, "-I", libdir, "-e", script)
    end
    expect(status).to be_success, "subprocess failed:\n#{text}"
    expect(text).to include("ok")
  end

  it "reports the swallowed LoadError even when no tier can parse" do
    script = <<~RUBY
      require "parsanol/native"
      abort "the MRI extension loaded" if Parsanol::Native::Parser.extension_loaded?
      error = Parsanol::Native.native_load_error.to_s
      abort "load error not surfaced: \#{error.inspect}" unless error.include?("simulated ABI mismatch")
      abort "fallback error missing: \#{error.inspect}" unless error.include?("fallback require")
      puts "ok"
    RUBY
    text, status = shadowed_extension do |shadow|
      Open3.capture2e(RbConfig.ruby, "-I", shadow, "-I", libdir, "-e", script)
    end
    expect(status).to be_success, "subprocess failed:\n#{text}"
    expect(text).to include("ok")
  end

  it "reports no load error when the extension loaded" do
    skip "native extension not loaded" unless Parsanol::Native::Parser.extension_loaded?

    expect(Parsanol::Native.native_load_error).to be_nil
  end
end
