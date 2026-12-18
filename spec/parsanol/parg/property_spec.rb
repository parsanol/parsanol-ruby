# frozen_string_literal: true

require "spec_helper"
require "json"
require_relative "../../support/random_grammar"

# parsanol-ruby#648: a runnable seeded property harness alongside the
# cross-engine differential fuzzer. Generates random PARG grammars and pins
# the tooling invariants: the formatter is idempotent and semantics
# preserving, and compiled artifacts agree across the Ruby and native parse
# paths on every generated input.
RSpec.describe "PARG property harness" do
  let(:seed) { 648 }
  let(:generated) { 12 }

  def canonical(value)
    Parsanol::PARG::Bindings.canonical(value)
  end

  def parse_outcome(artifact, entry, input, mode:)
    shape = artifact.parse(entry, input, mode: mode)
    [true, canonical(shape)]
  rescue Parsanol::ParseFailed
    [false, nil]
  end

  it "keeps the formatter idempotent and semantics-preserving on seeded random grammars" do
    checked = 0
    RandomGrammar.generate(seed: seed, count: generated).each do |fuzz|
      source = fuzz[:source]
      document = Parsanol::PARG::Parser.new(source).parse
      envelope = begin
        Parsanol::PARG::Compiler.compile(document).envelope
      rescue Parsanol::PARG::CompileError
        next
      end
      checked += 1

      formatted = Parsanol::PARG::Formatter.format(source)
      expect(Parsanol::PARG::Formatter.format(formatted)).to eq(formatted)
      formatted_envelope = Parsanol::PARG::Compiler.compile(
        Parsanol::PARG::Parser.new(formatted).parse,
      ).envelope

      original = Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
      reformatted = Parsanol::PARG::Artifact.from_json(JSON.generate(formatted_envelope))
      fuzz[:inputs].each do |input|
        got = parse_outcome(original, fuzz[:entry], input, mode: :ruby)
        expect(parse_outcome(reformatted, fuzz[:entry], input, mode: :ruby))
          .to eq(got), "formatted grammar changed parse outcome for #{input.inspect}"
      end
    end
    expect(checked).to be >= (generated * 0.7)
  end

  it "agrees between native and Ruby parse paths on seeded random grammars" do
    checked = 0
    RandomGrammar.generate(seed: seed + 1, count: generated).each do |fuzz|
      document = Parsanol::PARG::Parser.new(fuzz[:source]).parse
      envelope = begin
        Parsanol::PARG::Compiler.compile(document).envelope
      rescue Parsanol::PARG::CompileError
        next
      end
      checked += 1
      artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
      fuzz[:inputs].each do |input|
        native = parse_outcome(artifact, fuzz[:entry], input, mode: :native)
        ruby = parse_outcome(artifact, fuzz[:entry], input, mode: :ruby)
        expect(native).to eq(ruby), "native/ruby divergence on #{input.inspect}"
      end
    end
    expect(checked).to be >= (generated * 0.7)
  end
end
