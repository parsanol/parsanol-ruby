# frozen_string_literal: true

module Parsanol
  module PARG
    # A failed grammar test in a machine-consumable shape (parsanol-ruby#648).
    # `message` is the human line every existing caller printed (`to_s`);
    # `code`, `offset`, `rule`, `expected`, and `actual` give CI gates a
    # stable surface instead of scraping text.
    class TestFailure
      ATTRIBUTES = %i[code kind entry input message offset rule expected actual].freeze

      attr_reader(*ATTRIBUTES)

      def initialize(code:, message:, kind: nil, entry: nil, input: nil, # rubocop:disable Metrics/ParameterLists
                     offset: nil, rule: nil, expected: nil, actual: nil)
        @code = code
        @kind = kind
        @entry = entry
        @input = input
        @message = message
        @offset = offset
        @rule = rule
        @expected = expected
        @actual = actual
      end

      def to_s
        message
      end

      def to_h
        {
          "code" => code,
          "kind" => kind,
          "entry" => entry,
          "input" => input,
          "message" => message,
          "offset" => offset,
          "rule" => rule,
          "expected" => expected,
          "actual" => actual,
        }
      end
    end

    # Failure diagnostics shared by the compile-time and artifact test
    # runners (parsanol-ruby#648): byte offset of the deepest failure and
    # the rule that owns the atom which produced it.
    module TestDiagnostics
      module_function

      # The deepest leaf cause in a Ruby cause tree. Ties keep descending
      # so the leaf terminal that actually failed wins over its wrapping
      # sequence (both report the same position).
      def deepest_leaf(cause)
        return nil if cause.nil?

        best = cause
        Array(cause.children).each do |child|
          leaf = deepest_leaf(child)
          best = leaf if leaf && leaf.position.to_i >= best.position.to_i
        end
        best
      end

      # Byte offset of the deepest failure, or nil when the exception
      # carries no cause.
      def failure_offset(error)
        return nil unless error.is_a?(Parsanol::ParseFailed)

        deepest_leaf(error.parse_failure_cause)&.position
      end

      # Reporter subclass that remembers which atom produced each cause,
      # so a failed atom can be attributed to the rule whose body built it.
      class RuleReporter < Parsanol::ErrorReporter::Deepest
        attr_reader :atoms

        def initialize
          super
          @atoms = {}.compare_by_identity
        end

        def err(atom, source, message, children = nil)
          cause = super
          @atoms[cause] = atom
          cause
        end

        def err_at(atom, source, message, pos, children = nil)
          cause = super
          @atoms[cause] = atom
          cause
        end
      end

      # The innermost rule owning the atom that produced the deepest
      # failure, or nil when it cannot be attributed.
      def failure_rule(error, reporter, compiler)
        return nil unless error.is_a?(Parsanol::ParseFailed)

        leaf = deepest_leaf(error.parse_failure_cause)
        return nil unless leaf && reporter && compiler

        atom = reporter.atoms[leaf]
        return nil unless atom

        compiler.rule_name_for_atom(atom)
      end
    end

    # Shared comparison helpers for in-file test expectations: optional
    # capture-path keys (`items[].copublisher`, `pair.number`) resolve into
    # the raw capture tree or the bound map; plain keys keep the original
    # capture-name / bound-key comparison (parsanol-ruby#648).
    module TestChecks
      module_function

      def path_key?(key)
        Bindings.path_key?(key)
      end

      # Simple keys stay symbols (Document::Test callers compare against
      # symbol-keyed maps); path keys stay strings.
      def normalize_expect(expect)
        expect.to_h do |key, value|
          [path_key?(key) ? key.to_s : key.to_sym, value]
        end
      end

      # Returns [mismatched_expected, canonical_actuals] for `capture`.
      def capture_mismatches(shape, expect)
        captures = Bindings.collect_captures(shape)
        mismatched = {}
        actuals = {}
        normalize_expect(expect).each do |key, expected|
          if path_key?(key)
            values = Bindings.resolve_path(shape, key)
            ok = !values.empty? &&
              Bindings.canonical(single_value(values)) == Bindings.canonical(expected)
            actual = single_value(values)
          else
            values = captures[key]
            ok = values && !values.empty? &&
              Bindings.canonical(values.first) == Bindings.canonical(expected)
            actual = values&.first
          end
          next if ok

          mismatched[key] = expected
          actuals[key] = Bindings.canonical(actual)
        end
        [mismatched, actuals]
      end

      # Returns mismatched_expected for `example` (partial bound-map match).
      def example_mismatches(bound, expect)
        mismatched = {}
        normalize_expect(expect).each do |key, expected|
          ok = if path_key?(key)
                 values = Bindings.resolve_path(bound, key)
                 !values.empty? &&
                   Bindings.canonical(single_value(values)) == Bindings.canonical(expected)
               else
                 bound.key?(key) &&
                   Bindings.canonical(bound[key]) == Bindings.canonical(expected)
               end
          mismatched[key] = expected unless ok
        end
        mismatched
      end

      def single_value(values)
        values.length == 1 ? values.first : values
      end

      # Every string key in an expectation value (nested hashes/arrays).
      def expectation_keys(value, out = [])
        case value
        when Hash
          value.each do |key, item|
            out << key.to_s
            expectation_keys(item, out)
          end
        when Array
          value.each { |item| expectation_keys(item, out) }
        end
        out.uniq
      end

      def key_segments(key)
        key.to_s.split(/[.\[\]]+/).reject(&:empty?)
      end
    end
  end
end
