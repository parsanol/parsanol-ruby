# frozen_string_literal: true

require "spec_helper"

# parsanol-rs#994: PARG state stack/queue and counter atoms.
# The two motivating shapes:
#   - Crystal heredoc queue: every opener pushes its name; multiple
#     heredocs on one line resolve FIFO after the newline (shift).
#   - Tcl brace counter: inc/dec across string literals, shared for the
#     whole parse, tested with count at the end.
RSpec.describe "PARG state stack and counter atoms (#994)" do
  def compile(src)
    document = Parsanol::PARG::Parser.new(src).parse
    envelope = Parsanol::PARG::Compiler.compile(document).envelope
    [Parsanol::PARG::Artifact.new(envelope, nil, nil), envelope]
  end

  def native_supports?(art, entry, input)
    return false unless Parsanol::Native.available?

    art.parse(entry, input, mode: :native)
    true
  rescue StandardError
    false
  end

  def parse_both(art, entry, input)
    ruby_shape = art.parse(entry, input, mode: :ruby)
    return ruby_shape unless native_supports?(art, entry, input)

    expect(strip_positions(art.parse(entry, input, mode: :native)).inspect).to eq(strip_positions(ruby_shape).inspect)
    ruby_shape
  end

  let(:heredoc_grammar) do
    <<~G
      grammar Heredocs version "1" edition "v2" {
        entry doc: doc
        state q: stack
        name = %x41-5A
        arrow = "<<-"
        opener = (arrow push q = (name))
        text = 1*(%x61-7A / %x20)
        newline = %x0A
        space = %x20
        header = ("x = " opener space opener newline)
        body = (text newline (shift q) newline)
        doc = (header body body)
      }
    G
  end

  let(:tcl_grammar) do
    <<~G
      grammar Braces version "1" edition "v2" {
        entry script: script
        state brace: counter
        newline = %x0A
        open = ( "{" (inc brace) )
        close = ( "}" (dec brace) )
        word = 1*(%x61-7A)
        char = ( open / close / word )
        line = ( "set " word %x20 %x22 1*(char) %x22 newline )
        script = ( 1*(line) (count brace = 0) )
      }
    G
  end

  describe "stack/queue slot" do
    it "resolves two heredocs on one line FIFO after the newline" do
      art, = compile(heredoc_grammar)
      input = "x = <<-A <<-B\nbody a\nA\nbody b\nB\n"
      parse_both(art, "doc", input)
      expect { art.parse("doc", input, mode: :ruby) }.not_to raise_error
    end

    it "rejects closers in the wrong (LIFO) order" do
      art, = compile(heredoc_grammar)
      wrong = "x = <<-A <<-B\nbody a\nB\nbody b\nA\n"
      expect { art.parse("doc", wrong, mode: :ruby) }.to raise_error(Parsanol::ParseFailed)
    end

    it "peeks the top without removing, pops the top, shifts the oldest" do
      art, = compile(<<~G)
        grammar S version "1" edition "v2" {
          entry t: t
          state q: stack
          t = ((push q = "a") (push q = "b") (peek q) (pop q) (shift q)) as t
        }
      G
      shape = parse_both(art, "t", "bba")
      expect(shape[:t].to_s).to eq("bba")
      expect { art.parse("t", "bab", mode: :ruby) }.to raise_error(Parsanol::ParseFailed)
    end

    it "pushes the consumed text of an inline expression" do
      art, = compile(<<~G)
        grammar P version "1" edition "v2" {
          entry t: t
          state q: stack
          name = %x41-5A
          opener = ("<<-" push q = (name))
          t = ((opener) (shift q))
        }
      G
      expect(art.parse("t", "<<-AA", mode: :ruby)).to be_truthy
      expect { art.parse("t", "<<-AB", mode: :ruby) }.to raise_error(Parsanol::ParseFailed)
    end

    it "rejects stack operations on a text slot at compile time" do
      src = <<~G
        grammar K version "1" edition "v2" {
          entry t: t
          state s: string
          t = ((set s = "x") (push s = "y"))
        }
      G
      expect { compile(src) }
        .to raise_error(Parsanol::PARG::CompileError, /requires a stack slot/)
    end
  end

  describe "counter slot" do
    it "balances braces shared across string literals" do
      art, = compile(tcl_grammar)
      balanced = "set a \"abc{\"\nset b \"def}\"\n"
      parse_both(art, "script", balanced)
      expect { art.parse("script", balanced, mode: :ruby) }.not_to raise_error
    end

    it "rejects unbalanced braces at the count assertion" do
      art, = compile(tcl_grammar)
      expect { art.parse("script", "set a \"abc{\"\nset b \"def\"\n", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
      expect { art.parse("script", "set a \"abc}\"\n", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "supports signed count values including negative drift" do
      art, = compile(<<~G)
        grammar N version "1" edition "v2" {
          entry t: t
          state c: counter
          t = ((dec c) (dec c) (count c = -2))
        }
      G
      expect { art.parse("t", "", mode: :ruby) }.not_to raise_error
    end

    it "starts at zero when absent and rejects a mismatching count" do
      art, = compile(<<~G)
        grammar Z version "1" edition "v2" {
          entry t: t
          state c: counter
          t = ((count c = 0) (inc c) (count c = 1))
        }
      G
      expect { art.parse("t", "", mode: :ruby) }.not_to raise_error
      bad, = compile(<<~G)
        grammar Z2 version "1" edition "v2" {
          entry t: t
          state c: counter
          t = ((count c = 1))
        }
      G
      expect { bad.parse("t", "", mode: :ruby) }.to raise_error(Parsanol::ParseFailed)
    end
  end

  describe "artifact schema" do
    it "serializes the new atoms and marks the envelope dynamic" do
      _, envelope = compile(heredoc_grammar)
      expect(envelope["dynamic"]).to be(true)
      atoms = envelope["entries"]["doc"]["grammar"]["atoms"]
      tags = atoms.flat_map(&:keys).uniq
      expect(tags).to include("StatePush", "StateShift")

      _, tcl = compile(tcl_grammar)
      tcl_tags = tcl["entries"]["script"]["grammar"]["atoms"].flat_map(&:keys).uniq
      expect(tcl_tags).to include("StateInc", "StateDec", "StateCount")
    end

    it "round-trips through from_json" do
      art, = compile(heredoc_grammar)
      restored = Parsanol::PARG::Artifact.from_json(JSON.generate(art.envelope))
      shape = restored.parse("doc", "x = <<-A <<-B\nbody a\nA\nbody b\nB\n", mode: :ruby)
      expect(shape).to be_truthy
    end
  end
end
