# frozen_string_literal: true

require "parsanol"
require "parsanol/parg"
require "json"

# parsanol-ruby#641: lazy (minimal) repetition. `*?`, `1*?`, `n*m?` and
# `n?` are lazy repetitions; `[? x ]` is the lazy optional. Standalone a
# lazy repetition matches exactly `min` iterations; as a Sequence element
# (directly or through an Entity/Named spine) it matches minimal-first
# and expands when the remainder of the sequence fails.
RSpec.describe "PARG lazy repetition" do
  def compile(source)
    document = Parsanol::PARG::Parser.new(source).parse
    Parsanol::PARG::Compiler.compile(document)
  end

  def artifact_for(source)
    Parsanol::PARG::Artifact.from_json(JSON.generate(compile(source).envelope))
  end

  def parse_engines(artifact, entry, input)
    vm_tree = artifact.parse(entry, input, mode: :ruby)
    root = artifact.root_atom(entry)
    Parsanol::VM.disable_for!(root)
    interp_tree = artifact.parse(entry, input, mode: :ruby)
    expect(interp_tree).to eq(vm_tree)
    vm_tree
  end

  describe "op-node syntax" do
    it "parses lazy repetition prefixes into :lazy_rep nodes" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          zero = *? "a"
          one = 1*? "a"
          bounded = 0*2? "a"
          exact = 2? "a"
          greedy = * "a"
          entry zero: zero
        }
      PARG
      rules = Parsanol::PARG::Parser.new(source).parse.rules

      expect(rules["zero"]).to have_attributes(kind: :lazy_rep, b: 0, c: nil)
      expect(rules["one"]).to have_attributes(kind: :lazy_rep, b: 1, c: nil)
      expect(rules["bounded"]).to have_attributes(kind: :lazy_rep, b: 0, c: 2)
      expect(rules["exact"]).to have_attributes(kind: :lazy_rep, b: 2, c: 2)
      expect(rules["greedy"]).to have_attributes(kind: :rep, b: 0, c: nil)
    end

    it "parses the lazy optional bracket form into a :lazy_opt node" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          maybe = [? "x"] "y"
          greedy = ["x"] "y"
          entry maybe: maybe
        }
      PARG
      rules = Parsanol::PARG::Parser.new(source).parse.rules
      lazy_opt = rules["maybe"].a[0]
      greedy_opt = rules["greedy"].a[0]
      expect(lazy_opt.kind).to eq(:lazy_opt)
      expect(lazy_opt.a.kind).to eq(:lit)
      expect(greedy_opt.kind).to eq(:opt)
    end

    it "round-trips lazy syntax through the formatter" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          line = spaces "\\n"
          spaces = *? %x20
          opt = [? "x"] "y"
          entry line: line
        }
      PARG
      formatted = Parsanol::PARG::Formatter.format(source)
      expect(formatted).to include("*? %x20")
      expect(formatted).to include("[? \"x\"]")
      expect(Parsanol::PARG::Parser.new(formatted).parse.rules.keys)
        .to eq(%w[line spaces opt])
    end
  end

  describe "wire representation" do
    it "serializes lazy repetitions as the LazyRepetition variant" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          zero = *? "a"
          opt = [? "x"]
          greedy = * "a"
          entry zero: zero
          entry opt: opt
          entry greedy: greedy
        }
      PARG
      result = compile(source)
      envelope = JSON.parse(JSON.generate(result.envelope))
      atoms = envelope["entries"]["zero"]["grammar"]["atoms"]
      lazy = atoms.find { |atom| atom.key?("LazyRepetition") }
      expect(lazy["LazyRepetition"]).to include(
        "min" => 0, "max" => nil, "tag" => "Repetition",
      )
      expect(atoms.any? { |atom| atom.key?("Repetition") }).to be(false)

      opt_atoms = envelope["entries"]["opt"]["grammar"]["atoms"]
      opt_lazy = opt_atoms.find { |atom| atom.key?("LazyRepetition") }
      expect(opt_lazy["LazyRepetition"]).to include(
        "min" => 0, "max" => 1, "tag" => "Maybe",
      )

      greedy_atoms = envelope["entries"]["greedy"]["grammar"]["atoms"]
      expect(greedy_atoms.any? { |atom| atom.key?("Repetition") }).to be(true)
      expect(greedy_atoms.any? { |atom| atom.key?("LazyRepetition") }).to be(false)
    end
  end

  describe "execution semantics" do
    it "matches regex \\s*\\n where greedy repetition fails" do
      lazy_source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          line = spaces "\\n"
          spaces = *? (%x20 / %x09 / %x0A)
          entry line: line
        }
      PARG
      greedy_source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          line = spaces "\\n"
          spaces = * (%x20 / %x09 / %x0A)
          entry line: line
        }
      PARG
      lazy = artifact_for(lazy_source)
      expect(parse_engines(lazy, "line", "  \t\n")).to eq("  \t\n")

      greedy = artifact_for(greedy_source)
      expect { greedy.parse("line", "  \t\n", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "matches a lazy dot-star run before a newline" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          line = anything "\\n"
          anything = *? ANY
          entry line: line
        }
      PARG
      artifact = artifact_for(source)
      expect(parse_engines(artifact, "line", "hello\n")).to eq(anything: "hello")
      expect { artifact.parse("line", "hello", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "retries the prefix with a lazy one-or-more" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          pref = 1*? "a" "ab"
          entry pref: pref
        }
      PARG
      artifact = artifact_for(source)
      expect(parse_engines(artifact, "pref", "aaab")).to eq("aaab")
      expect(parse_engines(artifact, "pref", "aab")).to eq("aab")
      expect { artifact.parse("pref", "ab", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "splits trailing spaces lazily" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          trail = *? " " "end"
          entry trail: trail
        }
      PARG
      artifact = artifact_for(source)
      expect(parse_engines(artifact, "trail", "  end")).to eq("  end")
      expect(parse_engines(artifact, "trail", "end")).to eq("end")
      expect { artifact.parse("trail", "xend", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "is minimal for a lazy optional: absent first, present when needed" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          opt = [? "x"] "y"
          entry opt: opt
        }
      PARG
      artifact = artifact_for(source)
      expect(parse_engines(artifact, "opt", "y")).to eq("y")
      expect(parse_engines(artifact, "opt", "xy")).to eq("xy")
      expect { artifact.parse("opt", "x", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "expands only up to the max bound" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          bounded = 0*2? "a" "b"
          entry bounded: bounded
        }
      PARG
      artifact = artifact_for(source)
      expect(parse_engines(artifact, "bounded", "b")).to eq("b")
      expect(parse_engines(artifact, "bounded", "aab")).to eq("aab")
      expect { artifact.parse("bounded", "aaab", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "stops expanding at a zero-width body iteration (no hang)" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          z = 0*2? ("" as marker) "b"
          entry z: z
        }
      PARG
      artifact = artifact_for(source)
      expect(parse_engines(artifact, "z", "b")).to be_truthy
      expect { artifact.parse("z", "c", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "captures a named lazy repetition via the Named spine" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          run = (*? "a") as letters "b"
          entry run: run
        }
      PARG
      artifact = artifact_for(source)
      tree = parse_engines(artifact, "run", "aaab")
      expect(tree[:letters].to_s).to eq("aaa")
    end

    it "expands across an Entity rule reference" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          line = spaces "\\n"
          spaces = *? " "
          entry line: line
        }
      PARG
      artifact = artifact_for(source)
      expect(parse_engines(artifact, "line", "   \n")).to eq("   \n")
      expect { artifact.parse("line", "x\n", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "backtracks lexicographically across multiple lazy repetitions" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          expr = *? "x" *? "y" "z"
          entry expr: expr
        }
      PARG
      artifact = artifact_for(source)
      expect(parse_engines(artifact, "expr", "xyz")).to eq("xyz")
      expect(parse_engines(artifact, "expr", "xz")).to eq("xz")
      expect { artifact.parse("expr", "wz", mode: :ruby) }
        .to raise_error(Parsanol::ParseFailed)
    end
  end

  describe "atom-level standalone semantics" do
    it "matches exactly min iterations outside a sequence" do
      lazy = Parsanol::Atoms::Repetition.new(
        Parsanol::Atoms::Str.new("a"), 1, nil, lazy: true
      )
      tree = lazy.parse("aa", prefix: true)
      expect(tree.to_s).to eq("a")
    end

    it "keeps the lazy flag through the skip-trivia and wrap passes" do
      source = <<~PARG
        grammar L version "1.0.0" edition 2 {
          spaces = *? " "
          entry spaces: spaces
        }
      PARG
      result = compile(source)
      atom = result.atoms["spaces"]
      expect(atom).to be_a(Parsanol::Atoms::Repetition)
      expect(atom.lazy).to be(true)
    end
  end
end
