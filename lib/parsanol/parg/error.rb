# frozen_string_literal: true

module Parsanol
  module PARG
    # Base class for all PARG errors.
    class Error < StandardError; end

    # Raised when .parg source text cannot be tokenized or parsed.
    # `offset` is the character offset the parser failed at (from the
    # lexer's token stream), when known — the LSP maps it to a
    # line/character diagnostic position (F11). `expected` carries the
    # token hints known at the raise site (parsanol-ruby#646) so editors
    # can render expected-token hints.
    class ParseError < Error
      attr_reader :offset, :expected, :rule_path

      def initialize(message = nil, offset = nil, expected: [], rule_path: [])
        super(message)
        @offset = offset
        @expected = Array(expected)
        @rule_path = Array(rule_path)
      end
    end

    # Raised when a parsed document is semantically invalid: left recursion,
    # unknown rule references, shadowed alternatives, missing tables.
    #
    # `diagnostics` carries the structured findings when the error was
    # raised from a validated pass (state-schema validation, #644):
    # an array of hashes with :rule, :line, :column and :message keys
    # (line/column 1-based; rule may be nil for grammar-level findings).
    class CompileError < Error
      attr_reader :diagnostics

      def initialize(message = nil, diagnostics: nil)
        super(message)
        @diagnostics = diagnostics
      end
    end

    # Raised when an artifact envelope is corrupt or its checksum mismatches.
    class ArtifactError < Error; end

    # A declared capture is present in the parse tree but reached the
    # bound map nowhere (parsanol-ruby#413): silent data loss made loud.
    class BindError < ArtifactError; end
  end
end
