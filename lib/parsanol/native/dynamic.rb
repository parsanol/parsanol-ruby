# frozen_string_literal: true

require "json"

module Parsanol
  module Native
    # Manages Ruby callbacks for dynamic atoms
    #
    # Dynamic atoms allow runtime-determined parsing by invoking Ruby code
    # during parsing. This module provides:
    # - Registration of Ruby procs as callbacks
    # - Thread-safe callback storage
    # - GC-safe references (callbacks are kept alive while registered)
    #
    # @example Basic usage
    #   # Register a callback
    #   callback_id = Parsanol::Native::Dynamic.register(->(ctx) {
    #     ctx[:mode] == 'A' ? str('alpha') : str('beta')
    #   })
    #
    #   # Use in grammar
    #   grammar = str('MODE:').capture(:mode) >> dynamic(callback_id)
    #
    #   # Unregister when done
    #   Parsanol::Native::Dynamic.unregister(callback_id)
    #
    module Dynamic
      # Callback storage (callback_id => block)
      # This keeps strong references to prevent GC
      @callbacks = {}
      @mutex = Mutex.new
      @next_id = 1_000_000 # Start high to avoid conflicts with Rust-side IDs

      # The registry above is MAIN-RACTOR STATE: the table and its Mutex
      # are not shareable, so a non-main Ractor can neither register a
      # callback nor read, change or clear the registry — reading `@mutex`
      # there is a `Ractor::IsolationError`. Every registry API therefore
      # answers with one explicit `UnsupportedGrammar` instead, exactly as
      # `register` always has (#731); see `ensure_main_ractor!` below.
      # Dynamic atoms stay a main-Ractor feature: a worker's grammar that
      # needs one is refused by the serializer as unsupported.

      class << self
        # Register a Ruby block as a dynamic callback
        #
        # @param block [Proc] The block to register (must accept a context hash)
        # @param description [String, nil] Optional description for debugging
        # @return [Integer] Unique callback ID for use in grammar
        #
        # @example
        #   id = Parsanol::Native::Dynamic.register(->(ctx) {
        #     case ctx[:type]
        #     when 'int' then str('integer')
        #     when 'str' then str('string')
        #     else nil
        #     end
        #   })
        #
        def register(block, description: nil)
          ensure_main_ractor!
          unless Parsanol::Native::Parser.extension_loaded?
            raise Parsanol::Native::UnsupportedGrammar,
                  "dynamic atoms require the native extension: the ffi tier does " \
                  "not implement callback registration (#701)"
          end

          # Register with Rust FFI
          ffi_id = Native.register_callback(@next_id,
                                            description || "Ruby callback ##{@next_id}")
          @next_id += 1

          # Also keep a Ruby-side reference for GC safety
          @mutex.synchronize do
            @callbacks[ffi_id] = {
              block: block,
              description: description || "Ruby callback ##{ffi_id}",
            }
          end

          ffi_id
        end

        # Unregister a callback (free memory)
        #
        # @param callback_id [Integer] The callback ID to remove
        # @return [Boolean] True if the callback was found and removed
        #
        def unregister(callback_id)
          ensure_main_ractor!

          # Remove from Rust FFI
          Native.unregister_callback(callback_id)

          # Remove from Ruby storage
          @mutex.synchronize do
            @callbacks.delete(callback_id)
          end
        end

        # Get the description of a registered callback
        #
        # @param callback_id [Integer] The callback ID
        # @return [String, nil] The description or nil if not found
        #
        def description(callback_id)
          ensure_main_ractor!

          # Try Ruby-side first
          ruby_desc = @mutex.synchronize do
            @callbacks[callback_id]&.dig(:description)
          end

          return ruby_desc if ruby_desc

          # Fall back to FFI
          Native.get_callback_description(callback_id)
        end

        # Get the number of registered callbacks
        #
        # @return [Integer] Number of registered callbacks
        #
        def count
          Native.callback_count
        end

        # Clear all callbacks (for testing)
        #
        # WARNING: This clears all callbacks globally, including those
        # registered by other code. Use with caution.
        #
        def clear
          ensure_main_ractor!

          Native.clear_callbacks
          @mutex.synchronize { @callbacks.clear }
        end

        # Check if a callback is registered
        #
        # @param callback_id [Integer] The callback ID
        # @return [Boolean] True if registered
        #
        def registered?(callback_id)
          ensure_main_ractor!

          @mutex.synchronize { @callbacks.key?(callback_id) } ||
            Native.has_callback(callback_id)
        end

        # Invoke a callback from Rust (called via FFI)
        #
        # @param callback_id [Integer] The callback ID
        # @param context [Hash] The context hash from Rust
        # @return [Object, nil] The returned atom (parslet) or nil
        #
        def invoke_from_rust(callback_id, context)
          block = @mutex.synchronize { @callbacks[callback_id]&.dig(:block) }
          if ENV["PARSANOL_INVOKE_TRACE"]
            cont = context[:captures][:cont]
            warn "INVOKE id=#{callback_id} pos=#{context[:pos]} " \
                 "block=#{context[:captures][:block].inspect} " \
                 "cont=#{cont.class}@#{cont.object_id}"
          end
          return nil unless block

          # Build DynamicContext from hash
          ctx = DynamicContext.new(
            context[:input],
            context[:pos],
            context[:captures].transform_keys(&:to_sym),
          )

          # Call the block. Parslet-canonical blocks take two arguments
          # (source, context). The source is a REAL Parsanol::Source
          # positioned at the dispatch point: blocks that read source
          # state (bytepos, line_and_column — the lazy-continuation
          # guards do) previously got the context wrapper for both
          # args and raised NoMethodError, which the bridge turned
          # into a silent dispatch failure (rs#165). Consumption
          # side-effects stay local to the call: the resolved fragment
          # is the parse.
          result = if block.arity == 2
                     dispatch_source = Parsanol::Source.new(context[:input])
                     dispatch_source.bytepos = context[:pos]
                     block.call(dispatch_source, ctx)
                   else
                     block.call(ctx)
                   end

          return nil unless result

          if ENV["PARSANOL_FRAG_TRACE"]
            begin
              json = result.to_atom_json
              warn "FRAG id=#{callback_id} json=#{json[0, 120]}"
            rescue StandardError => e
              warn "FRAG id=#{callback_id} RAISE #{e.class}: #{e.message[0, 140]}"
            end
          end

          # Capture-write contract (GH-80): return the atom and the
          # post-call captures hash; the Rust bridge diffs it against
          # the seeded values and propagates the block's writes
          # (ctx.captures[:k] = v) into the parse's capture state,
          # where backtracking scopes discard them on branch failure.
          [result, ctx.captures]
        end

        private

        # The worker guard every registry API shares (#731): the guard
        # runs BEFORE any FFI call or registry read, so a non-main Ractor
        # gets one clear `UnsupportedGrammar` and never a half-performed
        # mutation followed by `Ractor::IsolationError`.
        def ensure_main_ractor!
          return if Parsanol::RactorSupport.main_ractor?

          raise Parsanol::Native::UnsupportedGrammar,
                "dynamic atoms are not supported in non-main Ractors: " \
                "callbacks are registered, inspected and cleared on the " \
                "main Ractor only"
        end
      end
    end

    # Context object passed to dynamic callbacks
    #
    # Provides access to the parsing context including input string,
    # current position, and captured values. Capture READS see state
    # set before the dynamic atom (capture atoms and earlier blocks'
    # writes). Capture WRITES (ctx.captures[:k] = v) propagate into
    # the parse's capture state and are visible to later blocks —
    # and are discarded with the enclosing branch when backtracking
    # fails it (parsanol-ruby#80).
    #
    # @example
    #   dynamic { |ctx|
    #     if ctx[:mode] == 'strict'
    #       str('strict_value')
    #     else
    #       str('relaxed_value')
    #     end
    #   }
    #
    class DynamicContext
      # @return [String] The full input string being parsed
      attr_reader :input

      # @return [Integer] Current byte position in the input
      attr_reader :pos

      # @return [Hash<Symbol, String>] Captured values
      attr_reader :captures

      def initialize(input, pos, captures)
        @input = input
        @pos = pos
        @captures = captures.transform_keys(&:to_sym)
      end

      # Get a captured value by name
      #
      # @param name [Symbol, String] The capture name
      # @return [String, nil] The captured value or nil
      #
      def [](name)
        @captures[name.to_sym]
      end

      # Check if a capture exists
      #
      # @param name [Symbol, String] The capture name
      # @return [Boolean] True if the capture exists
      #
      def key?(name)
        @captures.key?(name.to_sym)
      end
      alias has_key? key?

      # Get the remaining input from the current position
      #
      # @return [String] The remaining input
      #
      def remaining
        @input[@pos..] || ""
      end

      # Check if at end of input
      #
      # @return [Boolean] True if at end
      #
      def eos?
        @pos >= @input.length
      end
      alias at_end? eos?

      # Get a slice of the input
      #
      # @param start [Integer] Start position (relative to current pos if negative)
      # @param length [Integer, nil] Length of slice (nil = to end)
      # @return [String] The sliced input
      #
      def slice(start, length = nil)
        if length
          @input[@pos + start, length]
        else
          @input[(@pos + start)..]
        end
      end
    end
  end
end
