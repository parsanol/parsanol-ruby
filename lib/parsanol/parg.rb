# frozen_string_literal: true

# The PARG compiler builds Parsanol atoms, so requiring "parsanol/parg"
# directly must also load the parsanol core.
require "parsanol"
require "json"

module Parsanol
  # PARG — the parsanol grammar language.
  #
  # A text source format for parsanol grammars: human-readable, ABNF/RFC
  # flavoured, PEG semantics (ordered choice). PARG sources compile to a
  # checksummed artifact envelope whose grammar section is the same portable
  # JSON the native engines register — the text is the contract, the JSON is
  # its compiled form.
  module PARG
    autoload :Error, "parsanol/parg/error"
    autoload :ParseError, "parsanol/parg/error"
    autoload :CompileError, "parsanol/parg/error"
    autoload :ArtifactError, "parsanol/parg/error"
    autoload :BindError, "parsanol/parg/error"
    autoload :Node, "parsanol/parg/node"
    autoload :Export, "parsanol/parg/export"
    autoload :Lexer, "parsanol/parg/lexer"
    autoload :Formatter, "parsanol/parg/formatter"
    autoload :Parser, "parsanol/parg/parser"
    autoload :Document, "parsanol/parg/document"
    autoload :Compiler, "parsanol/parg/compiler"
    autoload :StateSchema, "parsanol/parg/state_schema"
    autoload :Artifact, "parsanol/parg/artifact"
    autoload :Packed, "parsanol/parg/packed"
    autoload :Bindings, "parsanol/parg/bindings"
    autoload :ModelBindings, "parsanol/parg/model_bindings"
    autoload :Render, "parsanol/parg/render"
    autoload :Derive, "parsanol/parg/derive"
    autoload :SelfHost, "parsanol/parg/selfhost"
    autoload :Frontend, "parsanol/parg/frontend"
    autoload :Lutaml, "parsanol/parg/lutaml"
    autoload :Import, "parsanol/parg/import"
    autoload :CLI, "parsanol/parg/cli"
    autoload :Lsp, "parsanol/parg/lsp"
    autoload :Lints, "parsanol/parg/lints"
    autoload :TestFailure, "parsanol/parg/test_report"
    autoload :TestDiagnostics, "parsanol/parg/test_report"
    autoload :TestChecks, "parsanol/parg/test_report"
    autoload :Coverage, "parsanol/parg/coverage"
    autoload :Diff, "parsanol/parg/diff"
    autoload :Preprocess, "parsanol/parg/preprocess"
    autoload :Visitor, "parsanol/parg/visitor"
    autoload :CapturePaths, "parsanol/parg/capture_paths"
    autoload :Imports, "parsanol/parg/imports"
    autoload :ImportMap, "parsanol/parg/import_map"
    autoload :Suite, "parsanol/parg/authoring"
    autoload :Schema, "parsanol/parg/authoring"

    # PARG sources and JSON artifacts are UTF-8 by definition: read them as
    # UTF-8 whatever the locale's default external encoding, and skip a
    # byte-order mark the way YAML.safe_load_file does (GH-121).
    def self.read_utf8(path)
      File.read(path, mode: "r:bom|utf-8")
    end

    # The canonical gate and the reverse writer (rs#906, legs 2 and 3) are
    # the extension's engine doors: `JSON.generate` keeps insertion order
    # and spells floats its own way, so the RFC 8785 form and the rendered
    # text are never reimplemented in Ruby. A value map crosses as the JSON
    # text the door decodes.
    CANONICAL_MISSING = "the parsanol extension does not carry the " \
                        "canonical doors, or is not loaded"

    # Whether the loaded extension carries the canonical doors.
    def self.canonical_available?
      Native.available? && Native.respond_to?(:_parg_canonical_json)
    end

    # The RFC 8785 (JCS) canonical JSON of a value tree: object keys sorted
    # by UTF-16 code unit at every depth, no whitespace, floats in the
    # ECMAScript spelling (`-0.0` canonicalizes to `0`).
    def self.canonical_json(value)
      canonical_door { Native._parg_canonical_json(JSON.generate(value)) }
    end

    # The lowercase hex sha256 of +canonical_json+: the identity every
    # runtime reproduces for the same value map.
    def self.canonical_sha256(value)
      canonical_door { Native._parg_canonical_sha256(JSON.generate(value)) }
    end

    # Render a value map through the emission templates keyed by its
    # attributes (+templates+), in the map's own order -- the text a writer
    # emits for a model. A value with no template, or a template naming a
    # field the captures do not carry, raises rather than dropping it.
    def self.render_templates(values, templates)
      canonical_door do
        Native._parg_render_templates(JSON.generate(values), JSON.generate(templates))
      end
    end

    # The normative text export (parsanol-rs#902) is the extension's engine
    # door too: the engine renders an artifact envelope as RFC 5234 ABNF or
    # W3C XML EBNF -- the grammar document published beside the artifact,
    # its `##` doc comments and artifact-checksum header included -- so no
    # Ruby port of the renderer exists. The envelope crosses as the JSON
    # text the door decodes, the same door the C ABI and the wasm tier
    # render from.
    #
    # +envelope+ is the envelope Hash (what a compile or Artifact#envelope
    # yields) or the artifact's own JSON text. +format+ is "abnf" or "ebnf"
    # (a Symbol spells the same).
    #
    # A construct no dialect spells (a positive lookahead, a Unicode
    # category) raises PARG::Error naming it: never a silent drop.
    def self.export_text(envelope, format:)
      # available? first: the extension loads lazily (a ~two-second dyld
      # bind deferred off `require "parsanol"`), and a bare respond_to?
      # probes the not-yet-loaded pure-Ruby shim -- the #942 guard error
      # a fresh process raised on every version until something parsed.
      unless Native.available? && Native.respond_to?(:_parg_export_text)
        raise Error, "the parsanol extension is unavailable or does not " \
                     "carry the text-export door (requires parsanol >= 1.8.5)"
      end
      json = envelope.is_a?(String) ? envelope : JSON.generate(envelope)
      Native._parg_export_text(json, format.to_s)
    rescue ArgumentError, RuntimeError, JSON::GeneratorError => e
      raise Error, e.message
    end

    # A block against the extension's canonical doors: a missing door, an
    # engine refusal and a value JSON cannot carry (a non-finite float) all
    # surface as PARG::Error, the engine's refusal in its own words -- the
    # same text the C ABI leaves in its last error.
    def self.canonical_door
      raise Error, CANONICAL_MISSING unless canonical_available?

      begin
        yield
      rescue ArgumentError, RuntimeError, JSON::GeneratorError => e
        raise Error, e.message
      end
    end
    private_class_method :canonical_door
  end
end
