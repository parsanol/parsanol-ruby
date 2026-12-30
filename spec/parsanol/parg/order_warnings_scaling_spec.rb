# frozen_string_literal: true

require "parsanol"
require "parsanol/parg"

# parsanol-ruby#805: the order-warnings lint compared every pair of
# alternatives, rebuilding each branch's guarded word and first sets per
# pair. The token-layer grammars carry keyword alternations with thousands
# of branches, which turned the lint into millions of pair walks. The lint
# now analyses each branch once and aggregates the warning buckets by the
# facts that decide a pair's outcome; these specs pin the warning payload
# and guard the cost.
RSpec.describe "PARG order-warnings scaling (parsanol-ruby#805)" do
  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  def order_warnings(source)
    document = Parsanol::PARG::Parser.new(source).parse
    result = Parsanol::PARG::Compiler.compile(document, enforce_tests: false)
    result.envelope.dig("lint", "order_warnings")
  end

  def literal_grammar(branches)
    "grammar Big version \"1.0.0\" {\n  p = #{branches.join(' / ')}\n  entry e: p\n}\n"
  end

  it "groups a 2,000-branch keyword alternation without walking every pair" do
    words = (0...2000).map { |i| format('"%c%04d"', (97 + (i % 26)).chr, i) }
    # 2000 = 26 * 76 + 24: 24 letters carry 77 words, two carry 76.
    expected_pairs = (24 * (77 * 76 / 2)) + (2 * (76 * 75 / 2))
    expected = ["rule p: #{expected_pairs} branch pairs are order-dependent " \
                "(shared first bytes; ordered choice is decisive) among 2000 branches; " \
                "e.g. branches 1 and 27, branches 1 and 53, branches 1 and 79"]
    warnings = nil
    seconds = elapsed { warnings = order_warnings(literal_grammar(words)) }
    expect(warnings).to eq(expected)
    expect(seconds).to be < 15
  end

  it "counts an all-shared-first-byte alternation exactly" do
    words = (0...2000).map { |i| format('"kw%04d"', i) }
    expected_pairs = 2000 * 1999 / 2
    expected = ["rule p: #{expected_pairs} branch pairs are order-dependent " \
                "(shared first bytes; ordered choice is decisive) among 2000 branches; " \
                "e.g. branches 1 and 2, branches 1 and 3, branches 1 and 4"]
    warnings = nil
    seconds = elapsed { warnings = order_warnings(literal_grammar(words)) }
    expect(warnings).to eq(expected)
    expect(seconds).to be < 15
  end

  it "suppresses word-boundary guarded keyword alternations at keyword-list scale" do
    guard = "!(%x41-5A / %x61-7A / %x30-39 / %x5F)"
    branches = (0...1000).map { |i| format('%%i"kw%04d" %s', i, guard) }
    warnings = nil
    seconds = elapsed { warnings = order_warnings(literal_grammar(branches)) }
    expect(warnings).to eq([])
    expect(seconds).to be < 15
  end

  it "keeps prefix-guarded escapes safe across a large guarded alternation" do
    guard = "!(%x41-5A / %x61-7A / %x30-39 / %x5F)"
    branches = (0...500).map { |i| format('%%i"kb%04d" %s', i, guard) }
    branches << %(%i"kb" #{guard})
    branches << %(%i"k" #{guard})
    warnings = nil
    seconds = elapsed { warnings = order_warnings(literal_grammar(branches)) }
    expect(warnings).to eq([])
    expect(seconds).to be < 15
  end
end
