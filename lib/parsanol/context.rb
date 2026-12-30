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
  #
  # `Context.ractor_local` is the same law at Ractor width: one Context
  # for the whole Ractor, shared by its Fibers, never shared ACROSS
  # Ractors. It holds the one cache that owns a process-wide resource —
  # the Rust-side grammar handles (ruby#724), which must not multiply
  # per Fiber — and is bounded across Ractors by the main Ractor's
  # published handle snapshot and `Native::Parser.release_handles!`.
  class Context
    # Thread-variable key backing {.ractor_local}. Thread#thread_variable
    # is per Thread (so per Ractor) and NOT fiber-local, unlike Thread#[].
    RACTOR_LOCAL_KEY = :parsanol_ractor_context

    class << self
      # The Context of the running Ractor / Thread / Fiber.
      def current
        Thread.current[:parsanol_context] ||= new
      end

      # The Context of the running Ractor as a whole — shared by every
      # Fiber of its thread. Use it only for state that is (a) a pure
      # memo or an interned resource, so sharing cannot interleave a
      # mid-operation write, and (b) usefully Ractor-wide: a per-Fiber
      # copy of it multiplies an external resource per Fiber.
      def ractor_local
        thread = Thread.current
        thread.thread_variable_get(RACTOR_LOCAL_KEY) ||
          thread.thread_variable_set(RACTOR_LOCAL_KEY, new)
      end
    end

    # The Rust-side grammar handles registered by THIS Ractor:
    # structure-hash (or legacy / artifact) key => handle. Interned at
    # Ractor width on purpose (ruby#724) — a handle pins a Rust
    # HandleEntry (parsed Grammar + compiled program) that only an
    # explicit `_release_grammar` frees, so a per-Fiber table turned
    # fiber churn into Rust-side leakage (300 fibers, one grammar: 300
    # live handles, ~21 MB) and `cache_stats` into a lie. Released here
    # by trim, `Native::Parser.clear_cache`,
    # `Native::Parser.release_handles!` and by the finalizer below.
    #
    # A Ractor-wide table is still per Ractor: a worker that parses a
    # grammar the MAIN Ractor registered reuses main's handle instead of
    # registering a private copy (`Native::Parser.published_handles`),
    # which is what keeps Ractor churn bounded. Ruby runs no finalizer
    # for a dead Ractor's objects, so a grammar the worker itself
    # defined is released by {Native::Parser.release_handles!}, called
    # by the worker before it ends.
    def handle_registry
      @handle_registry ||= begin
        handles = {}
        HandleRelease.attach(self, handles, borrowed_handles)
        handles
      end
    end

    # Handles this Ractor holds on loan from the main Ractor's published
    # snapshot (ruby#764): key => handle. They live in the main Ractor's
    # table and are released by it alone — a worker's trim, clear,
    # release_handles! or finalizer must only drop its own entries.
    def borrowed_handles
      @borrowed_handles ||= {}
    end

    # Structure-hash keys whose borrowed published handle turned out dead
    # Rust-side (ruby#764). A worker cannot republish the snapshot, so the
    # key is remembered here and grammar_handle registers a private handle
    # instead of borrowing the dead one again.
    def dead_shared_keys
      @dead_shared_keys ||= {}
    end

    # Parse-session handles (VM and walker incremental sessions) this
    # Ractor opened: handle => :vm | :walker (parsanol-ruby#809). A
    # session is OWNED by the Ractor that created it and is never
    # published or borrowed across Ractors (the ruby#764 borrow rules):
    # {Native::Parser.release_handles!} in a worker frees only the
    # worker's own sessions, never main's.
    def session_handles
      @session_handles ||= {}
    end

    # Builds and attaches the handle-table release finalizer. Built in
    # THIS module's binding, never in the Context's own method body: a
    # finalizer that closes over the object it is attached to pins that
    # object forever, so it would never run. The proc holds the tables
    # alone (which is all it needs) plus this permanent module.
    #
    # Fires when the Context is collected while its Ractor still lives
    # (a Ractor that spawns Threads gives each thread its own
    # Ractor-wide Context). It does NOT fire for a dead Ractor — Ruby
    # skips a finalizer whose Proc belongs to a dead Ractor — which is
    # why the Ractor-death paths are the published snapshot and
    # `release_handles!`.
    module HandleRelease
      def self.attach(context, handles, borrowed)
        ObjectSpace.define_finalizer(context, proc do
          handles.each_value do |handle|
            next unless handle.is_a?(Integer)
            next if borrowed.value?(handle)

            ::Parsanol::Native._release_grammar(handle)
          rescue StandardError
            nil # a finalizer must never raise
          end
        end)
      end
    end

    # The native parser's grammar caches: the identity-keyed
    # structure-hash memo and structure-hash => serialized grammar JSON.
    # (The Rust-side handles those keys resolve to are Ractor-wide
    # content: {#handle_registry}.)
    def parser_caches
      @parser_caches ||= {
        grammar_hash: {}.compare_by_identity,
        grammar: {},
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

    # The grammar DSL's rule memo: parser instance => { rule name =>
    # Entity atom }, keyed by identity. A pure function of the rule
    # definition, so it is Context information like +first_sets+ — and
    # it must NOT live on the parser instance: `Ractor.make_shareable`
    # freezes the instance, and the old `@rule_cache ||=` write then
    # raised FrozenError on the first parse (ruby#728). Weak-keyed
    # where the runtime has WeakKeyMap (Ruby >= 3.3) so a dead
    # instance's memo goes with it instead of pinning the instance.
    def rule_cache
      @rule_cache ||= if defined?(::ObjectSpace::WeakKeyMap)
                        ::ObjectSpace::WeakKeyMap.new
                      else
                        {}.compare_by_identity
                      end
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
