# frozen_string_literal: true

require "digest/md5"

module Parsanol
  module Native
    # Core parsing functionality using Rust native extension
    module Parser
      # Cap for the grammar-keyed caches. The handle cache pins a
      # Rust-side HandleEntry (parsed Grammar + compiled program) per
      # live entry — without the cap, every grammar ever registered
      # accumulates on both sides of the FFI boundary. 32 mirrors
      # VM::PROGRAM_CACHE_LIMIT; eviction re-registers on demand (the
      # Rust artifact cache short-circuits the re-compile).
      CACHE_LIMIT = 32

      # Default {.published_handles} before the main Ractor has published
      # anything (see #publish_handles!).
      EMPTY_PUBLISHED_HANDLES = {}.freeze

      # An immutable, shareable view of the MAIN Ractor's handle table:
      # structure hash => handle. Readable from every Ractor (a module
      # ivar holding a frozen shareable Hash may be read from a worker;
      # writing it may not). A worker that finds its grammar here reuses
      # the main Ractor's handle instead of registering a private copy:
      # the Rust handle map is process-wide, so main's handle is valid in
      # any Ractor. Without this, every Ractor that parsed a main-known
      # grammar registered its own handle, which nothing could release
      # when the Ractor died (ruby#724 — Ractor churn grew monotonically).
      # Only shareable keys (the strict structure hash) are published; the
      # legacy / artifact keys reference atoms and stay Ractor-local.

      # Identity-keyed memo: root atom object => structure hash. Keyed
      # by the OBJECT, not object_id — a recycled id must never return a
      # dead grammar's hash for a new grammar (through grammar_cache /
      # handle_cache that would alias the new grammar to the old
      # grammar's serialized JSON and Rust handle: a silent wrong
      # native parse).
      #
      # The caches are Context information (the Ractor law) — nothing
      # mutable is shared across Ractors and no module instance variable
      # is ever written from a non-main Ractor. The structure-hash and
      # JSON memos are per Fiber (`Context.current`); the HANDLE table is
      # Ractor-wide (`Context.ractor_local`), because it owns a
      # process-wide resource that a per-Fiber table leaked (ruby#724).

      class << self
        # This Fiber's grammar caches (identity-keyed structure-hash
        # memo, serialized grammars).
        def local_caches
          Parsanol::Context.current.parser_caches
        end

        # Identity-keyed memo: root atom object => structure hash.
        def grammar_hash_cache
          local_caches[:grammar_hash]
        end

        # structure-hash => serialized grammar JSON.
        def grammar_cache
          local_caches[:grammar]
        end

        # structure-hash => Rust-side grammar handle. Keyed by content so a
        # recycled object_id can never alias a different grammar.
        #
        # Interned for the whole Ractor, not per Fiber: 300 fibers
        # parsing one grammar share ONE handle instead of registering
        # 300 (ruby#724 — that leak grew RSS ~21 MB and no other Context
        # could release what a dead Fiber's table held). The table is
        # released by {#trim_caches}, {#clear_cache}, {#release_handles!}
        # and by the Ractor-wide Context's finalizer when that Context
        # dies. A handle evicted here while another Fiber holds it
        # self-heals: the `rescue ArgumentError` paths in Native.parse
        # re-register.
        def handle_cache
          Parsanol::Context.ractor_local.handle_registry
        end

        # Handles on loan from {#published_handles} (ruby#764): key =>
        # handle. Released only by the main Ractor; every release path here
        # and the Context's finalizer skip them.
        def borrowed_handles
          Parsanol::Context.ractor_local.borrowed_handles
        end

        # Keys whose borrowed published handle was found dead Rust-side
        # (ruby#764): grammar_handle skips the shared lookup for them and
        # registers a private handle instead.
        def dead_shared_keys
          Parsanol::Context.ractor_local.dead_shared_keys
        end

        def published_handles
          @published_handles || EMPTY_PUBLISHED_HANDLES
        end

        # Rebuild and publish {#published_handles}. Main Ractor only:
        # a worker may not write a module ivar, and only the main
        # Ractor's table is the interning authority.
        def publish_handles!
          return unless Parsanol::RactorSupport.main_ractor?

          snapshot = {}
          handle_cache.each do |key, handle|
            next unless handle.is_a?(Integer)
            next unless key.is_a?(String) || key.is_a?(Symbol)

            snapshot[key] = handle
          end
          @published_handles = Parsanol::RactorSupport.shareable_value(snapshot)
        end

        # Availability memo, per Ractor's Context.
        def availability_state
          Parsanol::Context.current.availability
        end

        def available?
          state = availability_state
          return state[:available] if state.key?(:available)

          state[:ext_loaded] = probe_extension_loaded
          state[:available] = state[:ext_loaded] || Ffi.available?
        end

        # True when the MRI C-API extension is loaded; false when the
        # engine runs through the ffi-gem cdylib tier instead.
        def extension_loaded?
          state = availability_state
          return state[:ext_loaded] ? true : false if state.key?(:ext_loaded)

          state[:ext_loaded] = probe_extension_loaded
          state[:ext_loaded] ? true : false
        end

        # Load (if needed) and report whether the MRI C-API extension is
        # available. The require is idempotent; the per-Ractor memo lives
        # in #availability_state.
        def probe_extension_loaded
          # The extension's definitions are on Native once loaded (normally on
          # the main Ractor); avoid requiring from a non-main Ractor, where
          # RubyGems' activation monitor is not shareable on older Rubies.
          return Parsanol::Native.is_available if Parsanol::Native.respond_to?(:is_available)

          # Try versioned path first (released gem), then non-versioned (local dev)
          ruby_version = RUBY_VERSION.split(".").take(2).join(".")
          begin
            require "parsanol/#{ruby_version}/parsanol_native"
          rescue LoadError => e
            begin
              require "parsanol/parsanol_native"
            rescue LoadError => fallback_error
              record_extension_load_error(e, fallback_error)
              return false
            end
          end
          Parsanol::Native.is_available
        rescue LoadError => e
          availability_state[:ext_load_error] =
            "#{e.class}: #{e.message}"
          false
        rescue StandardError => e
          raise unless defined?(Ractor::IsolationError) &&
            e.is_a?(Ractor::IsolationError)

          false
        end

        # Parse input with a Ruby grammar, returning clean AST.
        #
        # @param grammar [Parsanol::Atoms::Base] Ruby grammar or JSON string
        # @param input [String] Input string to parse
        def parse(grammar, input, **)
          # Delegate to Parsanol::Native.parse for consistency
          Parsanol::Native.parse(grammar, input, **)
        end

        # Parse input with a Ruby grammar, returning the parslet-shaped
        # AST as a flat event stream [[events], [strings]] — one FFI
        # return, no per-node Ruby objects. Replay with EventPlayer or
        # consume the opcodes directly.
        #
        # @param grammar [Parsanol::Atoms::Base] Ruby grammar definition
        # @param input [String] Input string to parse
        # @return [Array<Array<Integer>, Array<String>>]
        def parse_events(grammar, input)
          unless Native.respond_to?(:_parse_handle_events)
            raise NotImplementedError,
                  "event-stream parsing requires the MRI extension " \
                  "(the ffi tier parses to a decoded tree only)"
          end

          handle = grammar_handle(grammar)
          blob, strings = Native._parse_handle_events(handle, input)
          [blob.unpack("q*"), strings]
        end

        # Serialize a Ruby grammar to JSON (cached).
        def serialize_grammar(root_atom, include_rule_names: true)
          grammar_json(root_atom, include_rule_names: include_rule_names)
        end

        # Resolve a Rust-side handle for the grammar, registering it once.
        # Per-call cost is the memoized structure-hash lookup plus one Hash
        # access — no JSON marshal, no re-hash inside Rust.
        # diagnostics_policy: the failure-diagnostics storage policy
        # (ruby#520) — plain data on the handle (see diagnostics_handle).
        # A cached handle keeps its first policy; the caller's choice
        # re-applies on every return.
        def grammar_handle(root_atom, compatibility: :strict, diagnostics_policy: :legacy)
          unless %i[legacy pending].include?(diagnostics_policy)
            raise ArgumentError, "diagnostics policy must be :legacy or :pending"
          end

          root_atom = root_atom.root if root_atom.is_a?(::Parsanol::Parser)
          legacy = compatibility == :parslet
          # Legacy decisions depend on the exact shared-node graph. The
          # strict structure hash deliberately omits repeated-node targets.
          # Retaining the root in this bounded key also prevents id recycling.
          cache_key = legacy ? [:parslet, root_atom] : grammar_cache_key(root_atom)
          handle = handle_cache[cache_key]
          if handle
            # Refresh recency: reinsertion moves the entry to the end,
            # so churn cannot evict a hot grammar's handle.
            handle_cache[cache_key] = handle_cache.delete(cache_key)
            apply_diagnostics_policy(handle, diagnostics_policy)
            return handle
          end

          # A grammar the main Ractor already registered: reuse its
          # handle (valid in this Ractor — the Rust map is process-wide)
          # instead of registering a private copy the Ractor's death
          # would strand (ruby#724). The handle is on loan: recorded in
          # borrowed_handles so no release path here frees the main
          # Ractor's entry (ruby#764), and skipped for good when a
          # borrowed handle turns out dead Rust-side (dead_shared_keys).
          shared = (published_handles[cache_key] unless legacy || dead_shared_keys.key?(cache_key))
          if shared
            handle_cache[cache_key] = shared
            borrowed_handles[cache_key] = shared
            apply_diagnostics_policy(shared, diagnostics_policy)
            return shared
          end

          json = legacy ? GrammarSerializer.serialize(root_atom, preserve_identity: true) : grammar_json(root_atom)
          handle = Native._register_grammar(json)
          apply_diagnostics_policy(handle, diagnostics_policy)
          handle_cache[cache_key] = handle
          borrowed_handles.delete(cache_key)
          dead_shared_keys.delete(cache_key)
          trim_caches
          publish_handles!
          handle
        end

        # The handle for the per-reference layout, the one Parslet
        # compatibility used before it serialized each atom once. A shared
        # wire atom shares one memo entry, so a reference that replays a
        # successful prefix never re-runs the body; the speculative
        # failures of that first run are dropped with its success, and the
        # deepest position left in the failure is shallower than before.
        # The per-reference layout is kept to recover that position only.
        # nil when both layouts are the same and a second run would only
        # repeat the first.
        # policy: the failure-diagnostics storage policy (ruby#520) —
        # :legacy (the default; ordered live buffers) or :pending
        # (rs#498 v2: note-ordered inline labels, hash-first dedup,
        # parse-end materialization; observable output identical, the
        # successful-parse allocation drops). Plain data on the handle:
        # parser-local per construction, no shared-state implications
        # (Ractor-safe).
        def diagnostics_handle(root_atom, policy: :legacy)
          unless %i[legacy pending].include?(policy)
            raise ArgumentError, "diagnostics policy must be :legacy or :pending"
          end

          root_atom = root_atom.root if root_atom.is_a?(::Parsanol::Parser)
          cache_key = [:parslet_diagnostics, root_atom]
          if handle_cache.key?(cache_key)
            handle = handle_cache.delete(cache_key)
            handle_cache[cache_key] = handle
            apply_diagnostics_policy(handle, policy) if handle
            return handle || nil
          end

          # The shared layout numbers atoms in another order, so the
          # layouts are compared by size: the per-reference layout only
          # ever adds copies.
          json = GrammarSerializer.serialize(root_atom)
          shared = GrammarSerializer.serialize(root_atom, preserve_identity: true)
          same = JSON.parse(json)["atoms"].size == JSON.parse(shared)["atoms"].size
          handle = same ? false : Native._register_grammar(json)
          handle_cache[cache_key] = handle
          trim_caches
          publish_handles!
          apply_diagnostics_policy(handle, policy) if handle
          handle || nil
        end

        # The policy is selected AT PARSE TIME on the owner's FFI shape
        # (_parse_handle_with_compatibility carries the diagnostics
        # argument) — the handle carries no policy state, so this is a
        # no-op kept for the diagnostics_handle seam's symmetry.
        def apply_diagnostics_policy(handle, _policy)
          handle
        end

        # Drop a handle whose Rust-side entry no longer exists; the next
        # grammar_handle call re-registers.
        # Handle for a pre-serialized grammar (a sealed artifact's stored
        # entry grammar), cached under the caller's +key+ in the same
        # bounded handle_cache as atom grammars, so clear_cache and
        # trim_caches release it like any other handle.
        def json_handle(key, json)
          handle = handle_cache[key]
          if handle
            handle_cache[key] = handle_cache.delete(key)
            return handle
          end

          handle = Native._register_grammar(json)
          handle_cache[key] = handle
          trim_caches
          publish_handles!
          handle
        end

        def invalidate_handle(handle)
          handle_cache.each do |key, cached|
            next unless cached == handle

            borrowed_handles.delete(key)
            # A borrowed handle that died Rust-side: remember the key so
            # grammar_handle registers a private handle instead of
            # borrowing the same dead published handle again — a worker
            # cannot republish the snapshot (ruby#764).
            dead_shared_keys[key] = true if published_handles[key] == handle
          end
          handle_cache.reject! { |_key, cached| cached == handle }
          publish_handles!
        end

        def clear_cache
          borrowed = borrowed_handles
          handle_cache.each_value do |handle|
            next unless handle
            next if borrowed.value?(handle)

            Native._release_grammar(handle)
          end
          grammar_hash_cache.clear
          grammar_cache.clear
          handle_cache.clear
          borrowed_handles.clear
          dead_shared_keys.clear
          publish_handles!
        end

        # Release every Rust-side handle this Ractor registered and
        # forget their keys, leaving the Ruby-side memos alone. The
        # explicit release path for a worker that defined its own
        # grammars and is about to end: Ruby runs no finalizer for a dead
        # Ractor's objects, and its Context is gone with it (ruby#724),
        # so nothing else can reach these handles.
        #
        # A grammar borrowed from the main Ractor's published snapshot is
        # not affected: its handle belongs to main's table, stays published
        # for this Ractor to pick up again on the next parse, and is left
        # alone here (ruby#764).
        def release_handles!
          borrowed = borrowed_handles
          handle_cache.each_value do |handle|
            next unless handle.is_a?(Integer)
            next if borrowed.value?(handle)

            Native._release_grammar(handle)
          end
          handle_cache.clear
          borrowed_handles.clear
          release_session_handles!
          publish_handles!
          nil
        end

        # Release the parse-session handles THIS Ractor opened (VM and
        # walker incremental sessions). A session is owned by its Ractor
        # and never borrowed or published across Ractors
        # (parsanol-ruby#809), so a worker's cleanup cannot touch main's
        # sessions (ruby#764): the table is this Ractor's Context only.
        def release_session_handles!
          sessions = Parsanol::Context.ractor_local.session_handles
          sessions.each do |handle, kind|
            case kind
            when :vm then Native._vm_session_release(handle)
            when :walker then Native._incremental_release(handle)
            end
          rescue StandardError
            nil
          end
          sessions.clear
        end

        # Cache sizes, with the Rust-side handle count that matters.
        #
        # `hash_cache_size` / `grammar_cache_size` describe the running
        # Fiber's memos; `handle_cache_size` / `live_rust_handles`
        # describe the Ractor-wide handle table ({#handle_cache}), so a
        # fresh Fiber reports the handles its Ractor actually holds
        # instead of the 0 it reported while Rust held hundreds
        # (ruby#724). `live_rust_handles` excludes the non-handle
        # verdicts the table also carries (`diagnostics_handle` stores
        # +false+ for "no second layout").
        def cache_stats
          live = handle_cache.count { |_key, cached| cached.is_a?(Integer) }
          {
            hash_cache_size: grammar_hash_cache.size,
            grammar_cache_size: grammar_cache.size,
            handle_cache_size: handle_cache.size,
            live_rust_handles: live,
            handle_capacity: CACHE_LIMIT,
          }
        end

        # Public (rs#166): the VM program cache shares compiled
        # programs across fresh parser instances keyed on this —
        # the same disambiguator the grammar cache uses.
        def public_structure_hash(atom)
          grammar_structure_hash(atom)
        end

        # Shape a parse-session result to the Parslet-compatible tree
        # Native.parse returns: the MRI extension's session entries
        # return the raw Rust AST (AstTransformer flattens it, as for
        # _parse_handle), while the ffi tier's Ffi.vm_session_parse
        # already decodes and flattens the C ABI batch.
        def shape_session_tree(value, input)
          return value unless extension_loaded?

          Parsanol::Native::BatchDecoder.decode_and_flatten(
            value, input, Parsanol::Slice
          )
        end

        private

        # Keep the swallowed LoadError observable (ruby#775): the
        # reason rides this Context's availability state alongside the
        # probe verdicts (Native.native_load_error reads it too).
        def record_extension_load_error(versioned_error, fallback_error)
          availability_state[:ext_load_error] =
            Parsanol::Native.native_load_error_message(versioned_error, fallback_error)
        end

        def grammar_cache_key(root_atom)
          root_atom = root_atom.root if root_atom.is_a?(::Parsanol::Parser)
          cached = grammar_hash_cache[root_atom]
          return cached if cached

          hash = grammar_structure_hash(root_atom)
          grammar_hash_cache[root_atom] = hash
          grammar_hash_cache.shift while grammar_hash_cache.size > CACHE_LIMIT
          hash
        end

        def grammar_json(root_atom, include_rule_names: true)
          root_atom = root_atom.root if root_atom.is_a?(::Parsanol::Parser)
          unless include_rule_names
            return GrammarSerializer.serialize(root_atom, include_rule_names: false)
          end

          cache_key = grammar_cache_key(root_atom)
          json = grammar_cache[cache_key]
          return json if json

          json = GrammarSerializer.serialize(root_atom)
          grammar_cache[cache_key] = json
          json
        end

        # FIFO eviction past the cap; evicted handles are released
        # Rust-side so HandleEntries (Grammar + program) do not
        # accumulate. Re-registration on a later miss is cheap: the
        # Rust artifact cache reloads the compiled program. A borrowed
        # handle is only dropped, never released — it is the main
        # Ractor's (ruby#764).
        def trim_caches
          while handle_cache.size > CACHE_LIMIT
            key, handle = handle_cache.first
            handle_cache.delete(key)
            owned = borrowed_handles.delete(key).nil?
            grammar_cache.delete(key)
            Native._release_grammar(handle) if handle && owned
          end
          grammar_cache.shift while grammar_cache.size > CACHE_LIMIT
        end

        def grammar_structure_hash(atom)
          Digest::MD5.hexdigest(append_atom_structure(atom))
        end

        def append_atom_structure(atom, visited = {}.compare_by_identity, output = +"")
          if visited[atom]
            # An Entity's self-reference keeps its name in the
            # fingerprint, mirroring the non-visited branch (ruby#404).
            if atom.is_a?(Parsanol::Atoms::Entity)
              return output << "[:entity, " << atom.rule_name.to_s.inspect << ", [:cycle, " << atom.class.name.inspect << "]]"
            end

            return output << "[:cycle, " << atom.class.name.inspect << "]"
          end

          visited[atom] = true
          # PARG rule-name tags (parsanol-ruby#646) change the emitted
          # `rule_names` side table, so they belong in the cache
          # fingerprint (two same-shaped grammars with different rule
          # names must not share cached JSON).
          if !atom.is_a?(Parsanol::Atoms::Entity) &&
              atom.respond_to?(:diagnostic_rule_name) && atom.diagnostic_rule_name
            output << "[:rule_name, " << atom.diagnostic_rule_name.to_s.inspect << "]"
          end
          case atom
          when Parsanol::Atoms::Entity
            # The rule name belongs in the fingerprint (rs#404-class
            # collision): Entity is transparent in the serialized graph's
            # STRUCTURE only when the target is spelled out, but the JSON
            # keeps the Entity node itself — two webs whose Entities point
            # at different rules share a transparent fingerprint while
            # serializing differently, and the serializer cache then
            # serves one grammar's JSON for the other.
            output << "[:entity, " << atom.rule_name.to_s.inspect << ", "
            append_atom_structure(atom.parslet, visited, output) << "]"
          when Parsanol::Atoms::Str
            output << "[:str, " << atom.str.inspect << "]"
          when Parsanol::Atoms::Re
            output << "[:re, " << atom.match.inspect << "]"
          when Parsanol::Atoms::Sequence, Parsanol::Atoms::Alternative
            children = atom.is_a?(Parsanol::Atoms::Sequence) ? atom.parslets : atom.alternatives
            output << (atom.is_a?(Parsanol::Atoms::Sequence) ? "[:seq, [" : "[:alt, [")
            index = 0
            while index < children.length
              output << ", " unless index.zero?
              append_atom_structure(children[index], visited, output)
              index += 1
            end
            output << "]]"
          when Parsanol::Atoms::Repetition
            # The lazy flag (parsanol-ruby#641) is semantic: a greedy and a
            # lazy repetition of the same bounds must not share a
            # structure hash (they would share one cached grammar/VM
            # program and execute the wrong semantics).
            output << "[:rep, " << atom.min.inspect << ", " << atom.max.inspect
            output << ", :lazy" if atom.lazy
            output << ", "
            append_atom_structure(atom.parslet, visited, output) << "]"
          when Parsanol::Atoms::Named
            output << "[:named, " << atom.name.to_s.inspect << ", "
            append_atom_structure(atom.parslet, visited, output) << "]"
          when Parsanol::Atoms::Lookahead
            output << "[:lookahead, " << atom.positive.inspect << ", "
            append_atom_structure(atom.bound_parslet, visited, output) << "]"
          when Parsanol::Atoms::Constant
            # The inspected constant remains a string inside the fingerprint.
            output << "[:constant, " << atom.value.inspect.inspect << "]"
          when Parsanol::Atoms::Lookbehind
            output << "[:lookbehind, " << atom.count.inspect << ", " << atom.pattern.inspect << ", " << atom.positive.inspect << "]"
          when Parsanol::Atoms::WordBoundary
            output << "[:word_boundary, " << atom.positive.inspect << "]"
          when Parsanol::Atoms::Viable
            output << "[:viable]"
          when Parsanol::Atoms::Token
            # The PARG lexer token layer (rs#1105): the token type name
            # and the layer's rules/commands are semantic — two grammars
            # shaped alike must not share a cached grammar handle.
            output << "[:token, " << atom.name.to_s.inspect << "]"
          when Parsanol::Atoms::Tokens
            append_tokens_structure(atom, visited, output)
          # Capturing trivia must precede its Trivia and Ignored parents.
          when Parsanol::Atoms::TriviaCapture
            output << "[:trivia_capture, " << atom.capturers.to_a.sort.inspect << ", "
            append_atom_structure(atom.wrapped_atom, visited, output) << "]"
          when Parsanol::Atoms::Trivia
            output << "[:trivia, "
            append_atom_structure(atom.wrapped_atom, visited, output) << "]"
          when Parsanol::Atoms::Ignored
            output << "[:ignored, "
            append_atom_structure(atom.wrapped_atom, visited, output) << "]"
          # PARG state atoms: their slot/value/arm payload distinguishes
          # the wire JSON; without it every state-atom grammar shared one
          # structure hash and grammar_cache served a stale grammar
          # (parsanol-rs#1001).
          when Parsanol::Atoms::StateSet
            output << "[:state_set, " << atom.slot.to_s.inspect << ", " << atom.value.inspect << ", "
            if atom.atom
              append_atom_structure(atom.atom, visited, output)
            else
              output << "nil"
            end
            output << "]"
          when Parsanol::Atoms::StatePush
            output << "[:state_push, " << atom.slot.to_s.inspect << ", " << atom.value.inspect << ", "
            if atom.atom
              append_atom_structure(atom.atom, visited, output)
            else
              output << "nil"
            end
            output << "]"
          when Parsanol::Atoms::StatePop
            output << "[:state_pop, " << atom.slot.to_s.inspect << "]"
          when Parsanol::Atoms::StatePeek
            output << "[:state_peek, " << atom.slot.to_s.inspect << "]"
          when Parsanol::Atoms::StateShift
            output << "[:state_shift, " << atom.slot.to_s.inspect << "]"
          when Parsanol::Atoms::StateInc
            output << "[:state_inc, " << atom.slot.to_s.inspect << "]"
          when Parsanol::Atoms::StateDec
            output << "[:state_dec, " << atom.slot.to_s.inspect << "]"
          when Parsanol::Atoms::StateCount
            output << "[:state_count, " << atom.slot.to_s.inspect << ", " << atom.value.inspect << "]"
          when Parsanol::Atoms::StateCopy
            output << "[:state_copy, " << atom.src.to_s.inspect << ", " << atom.dst.to_s.inspect << "]"
          when Parsanol::Atoms::StateEq
            output << "[:state_eq, " << atom.slot.to_s.inspect << ", " << atom.value.inspect << "]"
          when Parsanol::Atoms::StateMatch
            output << "[:state_match, " << atom.slot.to_s.inspect << "]"
          when Parsanol::Atoms::StateSwitch
            output << "[:state_switch, " << atom.slot.to_s.inspect << ", "
            atom.arms.keys.map(&:to_s).sort.each do |match|
              rule = atom.arms[match] || atom.arms[match.to_sym]
              output << match.inspect << "=>" << rule.to_s.inspect << "=>"
              append_atom_structure(atom.resolve(rule.to_s), visited, output)
              output << ","
            end
            if atom.default
              output << "default=" << atom.default.to_s.inspect << "=>"
              append_atom_structure(atom.resolve(atom.default.to_s), visited, output)
            end
            output << "]"
          when Parsanol::Atoms::StateMapSet
            output << "[:state_map_set, " << atom.slot.to_s.inspect << ", " << atom.key.to_s.inspect << ", " << atom.value.inspect << ", "
            if atom.atom
              append_atom_structure(atom.atom, visited, output)
            else
              output << "nil"
            end
            output << "]"
          when Parsanol::Atoms::StateMapMatch
            output << "[:state_map_match, " << atom.slot.to_s.inspect << ", " << atom.key.to_s.inspect << "]"
          when Parsanol::Atoms::StateMapEq
            output << "[:state_map_eq, " << atom.slot.to_s.inspect << ", " << atom.key.to_s.inspect << ", " << atom.value.inspect << "]"
          when Parsanol::Atoms::StateSwitchCond
            output << "[:state_switch_cond, " << atom.slot.to_s.inspect << ", " << atom.key.to_s.inspect << ", "
            atom.arms.each do |arm|
              output << arm[:op].to_s.inspect << "," << arm[:kind].to_s.inspect << ","
              output << arm[:value].inspect << "=>" << arm[:rule].to_s.inspect << "=>"
              append_atom_structure(atom.resolve(arm[:rule].to_s), visited, output)
              output << ","
            end
            if atom.default
              output << "default=" << atom.default.to_s.inspect << "=>"
              append_atom_structure(atom.resolve(atom.default.to_s), visited, output)
            end
            output << "]"
          when Parsanol::Atoms::StateSeed
            output << "[:state_seed, " << atom.defaults.inspect << ", "
            append_atom_structure(atom.atom, visited, output) << "]"
          when Parsanol::Atoms::Scope
            output << "[:scope, "
            inner = begin
              atom.block.call
            rescue StandardError
              nil
            end
            if inner
              append_atom_structure(inner, visited, output)
            else
              output << "nil"
            end
            output << "]"
          else
            output << "[:unknown, " << atom.class.name.inspect << "]"
          end
        end

        # The Tokens wrapper's structure fingerprint (rs#1105): the default
        # mode, every mode's rules in declaration order (name, commands,
        # body atom), and the wrapped entry root, all included so distinct
        # token layers never share a cached grammar handle or VM program.
        def append_tokens_structure(atom, visited, output)
          layer = atom.layer
          output << "[:tokens, " << layer.default_mode.to_s.inspect << ", ["
          layer.modes.each_with_index do |mode, mode_index|
            output << ", " unless mode_index.zero?
            output << "[" << mode.name.to_s.inspect << ", ["
            mode.rules.each_with_index do |rule, rule_index|
              output << ", " unless rule_index.zero?
              commands = rule.commands.map { |command| [command.kind.to_s, command.arg.to_s] }
              output << "[" << rule.name.to_s.inspect << ", " << commands.inspect << ", "
              append_atom_structure(rule.atom, visited, output)
              output << "]"
            end
            output << "]]"
          end
          output << "], "
          append_atom_structure(atom.atom, visited, output) << "]"
        end
      end
    end
  end
end
