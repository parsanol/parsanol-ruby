# frozen_string_literal: true

require "spec_helper"

# parsanol-ruby#738: the batch parser is served by Native.parse from a
# worker pool (the rayon door was never exported to Ruby).
RSpec.describe Parsanol::Parallel do
  let(:parser) do
    Class.new(Parsanol::Parser) do
      rule(:letter) { str("a") | str("b") }
      root(:letter)
    end.new
  end
  let(:grammar_json) { Parsanol::Native::Parser.serialize_grammar(parser.root) }

  before do
    skip "native engine unavailable" unless Parsanol::Native.available?
  end

  it "parses every input and keeps the input order" do
    inputs = %w[a b a b]
    config = described_class::Config.new.with_num_threads(2)
    results = described_class.parse_batch(grammar_json, inputs, config: config)

    expect(results.map(&:to_s)).to eq(inputs)
  end

  it "returns a ParseFailed for a failing input" do
    results = described_class.parse_batch(grammar_json, %w[a z b])
    kinds = results.map { |r| r.is_a?(Exception) ? r.class : r.to_s }

    expect(kinds).to eq(["a", Parsanol::ParseFailed, "b"])
  end

  it "parses a single input" do
    expect(described_class.parse_batch(grammar_json, ["a"]).map(&:to_s)).to eq(["a"])
  end

  it "applies a transform to every result" do
    transform = Parsanol::Transform.new do
      rule(simple(:x)) { x.to_s.upcase }
    end
    results = described_class.parse_batch_with_transform(grammar_json, %w[a b], transform)

    expect(results).to eq(%w[A B])
  end
end
