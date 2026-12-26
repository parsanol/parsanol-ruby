# frozen_string_literal: true

require "spec_helper"
require "parsanol"
require "parsanol/native"
require "parsanol/parg"
require "json"
require "open3"
require "rbconfig"

# Ruby's Windows Ractor support is experimental and the parallel
# take/value path hangs there (ruby/ruby scheduler, not the native
# parse — unix 4.0 passes). Gate the specs to non-Windows.
WINDOWS = /mingw|mswin|windows/.match?(Gem::Platform.local.os) || false

# Ractor safety (parsanol-ruby Ractor support).
#
# Ruby Ractors isolate mutable state: a non-main Ractor cannot share a
# mutable object through a constant, cannot access class variables and
# cannot set a class/module instance variable. The library's lazy
# caches (grammar caches, symbol caches, availability flags, VM
# program caches) are per-Ractor (Parsanol::RactorSupport) and the
# extension declares itself Ractor-safe (rb_ext_ractor_safe).
#
# The grammar DSL defines rule methods from Procs (define_method), and
# Ruby binds such a method to the Ractor that created the Proc — a
# Parser class must therefore be defined inside the Ractor that parses
# with it (or parsing must go through a Rust grammar handle, as the
# first examples do).
RSpec.describe "Parsanol::Native Ractor safety",
               if: RUBY_ENGINE == "ruby" && defined?(Ractor) && !WINDOWS do
  let(:grammar) do
    Class.new(Parsanol::Parser) do
      rule(:line) { str("x") >> match("[0-9]").repeat(1) >> str("\n") }
      rule(:doc) { line.repeat(1) }
      root(:doc)
    end.new
  end

  let(:input) { "x123\n" * 500 }

  # Ruby 4.0 removed Ractor#take in favor of #value.
  def ractor_result(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  before { Parsanol::Native.available? }

  it "parses from a non-main Ractor" do
    handle = Parsanol::Native::Parser.grammar_handle(grammar)
    ractor = Ractor.new(handle, input) do |h, inp|
      Parsanol::Native._parse_handle(h, inp).class.name
    end

    expect(ractor_result(ractor)).to eq("Parsanol::Slice")
  end

  it "parses correctly across parallel Ractors" do
    handle = Parsanol::Native::Parser.grammar_handle(grammar)

    reference = Parsanol::Native._parse_handle(handle, input).to_s

    results = Array.new(4) do
      ractor = Ractor.new(handle, input) do |h, inp|
        Parsanol::Native._parse_handle(h, inp).to_s
      end
      ractor_result(ractor)
    end

    expect(results).to all(eq(reference))
  end

  it "parses a grammar defined inside the Ractor (native engine)" do
    ractor = Ractor.new(input) do |inp|
      parser = Class.new(Parsanol::Parser) do
        rule(:line) { str("x") >> match("[0-9]").repeat(1) >> str("\n") }
        rule(:doc) { line.repeat(1) }
        root(:doc)
      end
      parser.new.parse(inp).to_s
    end

    expect(ractor_result(ractor)).to eq(input)
  end

  it "parses through the Ruby VM engine inside a Ractor" do
    ractor = Ractor.new(input) do |inp|
      parser = Class.new(Parsanol::Parser) do
        rule(:line) { str("x") >> match("[0-9]").repeat(1) >> str("\n") }
        rule(:doc) { line.repeat(1) }
        root(:doc)
      end
      parser.new.parse(inp, mode: :ruby).to_s
    end

    expect(ractor_result(ractor)).to eq(input)
  end

  it "parses correctly across parallel Ractors through the Ruby VM engine" do
    results = Array.new(4) do
      ractor = Ractor.new(input) do |inp|
        parser = Class.new(Parsanol::Parser) do
          rule(:line) { str("x") >> match("[0-9]").repeat(1) >> str("\n") }
          rule(:doc) { line.repeat(1) }
          root(:doc)
        end
        parser.new.parse(inp, mode: :ruby).to_s
      end
      ractor_result(ractor)
    end

    expect(results).to all(eq(input))
  end

  it "parses a PARG artifact inside a Ractor" do
    source = <<~PARG
      grammar RactorDemo version "1.0.0" edition 2 {
        sp = *( %x20 )
        main = sp 1*( %x30-39 ) sp
        entry main: main
      }
    PARG
    document = Parsanol::PARG::Parser.new(source).parse
    envelope = Parsanol::PARG::Compiler.compile(document).envelope
    artifact_json = JSON.generate(envelope)

    ractor = Ractor.new(artifact_json) do |json|
      artifact = Parsanol::PARG::Artifact.from_json(json)
      artifact.parse("main", "  42  ").to_s
    end

    expect(ractor_result(ractor)).to eq("  42  ")
  end

  it "surfaces ParseFailed from a Ractor" do
    ractor = Ractor.new do
      parser = Class.new(Parsanol::Parser) do
        rule(:num) { match("[0-9]").repeat(1) }
        root(:num)
      end
      begin
        parser.new.parse("abc")
        "accepted"
      rescue Parsanol::ParseFailed
        "ParseFailed"
      end
    end

    expect(ractor_result(ractor)).to eq("ParseFailed")
  end

  # ruby#764: a worker that parses a grammar the main Ractor registered
  # borrows main's published handle (same structure hash). That handle
  # belongs to main's table and must survive the worker's own cleanup.
  it "leaves a borrowed handle alive when a worker releases its handles" do
    main_parser = Class.new(Parsanol::Parser) do
      rule(:word) { match("[a-z]").repeat(1) >> str("-end") }
      root(:word)
    end.new
    main_handle = Parsanol::Native::Parser.grammar_handle(main_parser.root)

    ractor = Ractor.new do
      parser = Class.new(Parsanol::Parser) do
        rule(:word) { match("[a-z]").repeat(1) >> str("-end") }
        root(:word)
      end.new
      parsed = parser.parse("abc-end")
      Parsanol::Native.release_handles!
      parsed.to_s
    end
    expect(ractor_result(ractor)).to eq("abc-end")

    expect { Parsanol::Native._parse_handle(main_handle, "xyz-end") }.not_to raise_error
  end

  # ruby#764: a published handle dropped Rust-side (a trim/publish window,
  # or any stale snapshot) must not trap a worker in the
  # borrow-fail-invalidate-borrow loop: the key is tombstoned and the
  # worker registers its own handle.
  it "re-registers when a borrowed published handle is dead" do
    main_parser = Class.new(Parsanol::Parser) do
      rule(:num) { match("[0-9]").repeat(1) >> str(";") }
      root(:num)
    end.new
    main_handle = Parsanol::Native::Parser.grammar_handle(main_parser.root)
    Parsanol::Native._release_grammar(main_handle)

    ractor = Ractor.new do
      parser = Class.new(Parsanol::Parser) do
        rule(:num) { match("[0-9]").repeat(1) >> str(";") }
        root(:num)
      end.new
      parser.parse("42;").to_s
    end
    expect(ractor_result(ractor)).to eq("42;")
  end

  # Ruby < 3.4: RubyGems' activation monitor is not shareable and an
  # autoload / require from a non-main Ractor raises IsolationError /
  # Ractor::UnsafeError, so a cold Ractor cannot load the extension there.
  # On those Rubies warm the extension on the main Ractor first (the
  # in-process examples above run after the `before` warm-up).
  it "settles native availability from a cold Ractor in a fresh process",
     if: RUBY_VERSION >= "3.4" do
    lib = File.expand_path("../../lib", __dir__)
    script = <<~RUBY
      $LOAD_PATH.unshift(#{lib.inspect})
      require "parsanol"
      require "parsanol/native"
      r = Ractor.new { Parsanol::Native.available? }
      puts r.respond_to?(:value) ? r.value : r.take
    RUBY
    out, status = Open3.capture2e(RbConfig.ruby, "-e", script)

    expect(status).to be_success
    expect(out).to include("true")
  end
end
