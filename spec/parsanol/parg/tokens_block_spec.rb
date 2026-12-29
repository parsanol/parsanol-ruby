# frozen_string_literal: true

require "spec_helper"
require "json"

# parsanol-rs#1105 / parsanol-ruby#1105: the PARG frontend's lexer token
# layer (`tokens { ... }`). The Ruby-compiled grammar JSON must equal the
# Rust frontend's: spec/fixtures/parg_tokens_block.rust_grammar.json was
# produced by parsanol-rs origin/main (1.8.33) `envelope::compile_source`
# on spec/fixtures/parg_tokens_block.parg.
RSpec.describe "PARG tokens block (#1105)" do
  def fixture(name)
    File.read(File.expand_path("../../fixtures/#{name}", __dir__))
  end

  def compile(src)
    document = Parsanol::PARG::Parser.new(src).parse
    Parsanol::PARG::Compiler.compile(document)
  end

  def grammar_json(src, entry = "main")
    compile(src).envelope["entries"].fetch(entry).fetch("grammar")
  end

  def compile_error(src)
    compile(src)
    raise "expected a CompileError"
  rescue Parsanol::PARG::CompileError => e
    e
  end

  describe "Rust frontend parity" do
    it "compiles the fixture grammar to the Rust frontend's grammar JSON" do
      source = fixture("parg_tokens_block.parg")
      rust = JSON.parse(fixture("parg_tokens_block.rust_grammar.json"))
      expect(JSON.parse(JSON.generate(grammar_json(source)))).to eq(rust)
    end

    it "wraps the entry root in Tokens and compiles token references to Token atoms" do
      grammar = grammar_json(fixture("parg_tokens_block.parg"))
      atoms = grammar["atoms"]
      root = atoms[grammar["root"]]
      expect(root.keys).to eq(["Tokens"])

      layer = root["Tokens"]["layer"]
      expect(layer["default_mode"]).to eq("DEFAULT_MODE")
      expect(layer["modes"].keys).to eq(%w[DEFAULT_MODE RAW STR])
      expect(layer["modes"]["STR"].map { |rule| rule["name"] }).to eq(%w[OPEN TEXT CLOSE])

      ws = layer["modes"]["DEFAULT_MODE"].find { |rule| rule["name"] == "WS" }
      expect(ws["commands"]).to eq(["Skip"])
      num = layer["modes"]["DEFAULT_MODE"].find { |rule| rule["name"] == "NUM" }
      expect(num["commands"]).to eq([{ "Type" => "NUMBER" }])

      token_names = atoms.filter_map { |atom| atom["Token"]&.fetch("name") }
      expect(token_names).to include("NAME", "NUMBER", "HEXADEC", "EOF")
    end

    it "keeps the grammar wire unchanged when the grammar declares no tokens block" do
      grammar = grammar_json(<<~PARG)
        grammar Plain version "1" edition 2 {
          p = "a" / "b"
          entry main: p
        }
      PARG
      expect(grammar).to eq(
        "atoms" => [
          { "Str" => { "pattern" => "a" } },
          { "Str" => { "pattern" => "b" } },
          { "Alternative" => { "atoms" => [0, 1] } },
        ],
        "root" => 2,
      )
    end

    it "leaves an empty tokens block inert (no Tokens wrapper)" do
      grammar = grammar_json(<<~PARG)
        grammar Empty version "1" edition 2 {
          tokens { }
          p = "a"
          entry main: p
        }
      PARG
      expect(grammar).to eq("atoms" => [{ "Str" => { "pattern" => "a" } }], "root" => 0)
    end

    it "wraps Tokens outside a state-defaults StateSeed" do
      grammar = grammar_json(<<~PARG)
        grammar Wrap version "1" edition 2 {
          tokens {
            WORD = 1*( %x61-7A )
          }
          state s: string = "x"
          w = WORD as w
          p = w EOF
          entry main: p
        }
      PARG
      atoms = grammar["atoms"]
      root = atoms[grammar["root"]]
      expect(root.keys).to eq(["Tokens"])
      expect(atoms[root["Tokens"]["atom"]].keys).to eq(["StateSeed"])
    end
  end

  describe "parsing" do
    it "keeps a rule named tokens parseable (contextual: only tokens { opens the block)" do
      grammar = grammar_json(<<~PARG)
        grammar Named version "1" edition 2 {
          tokens = "x"
          entry main: tokens
        }
      PARG
      expect(grammar).to eq("atoms" => [{ "Str" => { "pattern" => "x" } }], "root" => 0)
    end

    it "parses every lexer command into the Document declarations" do
      document = Parsanol::PARG::Parser.new(<<~PARG).parse
        grammar Commands version "1" edition 2 {
          tokens {
            A = "a" -> skip, more
            B = "b" -> type(NUMBER), channel(HIDDEN), mode(M), pushMode(M), popMode
            mode M {
              C = "c"
            }
          }
          p = A / B / C
          entry main: p
        }
      PARG
      rules = document.token_modes.flat_map(&:rules)
      by_name = rules.to_h { |rule| [rule.name, rule.commands.map { |c| [c.kind, c.arg] }] }
      expect(by_name["A"]).to eq([[:skip, nil], [:more, nil]])
      expect(by_name["B"]).to eq(
        [
          [:type, "NUMBER"], [:channel, "HIDDEN"], [:mode, "M"],
          [:push_mode, "M"], [:pop_mode, nil]
        ],
      )
    end

    it "merges repeated tokens blocks and reopened mode blocks in declaration order" do
      document = Parsanol::PARG::Parser.new(<<~PARG).parse
        grammar Merge version "1" edition 2 {
          tokens {
            A = "a"
            mode M {
              B = "b"
            }
          }
          tokens {
            C = "c"
            mode M {
              D = "d"
            }
          }
          p = A / B / C / D
          entry main: p
        }
      PARG
      modes = document.token_modes.to_h { |mode| [mode.name, mode.rules.map(&:name)] }
      expect(modes).to eq("DEFAULT_MODE" => %w[A C], "M" => %w[B D])
    end

    it "rejects an unterminated tokens block with a ParseError" do
      expect do
        Parsanol::PARG::Parser.new(<<~PARG).parse
          grammar Bad version "1" edition 2 {
            tokens {
              A = "a"
        PARG
      end.to raise_error(Parsanol::PARG::ParseError, /unterminated tokens block/)
    end

    it "rejects a duplicate token rule in one mode with a ParseError" do
      expect do
        Parsanol::PARG::Parser.new(<<~PARG).parse
          grammar Bad version "1" edition 2 {
            tokens {
              A = "a"
              A = "b"
            }
            p = A
            entry main: p
          }
        PARG
      end.to raise_error(Parsanol::PARG::ParseError, /duplicate token rule "A" in mode "DEFAULT_MODE"/)
    end

    it "rejects an empty token rule body with a ParseError" do
      expect do
        Parsanol::PARG::Parser.new(<<~PARG).parse
          grammar Bad version "1" edition 2 {
            tokens {
              A =
            }
            p = A
            entry main: p
          }
        PARG
      end.to raise_error(Parsanol::PARG::ParseError, /token rule "A" has an empty body/)
    end

    it "rejects an unknown lexer command with a ParseError" do
      expect do
        Parsanol::PARG::Parser.new(<<~PARG).parse
          grammar Bad version "1" edition 2 {
            tokens {
              A = "a" -> bogus
            }
            p = A
            entry main: p
          }
        PARG
      end.to raise_error(Parsanol::PARG::ParseError, /unknown lexer command "bogus"/)
    end

    it "rejects a command whose argument is not a name or number" do
      expect do
        Parsanol::PARG::Parser.new(<<~PARG).parse
          grammar Bad version "1" edition 2 {
            tokens {
              A = "a" -> type()
            }
            p = A
            entry main: p
          }
        PARG
      end.to raise_error(Parsanol::PARG::ParseError, /type\(…\) expects a name or a number/)
    end
  end

  describe "compile-time validation" do
    it "rejects a token rule named EOF" do
      error = compile_error(<<~PARG)
        grammar Bad version "1" edition 2 {
          tokens {
            EOF = "a"
          }
          p = EOF
          entry main: p
        }
      PARG
      expect(error.message).to include('token rule name "EOF" is reserved')
    end

    it "rejects a name declared as both a parser rule and a token rule" do
      error = compile_error(<<~PARG)
        grammar Bad version "1" edition 2 {
          tokens {
            r = "a"
          }
          r = "b"
          entry main: r
        }
      PARG
      expect(error.message).to include('"r" is declared as both a parser rule and a token rule')
    end

    it "rejects a token rule declared in more than one mode" do
      error = compile_error(<<~PARG)
        grammar Bad version "1" edition 2 {
          tokens {
            A = "a"
            mode M {
              A = "b"
            }
          }
          p = A
          entry main: p
        }
      PARG
      expect(error.message).to include('token rule "A" is declared in more than one mode')
    end

    it "rejects a mode switch to an undeclared mode" do
      error = compile_error(<<~PARG)
        grammar Bad version "1" edition 2 {
          tokens {
            A = "a" -> pushMode(NOWHERE)
          }
          p = A
          entry main: p
        }
      PARG
      expect(error.message).to include('token rule "A" switches to undeclared mode "NOWHERE"')
    end

    it "rejects a token body that references an unknown token rule" do
      error = compile_error(<<~PARG)
        grammar Bad version "1" edition 2 {
          tokens {
            A = B
          }
          p = A
          entry main: p
        }
      PARG
      expect(error.message).to include('unknown token rule "B"')
    end

    it "keeps parser rules out of scope inside a token rule body" do
      error = compile_error(<<~PARG)
        grammar Bad version "1" edition 2 {
          tokens {
            A = r
          }
          r = "x"
          p = A
          entry main: p
        }
      PARG
      expect(error.message).to include('unknown token rule "r"')
    end
  end

  describe "line-oriented Frontend" do
    it "routes a tokens block into the document declarations" do
      skip "self-host parg artifact not available" unless Parsanol::PARG::SelfHost.available?

      document = Parsanol::PARG::Frontend.parse(<<~PARG)
        grammar FrontTokens version "1" edition 2 {
          tokens {
            WS = " " -> skip
            mode M {
              A = "a"
            }
          }
          p = A
          entry main: p
        }
      PARG
      modes = document.token_modes.to_h { |mode| [mode.name, mode.rules.map(&:name)] }
      expect(modes).to eq("DEFAULT_MODE" => ["WS"], "M" => ["A"])
    end
  end

  describe "formatter round-trip" do
    it "canonicalizes a tokens block: idempotent and the same envelope" do
      source = fixture("parg_tokens_block.parg")
      formatted = Parsanol::PARG::Formatter.format(source)
      expect(Parsanol::PARG::Formatter.format(formatted)).to eq(formatted)
      expect(formatted).to include("  tokens {")
      expect(formatted).to include("    mode STR {")
      expect(formatted).to include("      OPEN = %x22 -> pushMode (STR)")

      provenance = %w[source source_hash semantics_hash checksum byte_checksum]
      original = compile(source).envelope.except(*provenance)
      recompiled = compile(formatted).envelope.except(*provenance)
      expect(recompiled).to eq(original)
    end
  end
end
