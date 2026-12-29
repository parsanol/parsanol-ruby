# frozen_string_literal: true

module Parsanol
  module PARG
    # Parsed PARG document: grammar rules plus the binding sections.
    class Document
      Binding = Struct.new(:capture, :path, :type, :card, :preprocess)
      # `capture` = phase 1 (grammar layer): asserts the raw capture tree,
      # no bindings section needed. `example` = phase 2 (bindings layer):
      # asserts the bound, preprocessed attribute hash.
      # `capture` = phase 1 (grammar layer): asserts the raw capture tree,
      # no bindings section needed. `example` = phase 2 (bindings layer):
      # asserts the bound, preprocessed attribute hash.
      TEST_KINDS = %i[accept reject example capture shape bind].freeze
      # Reject expectation keys (parsanol-ruby#648): failure offset in
      # bytes and the innermost failing rule.
      REJECT_EXPECTATION_KEYS = %w[offset rule].freeze
      # Test kinds whose expectations are `{ key: value }` pairs.
      PAIR_KINDS = %w[example capture bind].freeze

      Test = Struct.new(:entry, :kind, :input, :expect)

      # The lexer token layer's declarations (rs#1105): one `tokens { … }`
      # block's token rules per mode. Mirrors the Rust frontend's
      # TokenDeclarations / TokenModeDecl / TokenRuleDecl.
      #
      # TokenCommand#kind is one of :skip, :more, :pop_mode, :type,
      # :channel, :mode, :push_mode; #arg carries the command's argument
      # (nil for the argument-less commands).
      TokenCommand = Struct.new(:kind, :arg)
      TokenRule = Struct.new(:name, :node, :commands)
      TokenMode = Struct.new(:name, :rules)

      # ANTLR's default lexer mode and the reserved end-of-stream token
      # name (rs#1105): a token rule may not carry EOF.
      DEFAULT_TOKEN_MODE = "DEFAULT_MODE"
      EOF_TOKEN_NAME = "EOF"

      attr_accessor :grammar_name, :version, :edition, :source, :uses, :skip_declaration, :skip_source,
                    :atomic_rules, :skip_capture_key, :brace_rules, :glue_rules,
                    :token_default_mode
      # The declared lexer token layer: modes in declaration order, each
      # with its token rules (name, body node, lexer commands).
      attr_reader :token_modes
      # Provenance of package-aware imports (parsanol-ruby#649): one
      # record per resolved `use` edge when an ImportMap is active.
      attr_accessor :import_provenance
      # R2 declared resync: rule name -> skip pattern (the span matched
      # at a recovery point is consumed as annotated error text).
      attr_reader :resyncs
      attr_reader :rules, :bindings, :preprocess, :entries, :docs, :tests, :render, :derive,
                  :declaration_order,
                  :customs, :states
      # Inline tables declared in `tables { ... }` sections: table name ->
      # array of string-keyed row hashes (the same row shape external
      # tables normalize to). The compiler prefers these over files on
      # disk and embeds their rows in the artifact manifest.
      attr_reader :tables
      # State-slot initial values (`state slot: type = default`), keyed
      # by slot name: text String, counter Integer, stack Array<String>,
      # map Hash<String, String>. Only slots that declared a default
      # appear here.
      attr_reader :state_defaults
      # Source character offset per state-related Node (object_id =>
      # Integer), and per switch arm (node object_id => [offsets]).
      # Compile-time diagnostics resolve these to line/column with
      # #position_for.
      attr_reader :node_offsets, :switch_arm_offsets
      # Entries authored in this file (pre-import); nil-entry tests resolve
      # against these first.
      attr_accessor :own_entries
      # Rule names the grammar itself wrote, snapshotted before the
      # compiler injects core rules — lints must not mistake an injected
      # prelude rule for an authored shadow.
      attr_accessor :authored_rules

      # Canonical kind for every declared state slot type spelling. The
      # declaration keeps its raw spelling in #states (the envelope's
      # historical shape); validation reads the canonical kind here.
      STATE_KINDS = {
        "string" => :string,
        "text" => :string,
        "symbol" => :string,
        "stack" => :stack,
        "counter" => :counter,
        "map" => :map,
      }.freeze

      def initialize
        @grammar_name = nil
        # Edition 2 (named trees + explicit spans) is the only edition —
        # edition 1 was removed. Header declaration stays optional.
        @edition = "v2"
        @version = "0.0.0"
        @source = nil
        @rules = {}
        @render = {}
        @derive = {}
        @bindings = {}
        @preprocess = {}
        @entries = {}
        @declaration_order = []
        @docs = {}
        @tests = []
        @uses = []
        @import_provenance = []
        @own_entries = nil
        @customs = {}
        @states = {}
        @tables = {}
        @state_defaults = {}
        @token_default_mode = nil
        @token_modes = []
        @node_offsets = {}.compare_by_identity
        @switch_arm_offsets = {}.compare_by_identity
        # Rules declared `atomic <name> = ...`: skip-trivia injection is
        # suppressed inside their bodies (token-shaped rules match
        # contiguously).
        @atomic_rules = []
        @brace_rules = []
        # Rules declared `glue <name> ...` (parsanol-ruby#364): the
        # edition-2 wrap never names them — references stay bare and
        # the rule's own body compiles unwrapped.
        @glue_rules = []
        @authored_rules = nil
        # R2 declared resync: rule -> skip pattern. Recovery consumes
        # each pattern match at a failure point as annotated error text
        # and resumes the iteration after it.
        @resyncs = {}
      end

      def validate!
        entries.each do |name, rule|
          next if rules.key?(rule)

          raise ParseError,
                "entry #{name.inspect} references unknown rule #{rule.inspect}"
        end
        bindings.each_key do |rule|
          next if rules.key?(rule)

          raise ParseError,
                "bindings reference unknown rule #{rule.inspect}"
        end
        known_steps = preprocess.keys
        bindings.each_value do |list|
          list.each do |binding|
            next if binding.preprocess.nil? || known_steps.include?(binding.preprocess)

            raise ParseError,
                  "binding #{binding.capture.inspect} references unknown " \
                  "preprocess step #{binding.preprocess.inspect}"
          end
        end
        tests.each do |test|
          unless TEST_KINDS.include?(test.kind)
            raise ParseError, "unknown test kind #{test.kind.inspect}"
          end

          validate_reject_expectations!(test) if test.kind == :reject
          next if test.entry.nil? || entries.key?(test.entry)

          raise ParseError,
                "test references unknown entry #{test.entry.inspect}"
        end
      end

      # `reject "input" { offset: N, rule: "name" }`: the optional
      # expectation names the failure offset (byte) and the rule whose
      # body owns the failing atom (parsanol-ruby#648).
      def validate_reject_expectations!(test)
        expect = test.expect
        return unless expect.is_a?(Hash)

        expect.each do |key, value|
          name = key.to_s
          unless REJECT_EXPECTATION_KEYS.include?(name)
            raise ParseError,
                  "reject expectation key #{name.inspect} is not supported " \
                  "(use offset or rule)"
          end
          if name == "offset" && !(value.is_a?(Integer) && value >= 0)
            raise ParseError,
                  "reject offset must be a non-negative integer, got #{value.inspect}"
          end
          if name == "rule" &&
              !((value.is_a?(String) || value.is_a?(Symbol)) && !value.to_s.empty?)
            raise ParseError,
                  "reject rule must be a rule name string, got #{value.inspect}"
          end
        end
      end

      # 1-based [line, column] for a character offset into the source.
      # Columns count characters (not bytes) from the start of the line.
      def position_for(offset)
        text = source.to_s
        return [1, 1] if offset.nil?

        offset = offset.clamp(0, text.length)
        before = text[0, offset]
        line = before.count("\n") + 1
        last_newline = before.rindex("\n")
        column = last_newline ? offset - last_newline : offset + 1
        [line, column]
      end
    end
  end
end
