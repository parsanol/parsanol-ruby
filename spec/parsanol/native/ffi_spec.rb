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

  # ruby#775: when the prebuilt extension does not load (ruby-head, a
  # Ruby newer than the built binaries) the ffi cdylib backs the handle
  # API on Parsanol::Native. These drive the Ffi methods directly; the
  # Native delegation runs in a subprocess whose require path shadows
  # the extension (ffi_tier_handle_spec.rb) and in the installed-gem
  # smoke.
  describe "handle API (ruby#775)" do
    let(:atom) { Parsanol.str("ab").as(:greeting) }
    let(:grammar_json) { Parsanol::Native::Parser.serialize_grammar(atom) }

    it "parses by registered handle like the extension's _parse_handle",
       if: described_class.available? do
      handle = described_class.register_grammar(grammar_json)
      expect(handle).to be_a(Integer)
      expect(handle).to be_positive

      expect(described_class.parse_handle(handle, "ab"))
        .to eq(described_class.parse(atom, "ab"))
      described_class.release_grammar(handle)
    end

    it "accepts the four-argument compatibility entry in strict mode",
       if: described_class.available? do
      handle = described_class.register_grammar(grammar_json)
      tree = described_class.parse_handle_with_compatibility(handle, "ab", "strict", "pending")

      expect(tree).to eq(described_class.parse(atom, "ab"))
      described_class.release_grammar(handle)
    end

    it "rejects unknown policies and refuses parslet compatibility",
       if: described_class.available? do
      handle = described_class.register_grammar(grammar_json)

      expect do
        described_class.parse_handle_with_compatibility(handle, "ab", "loose", "legacy")
      end.to raise_error(ArgumentError, /unknown parsing compatibility/)
      expect do
        described_class.parse_handle_with_compatibility(handle, "ab", "strict", "turbo")
      end.to raise_error(ArgumentError, /unknown diagnostics policy/)
      expect do
        described_class.parse_handle_with_compatibility(handle, "ab", "parslet", "legacy")
      end.to raise_error(NotImplementedError, /strict parsing only/)
    end

    it "raises ArgumentError for a released handle, RuntimeError on refusal",
       if: described_class.available? do
      handle = described_class.register_grammar(grammar_json)
      expect(described_class.release_grammar(handle)).to be(true)
      expect { described_class.parse_handle(handle, "ab") }
        .to raise_error(ArgumentError, /unknown grammar handle/)

      live = described_class.register_grammar(grammar_json)
      expect { described_class.parse_handle(live, "zz") }
        .to raise_error(RuntimeError, /expected|Parse failed/)
    end
  end
end
