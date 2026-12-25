# frozen_string_literal: true

# Base class for all parser atoms. Handles parsing orchestration,
# memoization, error handling, and result processing.
#
# Concrete atoms must implement #try(source, context, consume_all).
#
# @abstract Implement #try to create custom parser atoms
module Parsanol
  module Atoms
    class Base
      include Parsanol::Atoms::Precedence
      include Parsanol::Atoms::DSL
      include Parsanol::Atoms::CanFlatten
      include Parsanol::FirstSet

      # Label used for error messages (optional)
      attr_accessor :label

      # Optional grammar rule name attached by the PARG compiler
      # (parsanol-ruby#646) to a rule's body atom; GrammarSerializer
      # emits it as `rule_names` so native diagnostics report rule_path.
      # Distinct from Entity#rule_name (the reference name).
      attr_accessor :diagnostic_rule_name

      # Canonical expected-terminal label for structured diagnostics
      # (parsanol-ruby#646). Literals render as `'pattern'`, regexes as
      # their pattern — the Rust engine's failure labels. nil when the
      # atom is composite (its children carry the labels).
      def failure_label
        nil
      end

      # Error message for unconsumed input
      UNCONSUMED_INPUT_MSG = "Don't know what to do with "

      # Primary parsing interface. Takes a string or Source and returns
      # the parsed tree, or raises ParseFailed on error.
      #
      # @param source [String, Parsanol::Source] input to parse
      # @param options [Hash] parsing options
      # @option options [Parsanol::ErrorReporter] :reporter error collector
      # @option options [Boolean] :prefix allow partial parse (default: false)
      # @option options [Symbol] :compatibility :strict (default), or :parslet
      #   for legacy consume-all memo decisions on the Ruby interpreter
      # @return [Object] the parsed result
      # @raise [Parsanol::ParseFailed] on parse failure
      def parse(source, options = {})
        must_consume_all = !options[:prefix]
        compatibility = options.fetch(:compatibility, :strict)
        unless %i[strict parslet].include?(compatibility)
          raise ArgumentError, "Unknown compatibility policy: #{compatibility}"
        end

        context_options = compatibility == :strict ? {} : { compatibility: compatibility }
        rule_name = options[:rule_name]
        # Pass the rule_name keyword only when present: subclasses may
        # override run_with_context with the historical 3-argument
        # signature.
        parse_options = context_options
        parse_options = parse_options.merge(rule_name: rule_name) if rule_name

        # Compiled-VM fast path: String input, full-consumption semantics.
        # On failure (or unsupported grammar / budget exhaustion) fall
        # through to the interpreter, which also produces the exact
        # cause-tree diagnostics. run_for memoizes heavy-backtracking
        # grammars transparently.
        # The VM implements strict memo semantics. The opt-in legacy policy
        # is currently supported by the Ruby interpreter only.
        #
        # A non-main Ractor takes this path only when the VM is ALREADY
        # loaded: the gate is load-bearing, not a stale Ruby-version
        # guard. A worker cannot load the VM itself — vm.rb requires
        # through RubyGems, which raises in a worker (IsolationError /
        # LoadError) on every Ruby, so relaxing the gate to a version
        # test turns a slow cold worker into a raised one. Prewarm
        # instead: `Parsanol.prepare_ractors!` on the main Ractor loads
        # the VM (and everything else a worker touches), and a worker
        # that runs after it takes the fast path (ruby#729).
        vm_ready = Parsanol::RactorSupport.main_ractor? ||
          Parsanol.autoload?(:VM).nil?
        if compatibility == :strict && must_consume_all && source.is_a?(String) &&
            vm_ready && (program = VM.program_for(self))
          begin
            result = VM.run_for(self, program, source, true)
          rescue ArgumentError, TypeError
            # Executor crash on a malformed program (GH-68): the
            # interpreter is the source of truth — fall through and
            # stop using the VM for this grammar.
            VM.disable_for!(self)
            result = VM::BAIL
          end
          if result == VM::BAIL
            # Internal bail: fall back to the interpreter and skip the VM
            # for this grammar from now on.
            VM.disable_for!(self)
          elsif result.first
            return finalize_result(result[1])
          end
          # Clean [false, nil]: the input does not parse — the interpreter
          # reparse below produces the detailed cause tree.
        end

        input = normalize_input(source)

        # Initial parse attempt (no error collection)
        success, value = run_with_context(input, nil, must_consume_all,
                                          **parse_options)
        return finalize_result(value) if success

        # Reparse with error reporting for diagnostics
        report_detailed_error(input, must_consume_all, options[:reporter],
                              value, **parse_options)
      end

      # Creates a new parsing context and executes the atom.
      #
      # @param input [Parsanol::Source] the source
      # @param reporter [Object, nil] error reporter
      # @param consume_all [Boolean] require complete consumption
      # @param rule_name [String, nil] outermost rule name for rule_path
      # @return [Array(Boolean, Object)] outcome tuple
      def run_with_context(input, reporter, consume_all, compatibility: :strict,
                           rule_name: nil)
        parser_class = detect_parser_class
        context = Parsanol::Atoms::Context.new(reporter,
                                               parser_class: parser_class,
                                               compatibility: compatibility,
                                               initial_rule: rule_name)
        apply(input, context, consume_all)
      end

      # Core execution method. Manages position, caching, and error handling.
      #
      # @param input [Parsanol::Source] source to parse
      # @param context [Parsanol::Atoms::Context] parsing state
      # @param consume_all [Boolean] consume entire input
      # @return [Array(Boolean, Object)] outcome pair
      def apply(input, context, consume_all = false)
        position_before = input.bytepos
        outcome = context.try_with_cache(self, input, consume_all)
        succeeded = outcome.first

        return handle_failure(input, position_before, outcome) unless succeeded

        context.succ(input)

        # Verify full consumption when required
        if consume_all && input.chars_left.positive?
          return unconsumed_error(input, context,
                                  position_before)
        end

        outcome
      end

      # Abstract matching method - override in subclasses.
      #
      # @param input [Parsanol::Source] source
      # @param context [Parsanol::Atoms::Context] context
      # @param consume_all [Boolean] consume all flag
      # @return [Array(Boolean, Object)] parse result
      # @raise [NotImplementedError] if not overridden
      def try(input, context, consume_all)
        raise NotImplementedError,
              "Atom must implement #try(source, context, consume_all)"
      end

      # Whether packrat caching benefits this atom.
      # Override to disable caching for simple atoms.
      #
      # @return [Boolean]
      # Single-atom JSON in the native grammar format
      # ({"Str":{"pattern":"a"}}, ...). Protocol for dynamic-atom
      # callbacks whose blocks return atoms: the Rust callback bridge
      # resolves the returned value through this method.
      def to_atom_json
        require "parsanol/native"
        Parsanol::GrammarSerializer.atom_json(self)
      end

      def cached?
        true
      end

      # Whether this atom produces flat results.
      # When true, flattening can be skipped.
      #
      # @return [Boolean]
      def flat?
        false
      end

      # DSL for setting precedence level (for pretty-printing).
      #
      # @param level [Integer] precedence value
      def self.precedence(level)
        Parsanol::RactorSupport.define_shareable_method(self, :precedence) { level }
      end
      precedence ATOM

      # String representation with precedence-aware parenthesization.
      #
      # @param outer [Integer] caller's precedence
      # @return [String]
      def to_s(outer = TOP)
        # The inner text is cached per instance: renders walk the atom
        # tree through shared references, and an uncached render is
        # exponential on cross-referencing grammars (parsanol-ruby#190).
        # The paren wrapper stays dynamic; the label is read live.
        inner = @to_s_inner_cache || to_s_inner(precedence)
        # A shareable (frozen) atom cannot take the cache write.
        @to_s_inner_cache = inner unless frozen? || @to_s_inner_cache
        text = label || inner
        outer < precedence ? "(#{text})" : text
      end

      def inspect
        to_s(TOP)
      end

      # Finalizes result by flattening. Public: the native error
      # fallback (both extension and ffi tiers) calls it cross-object to
      # finalize a recovered tree.
      def finalize_result(value)
        flatten(value)
      end

      protected

      # Pre-allocated constant result tuples
      NIL_OK = [true, nil].freeze
      EMPTY_ARR = [].freeze
      REP_TAG = [:repetition].freeze
      REP_OK = [true, REP_TAG].freeze
      SEQ_TAG = [:sequence].freeze
      SEQ_OK = [true, SEQ_TAG].freeze
      EMPTY_MAP = {}.freeze
      MAP_OK = [true, EMPTY_MAP].freeze
      CAP_TAG = [:capture].freeze
      CAP_OK = [true, CAP_TAG].freeze

      # Creates a success tuple.
      #
      # @param data [Object] the value
      # @return [Array(true, Object)]
      def ok(data)
        return NIL_OK if data.nil?
        return [true, EMPTY_ARR] if data.equal?(EMPTY_ARR)
        return MAP_OK if data.equal?(EMPTY_MAP)
        return REP_OK if data.equal?(REP_TAG)
        return SEQ_OK if data.equal?(SEQ_TAG)
        return CAP_OK if data.equal?(CAP_TAG)

        [true, data]
      end

      # Alias for ok (legacy compatibility)
      alias succ ok

      private

      # Converts raw input to Source if needed.
      def normalize_input(source)
        source.is_a?(Parsanol::Source) ? source : Parsanol::Source.new(source)
      end

      # Detects if we're in a Parser context.
      def detect_parser_class
        is_a?(Parsanol::Parser) ? self.class : nil
      end

      # Handles parse failure by restoring position.
      def handle_failure(input, saved_pos, outcome)
        input.bytepos = saved_pos
        outcome
      end

      # Creates error for unconsumed input.
      def unconsumed_error(input, context, saved_pos)
        excess_pos = input.bytepos
        preview = input.consume(10)
        input.bytepos = saved_pos
        result = context.err_at(self, input,
                                UNCONSUMED_INPUT_MSG + preview.to_s.inspect, excess_pos)
        cause = result[1]
        # The trivia stand-in is not a cause of this parse: while the
        # consume-all duty reaches an injected trivia wrapper, `err_at`
        # answers with the one shared, deep-frozen TRIVIA_ERROR
        # (shareable for non-main Ractors, ruby#719) instead of calling
        # the reporter. Its position (0) matches the excess position at
        # the start of the input, and writing to it raised FrozenError
        # in place of the parse failure (parsanol-ruby#747).
        if cause.is_a?(Parsanol::Cause) && !cause.trivia? &&
            cause.position == excess_pos && Array(cause.expected).empty?
          # Canonical label parity with the Rust engine's consumption
          # guard (`end of input`, parsanol-ruby#646).
          cause.expected = ["end of input"]
        end
        result
      end

      # Reports detailed error by reparsing with reporter.
      #
      # The default reporter is Deepest (parsanol-ruby#265): the native
      # engine's failure diagnostics report the furthest failure, and a
      # consumer's file:line:col degrades to "line 1 char 1" when the
      # interpreter raises the outermost sequence instead. Explicit
      # reporters (Tree for full cause trees) are honored unchanged.
      #
      # A CUSTOM reporter's #err/#err_at return value is
      # "implementation-specific" (ErrorReporter::Base) — it observes
      # the failure events but is not obliged to hand back a Cause. The
      # raise-able cause is then derived by re-parsing with the #265
      # default, so the raised ParseFailed still carries the
      # deepest-failure diagnostics (the interpreter tier crashed with
      # NoMethodError on the reporter's raw return value before).
      def report_detailed_error(input, consume_all, reporter, _initial_error,
                                compatibility: :strict, rule_name: nil)
        input.bytepos = 0
        error_reporter = reporter ||
          (compatibility == :parslet ? Parsanol::ErrorReporter::Tree.new : Parsanol::ErrorReporter::Deepest.new)
        context_options = compatibility == :strict ? {} : { compatibility: compatibility }
        context_options = context_options.merge(rule_name: rule_name) if rule_name
        success, cause = run_with_context(input, error_reporter, consume_all,
                                          **context_options)

        # Second parse should also fail
        raise "Invariant violation: parse succeeded during error reporting" if success

        unless cause.is_a?(Parsanol::Cause)
          input.bytepos = 0
          success, cause = run_with_context(input, Parsanol::ErrorReporter::Deepest.new,
                                            consume_all, **context_options)
          raise "Invariant violation: parse succeeded during error reporting" if success
        end

        cause.raise
      end
    end
  end
end
