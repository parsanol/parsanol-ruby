# frozen_string_literal: true

require "spec_helper"
require "parsanol/native"

# parsanol-ruby#724: Rust-side grammar handles must be bounded.
#
# A handle pins a Rust HandleEntry (parsed Grammar + compiled program)
# that only `_release_grammar` frees. The handle table used to live in
# the per-Fiber Context, so every Fiber that parsed registered a fresh
# handle (300 fibers, one grammar: 300 live handles, ~21 MB RSS), no
# other Context could release what a dead Fiber's table held, 102 Ractors
# grew monotonically, and `cache_stats` reported 0 from a fresh Context.
#
# The table is Ractor-wide now (`Context.ractor_local`; interned — one
# handle per grammar per Ractor) and the main Ractor publishes a
# shareable snapshot of it: a worker parses a grammar main knows with
# main's handle instead of registering a private copy. Ruby runs no
# finalizer for a dead Ractor's objects, so a grammar a worker defines
# itself is freed by `release_handles!`.
describe "native grammar handle lifecycle",
         if: RUBY_ENGINE == "ruby" && defined?(Ractor) &&
           !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
  before do
    Parsanol.prepare_ractors!
    Parsanol::Native.available?
    Parsanol::Native::Parser.clear_cache
  end

  def grammar(suffix = "")
    Class.new(Parsanol::Parser) do
      rule(:word) { match("[a-z]+").repeat(1) >> str(suffix) }
      root(:word)
    end.new
  end

  def ractor_result(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  # Non-destructive liveness probe: `_parse_handle` raises ArgumentError
  # ("unknown grammar handle") for a released handle and returns (or
  # refuses the input) for a live one — unlike `_release_grammar`, which
  # would itself release whatever it probes.
  def handle_live?(handle)
    Parsanol::Native._parse_handle(handle, "abc")
    true
  rescue ArgumentError
    false
  rescue StandardError
    true
  end

  it "interns one handle for a grammar parsed from many fibers" do
    parser = grammar("-fiber")

    handles = Array.new(60) do
      Fiber.new { Fiber.yield Parsanol::Native::Parser.grammar_handle(parser) }.resume
    end

    expect(handles.uniq.size).to eq(1)
  end

  it "reports the Ractor's real handle count from a fresh Context" do
    Parsanol::Native::Parser.grammar_handle(grammar("-stats"))

    # A fresh Fiber used to report handle_cache_size: 0 while Rust held
    # every handle the dead fibers had registered.
    stats = Fiber.new { Fiber.yield Parsanol::Native::Parser.cache_stats }.resume

    expect(stats[:live_rust_handles]).to eq(1)
    expect(stats[:handle_cache_size]).to eq(1)
  end

  it "reuses the main Ractor's handle in a worker instead of registering one" do
    main_handle = Parsanol::Native::Parser.grammar_handle(grammar("-shared"))

    handles = Array.new(6) do
      ractor = Ractor.new("-shared") do |suffix|
        worker_parser = Class.new(Parsanol::Parser) do
          rule(:word) { match("[a-z]+").repeat(1) >> str(suffix) }
          root(:word)
        end
        Parsanol::Native::Parser.grammar_handle(worker_parser.new)
      end
      ractor_result(ractor)
    end

    # Same structure hash => the main Ractor's handle, valid in any
    # Ractor (the Rust handle map is process-wide). Ractor churn adds no
    # handles.
    expect(handles).to all(eq(main_handle))
    expect(handle_live?(main_handle)).to be(true)
  end

  it "releases a worker's own handles on release_handles!" do
    released, kept = ractor_result(Ractor.new do
      make = lambda do
        Class.new(Parsanol::Parser) do
          rule(:word) { match("[a-z]+").repeat(1) }
          root(:word)
        end
      end

      first = Parsanol::Native::Parser.grammar_handle(make.call.new)
      Parsanol::Native.release_handles!
      second = Parsanol::Native::Parser.grammar_handle(make.call.new)
      [first, second]
    end)

    # Ruby runs no finalizer for a dead Ractor's objects, so the
    # worker's own handle is only freed by release_handles!.
    expect(handle_live?(released)).to be(false)
    expect(handle_live?(kept)).to be(true)
  end

  it "keeps each Ractor's handle table its own" do
    before_stats = Parsanol::Native::Parser.cache_stats

    ractor = Ractor.new do
      parser = Class.new(Parsanol::Parser) do
        rule(:word) { match("[a-z]+").repeat(1) }
        root(:word)
      end
      Parsanol::Native::Parser.grammar_handle(parser.new)
    end
    ractor_result(ractor)

    # The worker's registration is not the main Ractor's: no shared
    # mutable table crosses the boundary.
    expect(Parsanol::Native::Parser.cache_stats).to eq(before_stats)
  end
end
