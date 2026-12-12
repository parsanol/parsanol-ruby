# frozen_string_literal: true

require "parsanol"
require "json"

# The canonical gate and the reverse writer (rs#906, legs 2 and 3) are the
# extension's engine doors: a value map crosses as the JSON text
# JSON.generate writes, and the RFC 8785 form, its sha256 and the rendered
# text come back from the engine. The INI fixture is the cross-runtime one
# -- the Rust API, the C ABI and the wasm tier reproduce the same digest.
RSpec.describe "Parsanol::PARG canonical doors", :native do
  # The lutaml/lutaml fixture grammar, verbatim: sections and settings bind
  # into separate collections. The heredoc is double-quoted context, so the
  # example's newlines are spelled \\n.
  let(:source) do
    <<~PARG
      grammar IniBound version "1.0.0" edition 2 {
        crlf = %x0D %x0A
        lf = %x0A
        ws = *( %x20 / %x09 )
        nl = crlf / lf
        blank = ( ws nl ) as blank
        comment = ( ws comment_mark *( %x20-10FFFF ) [ nl ] ) as comment
        comment_mark = %x3B / %x23
        section = ( ws %x5B ws ( 1*name_char ) as name ws %x5D ws [ nl ] ) as section
        setting = ( ws key ws [ setting_tail ] [ nl ] ) as setting
        setting_tail = ( ( %x3D / %x3A ) ws *( %x20-10FFFF ) as value )
        key = ( 1*key_char *( %x20 1*key_char ) ) as key
        name_char = %x20-22 / %x24-39 / %x3C / %x3E-5A / %x5C / %x5E-10FFFF
        key_char = %x21-22 / %x24-39 / %x3C / %x3E-5A / %x5C / %x5E-10FFFF
        ini = *( blank / comment / section / setting )

        bindings ini {
          name  -> sections[].name (string)
          key   -> settings[].key (string)
          value -> settings[].value (string)
        }

        entry main: ini

        test main {
          example "[core]\\nname = x\\n[extra]\\ndebug = true\\n" {
            sections: [ { name: "core" }, { name: "extra" } ]
            settings: [ { key: "name", value: "x" }, { key: "debug", value: "true" } ]
          }
          accept "key = value"
          reject "=novalue"
          reject "[unclosed"
        }
      }
    PARG
  end

  let(:input) { "[core]\nname = x\n[extra]\ndebug = true\n" }

  let(:artifact) do
    document = Parsanol::PARG::Parser.new(source).parse
    envelope = Parsanol::PARG::Compiler.compile(document).envelope
    Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
  end

  let(:templates) do
    { "sections" => "[{name}]\n", "settings" => "{key} = {value}\n" }
  end

  let(:ini_canonical_sha256) do
    "1ae756ad64921bd8b26a7dbaa237bae4c8a6329b02bb6f86334830f90006b307"
  end

  describe "availability" do
    it "reports a boolean" do
      expect(Parsanol::PARG.canonical_available?).to be(true).or be(false)
    end
  end

  describe "the doors", if: Parsanol::PARG.canonical_available? do
    it "carries the fixture digest every runtime pins" do
      bound = artifact.parse_and_bind("main", input)
      expect(Parsanol::PARG.canonical_sha256(bound)).to eq(ini_canonical_sha256)
    end

    it "canonicalizes the bound map and renders it back" do
      bound = artifact.parse_and_bind("main", input)
      expect(Parsanol::PARG.canonical_json(bound)).to eq(
        '{"sections":[{"name":"core"},{"name":"extra"}],"settings":[{"key":"name","value":"x"},{"key":"debug","value":"true"}]}',
      )
      expect(Parsanol::PARG.render_templates(bound, templates)).to eq("[core]\n[extra]\nname = x\ndebug = true\n")
    end

    it "spells floats the ECMAScript way, not the way JSON.generate does" do
      expect(JSON.generate(big: 1e20)).to eq('{"big":1e+20}')
      expect(Parsanol::PARG.canonical_json(big: 1e20)).to eq('{"big":100000000000000000000}')
      expect(Parsanol::PARG.canonical_json(zero: -0.0)).to eq('{"zero":0}')
    end

    it "refuses a value with no template instead of dropping it" do
      expect do
        Parsanol::PARG.render_templates({ "orphan" => "x" }, templates)
      end.to raise_error(Parsanol::PARG::Error,
                         "no emission template for the attribute 'orphan'")
    end
  end
end
