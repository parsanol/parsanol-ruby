# frozen_string_literal: true

require "spec_helper"
require "parsanol"
require "parsanol/native"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

# parsanol-ruby#809: the additive C ABI VM session doors
# (`parsanol_c_vm_session_*`), bound by the ffi cdylib tier. Runs where a
# cdylib with the symbols is present (PARSANOL_FFI_LIB on CI's ubuntu
# 3.4 leg, or a vendored libparsanol).
RSpec.describe "ffi tier VM session doors (parsanol-ruby#809)",
               if: Parsanol::Native::Ffi.vm_session_supported? do
  def kv_parser
    Class.new(Parsanol::Parser) do
      rule(:pair) { match("[a-z][a-z0-9]*").repeat(1) >> str("=") >> match("[0-9]+").repeat(1) >> str("\n") }
      rule(:doc) { pair.repeat(1) }
      root(:doc)
    end.new
  end

  let(:parser) { kv_parser }
  let(:json) { Parsanol::Native::Parser.serialize_grammar(parser.root) }
  let(:doc) { (1..100).map { |i| "k#{i}=#{i}\n" }.join }

  it "parses, edits, reports stats and releases through the C ABI" do
    handle = Parsanol::Native::Ffi.vm_session_new(json)
    expect(handle).to be_a(Integer)
    expect(handle).to be > 0

    cold = Parsanol::Native::Ffi.vm_session_parse(handle, doc, -1, 0, 0)
    expect(cold).to eq(Parsanol::Native::Ffi.parse(parser.root, doc))

    old = "k50=50\n"
    new = "zz=9\n"
    edited = doc.sub(old, new)
    result = Parsanol::Native::Ffi.vm_session_parse(
      handle, edited, doc.index(old), old.bytesize, new.bytesize
    )
    expect(result).to eq(Parsanol::Native::Ffi.parse(parser.root, edited))

    stats = Parsanol::Native::Ffi.vm_session_stats(handle)
    expect(stats[:cold]).to be(false)
    expect(stats[:reusable]).to be(true)
    expect(stats[:hits]).to be > 0
    expect(stats[:entries]).to be > 0
    expect(stats[:kept_prefix] + stats[:shifted_suffix]).to be > 0
    expect(stats[:input_len]).to eq(edited.bytesize)

    expect(Parsanol::Native::Ffi.vm_session_release(handle)).to be(true)
    expect(Parsanol::Native::Ffi.vm_session_release(handle)).to be(false)
    expect { Parsanol::Native::Ffi.vm_session_stats(handle) }
      .to raise_error(ArgumentError, /unknown vm session/)
    expect { Parsanol::Native::Ffi.vm_session_parse(handle, doc, -1, 0, 0) }
      .to raise_error(ArgumentError, /unknown vm session/)
  end

  it "reports a parse failure as an error and keeps the session" do
    handle = Parsanol::Native::Ffi.vm_session_new(json)
    expect do
      Parsanol::Native::Ffi.vm_session_parse(handle, "broken!", -1, 0, 0)
    end.to raise_error(RuntimeError)
    expect(Parsanol::Native::Ffi.vm_session_parse(handle, doc, -1, 0, 0))
      .to eq(Parsanol::Native::Ffi.parse(parser.root, doc))
    expect(Parsanol::Native::Ffi.vm_session_release(handle)).to be(true)
  end

  it "refuses a grammar without a reusable static VM program" do
    dynamic_parser = Class.new(Parsanol::Parser) do
      rule(:x) do
        str("V:") >> dynamic { |ctx| ctx.remaining.start_with?("1") ? match("[0-9]").repeat(1) : str("none") }
      end
      root(:x)
    end.new
    dynamic_json = Parsanol::Native::Parser.serialize_grammar(dynamic_parser.root)
    expect(Parsanol::Native::Ffi.vm_session_new(dynamic_json)).to be_nil
  end

  # The real ffi tier: a subprocess whose require path shadows the MRI
  # extension (the ffi_tier_handle_spec pattern), so Native._vm_session_*
  # resolve to the Ruby fallbacks over the cdylib, and IncrementalSession
  # opens its session through the C ABI alone.
  it "serves IncrementalSession over the cdylib when the extension cannot load" do
    libdir = File.expand_path("../../../lib", __dir__)
    Dir.mktmpdir("parsanol-ext-shadow") do |shadow|
      versioned = File.join(shadow, "parsanol", RUBY_VERSION.split(".").take(2).join("."))
      FileUtils.mkdir_p(versioned)
      File.write(File.join(versioned, "parsanol_native.rb"),
                 %(raise LoadError, "simulated ABI mismatch (parsanol-ruby#809)"\n))
      File.write(File.join(shadow, "parsanol", "parsanol_native.rb"),
                 %(raise LoadError, "cannot load such file -- parsanol/parsanol_native (simulated)"\n))
      script = <<~RUBY
        require "parsanol"
        abort "the MRI extension loaded" if Parsanol::Native::Parser.extension_loaded?
        abort "ffi tier without VM sessions" unless Parsanol::Native::Ffi.vm_session_supported?
        parser = Class.new(Parsanol::Parser) do
          rule(:pair) { match("[a-z][a-z0-9]*").repeat(1) >> str("=") >> match("[0-9]+").repeat(1) >> str("\\n") }
          rule(:doc) { pair.repeat(1) }
          root(:doc)
        end.new
        doc = (1..40).map { |i| "k\#{i}=\#{i}\\n" }.join
        session = Parsanol::IncrementalSession.new(parser.root)
        abort "not a VM session" unless session.vm?
        abort "cold tree" unless session.parse(doc) == parser.parse(doc)
        old = "k20=20\\n"
        edited = doc.sub(old, "zz=9\\n")
        result = session.parse_with_edit(edited, offset: doc.index(old),
                                         old_length: old.bytesize,
                                         new_length: 5)
        abort "edit tree" unless result == parser.parse(edited)
        stats = session.vm_stats
        abort "not reused: \#{stats.inspect}" if stats[:cold] || stats[:hits].zero?
        abort "release" unless session.release
        abort "second release" if session.release
        puts "ok ffi session"
      RUBY
      text, status = Open3.capture2e(RbConfig.ruby, "-I", shadow, "-I", libdir,
                                     "-e", script)
      expect(status).to be_success, "subprocess failed:\n#{text}"
      expect(text).to include("ok ffi session")
    end
  end
end
