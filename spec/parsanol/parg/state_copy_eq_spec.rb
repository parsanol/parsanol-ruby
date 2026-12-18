# frozen_string_literal: true

require "spec_helper"

# parsanol-rs#1002: PARG state slot copy (`copy src -> dst`) and zero-width
# text equality (`eq slot = "value"`).
RSpec.describe "PARG state slot copy and text equality (#1002)" do
  def compile(src)
    document = Parsanol::PARG::Parser.new(src).parse
    envelope = Parsanol::PARG::Compiler.compile(document).envelope
    [Parsanol::PARG::Artifact.new(envelope, nil, nil), envelope]
  end

  def parse_both(art, entry, input)
    ruby_shape = art.parse(entry, input, mode: :ruby)
    return ruby_shape unless Parsanol::Native.available?

    expect(strip_positions(art.parse(entry, input, mode: :native)).inspect).to eq(strip_positions(ruby_shape).inspect)
    ruby_shape
  end

  describe "copy src -> dst" do
    it "saves and restores a slot without consuming input" do
      art, = compile(<<~G)
        grammar Save version "1" edition "v2" {
          entry t: t
          state delim: string
          state saved: string
          t = ((set delim = "a") (copy delim -> saved) (set delim = "b") (copy saved -> delim) (state delim) (eq delim = "a"))
        }
      G
      parse_both(art, "t", "a")
      expect { art.parse("t", "b", mode: :ruby) }.to raise_error(Parsanol::ParseFailed)
    end

    it "copies stack and counter values verbatim" do
      art, = compile(<<~G)
        grammar CopyKinds version "1" edition "v2" {
          entry t: t
          state c: counter
          state c2: counter
          t = ((inc c) (inc c) (copy c -> c2) (count c2 = 2))
        }
      G
      parse_both(art, "t", "")
    end

    it "fails on an unset source without mutating the destination" do
      art, = compile(<<~G)
        grammar Unset version "1" edition "v2" {
          entry t: t
          state dst: string
          state missing: string
          t = ((set dst = "keep") (copy missing -> dst))
        }
      G
      expect { art.parse("t", "", mode: :ruby) }.to raise_error(Parsanol::ParseFailed)

      # The destination keeps its value after the failed copy.
      kept, = compile(<<~G)
        grammar Kept version "1" edition "v2" {
          entry t: t
          state dst: string
          state missing: string
          t = ((set dst = "keep") !(copy missing -> dst) (eq dst = "keep"))
        }
      G
      parse_both(kept, "t", "")
    end
  end

  describe "eq slot = literal" do
    it "succeeds zero-width when the text slot equals the literal" do
      art, = compile(<<~G)
        grammar Eq version "1" edition "v2" {
          entry t: t
          state s: string
          t = ((set s = "x") (eq s = "x") "y")
        }
      G
      shape = parse_both(art, "t", "y")
      expect(shape.to_s).to eq("y")
    end

    it "fails on mismatch and on an unset slot" do
      mismatch, = compile(<<~G)
        grammar EqM version "1" edition "v2" {
          entry t: t
          state s: string
          t = ((set s = "x") (eq s = "z"))
        }
      G
      expect { mismatch.parse("t", "", mode: :ruby) }.to raise_error(Parsanol::ParseFailed)

      unset, = compile(<<~G)
        grammar EqU version "1" edition "v2" {
          entry t: t
          state s: string
          t = (eq s = "x")
        }
      G
      expect { unset.parse("t", "", mode: :ruby) }.to raise_error(Parsanol::ParseFailed)
    end

    it "is rejected at compile time on a non-text (stack or counter) slot" do
      stack_src = <<~G
        grammar EqS version "1" edition "v2" {
          entry t: t
          state q: stack
          t = ((push q = "x") (eq q = "x"))
        }
      G
      expect { compile(stack_src) }
        .to raise_error(Parsanol::PARG::CompileError, /requires a string slot/)

      counter_src = <<~G
        grammar EqC version "1" edition "v2" {
          entry t: t
          state c: counter
          t = ((inc c) (eq c = "1"))
        }
      G
      expect { compile(counter_src) }
        .to raise_error(Parsanol::PARG::CompileError, /requires a string slot/)
    end
  end

  describe "artifact schema" do
    it "serializes the new atoms and marks the envelope dynamic" do
      _, envelope = compile(<<~G)
        grammar Wire version "1" edition "v2" {
          entry t: t
          state s: string
          state d: string
          t = ((set s = "x") (copy s -> d) (eq d = "x"))
        }
      G
      expect(envelope["dynamic"]).to be(true)
      atoms = envelope["entries"]["t"]["grammar"]["atoms"]
      expect(atoms.any? { |a| a.key?("StateCopy") }).to be(true)
      expect(atoms.any? { |a| a.key?("StateEq") }).to be(true)
      copy = atoms.find { |a| a.key?("StateCopy") }["StateCopy"]
      expect(copy).to eq("src" => "s", "dst" => "d")
      eq = atoms.find { |a| a.key?("StateEq") }["StateEq"]
      expect(eq).to eq("slot" => "d", "value" => "x")
    end
  end
end
