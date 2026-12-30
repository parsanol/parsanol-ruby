# frozen_string_literal: true

require "json"
require "digest"

# This file is requirable on its own (`require "parsanol/native"`, without
# `require "parsanol"`), so it names its own Ractor dependencies: the
# sharing helpers and the per-Ractor Context its caches live in. Without
# them the load-time availability probe at the bottom of this file raised
# `NameError: uninitialized constant Parsanol::RactorSupport` (#730).
require "parsanol/ractor_support"
require "parsanol/context"
require "parsanol/version"

require "parsanol/native/types"
require "parsanol/native/parser"
require "parsanol/native/event_player"
require "parsanol/native/serializer"
require "parsanol/native/batch_decoder"

module Parsanol
  module Native
    # Raised when a grammar uses atoms the Rust backend cannot express.
    # Failing at registration (TODO.perf/8 item 4) instead of planting a
    # never-matching placeholder that explodes mid-parse.
    class UnsupportedGrammar < ArgumentError; end

    # The grammar-cache entries exist only in the MRI extension; the ffi
    # cdylib tier has no engine-side grammar cache to size or clear
    # (ruby#775).
    EXTENSION_CACHE_API_MESSAGE =
      "the grammar cache API requires the MRI extension " \
      "(the ffi tier has no engine grammar cache)"

    # ffi-gem cdylib tier: lazy — only loaded when the MRI extension is absent.
    autoload :Ffi, "parsanol/native/ffi"
    # Dynamic-atom callbacks: autoloaded so the serializer's reference
    # never raises NameError into the silent :ruby fallback (issue #38).
    autoload :Dynamic, "parsanol/native/dynamic"
    class << self
      # Check if native extension is available. First call performs the
      # lazy bundle load (see the bottom of this file).
      def available?
        native_load!
        Parser.available?
      end

      # Whether the reference walker is available (TODO.sota/8 B1): the
      # `_parse_handle_reference` export ships with parsanol >= 0.18.18.
      # Probed rather than assumed so a checkout whose extension predates
      # the export can report the missing fifth fuzz path instead of
      # raising NoMethodError mid-run.
      def reference_available?
        available? && Parser.extension_loaded? &&
          respond_to?(:_parse_handle_reference)
      end

      # ---- FFI-tier handle API (ruby#775) ----------------------------
      #
      # The MRI extension defines these module functions on load (magnus
      # init.rs). When the prebuilt extension does not load — JRuby/
      # TruffleRuby, or a Ruby newer than the built binaries — the ffi
      # cdylib backs the same names, so the handle API's callers
      # (Parser.grammar_handle, the PARG engine path, asciichem) keep
      # working instead of raising NoMethodError from a half-supported
      # tier. The extension's definitions replace these when it loads.

      def _register_grammar(grammar_json)
        Ffi.register_grammar(grammar_json)
      end

      def _release_grammar(handle)
        Ffi.release_grammar(handle)
      end

      def _parse_handle(handle, input)
        Ffi.parse_handle(handle, input)
      end

      def _parse_handle_with_compatibility(handle, input, compatibility, diagnostics_policy)
        Ffi.parse_handle_with_compatibility(handle, input, compatibility, diagnostics_policy)
      end

      # ---- FFI-tier VM session API (parsanol-ruby#809) ----------------
      #
      # The MRI extension defines `_vm_session_*` on load (magnus
      # init.rs); when the prebuilt extension does not load, the ffi
      # cdylib's additive C ABI backs the same names. The extension's
      # definitions replace these when it loads.

      def _vm_session_new(grammar_json)
        Ffi.vm_session_new(grammar_json)
      end

      def _vm_session_parse(handle, input, edit_offset, old_length, new_length)
        Ffi.vm_session_parse(handle, input, edit_offset, old_length, new_length)
      end

      def _vm_session_release(handle)
        Ffi.vm_session_release(handle)
      end

      def _vm_session_stats(handle)
        Ffi.vm_session_stats(handle)
      end

      # Why the MRI extension did not load (a String naming the
      # LoadError), or nil when it loaded (or was never tried). The load
      # probe swallows the error so the ffi tier can take over; this
      # keeps the cause observable (ruby#775).
      def native_load_error
        @native_load_error || Parsanol::Context.current.availability[:ext_load_error]
      end

      # Message for a failed extension load: the versioned require's
      # error is the informative one (a prebuilt gem ships only the
      # versioned path); the fallback's is appended when it differs.
      def native_load_error_message(versioned_error, fallback_error)
        message = "#{versioned_error.class}: #{versioned_error.message}"
        return message if fallback_error.message == versioned_error.message

        "#{message} (fallback require parsanol/parsanol_native: " \
          "#{fallback_error.class}: #{fallback_error.message})"
      end

      # Parse input with a Ruby grammar, returning clean AST with lazy line/column.
      #
      # Uses batch FFI format for maximum performance (3-5x faster than object-by-object).
      # The Rust-side transformation (to_parslet_compatible) produces Parslet-compatible
      # output that can be consumed directly by Builder.build without additional
      # Ruby-side transformation.
      #
      # @param grammar [Parsanol::Atoms::Base] Ruby grammar definition
      # @param input [String] Input string to parse
      # @return [Hash, Array, Parsanol::Slice] Transformed AST
      #
      # @example Simple parsing
      #   result = Parsanol::Native.parse(str('hello').as(:greeting), 'hello')
      #   # => {greeting: "hello"@0}
      #
      # @example With lazy line/column
      #   result = Parsanol::Native.parse(str('hello').as(:greeting), "hello\nworld")
      #   result[:greeting].line_and_column  # => [1, 1]
      #
      def parse(grammar, input, compatibility: :strict, diagnostics_policy: :legacy)
        unless %i[strict parslet].include?(compatibility)
          raise ArgumentError, "Unknown compatibility policy: #{compatibility}"
        end
        unless %i[legacy pending].include?(diagnostics_policy)
          raise ArgumentError, "diagnostics policy must be :legacy or :pending"
        end
        raise LoadError, "Native parser not available" unless available?

        if compatibility == :parslet
          unless Parser.extension_loaded? && respond_to?(:_parse_handle_with_compatibility)
            raise NotImplementedError,
                  "Native Parslet compatibility requires an extension with _parse_handle_with_compatibility"
          end
          if grammar.is_a?(String)
            raise NotImplementedError, "Native Parslet compatibility requires grammar atoms, not JSON"
          end

          return parse_compatible_atom_grammar(grammar, input)
        end

        # ffi-gem tier (JRuby/TruffleRuby/no-binary MRI): same contract,
        # batch-decoded results, single reporter-pass error fallback.
        return Ffi.parse(grammar, input) unless Parser.extension_loaded?

        # Both sub-methods return the final decoded tree; on native failure
        # they fall back to the pure-Ruby parser, whose result is already
        # final and must not be transformed again.
        if grammar.is_a?(String)
          parse_json_grammar(grammar, input)
        else
          parse_atom_grammar(grammar, input, diagnostics_policy: diagnostics_policy)
        end
      end

      # Memory-bounded parsing without packrat cache.
      #
      # This creates a fresh arena and empty cache per call, bounding memory
      # to AST size rather than input × atoms. Use for large files.
      #
      # @param grammar [Parsanol::Atoms::Base] Ruby grammar definition
      # @param input [String] Input string to parse
      # @return [Hash, Array, Parsanol::Slice] Transformed AST
      def parse_fresh(grammar, input)
        raise LoadError, "Native parser not available" unless available?

        grammar_json = if grammar.is_a?(String)
                         grammar
                       else
                         Parser.serialize_grammar(grammar)
                       end

        # Decode here, not around the fallback: raise_native_parse_error
        # returns the Ruby parser's already-final tree on success.
        begin
          BatchDecoder.decode_and_flatten(_parse_fresh_raw(grammar_json, input),
                                          input, Parsanol::Slice)
        rescue RuntimeError => e
          raise_native_parse_error(e, grammar, input)
        end
      end

      # Parse and return RAW AST without transformation.
      #
      # This returns the raw Parslet intermediate format before any transformation.
      # Use this only if you need the raw AST for custom processing.
      #
      # For most use cases (including Expressir), use parse() instead which
      # returns properly transformed AST.
      #
      # @param grammar [Parsanol::Atoms::Base] Ruby grammar definition
      # @param input [String] Input string to parse
      # @return [Hash, Array] Raw untransformed AST
      #
      # @example Raw parsing
      #   result = Parsanol::Native.parse_raw(str('hello').as(:greeting), 'hello')
      #   # => {:syntax => [{:spaces => ...}, {:greeting => "hello"@0}, {:spaces => ...}]}
      #
      def parse_raw(grammar, input)
        raise LoadError, "Native parser not available" unless available?

        # Handle both grammar atoms and pre-serialized JSON strings
        grammar_json = if grammar.is_a?(String)
                         grammar
                       else
                         Parser.serialize_grammar(grammar)
                       end

        # Use batch_raw format for raw AST (no transformation)
        slice_class = Parsanol::Slice
        batch_data = _parse_batch_raw(grammar_json, input)

        # Decode without transformation - raw AST format
        BatchDecoder.decode(batch_data, input, slice_class)
      end

      # Fast batch parsing - uses u64 array format to minimize FFI overhead.
      #
      # This is 3-5x faster than regular parse() for large grammars.
      # The batch format passes a flat u64 array across FFI, then decodes
      # in pure Ruby, avoiding expensive per-node FFI calls.
      #
      # Returns RAW AST without transformation. For Expressir use case,
      # use parse() instead which returns properly transformed AST.
      #
      # @param grammar_json [String] Pre-serialized grammar JSON
      # @param input [String] Input string to parse
      # @param slice_class [Class] The Slice class to use for string refs
      # @return [Hash, Array, Slice] Raw AST (not transformed)
      def parse_batch(grammar_json, input, slice_class)
        raise LoadError, "Native parser not available" unless available?

        # Call native extension's _parse_batch_raw method (named with _raw suffix
        # to avoid conflict with this Ruby wrapper method)
        batch_data = _parse_batch_raw(grammar_json, input)
        BatchDecoder.decode(batch_data, input, slice_class)
      end

      # Serialize a Ruby grammar to JSON (cached).
      #
      # @param root_atom [Parsanol::Atoms::Base] Root atom of the grammar
      # @return [String] JSON string
      def serialize_grammar(root_atom)
        Parser.serialize_grammar(root_atom)
      end

      # Clear grammar caches (call if grammar changes)
      def clear_cache
        Parser.clear_cache
        clear_grammar_cache if Parser.extension_loaded?
      end

      # Release every Rust-side grammar handle REGISTERED BY THIS RACTOR
      # and forget their keys (ruby#724). Ruby runs no finalizer for a
      # dead Ractor's objects, so a worker that defines its own grammars
      # is the only one that can free their Rust HandleEntries: call
      # this before the worker ends. Main-registered grammars are not
      # affected — their handles stay published for other Ractors.
      #
      # @return [nil]
      def release_handles!
        Parser.release_handles!
      end

      # Clear the Rust grammar cache to free memory.
      #
      # This is useful for batch processing scenarios where you want to
      # limit memory usage by clearing unused grammars.
      #
      # @return [nil]
      def clear_grammar_cache
        raise LoadError, "Native parser not available" unless available?
        unless Parser.extension_loaded?
          raise NotImplementedError, EXTENSION_CACHE_API_MESSAGE
        end

        _clear_grammar_cache
      end

      # Get the current number of cached grammars in Rust.
      #
      # @return [Integer] Number of cached grammars
      def grammar_cache_size
        raise LoadError, "Native parser not available" unless available?
        unless Parser.extension_loaded?
          raise NotImplementedError, EXTENSION_CACHE_API_MESSAGE
        end

        _grammar_cache_size
      end

      # Get the grammar cache capacity.
      #
      # @return [Integer] Maximum cache capacity
      def grammar_cache_capacity
        raise LoadError, "Native parser not available" unless available?
        unless Parser.extension_loaded?
          raise NotImplementedError, EXTENSION_CACHE_API_MESSAGE
        end

        _grammar_cache_capacity
      end

      # Get cache statistics
      def cache_stats
        stats = Parser.cache_stats
        if Parser.extension_loaded?
          stats[:rust_grammar_cache_size] = grammar_cache_size
          stats[:rust_grammar_cache_capacity] = grammar_cache_capacity
        end
        stats
      end

      # True when the grammar carries no atoms the native tier cannot
      # express (Dynamic callbacks, artifact custom bindings). Cached by
      # grammar identity — the scan walks the atom tree once.
      def native_expressible?(grammar)
        root = grammar.is_a?(Parsanol::Parser) ? grammar.root : grammar
        # The verdicts are Context information: this Ractor's Context.
        cache = Parsanol::Context.current.native_expressible
        cache.fetch(root) do
          expressible = !contains_inexpressible?(root, {}.compare_by_identity)
          cache[root] = expressible
        end
      end

      def contains_inexpressible?(atom, seen)
        return false if seen.key?(atom)

        seen[atom] = true
        case atom
        when Parsanol::Atoms::Dynamic, Parsanol::Atoms::CustomRef then true
        when Parsanol::Atoms::Sequence, Parsanol::Atoms::Alternative
          children = atom.respond_to?(:parslets) ? atom.parslets : atom.alternatives
          children.any? { |child| contains_inexpressible?(child, seen) }
        when Parsanol::Atoms::Entity, Parsanol::Atoms::Repetition,
             Parsanol::Atoms::Named, Parsanol::Atoms::Capture, Parsanol::Atoms::Ignored,
             Parsanol::Atoms::Trivia, Parsanol::Atoms::TriviaCapture, Parsanol::Atoms::Lookahead
          inner = atom.respond_to?(:parslet) ? atom.parslet : nil
          inner ||= atom.wrapped_atom if atom.respond_to?(:wrapped_atom)
          inner && contains_inexpressible?(inner, seen)
        else
          false
        end
      end

      # Translates a native backend failure into the Parsanol error protocol.
      #
      # When the grammar atom is at hand, reparses through the pure Ruby
      # backend: a Ruby failure raises Parsanol::ParseFailed with the full
      # cause-tree diagnostics, and a Ruby success recovers grammars the
      # native serializer cannot express (e.g. custom atoms). For
      # pre-serialized JSON grammars the native message is wrapped in a
      # Parsanol::ParseFailed directly.
      NATIVE_POS_MARKER = /\n@@parsanol_pos:(\d+)/
      # Structured diagnostic marker (parsanol-ruby#646 /
      # parsanol-rs#1010): one compact JSON line after the position
      # marker. Stripped before the cause is built; attached to the
      # raised ParseFailed as `#diagnostic`.
      NATIVE_DIAG_MARKER = /\n@@parsanol_diag:(\{[^\n]*\})\z/

      # Strip the structured-diagnostic marker from a native error
      # message, returning [stripped_message, diagnostic_or_nil].
      def extract_diagnostic_marker(message)
        return [message, nil] unless (diag_json = message[NATIVE_DIAG_MARKER, 1])

        stripped = message.sub(NATIVE_DIAG_MARKER, "")
        diagnostic = begin
          Parsanol::ParseDiagnostic.from_engine(JSON.parse(diag_json))
        rescue JSON::ParserError
          nil
        end
        [stripped, diagnostic]
      end

      def raise_native_parse_error(error, grammar, input)
        # Native diagnostics: the Rust tracker reports the deepest
        # failure position and the terminals expected there. Build the
        # cause from that directly — the failure path never needs a
        # reporter reparse. The single interpreter pass below stays only
        # to recover inputs from grammars native cannot express.
        parsanol_grammar =
          grammar.is_a?(Parsanol::Atoms::Base) || grammar.is_a?(Parsanol::Parser)
        # The position capture is extracted as a plain String: a MatchData
        # would pin its subject — the full multi-KB failure message — for
        # as long as anything downstream retains it, and callers that
        # rescue-and-collect (pubid's flavor dispatcher) retain millions
        # across long parses (#123).
        message, diagnostic = extract_diagnostic_marker(error.message)
        if parsanol_grammar && (pos_str = message[NATIVE_POS_MARKER, 1])
          # The interpreter reparse exists to RECOVER grammars the
          # native tier cannot express (Dynamic/CustomRef atoms —
          # parsanol-ruby#80/#129). For grammars without them the
          # native failure is authoritative and the deepest-position
          # diagnostics ride in this message — reparsing through the
          # interpreter buys nothing and, on capture-heavy injected
          # grammars, explodes (#190: the interpreter memo never
          # stores capture-spanning outcomes).
          source = Parsanol::Source.new(input)
          unless native_expressible?(grammar)
            success, value = grammar.run_with_context(source, nil, true)
            return grammar.finalize_result(value) if success
          end

          pos = pos_str.to_i
          msg = message.sub(NATIVE_POS_MARKER, "")
          cause = Parsanol::Cause.new(msg, source, pos)
          raise Parsanol::ParseFailed.new(cause.to_s, cause, diagnostic: diagnostic), cause: nil
        end

        if parsanol_grammar
          # No native diagnostics (e.g. incomplete-input errors): one
          # interpreter pass with the reporter attached — a success
          # recovers the tree, a failure raises the cause tree. Deepest
          # keeps the fallback's diagnostics at parity with the direct
          # interpreter path (parsanol-ruby#265).
          reporter = Parsanol::ErrorReporter::Deepest.new
          source = Parsanol::Source.new(input)
          success, value = grammar.run_with_context(source, reporter, true)
          return grammar.finalize_result(value) if success

          begin
            value.raise
          rescue Parsanol::ParseFailed => e
            e.attach_diagnostic(diagnostic) if diagnostic
            raise
          end
        end

        # Same capture-string extraction as above; `cause: nil` keeps the
        # retained ParseFailed from pinning the original RuntimeError and
        # its message through the exception-cause chain (#123).
        if (pos_str = message[NATIVE_POS_MARKER, 1])
          source = Parsanol::Source.new(input)
          cause = Parsanol::Cause.new(
            message.sub(NATIVE_POS_MARKER, ""), source, pos_str.to_i
          )
          raise Parsanol::ParseFailed.new(cause.to_s, cause, diagnostic: diagnostic), cause: nil
        end

        source = Parsanol::Source.new(input)
        cause = Parsanol::Cause.new(message, source, source.bytepos)
        raise Parsanol::ParseFailed.new(cause.to_s, cause, diagnostic: diagnostic), cause: nil
      end

      # Pre-serialized JSON grammar path (library authors with cached JSON).
      def parse_json_grammar(grammar_json, input)
        BatchDecoder.decode_and_flatten(_parse_raw(grammar_json, input),
                                        input, Parsanol::Slice)
      rescue RuntimeError => e
        raise_native_parse_error(e, grammar_json, input)
      end

      # Prefix-mode parse (partial match allowed): the grammar registers
      # by handle exactly like #parse; the Rust side returns
      # [value, end_pos] with trailing input unconsumed.
      def parse_prefix(grammar, input)
        unless respond_to?(:_parse_handle_prefix)
          raise NotImplementedError,
                "native prefix mode requires the MRI extension " \
                "(the ffi tier parses whole inputs only)"
        end

        handle = Parser.grammar_handle(grammar)

        begin
          value, end_pos = _parse_handle_prefix(handle, input)
          [value, end_pos]
        rescue ArgumentError
          Parser.invalidate_handle(handle)
          _parse_handle_prefix(Parser.grammar_handle(grammar), input)
        end
      end

      # Grammar-atom path: registers once and parses by Rust-side handle,
      # so steady-state calls marshal no JSON and copy no input string.
      def parse_atom_grammar(grammar, input, diagnostics_policy: :legacy)
        pending = diagnostics_policy == :pending
        handle = Parser.grammar_handle(grammar, diagnostics_policy: diagnostics_policy)

        parse_one = lambda do |h|
          if pending
            # The owner FFI shape: the diagnostics storage policy rides
            # _parse_handle_with_compatibility (strict + "pending"); the
            # VM fast path ignores it and VM failures fall through to
            # the walker, where the policy applies.
            BatchDecoder.decode_and_flatten(
              _parse_handle_with_compatibility(h, input, "strict", "pending"),
              input, Parsanol::Slice
            )
          else
            BatchDecoder.decode_and_flatten(_parse_handle(h, input),
                                            input, Parsanol::Slice)
          end
        end

        begin
          parse_one.call(handle)
        rescue ArgumentError
          # Handle dropped Rust-side (e.g. cache cleared): re-register once.
          Parser.invalidate_handle(handle)
          begin
            parse_one.call(Parser.grammar_handle(
                             grammar, diagnostics_policy: diagnostics_policy
                           ))
          rescue RuntimeError => e
            raise_native_parse_error(e, grammar, input)
          end
        rescue RuntimeError => e
          raise_native_parse_error(e, grammar, input)
        end
      end

      # Compatibility failures are authoritative native refusals. Unlike the
      # legacy strict helper, this path never reparses or accepts in Ruby.
      def parse_compatible_atom_grammar(grammar, input)
        handle = Parser.grammar_handle(grammar, compatibility: :parslet)
        raw = begin
          _parse_handle_with_compatibility(handle, input, "parslet", "legacy")
        rescue ArgumentError
          Parser.invalidate_handle(handle)
          begin
            _parse_handle_with_compatibility(
              Parser.grammar_handle(grammar, compatibility: :parslet), input, "parslet", "legacy"
            )
          rescue RuntimeError => e
            raise_compatible_parse_error(per_reference_refusal(grammar, input, e), input)
          end
        rescue RuntimeError => e
          raise_compatible_parse_error(per_reference_refusal(grammar, input, e), input)
        end
        BatchDecoder.decode_and_flatten(raw, input, Parsanol::Slice)
      end

      # The refusal to report for a Parslet-compatible parse. The shared
      # layout decides whether the input is accepted; when it refuses,
      # the per-reference layout is run once more for the position and
      # message, so the reported refusal is the one the engine gave
      # before each atom was serialized once (see
      # Parser.diagnostics_handle). The shared refusal stands when the
      # per-reference layout accepts the input, stops on a resource limit,
      # or is the same layout.
      def per_reference_refusal(grammar, input, error)
        return error unless error.message.match?(NATIVE_POS_MARKER)

        retried = false
        begin
          handle = Parser.diagnostics_handle(grammar)
          return error unless handle

          _parse_handle_with_compatibility(handle, input, "parslet", "legacy")
          error
        rescue ArgumentError
          return error if retried

          # A released handle: register it again once.
          Parser.invalidate_handle(handle)
          retried = true
          retry
        rescue RuntimeError => e
          e.message.match?(NATIVE_POS_MARKER) ? e : error
        end
      end

      # The native engine's recursion-limit abort (ParseError::
      # RecursionLimitExceeded in parsanol-rs). It carries no position
      # marker: it is a resource limit, not a refusal of the input.
      NATIVE_RECURSION_LIMIT = /\A(?:Recursion limit exceeded\b|Maximum recursion depth \(\d+\) exceeded)/

      def raise_compatible_parse_error(error, input)
        message, diagnostic = extract_diagnostic_marker(error.message)
        position = message[NATIVE_POS_MARKER, 1].to_i
        cause = Parsanol::Cause.new(message.sub(NATIVE_POS_MARKER, ""),
                                    Parsanol::Source.new(input), position)
        failure = if !message.match?(NATIVE_POS_MARKER) && message.match?(NATIVE_RECURSION_LIMIT)
                    Parsanol::RecursionLimitExceeded
                  else
                    Parsanol::ParseFailed
                  end
        raise failure.new(cause.to_s, cause, diagnostic: diagnostic), cause: nil
      end

      # Reference-walker path (TODO.sota/8 B1): the plain recursive
      # relation — no VM, no memo tables, no fused scans, no terminal
      # fast paths. Deliberately slow; the cross-engine differential
      # fuzz runs it as an independent path, so a native failure here is
      # a real disagreement and must not be rescued into a different
      # engine's answer.
      def parse_reference(grammar, input)
        unless reference_available?
          raise NotImplementedError,
                "reference mode requires the native extension with " \
                "parsanol >= 0.18.18"
        end

        handle = Parser.grammar_handle(grammar)

        begin
          BatchDecoder.decode_and_flatten(_parse_handle_reference(handle, input),
                                          input, Parsanol::Slice)
        rescue ArgumentError
          # Handle dropped Rust-side (e.g. cache cleared): re-register once.
          Parser.invalidate_handle(handle)
          begin
            BatchDecoder.decode_and_flatten(
              _parse_handle_reference(Parser.grammar_handle(grammar), input),
              input, Parsanol::Slice
            )
          rescue RuntimeError => e
            raise_native_parse_error(e, grammar, input)
          end
        rescue RuntimeError => e
          raise_native_parse_error(e, grammar, input)
        end
      end
    end
  end
end

# The native extension loads lazily: dyld-binding the statically-linked
# engine plus magnus/rb-sys init costs on the order of two seconds, and
# `require "parsanol"` must stay cheap for consumers that only configure
# grammars up front. `available?` and `parse` trigger the load; once the
# bundle is in, its definitions of these same methods take over.
module Parsanol
  module Native
    @native_state = :pending
    @native_load_error = nil

    class << self
      def native_load!
        state = @native_state
        return state unless state == :pending

        result = begin
          ruby_version = RUBY_VERSION.split(".").take(2).join(".")
          require "parsanol/#{ruby_version}/parsanol_native"
          :loaded
        rescue LoadError => e
          begin
            require "parsanol/parsanol_native"
            :loaded
          rescue LoadError => fallback_error
            record_native_load_error(e, fallback_error)
            :unavailable
          end
        rescue StandardError => e
          raise unless defined?(Ractor::IsolationError) &&
            e.is_a?(Ractor::IsolationError)

          :unavailable
        end
        # Ractors: a non-main Ractor may not set a module's instance
        # variable; the require above is idempotent, so the Ractor
        # simply reports the state without memoizing it.
        @native_state = result if Parsanol::RactorSupport.main_ractor?
        name_cache_version if result == :loaded
        result
      end

      private

      # Keep the swallowed LoadError observable (ruby#775): the reason
      # lands in this thread's Context (any Ractor) and, on the main
      # Ractor, in a shareable module value every Ractor reads through
      # Native.native_load_error; -w prints it once.
      def record_native_load_error(versioned_error, fallback_error)
        message = native_load_error_message(versioned_error, fallback_error)
        Parsanol::Context.current.availability[:ext_load_error] = message
        return unless Parsanol::RactorSupport.main_ractor?

        @native_load_error = Parsanol::RactorSupport.shareable_value(message)
        warn "parsanol: native extension did not load: #{message}" if $VERBOSE
      end

      # Compiled VM programs are cached on disk across processes; naming
      # this gem release in the cache key means a new release never runs
      # a program an older one compiled. Extensions built before the
      # engine grew the hook simply skip it.
      def name_cache_version
        return unless respond_to?(:_set_cache_version)

        _set_cache_version("parsanol-ruby #{Parsanol::VERSION}")
      end
    end
  end
end

# Resolve the extension on the main Ractor when parsanol/native is loaded
# there: requiring a native extension from a non-main Ractor is an
# IsolationError on older Rubies, so a cold worker can only observe the
# cached state.
Parsanol::Native.available? if Parsanol::RactorSupport.main_ractor?
