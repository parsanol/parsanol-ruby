# frozen_string_literal: true

require "spec_helper"

RSpec.describe Parsanol::Native::Ffi, :native do
  describe "availability" do
    it "reports a boolean" do
      expect(described_class.available?).to be(true).or be(false)
    end
  end

  describe "parse" do
    let(:grammar) { Parsanol.str("ab").as(:greeting) }

    it "parses through the cdylib with position info", if: described_class.available? do
      expect(described_class.parse(grammar, "ab"))
        .to eq(greeting: Parsanol::Slice.new(0, "ab", "ab"))
    end

    it "raises a parslet-compatible error for unparseable input", if: described_class.available? do
      expect { described_class.parse(grammar, "zz") }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "reuses the registered handle across parses", if: described_class.available? do
      3.times { described_class.parse(grammar, "ab") }
      expect(described_class.parse(grammar, "ab")[:greeting].to_s).to eq("ab")
    end

    it "keeps interior NUL bytes intact via the length-taking entry point",
       if: described_class.available? do
      grammar = Parsanol.str("a\0b").as(:nulled)
      expect(described_class.parse(grammar, "a\0b")[:nulled].to_s).to eq("a\0b")
    end

    it "matches the extension tier tree",
       if: described_class.available? && Parsanol::Native::Parser.extension_loaded? do
      atom = Parsanol.match("[a-z]").repeat(1).as(:w)
      expect(described_class.parse(atom, "hey"))
        .to eq(Parsanol::Native.parse(atom, "hey"))
    end

    # ruby#752: the ffi tier reported the outermost sequence ("Failed to
    # match sequence (...)...") instead of the deepest expected set the
    # magnus tier reports. The cdylib now carries the same wire.
    it "reports the deepest expected set on the ffi tier", if: described_class.available? do
      atom = Parsanol.str("a") >> (Parsanol.str("b") | Parsanol.str("c"))
      message = begin
        described_class.parse(atom, "ax")
        nil
      rescue Parsanol::ParseFailed => e
        e.message
      end
      expect(message).not_to be_nil

      if described_class.state[:binding].respond_to?(:c_last_failure)
        expect(message).to include("expected one of ['b', 'c']")
        expect(message).to include("line 1 char 2")
      else
        expect(message).to include("Failed to match")
      end
    end
  end
end
