# frozen_string_literal: true

require "parsanol"
require "json"

# The normative text export (parsanol-rs#902) is the extension's engine
# door: the engine renders an artifact envelope as RFC 5234 ABNF or W3C
# XML EBNF -- the grammar document published beside the artifact -- so the
# text is never reimplemented in Ruby. The golden fixture and its pinned
# bytes are the Rust tier's (parsanol-rs
# parsanol/tests/parg_export_text.rs), verbatim: every runtime pins the same
# bytes.
RSpec.describe "Parsanol::PARG normative text export", :native do
  # The golden export fixture: docs, classes, a fold, bounded and open
  # repetitions, an optional, a choice, and a skip declaration.
  let(:source) do
    <<~PARG
      ## The golden export fixture: docs, classes, fold, bounded and
      ## open repetitions, an optional, a choice, and a skip declaration.
      grammar GoldenExport version "2.3.1" edition "v2" {
        ## ws = whitespace between tokens.
        ws = 1*( %x20 / %x09 )
        ## word = lowercase letters and digits, at least two.
        word = 2*( %x61-7A / %x30-39 )
        ## item = a word or a quoted span.
        item = word / %x22 *%x20-21 %x22
        ## mode = the case-insensitive keyword, one of off/on.
        mode = %i"on" / %i"off"
        ## row = items joined by commas, optionally followed by a bang.
        row = item *( "," item ) [ "!" ] mode

        skip = ws

        entry row: row
      }
    PARG
  end

  # The grammar whose positive lookahead no normative text can spell.
  let(:lookahead) do
    <<~PARG
      grammar P version "1.0.0" edition "v2" {
        x = &"ab" "cd"
        entry main: x
      }
    PARG
  end

  let(:envelope) { compile(source) }

  # The golden ABNF, checksum line blanked: the Rust tier's pin, byte-exact.
  let(:golden_abnf) do
    <<~ABNF
      ; normative ABNF export of a sealed PARG artifact.
      ; grammar: GoldenExport
      ; version: 2.3.1
      CHECKSUM
      ; captures and bindings are schema data of the artifact, not part of this text.
      ; default entry: row
      ; entry row

      ; the skip declaration: trivia injected between tokens.
      skip = ws
      ; word = lowercase letters and digits, at least two.
      word = 2*( %x61-7a / %x30-39 )
      ; item = a word or a quoted span.
      item = word / %x22 *%x20-21 %x22
      ; mode = the case-insensitive keyword, one of off/on.
      mode = %i"on" / %i"off"
      ; row = items joined by commas, optionally followed by a bang.
      row = item *( "," item ) [ "!" ] mode
      ; ws = whitespace between tokens.
      ws = 1*( %x20 / %x9 )
    ABNF
  end

  # The golden EBNF, checksum line blanked: the Rust tier's pin, byte-exact.
  let(:golden_ebnf) do
    <<~EBNF
      /* normative EBNF export of a sealed PARG artifact. */
      /* grammar: GoldenExport */
      /* version: 2.3.1 */
      CHECKSUM
      /* captures and bindings are schema data of the artifact, not part of this text. */
      /* default entry: row */
      /* entry row */

      /* the skip declaration: trivia injected between tokens. */
      skip ::= ws
      /* word = lowercase letters and digits, at least two. */
      word ::= ( [#x61-#x7a] | [#x30-#x39] ) ( [#x61-#x7a] | [#x30-#x39] ) ( [#x61-#x7a] | [#x30-#x39] )*
      /* item = a word or a quoted span. */
      item ::= word | [#x22] [#x20-#x21]* [#x22]
      /* mode = the case-insensitive keyword, one of off/on. */
      mode ::= ( "O" / "o" ) ( "N" / "n" ) | ( "O" / "o" ) ( "F" / "f" ) ( "F" / "f" )
      /* row = items joined by commas, optionally followed by a bang. */
      row ::= item ( "," item )* "!"? mode
      /* ws = whitespace between tokens. */
      ws ::= ( [#x20] | [#x9] )+
    EBNF
  end

  def compile(source)
    document = Parsanol::PARG::Parser.new(source).parse
    Parsanol::PARG::Compiler.compile(document).envelope
  end

  # The door is mandatory wherever this gem's extension is compiled; an
  # extension built from an engine that predates it has nothing to drive, so
  # the examples wait for the engine ride rather than fail on its behalf.
  def door_loaded?
    Parsanol::Native.available? && Parsanol::Native.respond_to?(:_parg_export_text)
  end

  # The checksum line is producer-pinned (it covers the compiler version),
  # so the pins compare the text with it blanked -- the Rust tier's own law;
  # the header example pins the line's presence separately.
  def strip_checksum(text)
    blanked = text.lines(chomp: true).map do |line|
      line.start_with?("; artifact checksum:", "/* artifact checksum:") ? "CHECKSUM" : line
    end
    "#{blanked.join("\n")}\n"
  end

  before do
    skip "the extension predates the normative text export door" unless door_loaded?
  end

  it "renders the pinned ABNF" do
    expect(strip_checksum(Parsanol::PARG.export_text(envelope, format: :abnf))).to eq(golden_abnf)
  end

  it "renders the pinned EBNF" do
    expect(strip_checksum(Parsanol::PARG.export_text(envelope, format: :ebnf))).to eq(golden_ebnf)
  end

  it "takes the artifact's own JSON text, and a spelled format, the same way" do
    text = JSON.generate(envelope)
    expect(Parsanol::PARG.export_text(text, format: "abnf"))
      .to eq(Parsanol::PARG.export_text(envelope, format: :abnf))
  end

  it "pins the artifact checksum and identity in the header" do
    checksum = envelope["checksum"]
    abnf = Parsanol::PARG.export_text(envelope, format: :abnf)
    expect(abnf).to include("; artifact checksum: #{checksum}\n")
    expect(abnf).to include("; grammar: GoldenExport\n")
    expect(abnf).to include("; version: 2.3.1\n")
    expect(abnf).to include("; default entry: row\n")
    expect(abnf).to include("; entry row\n")
    # The EBNF dialect carries the same facts in its own comments.
    ebnf = Parsanol::PARG.export_text(envelope, format: :ebnf)
    expect(ebnf).to include("/* artifact checksum: #{checksum} */")
  end

  it "renders a loaded artifact's envelope, a packed load included" do
    text = JSON.generate(envelope)
    reference = Parsanol::PARG::Artifact.from_json(text)
    packed = Parsanol::PARG::Artifact.from_bytes(Parsanol::PARG::Artifact.pack(text))
    %i[abnf ebnf].each do |format|
      rendered = Parsanol::PARG.export_text(reference.envelope, format: format)
      expect(Parsanol::PARG.export_text(reference.envelope, format: format)).to eq(rendered)
      expect(Parsanol::PARG.export_text(packed.envelope, format: format)).to eq(rendered)
    end
  end

  it "refuses a construct no dialect spells, naming it" do
    refusing = compile(lookahead)
    expect { Parsanol::PARG.export_text(refusing, format: :abnf) }
      .to raise_error(Parsanol::PARG::Error, /abnf text export: .*a positive lookahead \(&x\)/)
  end

  it "refuses an unknown format in the engine's words" do
    expect { Parsanol::PARG.export_text(envelope, format: :gbnf) }
      .to raise_error(Parsanol::PARG::Error,
                      'unknown text format "gbnf" (supported: abnf, ebnf)')
  end

  # parsanol-rs#942: the door guard must trigger the lazy native load.
  # `require "parsanol"` defers the dyld bind to the first available?/parse;
  # a bare respond_to? probes the pure-Ruby shim, so a fresh process that
  # exports BEFORE anything parses raised the spurious "does not carry the
  # door" error on every gem version. This spec drives a clean subprocess
  # that requires, compiles, and exports -- with nothing else loaded first.
  it "exports from a fresh process without any prior parse (#942)" do
    script = <<~RUBY
      require "parsanol"
      require "json"
      document = Parsanol::PARG::Parser.new(<<~'PARG').parse
        grammar P version "1.0.0" edition "v2" {
          word = 1*( %x61-7A )
          entry main: word
        }
      PARG
      envelope = Parsanol::PARG::Compiler.compile(document).envelope
      text = Parsanol::PARG.export_text(envelope, format: :abnf)
      puts "EXPORT-OK #{text.bytesize}"
    RUBY
    out = IO.popen([Gem.ruby, "-I", File.expand_path("../../../lib", __dir__),
                    "-e", script], &:read)
    expect(out).to include("EXPORT-OK")
    expect(out).not_to include("does not carry")
    expect(out).not_to include("unavailable")
  end
end
