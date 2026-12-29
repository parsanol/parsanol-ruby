# frozen_string_literal: true

module Parsanol
  module Native
    # Rust engine for runtimes that cannot load C-API extensions
    # (JRuby, TruffleRuby, or an MRI whose platform gem is absent and
    # cannot build one). Binds the parsanol cdylib's C ABI through the
    # `ffi` gem: grammars register once into Rust-side handles keyed by
    # serialized structure; results cross the boundary as flat-u64 batch
    # arrays decoded by the same BatchDecoder used elsewhere.
    module Ffi
      class Error < StandardError
      end

      class << self
        # The ffi tier's state is Context information: this Ractor's
        # Context (availability, the bound library, the reusable parse
        # buffer, the registered grammar handles).
        def state
          Parsanol::Context.current.ffi_state
        end

        def available?
          st = state
          return st[:available] unless st[:available].nil?

          st[:available] = begin
            require "ffi"
            lib = locate_library
            lib && bind_library(lib, st)
          rescue LoadError, StandardError
            false
          end
        end

        # Registers (once, cached) and parses. +grammar+ is a grammar
        # atom or a pre-serialized JSON string. Mirrors Native.parse's
        # contract, including the single reporter-pass fallback to the
        # pure-Ruby engine for parslet-compatible failure errors.
        def parse(grammar, input)
          st = state
          unless available? && st[:binding]
            raise Error, "parsanol FFI library not available"
          end

          if grammar.is_a?(String)
            json = grammar
            atom = nil
          else
            json = ::Parsanol::Native::Parser.serialize_grammar(grammar)
            atom = grammar
          end
          handle = st[:handles][json]
          if handle
            # Refresh recency: reinsertion moves the entry to the end,
            # so churn cannot evict a hot grammar's handle.
            st[:handles][json] = st[:handles].delete(json)
          else
            handle = st[:binding].c_register(json)
            raise Error, "grammar registration failed" if handle.zero?

            st[:handles][json] = handle
            trim_handles(st)
          end

          written = parse_into(st, handle, input)
          if written.positive?
            return ::Parsanol::Native::BatchDecoder.decode_and_flatten(
              st[:buffer].read_array_of_uint64(written), input, ::Parsanol::Slice
            )
          end

          message = failure_message(st)
          if atom
            return ::Parsanol::Native.raise_native_parse_error(
              RuntimeError.new(message), atom, input
            )
          end

          raise Error, "parse failed: #{message}"
        end

        # ---- Handle API (ruby#775) -------------------------------------
        #
        # The MRI extension defines _register_grammar, _release_grammar,
        # _parse_handle and _parse_handle_with_compatibility on
        # Parsanol::Native. When the prebuilt extension does not load
        # (JRuby/TruffleRuby, or a Ruby newer than the built binaries)
        # native.rb binds those names to the methods below, so the handle
        # API's callers — Parser.grammar_handle, the PARG engine path,
        # asciichem — run on the cdylib instead of raising NoMethodError
        # from a half-supported tier.
        #
        # The handles are the C ABI's: parsanol_c_register / c_release /
        # c_parse_len on the process-wide Rust handle map, so a handle
        # registered on one Ractor parses from any other.

        # The exact message parsanol_c_parse_len reports for a handle the
        # Rust map does not hold (the extension raises ArgumentError
        # there, which Native.parse's handle path uses to re-register).
        UNKNOWN_HANDLE_ERROR = "unknown grammar handle"

        # Register a grammar JSON string; returns the handle (Integer).
        # Mirrors the extension's _register_grammar (ArgumentError on an
        # invalid grammar JSON).
        def register_grammar(grammar_json)
          binding = require_binding!(state)
          handle = binding.c_register(grammar_json)
          if handle.zero?
            detail = binding.c_last_error.to_s
            raise ArgumentError, detail.empty? ? "grammar registration failed" : detail
          end

          handle
        end

        # Release a handle registered by register_grammar.
        def release_grammar(handle) # rubocop:disable Naming/PredicateMethod -- mirrors the extension's boolean return
          st = state
          return false unless available? && st[:binding]

          st[:binding].c_release(handle)
          true
        end

        # Parse by handle, returning the transformed tree — the same
        # contract as the extension's _parse_handle (which builds Ruby
        # objects directly). Raises ArgumentError for a handle the Rust
        # map does not hold (matching the extension's unknown-handle
        # error) and RuntimeError carrying the deepest-failure wire on a
        # refusal.
        def parse_handle(handle, input)
          st = state
          binding = require_binding!(st)

          written = parse_into(st, handle, input)
          if written.positive?
            return ::Parsanol::Native::BatchDecoder.decode_and_flatten(
              st[:buffer].read_array_of_uint64(written), input, ::Parsanol::Slice
            )
          end

          if binding.c_last_error.to_s == UNKNOWN_HANDLE_ERROR
            raise ArgumentError, "#{UNKNOWN_HANDLE_ERROR}: #{handle}"
          end

          raise failure_message(st)
        end

        # The extension's 4-argument parse entry. The ffi tier runs the
        # strict portable walker only: "parslet" compatibility (a
        # separate native layout) is refused, and the diagnostics
        # storage policy has no effect on the portable walker (the
        # observable output is identical).
        def parse_handle_with_compatibility(handle, input, compatibility, diagnostics_policy)
          unless %w[strict parslet].include?(compatibility)
            raise ArgumentError, "unknown parsing compatibility: #{compatibility}"
          end
          unless %w[legacy pending].include?(diagnostics_policy)
            raise ArgumentError, "unknown diagnostics policy: #{diagnostics_policy}"
          end
          if compatibility == "parslet"
            raise NotImplementedError,
                  "the ffi tier supports strict parsing only " \
                  "(parslet compatibility requires the MRI extension)"
          end

          parse_handle(handle, input)
        end

        private

        # Bind the cdylib in this Ractor's Context (idempotent) and
        # return the binding module; raises Error when neither the ffi
        # gem nor a parsanol cdylib is present.
        def require_binding!(ffi_state)
          binding = (available? && ffi_state[:binding]) || nil
          raise Error, "parsanol FFI library not available" unless binding

          binding
        end

        # The deepest-failure wire when the cdylib carries it (ruby#752):
        # the same "Failed to match: expected ...\n@@parsanol_pos:N
        # \n@@parsanol_diag:{...}" message the Ruby extension raises, which
        # raise_native_parse_error turns into the deepest cause. A cdylib
        # built before the symbol falls back to the plain last error.
        def failure_message(state)
          binding = state[:binding]
          if binding.respond_to?(:c_last_failure)
            detailed = binding.c_last_failure.to_s
            return detailed unless detailed.empty?
          end
          binding.c_last_error.to_s
        end

        # FIFO cap with recency refresh, mirroring Parser::CACHE_LIMIT.
        # Without it, every grammar ever parsed kept its Rust-side
        # HandleEntry (parsed Grammar + engine state) forever, and the
        # map keys are full grammar JSON strings. Evicted handles are
        # released through c_release; a later miss re-registers.
        def trim_handles(state)
          while state[:handles].size > ::Parsanol::Native::Parser::CACHE_LIMIT
            json, handle = state[:handles].first
            state[:handles].delete(json)
            state[:binding].c_release(handle)
          end
        end

        # Search order: explicit override, gem-vendored cdylib next to
        # this file, then the system linker path.
        def locate_library
          candidates = []
          env = ENV.fetch("PARSANOL_FFI_LIB", nil)
          candidates << env if env && !env.empty?
          here = File.dirname(__FILE__)
          %w[libparsanol.dylib libparsanol.so parsanol.dll].each do |name|
            path = File.expand_path(name, here)
            candidates << path if File.file?(path)
          end
          candidates << "parsanol"
          candidates.each do |cand|
            return cand if File.file?(cand)

            begin
              FFI::DynamicLibrary.open(cand, FFI::DynamicLibrary::RTLD_NOW)
              return cand
            rescue StandardError
              next
            end
          end
          nil
        end

        def bind_library(path, state) # rubocop:disable Naming/PredicateMethod -- binds and reports success
          binding_mod = Parsanol::RactorSupport.main_ractor? ? bind_on_main(path) : @binding
          return false unless binding_mod

          state[:binding] = binding_mod
          state[:buffer] = nil
          true
        end

        # Build the binding once on the MAIN Ractor and hand the same
        # module to every Context (a Module is shareable read-only).
        # FFI::Library attaches functions by writing module ivars — a
        # main-Ractor privilege: a worker's Module.new + attach_function
        # raises Ractor::IsolationError (ruby#775). Calling the attached
        # functions from any Ractor is safe; each call copies its args.
        def bind_on_main(path)
          return @binding if @binding

          binding_mod = Module.new do
            extend FFI::Library

            ffi_lib path
            attach_function :c_register, :parsanol_c_register,
                            %i[string], :uint64
            # Explicit-length entry point: interior NULs stay intact. The
            # input crosses as a raw buffer (:string rejects NUL bytes by
            # design); a cdylib without the symbol is stale relative to
            # this binding and fails availability loudly (pure-Ruby
            # fallback) instead of silently truncating at NULs.
            attach_function :c_parse_len, :parsanol_c_parse_len,
                            %i[uint64 buffer_in size_t pointer size_t], :long_long
            attach_function :c_last_error, :parsanol_c_last_error,
                            [], :string
            # Optional (ruby#752): the native-format failure message with
            # position and structured diagnostics. Absent from cdylibs
            # built before the symbol; failure_message falls back to
            # c_last_error then.
            begin
              attach_function :c_last_failure, :parsanol_c_last_failure,
                              [], :string
            rescue FFI::NotFoundError
              nil
            end
            attach_function :c_release, :parsanol_c_release,
                            %i[uint64], :void
            # Optional (parsanol-ruby#790): join the main thread's reusable
            # parser worker at exit. Absent from cdylibs built before the
            # symbol.
            begin
              attach_function :c_shutdown_parser_worker,
                              :parsanol_c_shutdown_parser_worker, [], :void
            rescue FFI::NotFoundError
              nil
            end
          end
          # Probe the symbols now so a mismatched library fails loudly
          # at availability time, not at first parse. c_release(0) is a
          # no-op (unknown handle), so the probe has no side effect.
          binding_mod.c_last_error
          binding_mod.c_release(0)
          # parsanol-ruby#790: the portable parse dispatch runs on a
          # per-thread Rust worker; on Windows its thread-local destructor
          # races the DLL unload at teardown (parsanol-rs#1106). A Ruby end
          # proc joins the main thread's worker while the loader lock is
          # free — the thread that parses in the gem's smokes.
          if binding_mod.respond_to?(:c_shutdown_parser_worker)
            at_exit { binding_mod.c_shutdown_parser_worker }
          end
          @binding = binding_mod
        end

        # Two-call buffer protocol: cap=0 asks for the needed size, then
        # the batch lands in a persistent buffer that only grows —
        # steady-state parses allocate nothing. The explicit-length call
        # keeps interior NULs intact.
        def parse_into(state, handle, input)
          binding = state[:binding]
          needed = binding.c_parse_len(handle, input, input.bytesize, nil, 0)
          return needed unless needed.negative?

          cap = -needed
          if state[:buffer].nil? || state[:buffer].total < cap * 8
            state[:buffer]&.free
            state[:buffer] = FFI::MemoryPointer.new(:uint64, cap * 2)
          end
          binding.c_parse_len(handle, input, input.bytesize, state[:buffer], cap)
        end
      end
    end
  end
end
