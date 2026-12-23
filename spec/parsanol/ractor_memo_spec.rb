# frozen_string_literal: true

require "spec_helper"
require "json"

# The Context architecture (owner directive 2026-12-23) and the
# parsanol-ruby#705 Ractor audit:
#
# - GLOBAL READ-ONLY content is shared — built at load, frozen, readable
#   from every Ractor (the PARG lint registry; a Lookbehind atom's
#   precompiled regex; a ZeroCopy class's shareable output-type mapping).
# - CONTEXT information is not shared — caches and per-call state live in
#   `Parsanol::Context.current` (one Context per Ractor, and per Fiber)
#   or in the per-compile/per-call object; a frozen (shareable) object's
#   lazy memos recompute instead of writing.
RSpec.describe "Ractor safety: the Context architecture",
               if: RUBY_ENGINE == "ruby" && defined?(Ractor) &&
                 !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
  def ractor_result(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  before { Parsanol::ZeroCopy }

  describe "the audited lazy memos stay Ractor-safe" do
    it "reads ZeroCopy output types from a non-main Ractor" do
      klass = Class.new(Parsanol::Parser) do
        include Parsanol::ZeroCopy

        output_types(num: Object)
      end

      ractor = Ractor.new(klass) { |k| k.output_types_for_ffi["num"] }
      expect(ractor_result(ractor)).to eq("Object")
    end

    it "declares ZeroCopy output types inside a non-main Ractor" do
      ractor = Ractor.new do
        klass = Class.new(Parsanol::Parser) do
          include Parsanol::ZeroCopy

          output_types(num: Object)
        end
        klass.output_types_for_ffi["num"]
      end
      expect(ractor_result(ractor)).to eq("Object")
    end

    it "applies a shareable Lookbehind atom in a non-main Ractor" do
      atom = Parsanol::Atoms::Lookbehind.regex("[[:space:]]")
      Ractor.make_shareable(atom)

      ractor = Ractor.new(atom) do |shared|
        source = Parsanol::Source.new("x rest")
        context = Parsanol::Atoms::Context.new
        source.bytepos = 2
        ok, = shared.apply(source, context, false)
        ok
      end
      expect(ractor_result(ractor)).to be(true)
    end

    it "reads line and column from a shareable Slice in a non-main Ractor" do
      slice = Parsanol::Slice.new(3, "ab", "ab cd")
      Ractor.make_shareable(slice)

      ractor = Ractor.new(slice, &:line_and_column)
      expect(ractor_result(ractor)).to eq([1, 4])
    end
  end

  describe "the Context architecture (global read-only vs Context)" do
    it "gives every Ractor its own Context" do
      ractor = Ractor.new do
        Parsanol::Context.current.symbol_cache[:ractor_local] = :from_ractor
        Parsanol::Context.current.symbol_cache[:ractor_local]
      end
      expect(ractor_result(ractor)).to eq(:from_ractor)

      # The main Ractor's Context never saw the other Ractor's write.
      expect(Parsanol::Context.current.symbol_cache).not_to have_key(:ractor_local)
    end

    it "keeps the lint registry global read-only" do
      expect(Ractor.shareable?(Parsanol::PARG::Lints.strategies)).to be(true)
    end

    it "shares a transform's class-level rules with a non-main Ractor" do
      transform = Class.new(Parsanol::Transform) do
        rule(doc: simple(:d)) { d.to_s }
      end

      ractor = Ractor.new(transform) { |t| [t.class_rules.size, t.class_rules.frozen?] }
      expect(ractor_result(ractor)).to eq([1, true])
    end

    it "reads a FIRST set from a shareable atom in a non-main Ractor" do
      atom = Parsanol::Atoms::Lookbehind.regex("[[:space:]]")
      Ractor.make_shareable(atom)

      ractor = Ractor.new(atom) { |shared| shared.first_set.class.name }
      expect(ractor_result(ractor)).to eq("Set")
    end

    it "parses from a shareable (frozen) artifact in a non-main Ractor" do
      source = <<~PARG
        grammar RactorArtifact version "1" {
          word = 1*( ALPHA )
          doc = *( word / " " ) as doc
          entry document: doc
        }
      PARG
      envelope = Parsanol::PARG::Compiler.compile(Parsanol::PARG::Parser.new(source).parse).envelope
      artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
      Ractor.make_shareable(artifact)

      ractor = Ractor.new(artifact) do |shared|
        shared.parse("document", "ab cd", mode: :ruby)[:doc].to_s
      end
      expect(ractor_result(ractor)).to eq("ab cd")
    end

    it "compiles and parses a PARG grammar inside a non-main Ractor" do
      source = <<~PARG
        grammar RactorCompile version "1" {
          word = 1*( ALPHA )
          doc = *( word / " " ) as doc
          entry document: doc
        }
      PARG

      ractor = Ractor.new(source) do |grammar_source|
        document = Parsanol::PARG::Parser.new(grammar_source).parse
        envelope = Parsanol::PARG::Compiler.compile(document).envelope
        artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
        artifact.parse("document", "ab cd", mode: :ruby)[:doc].to_s
      end
      expect(ractor_result(ractor)).to eq("ab cd")
    end
  end
end
