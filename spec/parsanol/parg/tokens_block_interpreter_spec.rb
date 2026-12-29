# frozen_string_literal: true

require "spec_helper"
require "json"

# parsanol-ruby#1105: the pure-Ruby interpreter runs the PARG lexer token
# layer (`tokens { ... }`). A grammar with a token layer parses on
# `mode: :ruby` exactly as the native engine does: the same longest-match
# lexing per mode (skip/channels, type(), more, mode stack, EOF), the same
# token slices and positions, and the same accept/reject decisions.
RSpec.describe "PARG tokens block on the Ruby interpreter (#1105)" do
  def fixture(name)
    File.read(File.expand_path("../../fixtures/#{name}", __dir__))
  end

  def compile_document(source)
    Parsanol::PARG::Parser.new(source).parse
  end

  def artifact(source, **options)
    envelope = Parsanol::PARG::Compiler.compile(compile_document(source),
                                                **options).envelope
    Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
  end

  def entry_atom(source, entry = "main")
    document = compile_document(source)
    rule = document.entries.fetch(entry)
    Parsanol::PARG::Compiler.new(document, nil).entry_root_atom(rule)
  end

  # Slices compare by content only; normalize to [text, offset] so both
  # the tree and the positions are asserted explicitly.
  def normalize(value)
    case value
    when Parsanol::Slice then [value.content, value.offset]
    when Hash then value.to_h { |key, item| [key, normalize(item)] }
    when Array then value.map { |item| normalize(item) }
    else value
    end
  end

  def parse_mode(art, input, mode, entry: "main")
    return nil if mode == :native && !Parsanol::Native.available?

    [:ok, normalize(art.parse(entry, input, mode: mode))]
  rescue Parsanol::ParseFailed => e
    [:failed, e.diagnostic&.offset, e.diagnostic&.code]
  end

  # Parses on the Ruby engine (the subject) and, when the native engine is
  # available, asserts the two engines agree on the outcome; returns the
  # Ruby outcome.
  def expect_parity(source, input, entry: "main")
    art = artifact(source)
    ruby = parse_mode(art, input, :ruby, entry: entry)
    native = parse_mode(art, input, :native, entry: entry)
    expect(native).to eq(ruby) if native
    ruby
  end

  describe "the fixture grammar" do
    let(:source) { fixture("parg_tokens_block.parg") }

    it "parses identical trees on mode: :ruby and mode: :native" do
      expect(expect_parity(source, "  AB12  //hi\n  CD\n"))
        .to eq([:ok, [{ piece: ["AB12", 2] }, { piece: ["CD", 15] }]])
      expect(expect_parity(source, "AB12\n"))
        .to eq([:ok, [{ piece: ["AB12", 0] }]])
      expect(expect_parity(source, "AB CD 12"))
        .to eq([:ok, [
                 { piece: ["AB", 0] }, { piece: ["CD", 3] },
                 { piece: ["1", 6] }, { piece: ["2", 7] }
               ]])
    end

    it "rejects at the native engine's failure offset" do
      expect(expect_parity(source, "$")).to eq([:failed, 0, "unexpected_token"])
      expect(expect_parity(source, "9A")).to eq([:failed, 1, "unexpected_token"])
      expect(expect_parity(source, "AB12 x")).to eq([:failed, 5, "unexpected_token"])
    end
  end

  describe "longest match and tie-breaking" do
    def tie_grammar(rules, wanted)
      <<~PARG
        grammar Tie version "1" edition 2 {
          tokens {
        #{rules}
          }
          p = #{wanted} EOF
          entry main: p
        }
      PARG
    end

    let(:number_first) do
      tie_grammar(
        <<~RULES,
          NUMBER = 1*( %x30-39 / %x41-46 )
          NAME = 1*( %x41-5A / %x30-39 )
        RULES
        "NUMBER",
      )
    end

    let(:name_first) do
      tie_grammar(
        <<~RULES,
          NAME = 1*( %x41-5A / %x30-39 )
          NUMBER = 1*( %x30-39 / %x41-46 )
        RULES
        "NAME",
      )
    end

    it "takes the longest match across the mode's rules" do
      number_first_name = tie_grammar(
        <<~RULES,
          NUMBER = 1*( %x30-39 / %x41-46 )
          NAME = 1*( %x41-5A / %x30-39 )
        RULES
        "NAME",
      )
      expect(expect_parity(name_first, "FOO")).to eq([:ok, ["FOO", 0]])
      expect(expect_parity(number_first_name, "FOO")).to eq([:ok, ["FOO", 0]])
    end

    it "breaks a tie by declaration order" do
      expect(expect_parity(name_first, "DEAD")).to eq([:ok, ["DEAD", 0]])
      expect(expect_parity(number_first, "DEAD")).to eq([:ok, ["DEAD", 0]])
      number_first_name = tie_grammar(
        <<~RULES,
          NUMBER = 1*( %x30-39 / %x41-46 )
          NAME = 1*( %x41-5A / %x30-39 )
        RULES
        "NAME",
      )
      expect(expect_parity(number_first_name, "DEAD"))
        .to eq([:failed, 0, "unexpected_token"])
      name_first_number = tie_grammar(
        <<~RULES,
          NAME = 1*( %x41-5A / %x30-39 )
          NUMBER = 1*( %x30-39 / %x41-46 )
        RULES
        "NUMBER",
      )
      expect(expect_parity(name_first_number, "DEAD"))
        .to eq([:failed, 0, "unexpected_token"])
    end

    it "races a rule's top-level alternatives by longest match too" do
      source = <<~PARG
        grammar Alt version "1" edition 2 {
          tokens {
            A = "ab" / "abc"
          }
          p = A EOF
          entry main: p
        }
      PARG
      expect(expect_parity(source, "abc")).to eq([:ok, ["abc", 0]])
      expect(expect_parity(source, "ab")).to eq([:ok, ["ab", 0]])
    end
  end

  describe "skip and channels" do
    let(:source) do
      <<~PARG
        grammar Hidden version "1" edition 2 {
          tokens {
            WS = 1*( %x20 ) -> skip
            COMMENT = "//" *( %x21-7E ) -> channel(HIDDEN)
            NAME = 1*( %x61-7A )
            VIS = 1*( %x30-39 ) -> channel(DEFAULT)
          }
          p = 1*NAME VIS EOF
          entry main: p
        }
      PARG
    end

    it "walks over skip and hidden spans and keeps the DEFAULT channel visible" do
      expect(expect_parity(source, "ab 12//tail")).to eq([:ok, ["ab12", 0]])
      expect(expect_parity(source, "  ab 12  ")).to eq([:ok, ["ab12", 2]])
      expect(expect_parity(source, "// only comment"))
        .to eq([:failed, 15, "unexpected_eof"])
      expect(expect_parity(source, "ab 12 // let"))
        .to eq([:failed, 9, "unexpected_token"])
    end

    it "skips a hidden comment between two names" do
      between = <<~PARG
        grammar Between version "1" edition 2 {
          tokens {
            WS = " " -> skip
            COMMENT = "//" *( %x21-7E ) -> channel(HIDDEN)
            NAME = 1*( %x61-7A )
          }
          p = 1*NAME EOF
          entry main: p
        }
      PARG
      expect(expect_parity(between, "ab//hi cd")).to eq([:ok, ["abcd", 0]])
      expect(expect_parity(between, "ab // hi cd")).to eq([:ok, ["abhicd", 0]])
    end
  end

  describe "type(), more and command precedence" do
    it "renames the emitted token type with type()" do
      renamed = <<~PARG
        grammar TypeR version "1" edition 2 {
          tokens {
            NUM = 1*( %x30-39 ) -> type(NUMBER)
          }
          p = NUMBER EOF
          entry main: p
        }
      PARG
      expect(expect_parity(renamed, "42")).to eq([:ok, ["42", 0]])

      by_rule_name = <<~PARG
        grammar TypeR2 version "1" edition 2 {
          tokens {
            NUM = 1*( %x30-39 ) -> type(NUMBER)
          }
          p = NUM EOF
          entry main: p
        }
      PARG
      expect(expect_parity(by_rule_name, "42"))
        .to eq([:failed, 0, "unexpected_token"])
    end

    it "continues the current token across more rules" do
      hex = <<~PARG
        grammar Hex version "1" edition 2 {
          tokens {
            HEX = %x30-39 -> more
            HEX_END = %x41-46 -> type(HEXADEC)
          }
          p = HEXADEC EOF
          entry main: p
        }
      PARG
      expect(expect_parity(hex, "1A")).to eq([:ok, ["1A", 0]])
      expect(expect_parity(hex, "12")).to eq([:failed, 0, "unexpected_token"])
      expect(expect_parity(hex, "AF")).to eq([:failed, 1, "unexpected_token"])
    end

    it "carries a type() override across the more chain" do
      typed = <<~PARG
        grammar MoreType version "1" edition 2 {
          tokens {
            PART = "a" -> more, type(T)
            END = "c"
          }
          p = T EOF
          entry main: p
        }
      PARG
      expect(expect_parity(typed, "ac")).to eq([:ok, ["ac", 0]])
      expect(expect_parity(typed, "a")).to eq([:ok, ["a", 0]])

      retyped = <<~PARG
        grammar MoreType2 version "1" edition 2 {
          tokens {
            PART = "a" -> more
            END = "c" -> type(U)
          }
          p = U EOF
          entry main: p
        }
      PARG
      expect(expect_parity(retyped, "ac")).to eq([:ok, ["ac", 0]])
    end

    it "emits an open more chain at end of input with the last more rule's type" do
      open = <<~PARG
        grammar OpenMore version "1" edition 2 {
          tokens {
            PART = "a" -> more
            END = "c"
          }
          p = PART EOF
          entry main: p
        }
      PARG
      expect(expect_parity(open, "a")).to eq([:ok, ["a", 0]])
      expect(expect_parity(open, "aa")).to eq([:ok, ["aa", 0]])
      expect(expect_parity(open, "ac")).to eq([:failed, 0, "unexpected_token"])
    end

    it "lets the last of skip/more win" do
      source = <<~PARG
        grammar SkipWins version "1" edition 2 {
          tokens {
            A = "a" -> more, skip
            B = "b"
          }
          p = B EOF
          entry main: p
        }
      PARG
      expect(expect_parity(source, "ab")).to eq([:ok, ["b", 1]])
      expect(expect_parity(source, "b")).to eq([:ok, ["b", 0]])
    end
  end

  describe "mode, pushMode and popMode" do
    let(:stack) do
      <<~PARG
        grammar Stack version "1" edition 2 {
          tokens {
            START = "<" -> pushMode(M1)
            mode M1 {
              PUSH = "(" -> pushMode(M2)
              ID = 1*( %x61-7A )
              POP = ">" -> popMode
            }
            mode M2 {
              DIGITS = 1*( %x30-39 )
              POP2 = ">" -> popMode
            }
          }
          p = START PUSH DIGITS POP2 ID POP EOF
          entry main: p
        }
      PARG
    end

    it "nests pushMode and popMode as a stack" do
      expect(expect_parity(stack, "<(12>ab>")).to eq([:ok, ["<(12>ab>", 0]])
      expect(expect_parity(stack, "<(a1>ab>"))
        .to eq([:failed, 2, "unexpected_token"])
    end

    it "switches modes with mode(…) without touching the stack" do
      source = <<~PARG
        grammar ModeSw version "1" edition 2 {
          tokens {
            OPEN = "[" -> mode(STR)
            NAME = 1*( %x61-7A )
            mode STR {
              TEXT = 1*( %x61-7A )
              CLOSE = "]" -> mode(DEFAULT_MODE)
            }
          }
          p = OPEN TEXT CLOSE NAME EOF
          entry main: p
        }
      PARG
      expect(expect_parity(source, "[ab]cd")).to eq([:ok, ["[ab]cd", 0]])
    end

    it "keeps the mode when popMode runs on an empty stack" do
      source = <<~PARG
        grammar PopEmpty version "1" edition 2 {
          tokens {
            X = "x" -> popMode
            Y = "y"
          }
          p = X Y EOF
          entry main: p
        }
      PARG
      expect(expect_parity(source, "xy")).to eq([:ok, ["xy", 0]])
    end
  end

  describe "EOF and error tokens" do
    it "matches the zero-width EOF token and consumes trailing hidden spans" do
      source = <<~PARG
        grammar Eof version "1" edition 2 {
          tokens {
            A = "a"
            WS = " " -> skip
            COMMENT = "//" *( %x21-7E ) -> channel(HIDDEN)
          }
          p = A EOF
          entry main: p
        }
      PARG
      expect(expect_parity(source, "a")).to eq([:ok, ["a", 0]])
      expect(expect_parity(source, "a //z")).to eq([:ok, ["a", 0]])
    end

    it "matches the bare EOF token on the empty input" do
      source = <<~PARG
        grammar EofOnly version "1" edition 2 {
          tokens {
            A = "a"
          }
          p = EOF
          entry main: p
        }
      PARG
      expect(expect_parity(source, "")).to eq([:ok, ["", 0]])
    end

    it "lexes an unmatched position as a one-code-point error token" do
      source = <<~PARG
        grammar Uni version "1" edition 2 {
          tokens {
            A = "a"
          }
          p = A EOF
          entry main: p
        }
      PARG
      expect(expect_parity(source, "\u2603a"))
        .to eq([:failed, 0, "unexpected_token"])
      expect(expect_parity(source, "a\u2603"))
        .to eq([:failed, 1, "unexpected_token"])
    end
  end

  describe "state defaults around the token layer" do
    it "wraps Tokens outside a StateSeed and parses identically" do
      source = <<~PARG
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
      expect(expect_parity(source, "ab")).to eq([:ok, { w: ["ab", 0] }])
    end
  end

  describe "the pure-Ruby engine path" do
    let(:source) do
      <<~PARG
        grammar Small version "1" edition 2 {
          tokens {
            A = "a"
          }
          p = A EOF
          entry main: p
        }
      PARG
    end

    it "runs token-layer grammars through the interpreter, not the VM" do
      atom = entry_atom(source)
      expect(Parsanol::VM.compile(atom)).to be_nil
      expect(normalize(atom.parse("a"))).to eq(["a", 0])
      if Parsanol::Native.available?
        expect(normalize(Parsanol::Native.parse(atom, "a"))).to eq(["a", 0])
      end
    end

    it "bakes no stored VM program for a token-layer grammar" do
      compiled = Parsanol::PARG::Compiler.compile(compile_document(source),
                                                  vm_program: true)
      expect(compiled.envelope.dig("vm", "entries")).to eq({})
      art = Parsanol::PARG::Artifact.from_json(JSON.generate(compiled.envelope))
      expect(parse_mode(art, "a", :ruby)).to eq([:ok, ["a", 0]])
    end

    it "gives distinct token layers distinct native grammar-cache keys" do
      skip "native engine unavailable" unless Parsanol::Native.available?

      first = entry_atom(<<~PARG)
        grammar One version "1" edition 2 {
          tokens {
            A = "a"
          }
          p = A EOF
          entry main: p
        }
      PARG
      second = entry_atom(<<~PARG)
        grammar Two version "1" edition 2 {
          tokens {
            A = "b"
          }
          p = A EOF
          entry main: p
        }
      PARG
      expect(Parsanol::Native::Parser.public_structure_hash(first))
        .not_to eq(Parsanol::Native::Parser.public_structure_hash(second))
      expect(normalize(Parsanol::Native.parse(first, "a"))).to eq(["a", 0])
      expect(normalize(Parsanol::Native.parse(second, "b"))).to eq(["b", 0])
      expect { Parsanol::Native.parse(second, "a") }
        .to raise_error(Parsanol::ParseFailed)
    end

    it "reports a token layer without a default mode as a grammar error" do
      only_mode = <<~PARG
        grammar OnlyMode version "1" edition 2 {
          tokens {
            mode M {
              A = "a"
            }
          }
          p = A EOF
          entry main: p
        }
      PARG
      art = artifact(only_mode)
      %i[ruby native].each do |mode|
        next if mode == :native && !Parsanol::Native.available?

        expect { art.parse("main", "a", mode: mode) }
          .to raise_error(Parsanol::GrammarError,
                          /default mode "DEFAULT_MODE" is not defined/)
      end
    end

    it "reports a Token atom reached without a layer as a grammar error" do
      expect { Parsanol::Atoms::Token.new("NAME").parse("x") }
        .to raise_error(Parsanol::GrammarError, /Tokens wrapper/)
    end

    it "rejects a token rule body that reaches a Token atom" do
      layer = Parsanol::Atoms::Tokens::Layer.new("DEFAULT_MODE", [
                                                   Parsanol::Atoms::Tokens::Mode.new(
                                                     "DEFAULT_MODE",
                                                     [
                                                       Parsanol::Atoms::Tokens::Rule.new(
                                                         "BAD",
                                                         Parsanol::Atoms::Token.new("A"),
                                                         [],
                                                       ),
                                                     ],
                                                   ),
                                                 ])
      root = Parsanol::Atoms::Tokens.new(Parsanol::Atoms::Token.new("A"), layer)
      expect { root.parse("a") }
        .to raise_error(Parsanol::GrammarError, /character-level/)
    end
  end
end
