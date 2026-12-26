# frozen_string_literal: true

require "spec_helper"

# The interpreter tier's error reporting must raise ParseFailed on every
# path that builds the raise-able cause.
RSpec.describe "interpreter error reporting" do
  # A CUSTOM reporter's #err/#err_at return their own objects: the
  # ErrorReporter::Base contract declares the return value
  # "implementation-specific", so the reporter observes the failure
  # events while the raise-able deepest cause is derived with the #265
  # default. Before the guard the raw return value reached `cause.raise`
  # and crashed with NoMethodError (private Kernel#raise) on any
  # non-Cause — Hash per the README example, Array per event recording,
  # nil per fire-and-forget reporters. (The native tier feeds its own
  # deepest through native/parser.rb and was never affected.)
  describe "with custom reporters" do
    let(:parser_class) do
      Class.new(Parsanol::Parser) do
        root(:w)
        rule(:w) { str("ab") >> match("[0-9]").repeat(1).as(:n) }
      end
    end

    def recording_reporter(sink)
      Class.new(Parsanol::ErrorReporter::Base) do
        define_method(:err) { |_a, _s, m, _c = nil| sink << [:err, m] }
        define_method(:err_at) { |_a, _s, m, pos, _c = nil| sink << [:err_at, m, pos] }
      end.new
    end

    it "raises ParseFailed when the reporter returns an Array of events" do
      events = []
      expect { parser_class.new.parse("abx", reporter: recording_reporter(events)) }
        .to raise_error(Parsanol::ParseFailed, /\[0-9\]/)

      # The deepest failure is the err_at at offset 2 on both tiers —
      # the interpreter feeds the honest event stream (the failing
      # matcher, the repetition, the outer sequence); the native tier
      # synthesizes exactly that one event.
      expect(events).to include([:err_at, kind_of(String), 2])
    end

    it "raises ParseFailed when the reporter returns a Hash cause" do
      # The ErrorReporter::Base docstring example: err appends a Hash and
      # returns it (`@errors.last`).
      sink = []
      reporter = Class.new(Parsanol::ErrorReporter::Base) do
        define_method(:err) { |_a, _s, m, _c = nil| (sink << { position: m }) && sink.last }
        define_method(:err_at) { |_a, _s, m, pos, _c = nil| (sink << { position: pos, message: m }) && sink.last }
      end.new
      expect { parser_class.new.parse("abx", reporter: reporter) }
        .to raise_error(Parsanol::ParseFailed, /\[0-9\]/)
    end

    it "raises ParseFailed when the reporter returns nil" do
      reporter = Class.new(Parsanol::ErrorReporter::Base) do
        define_method(:err) { |_a, _s, _m, _c = nil| nil }
        define_method(:err_at) { |_a, _s, _m, _pos, _c = nil| nil }
      end.new
      expect { parser_class.new.parse("abx", reporter: reporter) }
        .to raise_error(Parsanol::ParseFailed, /\[0-9\]/)
    end

    it "still raises the built-in Deepest cause when no reporter is supplied" do
      expect { parser_class.new.parse("abx") }
        .to raise_error(Parsanol::ParseFailed, /\[0-9\]/)
    end
  end

  # A failure inside injected skip trivia is reported through ONE shared,
  # deep-frozen stand-in Cause (Atoms::Context::TRIVIA_ERROR, made
  # shareable so a non-main Ractor can return it too — ruby#719), and
  # nothing on the reporting path may write to it. The unconsumed-input
  # guard annotated whatever `err_at` handed back: a root whose body may
  # match empty (a nullable repetition) gives the trailing trivia wrapper
  # the consume-all duty, the wrapper reports the leftover input through
  # the stand-in, whose position (0) equals the excess position at the
  # start of the input, and the `end of input` annotation raised
  # FrozenError instead of ParseFailed. Every tier that reaches the
  # interpreter was affected: `mode: :ruby`, and the ffi cdylib tier's
  # error fallback — the only engine a Ruby without a native binary has
  # (parsanol-ruby#747, lutaml/lutaml#1942).
  describe "under injected skip trivia" do
    # `doc` may match empty (a nullable repetition), so on input that is
    # not a word the body succeeds at offset 0 and the entry's trailing
    # trivia wrapper inherits the consume-all duty.
    let(:parser_class) do
      Class.new(Parsanol::Parser) do
        rule(:spaces) { match(/[ \t]/).repeat(1) }
        rule(:trivia) { spaces.repeat(1) }
        rule(:word) { match(/[a-z]/).as(:w) }
        rule(:doc) { word.repeat.as(:words) }
        skip :trivia
        root :doc

        def self.name
          "TriviaWordsParser"
        end
      end
    end

    it "still parses a valid document on the interpreter" do
      tree = parser_class.new.parse("a b c", mode: :ruby)
      expect(tree[:words].map { |word| word[:w].to_s }).to eq(%w[a b c])
    end

    it "raises ParseFailed when nothing matches at the start of the input" do
      expect { parser_class.new.parse("!!!", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed, /DOC/)
    end

    it "raises ParseFailed when the body matches and input remains" do
      expect { parser_class.new.parse("a b !!!", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "raises ParseFailed through the native tier's interpreter fallback" do
      # The fallback Native.raise_native_parse_error takes when the engine
      # reported no position (an incomplete-input error): one interpreter
      # pass with the Deepest reporter, then the cause is raised.
      root = parser_class.new.root
      error = RuntimeError.new("incomplete input")
      expect { Parsanol::Native.raise_native_parse_error(error, root, "!!!") }
        .to raise_error(Parsanol::ParseFailed, /DOC/)
    end

    it "builds the deepest cause from the engine's marker wire" do
      # The wire both the magnus tier and the C ABI (parsanol_c_last_failure,
      # ruby#752) hand over: expected set + position marker. The cause is
      # built straight from it, with no interpreter pass.
      root = parser_class.new.root
      marker = "Failed to match: expected one of ['x', 'y']\n@@parsanol_pos:2"
      error = RuntimeError.new(marker)
      expect { Parsanol::Native.raise_native_parse_error(error, root, "a b !!!") }
        .to raise_error(Parsanol::ParseFailed, /expected one of \['x', 'y'\]/)
    end

    it "leaves the shared trivia stand-in unannotated" do
      begin
        parser_class.new.parse("!!!", mode: :ruby)
      rescue Parsanol::ParseFailed
        nil
      end
      stand_in = Parsanol::Cause::TriviaCause.instance
      expect(stand_in.trivia?).to be(true)
      expect(stand_in.expected).to eq([])
    end
  end
end
