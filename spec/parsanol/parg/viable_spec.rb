# frozen_string_literal: true

require "parsanol"
require "json"

# rs#1210: the continuation-viability predicate `~` — the engine
# construct behind ANTLR ALL(*) adaptive prediction. Zero-width, yields
# nil, succeeds iff the enclosing continuation can complete from the
# current position. The Ruby compiler carries the language surface and
# the wire atom (`Viable`); the native engines enforce it, the pure-Ruby
# engine declines with a named NotImplementedError, and the constrained
# decoding exports reject it by name.
RSpec.describe "PARG continuation-viability predicate (`~`)" do
  let(:source) do
    <<~PARG
      grammar E version "1" {
        doc = "x" ~ "y" as doc
        entry document: doc
      }
    PARG
  end

  def envelope_for(src)
    document = Parsanol::PARG::Parser.new(src).parse
    Parsanol::PARG::Compiler.compile(document).envelope
  end

  it "compiles `~` to the Viable wire atom" do
    atoms = envelope_for(source).dig("entries", "document", "grammar", "atoms")
    expect(atoms).to include({ "Viable" => {} })
  end

  it "round-trips the Viable atom through the artifact loader" do
    envelope = envelope_for(source)
    artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
    atoms = artifact.entry("document")["grammar"]["atoms"]
    expect(atoms).to include({ "Viable" => {} })
  end

  it "serializes the Viable atom for the native engine" do
    atom = Parsanol::Atoms::Sequence.new(
      Parsanol::Atoms::Str.new("x"),
      Parsanol::Atoms::Viable.new,
      Parsanol::Atoms::Str.new("y"),
    )
    json = JSON.parse(Parsanol::GrammarSerializer.serialize(atom))
    expect(json["atoms"]).to include({ "Viable" => {} })
    expect(Parsanol::Atoms::Viable.new.to_s).to eq("~")
  end

  it "declines to parse in the pure-Ruby engine with a named error" do
    envelope = envelope_for(source)
    artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
    expect { artifact.parse("document", "xy", mode: :ruby) }
      .to raise_error(NotImplementedError, /continuation-viability predicate.*mode: :native/)
  end

  it "is rejected by both constrained-decoding exports by name" do
    json = JSON.generate(envelope_for(source))
    {
      xgrammar: /xgrammar export: continuation viability guard \(~\) has no XGrammar equivalent/,
      llguidance: /llguidance export: continuation viability guard \(~\) has no llguidance equivalent/,
    }.each do |target, message|
      expect { Parsanol::PARG::Export.call(json, target: target) }
        .to raise_error(Parsanol::PARG::Export::Error, message)
    end
  end
end
