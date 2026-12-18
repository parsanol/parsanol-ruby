# frozen_string_literal: true

require "spec_helper"

# parsanol-ruby#644: the mature state-machine DSL — typed slot
# declarations with defaults, compile-time diagnostics with
# rule/line/column, scoped state blocks (frames), map slots, and
# conditional switches. New atoms are exercised on the Ruby-dsl interpreter
# (mode: :ruby); the Rust engine's parity is pinned in parsanol-rs.
RSpec.describe "PARG state DSL (#644)" do
  def compile(src)
    document = Parsanol::PARG::Parser.new(src).parse
    envelope = Parsanol::PARG::Compiler.compile(document).envelope
    [Parsanol::PARG::Artifact.new(envelope, nil, nil), envelope]
  end

  def parse_ruby(art, entry, input)
    art.parse(entry, input, mode: :ruby)
  end

  describe "typed slot declarations and defaults" do
    it "parses all four slot types with default values" do
      art, envelope = compile(<<~G)
        grammar D version "1" edition "v2" {
          entry t: t
          state mode: string = "quote"
          state brace: counter = 2
          state q: stack = ["a", "b"]
          state env: map = {"k": "v"}
          t = ((switch mode { "quote" -> rq _ -> rp }) (count brace = 2) (peek q) (pop q) (state env.k)) as t
          rq = "Q"
          rp = "P"
        }
      G
      expect(envelope["states"]).to eq(
        "mode" => "string", "brace" => "counter", "q" => "stack", "env" => "map",
      )
      expect(envelope["state_defaults"]).to eq(
        "mode" => "quote", "brace" => 2, "q" => ["a", "b"], "env" => { "k" => "v" },
      )
      expect(envelope["dynamic"]).to be(true)
      # string default drives the switch; counter/stack/map defaults read
      # through count / peek / pop / state.
      shape = parse_ruby(art, "t", "Qbbv")
      expect(shape[:t].to_s).to include("Q")
    end

    it "keeps defaults per parse: no state leaks between parses" do
      art, = compile(<<~G)
        grammar P version "1" edition "v2" {
          entry t: t
          state c: counter = 3
          t = ((count c = 3) (dec c) (count c = 2)) as t
        }
      G
      2.times { expect { parse_ruby(art, "t", "") }.not_to raise_error }
    end

    it "treats text/symbol aliases as string-kind slots" do
      art, envelope = compile(<<~G)
        grammar A version "1" edition "v2" {
          entry t: t
          state s: text = "x"
          state mode: symbol = "go"
          go = "G"
          t = ((eq s = "x") (switch mode { "go" -> go })) as t
        }
      G
      expect(envelope["states"]).to eq("s" => "text", "mode" => "symbol")
      expect(parse_ruby(art, "t", "G")[:t].to_s).to eq("G")
    end

    it "rejects duplicate declarations with line/column" do
      expect do
        Parsanol::PARG::Parser.new(<<~G).parse
          grammar X version "1" edition "v2" {
            entry t: t
            state s: string
            state s: counter
            t = "a"
          }
        G
      end.to raise_error(Parsanol::PARG::ParseError, /duplicate state declaration.*line 4, column 9/)
    end

    it "rejects unknown slot types with line/column" do
      expect do
        Parsanol::PARG::Parser.new(<<~G).parse
          grammar X version "1" edition "v2" {
            entry t: t
            state s: widget
            t = "a"
          }
        G
      end.to raise_error(Parsanol::PARG::ParseError, /unknown state slot type "widget".*line 3, column 12/)
    end

    it "rejects a default literal that does not match the slot type" do
      expect do
        compile(<<~G)
          grammar X version "1" edition "v2" {
            entry t: t
            state c: counter = "x"
            t = "a"
          }
        G
      end.to raise_error(Parsanol::PARG::ParseError, /counter default must be an integer/)
    end
  end

  describe "compile-time diagnostics" do
    def compile_error(src)
      document = Parsanol::PARG::Parser.new(src).parse
      Parsanol::PARG::Compiler.compile(document)
      raise "expected a CompileError"
    rescue Parsanol::PARG::CompileError => e
      e
    end

    it "reports undeclared slots with rule, line, and column" do
      error = compile_error(<<~G)
        grammar U version "1" edition "v2" {
          entry t: t
          t = (set missing = "x")
        }
      G
      expect(error.message).to match(/rule t: line 3, column 8: .*undeclared state slot "missing"/)
      expect(error.diagnostics).to eq(
        [{ rule: "t", line: 3, column: 8,
           message: 'set: undeclared state slot "missing" (declare it in the grammar header as `state missing: <type>`)' }],
      )
    end

    it "reports wrong-type operations with the declared kind" do
      error = compile_error(<<~G)
        grammar W version "1" edition "v2" {
          entry t: t
          state c: counter
          state q: stack
          t = ((push c = "x") (inc q) (eq c = "1"))
        }
      G
      expect(error.diagnostics.map { |d| d[:message] }).to eq(
        [
          'push: slot "c" is declared counter, but this operation requires a stack slot',
          'inc: slot "q" is declared stack, but this operation requires a counter slot',
          'eq: slot "c" is declared counter, but this operation requires a string slot',
        ],
      )
      expect(error.diagnostics.map { |d| [d[:rule], d[:line]] }.uniq).to eq([["t", 5]])
      expect(error.diagnostics.map { |d| d[:column] }).to all(be_a(Integer))
    end

    it "rejects copy between slots of different kinds" do
      error = compile_error(<<~G)
        grammar C version "1" edition "v2" {
          entry t: t
          state s: string
          state c: counter
          t = (copy s -> c)
        }
      G
      expect(error.message).to include("copy s -> c: slot kind mismatch")
    end

    it "reports unreachable switch arms with their arm positions" do
      error = compile_error(<<~G)
        grammar R version "1" edition "v2" {
          entry t: t
          state s: string
          a = "a"
          b = "b"
          t = switch s { "x" -> a "x" -> b _ -> a "y" -> b }
        }
      G
      messages = error.diagnostics.map { |d| d[:message] }
      expect(messages).to include(match(/unreachable switch arm "x": a duplicate arm/))
      expect(messages).to include(match(/unreachable switch arm -> b: arms after the `_` default are dead/))
      expect(error.diagnostics.all? { |d| d[:rule] == "t" && d[:line] == 6 }).to be(true)
    end

    it "reports condition/slot-kind mismatches and unknown arm rules" do
      error = compile_error(<<~G)
        grammar M version "1" edition "v2" {
          entry t: t
          state s: string
          state c: counter
          a = "a"
          t = ((switch s { < 3 -> a == c -> a }) (switch c { == missing -> a }))
        }
      G
      messages = error.diagnostics.map { |d| d[:message] }
      expect(messages).to include(match(/integer condition lt 3 on a string slot/))
      expect(messages).to include(match(/switch condition compares a string slot against "c"/))
      expect(messages).to include(match(/undeclared state slot "missing"/))
      expect(error.diagnostics.map { |d| d[:rule] }.uniq).to eq(["t"])
    end
  end

  describe "scoped state blocks (frames)" do
    it "restores outer slot values when the block exits successfully" do
      art, = compile(<<~G)
        grammar F version "1" edition "v2" {
          entry t: t
          state s: string
          inner = ((set s = "inside") "x")
          t = ((set s = "outer") (state { inner }) (eq s = "outer")) as t
        }
      G
      expect(parse_ruby(art, "t", "x")[:t].to_s).to eq("x")
    end

    it "supports nested scopes and restoring stacks/maps" do
      art, = compile(<<~G)
        grammar N version "1" edition "v2" {
          entry t: t
          state q: stack = ["a"]
          state m: map = {"k": "v"}
          inner = ((push q = "b") (set m.k = "changed") "y")
          t = ((state { inner }) (peek q) (pop q) (eq m.k = "v")) as t
        }
      G
      expect(parse_ruby(art, "t", "yaa")[:t].to_s).to include("y")
    end

    it "discards inner writes when the block fails" do
      art, = compile(<<~G)
        grammar FB version "1" edition "v2" {
          entry t: t
          state s: string
          failing = ((set s = "inner") "x")
          t = ((set s = "outer") ( ((state { failing }) "z") / ("y" (eq s = "outer")) )) as t
        }
      G
      expect(parse_ruby(art, "t", "y")[:t].to_s).to eq("y")
    end
  end

  describe "map slots" do
    it "sets, matches, and compares map entries" do
      art, = compile(<<~G)
        grammar Map version "1" edition "v2" {
          entry t: t
          state m: map
          t = ((set m.k = "go") (eq m.k = "go") (state m.k)) as t
        }
      G
      expect(parse_ruby(art, "t", "go")[:t].to_s).to eq("go")
      expect { parse_ruby(art, "t", "no") }.to raise_error(Parsanol::ParseFailed)
    end

    it "rejects map operations on a non-map slot at compile time" do
      document = Parsanol::PARG::Parser.new(<<~G).parse
        grammar MapErr version "1" edition "v2" {
          entry t: t
          state s: string
          t = (set s.k = "x")
        }
      G
      expect { Parsanol::PARG::Compiler.compile(document) }
        .to raise_error(Parsanol::PARG::CompileError, /requires a map slot/)
    end

    it "switches on a map entry" do
      art, = compile(<<~G)
        grammar MapSw version "1" edition "v2" {
          entry t: t
          state m: map = {"mode": "b"}
          a = "A"
          b = "B"
          t = ((switch m.mode { "a" -> a _ -> b })) as t
        }
      G
      expect(parse_ruby(art, "t", "B")[:t].to_s).to eq("B")
    end
  end

  describe "conditional switches" do
    it "dispatches integer comparisons in declaration order" do
      art, envelope = compile(<<~G)
        grammar Cond version "1" edition "v2" {
          entry t: t
          state c: counter = 12
          neg = "N"
          big = "B"
          small = "S"
          other = "O"
          t = ((switch c { < 0 -> neg >= 10 -> big == 2 -> small _ -> other })) as t
        }
      G
      atoms = envelope["entries"]["t"]["grammar"]["atoms"]
      expect(atoms.any? { |a| a.key?("StateSwitchCond") }).to be(true)
      expect(parse_ruby(art, "t", "B")[:t].to_s).to eq("B")
    end

    it "supports text equality and inequality plus slot-to-slot comparisons" do
      art, = compile(<<~G)
        grammar CondT version "1" edition "v2" {
          entry t: t
          state mode: string = "go"
          state other: string = "go"
          a = "A"
          b = "B"
          t = ((switch mode {
            == other -> a
            != "stop" -> a
            _ -> b
          })) as t
        }
      G
      expect(parse_ruby(art, "t", "A")[:t].to_s).to eq("A")
    end

    it "supports counter conditions against another counter slot" do
      art, = compile(<<~G)
        grammar CondC version "1" edition "v2" {
          entry t: t
          state c: counter = 2
          state lim: counter = 5
          below = "L"
          above = "H"
          t = ((switch c { < lim -> below >= lim -> above })) as t
        }
      G
      expect(parse_ruby(art, "t", "L")[:t].to_s).to eq("L")
    end

    it "fails when no arm matches and no default exists" do
      art, = compile(<<~G)
        grammar CondF version "1" edition "v2" {
          entry t: t
          state c: counter = 7
          a = "A"
          t = ((switch c { == 1 -> a })) as t
        }
      G
      expect { parse_ruby(art, "t", "A") }.to raise_error(Parsanol::ParseFailed)
    end

    it "keeps literal-only scalar switches on the historical StateSwitch wire" do
      _, envelope = compile(<<~G)
        grammar Lit version "1" edition "v2" {
          entry t: t
          state s: string = "x"
          a = "A"
          t = ((switch s { "x" -> a })) as t
        }
      G
      atoms = envelope["entries"]["t"]["grammar"]["atoms"]
      expect(atoms.any? { |a| a.key?("StateSwitch") }).to be(true)
      expect(atoms.any? { |a| a.key?("StateSwitchCond") }).to be(false)
    end
  end

  describe "deterministic rollback on backtracking (Ruby interpreter)" do
    it "rolls a failed alternative's slot writes back before the next branch" do
      art, = compile(<<~G)
        grammar Alt version "1" edition "v2" {
          entry t: t
          state s: string
          t = ( ((set s = "bad") "x") / ("y" (eq s = "bad")) ) as t
        }
      G
      expect { parse_ruby(art, "t", "y") }.to raise_error(Parsanol::ParseFailed)
    end

    it "rolls successful alternative writes forward" do
      art, = compile(<<~G)
        grammar AltOk version "1" edition "v2" {
          entry t: t
          state s: string
          t = ( ((set s = "bad") "x") / ("y" (set s = "ok")) (eq s = "ok") ) as t
        }
      G
      expect(parse_ruby(art, "t", "y")[:t].to_s).to eq("y")
    end

    it "rolls back earlier sequence writes when a later element fails" do
      art, = compile(<<~G)
        grammar SeqRb version "1" edition "v2" {
          entry t: t
          state c: counter
          failing = ((inc c) (inc c) "x")
          t = ( (failing) / ((count c = 0) "y") ) as t
        }
      G
      expect(parse_ruby(art, "t", "y")[:t].to_s).to eq("y")
    end

    it "rolls back a failed repetition iteration's writes" do
      art, = compile(<<~G)
        grammar RepRb version "1" edition "v2" {
          entry t: t
          state c: counter
          item = ((inc c) "a")
          t = ((0*(item)) (count c = 0) "b") as t
        }
      G
      # The attempted iteration fails after inc; its write must roll back.
      expect(parse_ruby(art, "t", "b")[:t].to_s).to eq("b")
      # Two successful iterations leave c = 2 (then the trailing "b" fails
      # count c = 0 because no iteration was rejected before it).
      expect { parse_ruby(art, "t", "aab") }.to raise_error(Parsanol::ParseFailed)
    end

    it "does not persist state writes made inside a lookahead" do
      art, = compile(<<~G)
        grammar LookRb version "1" edition "v2" {
          entry t: t
          state s: string
          t = ((&("y" (set s = "peek"))) "y" (eq s = "peek")) as t
        }
      G
      expect { parse_ruby(art, "t", "y") }.to raise_error(Parsanol::ParseFailed)
    end
  end

  describe "artifact wire" do
    it "emits the new atoms and keeps StateSet's explicit null fields" do
      _, envelope = compile(<<~G)
        grammar Wire version "1" edition "v2" {
          entry t: t
          state m: map
          t = ((set m.k = "x") (eq m.k = "x"))
        }
      G
      atoms = envelope["entries"]["t"]["grammar"]["atoms"]
      map_set = atoms.find { |a| a.key?("StateMapSet") }["StateMapSet"]
      expect(map_set).to include("slot" => "m", "key" => "k", "value" => "x", "expr" => nil)
      map_eq = atoms.find { |a| a.key?("StateMapEq") }["StateMapEq"]
      expect(map_eq).to eq("slot" => "m", "key" => "k", "value" => "x")
    end

    it "wraps defaulted entries in a StateSeed atom" do
      _, envelope = compile(<<~G)
        grammar SeedWire version "1" edition "v2" {
          entry t: t
          state s: string = "x"
          t = "a"
        }
      G
      atoms = envelope["entries"]["t"]["grammar"]["atoms"]
      seed = atoms.find { |a| a.key?("StateSeed") }
      expect(seed).not_to be_nil
      expect(seed["StateSeed"]["defaults"]).to eq("s" => "x")
      root = envelope["entries"]["t"]["grammar"]["root"]
      expect(atoms[root]).to eq(seed)
    end
  end

  describe "existing state grammars keep working" do
    it "compiles the block-delimiter and stack/counter shapes unchanged" do
      art, = compile(<<~G)
        grammar Existing version "1" edition "v2" {
          entry t: t
          state q: stack
          state c: counter
          t = ((push q = "a") (inc c) (pop q) (count c = 1)) as t
        }
      G
      expect(parse_ruby(art, "t", "a")[:t].to_s).to eq("a")
    end
  end
end
