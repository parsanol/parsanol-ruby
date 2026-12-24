# frozen_string_literal: true

require "spec_helper"
require "parsanol"

# parsanol-ruby#728: `Ractor.make_shareable(parser)` freezes the parser
# instance, and the rule DSL memoized each rule's Entity in `@rule_cache`
# on that instance — so the first parse raised FrozenError
# ("can't modify frozen ..."). The memo is Context information now
# (`Context.current.rule_cache`), keyed by the parser instance.
RSpec.describe "a made-shareable parser (ruby#728)" do
  let(:parser_class) do
    Class.new(Parsanol::Parser) do
      rule(:num) { match("[0-9]").repeat(1) }
      rule(:doc) { num >> str(",").maybe }
      root(:doc)
    end
  end

  def ractor_result(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  it "parses on the main Ractor after Ractor.make_shareable" do
    parser = parser_class.new
    Ractor.make_shareable(parser)

    expect(parser.frozen?).to be(true)
    expect(parser.parse("123,").to_s).to eq("123,")
  end

  it "parses a made-shareable parser on the Ruby engine too" do
    parser = parser_class.new
    Ractor.make_shareable(parser)

    expect(parser.parse("123,", mode: :ruby).to_s).to eq("123,")
  end

  it "keeps the rule memo off the instance" do
    parser = parser_class.new
    Ractor.make_shareable(parser)
    parser.parse("123,") # would have raised FrozenError on the @rule_cache write

    expect(parser.instance_variables).not_to include(:@rule_cache)
  end

  it "still memoizes per parser instance" do
    first = parser_class.new
    second = parser_class.new

    expect(first.root).not_to equal(second.root)
    expect(first.root).to equal(first.root)
  end

  it "parses from a non-main Ractor",
     if: RUBY_ENGINE == "ruby" && defined?(Ractor) &&
       !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
    # A worker cannot load Digest::MD5 (or anything else) itself on Ruby
    # < 3.4; resolve what a worker needs on the main Ractor first.
    Parsanol.prepare_ractors!
    parser = parser_class.new
    Ractor.make_shareable(parser)

    result = ractor_result(Ractor.new(parser) { |p| p.parse("123,").to_s })

    expect(result).to eq("123,")
  end
end
