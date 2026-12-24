# frozen_string_literal: true

require "spec_helper"
require "parsanol"
require "parsanol/native"
require "json"

# The direct-object boundary (parsanol-ruby#725).
#
# `Parsanol::Native.parse` IS the zero-copy path: the Rust engine builds
# the Ruby result itself — `Parsanol::Slice` objects and Hashes of them —
# with no serialization round trip, no transform pass and no type map.
# The dedicated entry point the ZeroCopy mode was designed around,
# `parse_to_objects(grammar, input, type_map)`, was removed in
# parsanol-rs 0.4.0 ("unified to a single parse() function") and dropped
# from this gem in 1.3.0 (MIGRATION.md), but the `Parsanol::ZeroCopy`
# option module kept calling it — so `include Parsanol::ZeroCopy` parsed
# nothing at all: both of its entry points raised NoMethodError. The
# module is gone; these examples pin the boundary that does exist, so the
# "direct Ruby objects" claim is backed by the real FFI crossing rather
# than by a method that is not there.
RSpec.describe "the native engine's direct Ruby objects" do
  describe "Parsanol::Native.parse" do
    let(:string_grammar) do
      { atoms: [{ Str: { pattern: "hello" } }], root: 0 }.to_json
    end

    let(:named_grammar) do
      {
        atoms: [
          { Str: { pattern: "hello" } },
          { Named: { name: "greeting", atom: 0 } },
        ],
        root: 1,
      }.to_json
    end

    let(:sequence_grammar) do
      {
        atoms: [
          { Str: { pattern: "hello" } },
          { Str: { pattern: " " } },
          { Str: { pattern: "world" } },
          { Sequence: { atoms: [0, 1, 2] } },
        ],
        root: 3,
      }.to_json
    end

    before { skip "native extension not available" unless Parsanol::Native.available? }

    it "returns a Slice for a simple string match" do
      result = Parsanol::Native.parse(string_grammar, "hello")

      expect(result).to be_a(Parsanol::Slice)
      expect(result.to_s).to eq("hello")
      expect(result.offset).to eq(0)
    end

    it "returns a Hash with Symbol keys and Slice values for named captures" do
      result = Parsanol::Native.parse(named_grammar, "hello")

      expect(result).to be_a(Hash)
      expect(result.keys).to eq([:greeting])

      greeting = result[:greeting]
      expect(greeting).to be_a(Parsanol::Slice)
      expect(greeting.to_s).to eq("hello")
      expect(greeting.offset).to eq(0)
    end

    it "joins a sequence into one Slice, like the Ruby parser does" do
      result = Parsanol::Native.parse(sequence_grammar, "hello world")

      expect(result).to be_a(Parsanol::Slice)
      expect(result.to_s).to eq("hello world")
      expect(result.offset).to eq(0)
    end

    it "keeps byte offsets correct across multi-byte characters" do
      utf8_grammar = { atoms: [{ Str: { pattern: "日本語" } }], root: 0 }.to_json

      result = Parsanol::Native.parse(utf8_grammar, "日本語")

      expect(result).to be_a(Parsanol::Slice)
      expect(result.to_s).to eq("日本語")
      expect(result.offset).to eq(0)
    end

    it "carries lazy position information on the objects it built" do
      result = Parsanol::Native.parse(named_grammar, "hello")

      expect(result[:greeting].line_and_column).to eq([1, 1])
    end

    it "is the same boundary the :native parse mode goes through" do
      parser = Class.new(Parsanol::Parser) do
        rule(:greeting) { str("hello").as(:greeting) }
        root(:greeting)
      end.new

      native = Parsanol::Native.parse(named_grammar, "hello")
      mode = parser.parse("hello", mode: :native)

      expect(mode).to be_a(Hash)
      expect(mode.keys).to eq(native.keys)
      expect(mode[:greeting].to_s).to eq(native[:greeting].to_s)
      expect(mode[:greeting].offset).to eq(native[:greeting].offset)
    end
  end

  # The other half of #725: the API that could never work must stay gone.
  # `Parsanol::ZeroCopy` promised "Rust constructs your Ruby classes" via
  # `output_types` / `output_type` and then called
  # `Parsanol::Native.parse_to_objects`, which no parsanol-rs release
  # since 0.4.0 exports. Typed ASTs are built with `Parsanol::Transform`
  # (see "Parse Modes" in the README); direct Ruby objects come from
  # `Parsanol::Native.parse`.
  describe "the removed parse_to_objects entry point" do
    it "is not on the native surface" do
      expect(Parsanol::Native).not_to respond_to(:parse_to_objects)
    end

    it "takes the ZeroCopy option module with it" do
      # The autoload is gone from lib/parsanol.rb, so the constant no
      # longer resolves for a consumer that only required "parsanol".
      expect(defined?(Parsanol::ZeroCopy)).to be_nil
      expect(Parsanol.const_defined?(:ZeroCopy, false)).to be(false)
    end
  end
end
