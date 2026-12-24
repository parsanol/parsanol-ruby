# frozen_string_literal: true

module Parsanol
  # THE Context — the mutable half of the Ractor architecture law
  # (owner directive 2026-12-23):
  #
  # - **GLOBAL READ-ONLY content is shared.** Tables, registries,
  #   compiled regexes and the other load-time constants are built once
  #   at load, frozen (Ractor.make_shareable) and read from every Ractor.
  #
  # - **CONTEXT information is not shared.** Caches, handles,
  #   availability flags, memo tables — everything the library writes
  #   while it runs — belongs to a Context owned by the Ractor (and
  #   Fiber) doing the work. A Context crosses a Ractor boundary only
  #   when that is explicitly useful AND safe (shareable + frozen); by
  #   default it never does.
  #
  # `Context.current` is the Context of the running Ractor:
  # Thread.current[] is isolated per Ractor and per Fiber, so every
  # Ractor gets its own Context by construction and no mutable state
  # leaks across a Ractor boundary. (The tree-transformation bindings
  # context lives at `Parsanol::Transform::Context`.)
  class Context
    class << self
      # The Context of the running Ractor / Thread / Fiber.
      def current
        Thread.current[:parsanol_context] ||= new
      end
    end

    # The native parser's grammar caches: the identity-keyed
    # structure-hash memo, structure-hash => serialized grammar JSON and
    # structure-hash => Rust-side handle.
    def parser_caches
      @parser_caches ||= {
        grammar_hash: {}.compare_by_identity,
        grammar: {},
        handle: {},
      }
    end

    # The transformer / event-player symbol interning cache.
    def symbol_cache
      @symbol_cache ||= {}
    end

    # The Ruby VM's compiled-program caches (identity- and hash-keyed,
    # FIFO-capped) plus the last compile-prone mark.
    def vm_caches
      @vm_caches ||= {
        programs: {}.compare_by_identity,
        programs_by_hash: {},
        heavy: {}.compare_by_identity,
        heavy_by_hash: {},
        last_compile_prone: nil,
      }
    end

    # Native availability state (`extension_loaded?` / `available?`).
    def availability
      @availability ||= {}
    end

    # The ffi tier's state: availability, the bound library module, the
    # reusable parse buffer and the registered grammar handles.
    def ffi_state
      @ffi_state ||= { available: nil, binding: nil, buffer: nil, handles: {} }
    end

    # The batch decoder's decode state.
    def batch_decoder_state
      @batch_decoder_state ||= {}
    end

    # Preprocess operations registered through `Preprocess.register`:
    # per Ractor, because a Proc cannot cross the Ractor boundary (the
    # built-in vocabulary is global read-only and shared).
    def preprocess_operations
      @preprocess_operations ||= {}
    end

    # ZeroCopy output-type mappings declared inside THIS Ractor; the
    # main-Ractor declarations ride the parser class, shareable.
    def zero_copy_output_types
      @zero_copy_output_types ||= {}.compare_by_identity
    end

    # One-shot warnings ("parsing with the Ruby engine because ...").
    def unsupported_warnings
      @unsupported_warnings ||= {}
    end

    # Native-expressibility verdicts, keyed by grammar identity.
    def native_expressible
      @native_expressible ||= {}.compare_by_identity
    end

    # FIRST sets, keyed by atom identity: a pure function of the (global
    # read-only) atom, computed and remembered per Ractor.
    def first_sets
      @first_sets ||= {}.compare_by_identity
    end

    # Per-artifact derived state (the rebuilt compiler, compiled atom
    # graphs, capture paths, table rows, stored grammar JSON), keyed by
    # artifact identity: an artifact's envelope is global read-only, what
    # the runtime derives from it is Context information — each Ractor
    # derives its own, and a shareable (frozen) artifact never takes an
    # instance-variable write. Weak-keyed where the runtime has WeakKeyMap
    # (Ruby >= 3.3) so a dead artifact's entry goes with it.
    def artifact_state
      @artifact_state ||= if defined?(::ObjectSpace::WeakKeyMap)
                            ::ObjectSpace::WeakKeyMap.new
                          else
                            {}.compare_by_identity
                          end
    end

    # Parser.skip declarations made inside THIS Ractor, keyed by the
    # parser class: a non-main Ractor may not write a class instance
    # variable (Ractor::IsolationError), so the declaration lands here
    # (ruby#718).
    def parser_skip_settings
      @parser_skip_settings ||= {}.compare_by_identity
    end

    # Transform class-level rules (Transform.rule / inherited) declared
    # inside THIS Ractor, keyed by the transform class (ruby#718).
    def transform_class_rules
      @transform_class_rules ||= {}.compare_by_identity
    end

    # Per-class optimize_rules! flags set inside THIS Ractor (ruby#718).
    def class_optimize_rules
      @class_optimize_rules ||= {}.compare_by_identity
    end

    # A worker's own overrides of the process-wide configuration knobs
    # (`VM.trace_destination`, `Artifact.verify_json_with_engine`): a
    # non-main Ractor may not write a class instance variable, so its
    # setting lands here (ruby#721). nil = the main-Ractor value applies.
    attr_accessor :vm_trace_destination, :artifact_verify_json_with_engine

    # A generic named bag — the storage behind `RactorSupport.fetch`
    # (named accessors above are the preferred form).
    def bag(key)
      @bags ||= {}
      @bags[key] ||= yield
    end
  end
end
