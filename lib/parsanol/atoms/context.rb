# frozen_string_literal: true

module Parsanol
  module Atoms
    # Parsing context that coordinates memoization caching, error reporting,
    # and resource pooling. Created fresh for each parse operation.
    #
    # Key responsibilities:
    # - Packrat-style memoization (caching parse results by position+atom)
    # - Pluggable error reporting through reporter interface
    # - Object pooling for arrays and buffers to reduce GC pressure
    # - Adaptive caching based on input size
    #
    # @example Basic usage
    #   ctx = Context.new(reporter)
    #   result = ctx.try_with_cache(parser, source, true)
    #
    # Inspired by packrat parsing memoization and incremental parsing techniques.
    #
    class Context
      # Threshold for parser classes without a profiled entry below: recursive
      # parser-class grammars can need memoization even for tiny inputs.
      PARSER_DEFAULT_THRESHOLD = 0

      # Threshold for plain atom-level contexts (no parser class): memoization
      # only pays off past this input size, so small parses skip the overhead.
      DEFAULT_THRESHOLD = 1000

      # Per-parser cache size thresholds based on profiling different grammar types.
      PARSER_CACHE_LIMITS = {
        "JsonParser" => 10_000,      # JSON needs large inputs to benefit
        "JsonParsanolParser" => 10_000,
        "ErbParser" => 800,          # ERB benefits earlier
        "CalcParser" => 2000,        # Calculator has low repetition
        "SentenceParser" => 5000,    # Linear grammar, minimal benefit
      }.freeze

      # Number of observed backtrack events before packrat caching engages.
      BACKTRACK_ACTIVATION_LIMIT = 64

      # Creates a new parsing context.
      #
      # @param error_reporter [#err, #err_at] error reporter instance
      # @param interval_cache: [Boolean] enable GPeg-style interval caching
      # @param adaptive_cache_threshold: [Integer, nil] minimum input size for caching
      # @param parser_class: [Class, nil] parser class for threshold selection
      # @param compatibility: [Symbol] :strict or opt-in :parslet. Legacy
      #   decisions use eager, parse-lifetime memo entries; mutable capture
      #   and dynamic evaluations still retain their cache barriers.
      #
      def initialize(error_reporter = Parsanol::ErrorReporter::Tree.new,
                     interval_cache: false,
                     adaptive_cache_threshold: nil,
                     parser_class: nil,
                     compatibility: :strict,
                     initial_rule: nil)
        unless %i[strict parslet].include?(compatibility)
          raise ArgumentError, "Unknown compatibility policy: #{compatibility}"
        end

        @parslet_compatibility = compatibility == :parslet
        if @parslet_compatibility && interval_cache
          raise NotImplementedError, "Parslet compatibility does not yet support interval caching"
        end

        # Rule-path tracking (parsanol-ruby#646): the active rule names,
        # outermost-first. Only maintained while a reporter is attached
        # (the error-reporting pass); the fast no-reporter pass skips it.
        @rule_stack = initial_rule ? [initial_rule.to_s] : []

        # Core memoization cache: position -> { atom_id -> [result, advance] }
        # Auto-vivifying sub-hashes: a probe-phase position can reach the
        # active-path lookup before any entry exists at that position
        # (parsanol-ruby#122 — NoMethodError on nil under fresh positions).
        @memo = Hash.new { |hash, pos| hash[pos] = {} }

        # Error reporting delegate
        @reporter = error_reporter

        # Capture scope for variable bindings
        @captures = Parsanol::Scope.new

        # Cache eviction state
        @furthest_pos = 0

        # Injected-trivia depth: while positive, reported causes are
        # marked trivia and never surface in diagnostics.
        @trivia_depth = 0
        # Captured trivia channel (parsanol-ruby#152): when the grammar
        # declares `skip ... capture:`, matched trivia units land here
        # and the NEXT successful Named capture attaches (and drains)
        # them under `comments:`.
        @pending_trivia = []

        # Recovery journal (TODO.sota/1): non-nil only in recovery
        # re-parses; Named captures append to the shared array.
        @recovery_journal = Parsanol::Recovery.journal if Parsanol::Recovery.journaling?
        @evict_threshold = 200
        @evict_counter = 0
        @evict_interval = 100

        # Object pools for reducing allocations
        @array_pool = Parsanol::Pools::ArrayPool.new(size: 10_000, preallocate: false)
        @buffer_pool = Parsanol::Pools::BufferPool.new(pool_size: 100)

        # Optional GPeg-style interval caching
        @use_intervals = interval_cache
        if @use_intervals
          require "parsanol/interval_tree"
          require "parsanol/edit_tracker"
          @interval_trees = Hash.new { |h, k| h[k] = Parsanol::IntervalTree.new }
          @edits = Parsanol::EditTracker.new
          # Composite [:tree_memo, key] keys keep repetition tree-memo entries
          # in a namespace separate from try_with_interval entries (raw
          # +/-object_id integers) within the same @interval_trees hash.
          # Memoized because tree-memo lookups sit on hot paths and would
          # otherwise allocate a fresh array per query/store.
          @tree_memo_keys = Hash.new { |h, k| h[k] = [:tree_memo, k].freeze }
        end

        # Cut operator support for aggressive eviction
        @cut_pos = 0

        # Determine adaptive cache threshold
        threshold = adaptive_cache_threshold
        if threshold.nil? && parser_class
          name = parser_class.name&.split("::")&.last
          threshold = PARSER_CACHE_LIMITS.fetch(name, PARSER_DEFAULT_THRESHOLD)
        end
        threshold = DEFAULT_THRESHOLD if threshold.nil?

        @adaptive_threshold = threshold
        @input_len = nil
        @caching_active = @parslet_compatibility
        @backtrack_events = 0

        # Monotonic counter of cache-unsafe events (dynamic-atom evaluations
        # and capture writes). A result whose computation bumped this counter
        # depends on mutable parse state, so replaying it from any cache could
        # change semantics — such results are never stored. This keeps cache
        # thresholds performance-only: dynamic{} blocks are always
        # re-evaluated, as their documentation promises.
        @cache_unsafe_events = 0
      end

      # @return [Integer] monotonic count of cache-unsafe events so far
      attr_reader :cache_unsafe_events

      def parslet_compatible?
        @parslet_compatibility
      end

      # Records that mutable parse state was read or written (dynamic atom
      # evaluated, capture stored). Called by atoms; results computed across
      # such events are excluded from memoization.
      #
      # @return [Integer] the updated event count
      #
      def mark_cache_unsafe!
        @cache_unsafe_events += 1
      end

      # Attempts to parse using memoization. Returns cached result if available,
      # otherwise executes the parser and caches the result.
      #
      # @param atom [Parsanol::Atoms::Base] parser to apply
      # @param src [Parsanol::Source] input source
      # @param must_consume_all [Boolean] require complete consumption
      # @return [Array(Boolean, Object)] parse result tuple
      #
      def try_with_cache(atom, src, must_consume_all)
        # Skip caching for atoms that don't benefit from it
        legacy_pure = @parslet_compatibility &&
          (atom.instance_of?(Parsanol::Atoms::Entity) ||
           atom.instance_of?(Parsanol::Atoms::Str) || atom.instance_of?(Parsanol::Atoms::Re))
        cacheable = atom.cached? || legacy_pure
        return atom.try(src, self, must_consume_all) unless cacheable

        # Use interval-based caching if enabled
        return try_with_interval(atom, src, must_consume_all) if @use_intervals

        # Adaptive activation: packrat memoization costs more than it saves
        # on deterministic forward-only grammars, so start uncached and only
        # engage once real backtracking (re-parsing behind the progress
        # frontier) is observed.
        return try_uncached_probe(atom, src, must_consume_all) unless @caching_active

        pos = src.bytepos
        key = scoped_cache_key(atom, must_consume_all)

        # Periodic cache eviction to prevent unbounded growth
        if pos > @furthest_pos
          @furthest_pos = pos
          @evict_counter += 1

          # Legacy prefix decisions remain observable on later backtracking;
          # retain them for this parse rather than silently re-evaluating.
          if !@parslet_compatibility && @evict_counter >= @evict_interval
            @evict_counter = 0
            cutoff = pos - @evict_threshold
            @memo.delete_if { |p, _| p < cutoff }
          end
        end

        # Check for cache hit (scoped, with the Parslet-compatible
        # prefix-success fallback for ordered choice)
        cached_key = cached_entry_key(@memo[pos], atom, must_consume_all)
        if cached_key
          outcome, delta = @memo[pos][cached_key]
          src.bytepos = pos + delta
          return outcome
        end

        # Cache miss - execute and store
        unsafe_before = @cache_unsafe_events
        outcome = atom.try(src, self, must_consume_all)
        delta = src.bytepos - pos

        # Once backtracking activates memoization, retain every safe answer.
        # An atom-wide attempts limit suppresses its entries at later positions
        # and can leave recursive alternatives with exponential repeated work.
        if @cache_unsafe_events == unsafe_before
          (@memo[pos] ||= {})[key] = [outcome, delta]
        end

        outcome
      end

      # GPeg-style interval-based caching for incremental parsing.
      #
      # @param atom [Parsanol::Atoms::Base] parser to apply
      # @param src [Parsanol::Source] input source
      # @param must_consume_all [Boolean] require complete consumption
      # @return [Array(Boolean, Object)] parse result tuple
      #
      def try_with_interval(atom, src, must_consume_all)
        pos = src.bytepos
        key = scoped_cache_key(atom, must_consume_all)
        _cached_key, cached = cached_interval_entry(atom, pos,
                                                    must_consume_all)

        if cached
          outcome, delta = cached
          src.bytepos = pos + delta
          return outcome
        end

        unsafe_before = @cache_unsafe_events
        outcome = atom.try(src, self, must_consume_all)
        delta = src.bytepos - pos
        end_pos = pos + delta

        if @cache_unsafe_events == unsafe_before
          @interval_trees[key].insert(pos, end_pos, [outcome, delta])
        end

        outcome
      end

      # Pre-allocated result constants
      SUCCESS_RESULT = [true, nil].freeze
      ERROR_RESULT = [false, nil].freeze
      # Shareable: a non-main Ractor's trivia error path returns it too,
      # which deep-freezes the TriviaCause singleton (ruby#719).
      TRIVIA_ERROR = Parsanol::RactorSupport.shareable_value(
        [false, Cause::TriviaCause.instance],
      ).freeze

      # Reports an error at a specific position.
      #
      # @return [Array(Boolean, Object)] error result tuple
      #
      def err_at(*args)
        return TRIVIA_ERROR if @trivia_depth.positive?
        return ERROR_RESULT unless @reporter

        cause = @reporter.err_at(*args)
        annotate_cause(cause, args[0], args[3])
        [false, cause]
      end

      # Reports an error at the current position.
      #
      # @return [Array(Boolean, Object)] error result tuple
      #
      def err(*args)
        return TRIVIA_ERROR if @trivia_depth.positive?
        return ERROR_RESULT unless @reporter

        cause = @reporter.err(*args)
        source = args[1]
        position = source.respond_to?(:pos) ? source.pos : nil
        annotate_cause(cause, args[0], position)
        [false, cause]
      end

      # Rule-path tracking hooks used by Atoms::Entity while a reporter
      # is attached (parsanol-ruby#646).
      def tracking_rules?
        !@reporter.nil?
      end

      def push_rule(name)
        @rule_stack << name.to_s
        nil
      end

      def pop_rule
        @rule_stack.pop
        nil
      end

      # The active rule names at the current point, outermost-first.
      def rule_path_snapshot
        @rule_stack.dup
      end

      # Attach canonical expected labels and the active rule path to a
      # freshly recorded Cause (parsanol-ruby#646).
      def annotate_cause(cause, atom, position)
        return cause unless cause.is_a?(Parsanol::Cause)
        return cause if position && cause.position != position

        if Array(cause.expected).empty?
          label = atom.respond_to?(:failure_label) ? atom.failure_label : nil
          cause.expected = [label.to_s] if label
        end
        if (cause.rule_path.nil? || cause.rule_path.empty?) && !@rule_stack.empty?
          cause.rule_path = @rule_stack.dup
        end
        cause
      end

      # Records one captured trivia unit (kind, text, input offset)
      # for attachment to the next successful Named capture.
      def push_captured_trivia(kind, text, pos)
        @pending_trivia << { kind: kind, text: text, pos: pos }
        nil
      end

      # Snapshot for backtracking: a failed branch must not leak its
      # half-recorded trivia into the successful alternative.
      def take_pending_trivia_snapshot
        @pending_trivia.dup
      end

      def restore_pending_trivia(snapshot)
        @pending_trivia = snapshot
        nil
      end

      # Drains pending captured trivia (attached by the next
      # successful Named capture). Backtracking discards whatever has
      # not been attached yet — the caller snapshots position and
      # restores this list alongside.
      def take_pending_trivia
        list = @pending_trivia
        @pending_trivia = []
        list
      end

      # Brackets a parse inside injected trivia: causes reported while
      # the depth is positive carry the trivia flag and never surface
      # in rendered trees or deepest-failure positions.
      def with_trivia
        @trivia_depth += 1
        begin
          yield
        ensure
          @trivia_depth -= 1
        end
      end

      # Checks if this context is collecting diagnostic errors.
      #
      # @return [Boolean] true when an error reporter is attached
      #
      def reporting?
        !@reporter.nil?
      end

      # Reports a successful parse.
      #
      # @return [Array(Boolean, Object)] success result tuple
      #
      def succ(*)
        return SUCCESS_RESULT unless @reporter

        val = @reporter.succ(*)
        return SUCCESS_RESULT if val.nil?

        [true, val]
      end

      # @return [Parsanol::Scope] capture variable bindings
      attr_reader :captures

      # The PARG lexer token layer's table for this parse (rs#1105):
      # built once by the Tokens root wrapper before the entry root runs
      # and read by every Token atom. nil on grammars without a layer.
      # @return [Parsanol::TokenTable, nil]
      attr_accessor :token_table

      # Recovery journal (TODO.sota/1): a shared array when this
      # context was created inside a recovery re-parse; nil otherwise.
      attr_accessor :recovery_journal

      # @return [Parsanol::Pools::ArrayPool] array object pool
      attr_reader :array_pool

      # @return [Parsanol::Pools::BufferPool] buffer object pool
      attr_reader :buffer_pool

      # Acquires an empty array from the pool.
      #
      # @return [Array] cleared array ready for use
      #
      def acquire_array
        @array_pool.acquire
      end

      # Returns an array to the pool for reuse.
      #
      # @param arr [Array] array to release
      # @return [Boolean] true if pooled, false if discarded
      #
      def release_array(arr)
        @array_pool.release(arr)
      end

      # Acquires a buffer with minimum capacity from the pool.
      #
      # @param size: [Integer] minimum required capacity
      # @return [Parsanol::Buffer] buffer with capacity >= size
      #
      def acquire_buffer(size:)
        @buffer_pool.acquire(size: size)
      end

      # Returns a buffer to the pool for reuse.
      #
      # @param buf [Parsanol::Buffer] buffer to release
      # @return [Boolean] true if pooled, false if discarded
      #
      def release_buffer(buf)
        @buffer_pool.release(buf)
      end

      # Creates a new capture scope for the duration of the block.
      #
      # @yield block executed in new scope
      #
      def scope
        captures.push
        yield
      ensure
        captures.pop
      end

      # Checks if interval-based caching is active.
      #
      # @return [Boolean] true if interval caching enabled
      #
      def use_tree_memoization?
        @use_intervals
      end

      # Queries interval cache for a cached result.
      #
      # @param key [Integer] cache key (atom object_id)
      # @param start_pos [Integer] starting position
      # @return [Array, nil] cached [values, end_pos] or nil
      #
      def query_tree_memo(key, start_pos)
        return nil unless @use_intervals

        tree = @interval_trees[tree_memo_cache_key(key)]
        tree.query_starting_at(start_pos).first
      end

      # Stores a result in the interval cache.
      #
      # @param key [Integer] cache key
      # @param start_pos [Integer] start position
      # @param values [Array] parsed values
      # @param end_pos [Integer] end position
      #
      def store_tree_memo(key, start_pos, values, end_pos)
        return unless @use_intervals

        @interval_trees[tree_memo_cache_key(key)].insert(start_pos, end_pos,
                                                         [values, end_pos])
      end

      # Removes tree-memo entries overlapping [start_pos, end_pos) for a key.
      # Used when a cached entry is detected stale for the current input so a
      # freshly stored result is not shadowed by the old one.
      #
      # @param key [Integer] cache key
      # @param start_pos [Integer] start position
      # @param end_pos [Integer] end position
      #
      def evict_tree_memo(key, start_pos, end_pos)
        return unless @use_intervals

        @interval_trees[tree_memo_cache_key(key)].delete_overlapping(start_pos,
                                                                     end_pos)
      end

      # Marks a cut position for aggressive cache eviction.
      # Called when a cut operator succeeds.
      #
      # @param position [Integer] cut position
      #
      def cut!(position)
        @cut_pos = position
        @memo.delete_if { |pos, _| pos < position }
      end

      private

      # Executes an atom without memoization while watching for backtracking.
      # A failed attempt at a position behind the progress frontier means work
      # is being re-done; once that repeats, packrat caching engages.
      def try_uncached_probe(atom, src, must_consume_all)
        pos = src.bytepos
        outcome = atom.try(src, self, must_consume_all)
        if pos > @furthest_pos
          @furthest_pos = pos
        elsif !outcome[0] && pos < @furthest_pos
          @backtrack_events += 1
          @caching_active = true if @backtrack_events >= BACKTRACK_ACTIVATION_LIMIT
        end
        outcome
      end

      def cached_entry_key(cache, atom, must_consume_all)
        key = scoped_cache_key(atom, must_consume_all)
        return key if cache.key?(key)

        return nil unless prefix_success_fallback?(atom, must_consume_all)

        shared_key = shared_cache_key(atom)
        return shared_key if successful_prefix_entry?(cache[shared_key])

        nil
      end

      def cached_interval_entry(atom, pos, must_consume_all)
        key = scoped_cache_key(atom, must_consume_all)
        cached = @interval_trees[key].query_exact(pos, pos)
        return [key, cached] if cached

        cached = cached_interval_success_starting_at(key, pos)
        return [key, cached] if cached

        if prefix_success_fallback?(atom, must_consume_all)
          shared_key = shared_cache_key(atom)
          shared = cached_interval_success_starting_at(shared_key, pos)
          return [shared_key, shared] if shared
        end

        [nil, nil]
      end

      def cached_interval_success_starting_at(key, pos)
        @interval_trees[key].query_starting_at(pos).find do |entry|
          successful_prefix_entry?(entry)
        end
      end

      def tree_memo_cache_key(key)
        @tree_memo_keys[key]
      end

      def try_with_prefix_success_cache(atom, src, must_consume_all)
        pos = src.bytepos
        shared_key = shared_cache_key(atom)

        if prefix_success_fallback?(atom, must_consume_all)
          entry = @memo[pos][shared_key]
          if successful_prefix_entry?(entry)
            outcome, delta = entry
            src.bytepos = pos + delta
            return outcome
          end
        end

        unsafe_before = @cache_unsafe_events
        outcome = atom.try(src, self, must_consume_all)

        if @cache_unsafe_events == unsafe_before &&
            !must_consume_all && outcome.first &&
            share_prefix_success_cache?(atom)
          delta = src.bytepos - pos
          # This path intentionally keeps only shared prefix successes while
          # full memoization is inactive. That preserves Parslet ordered-choice
          # semantics without turning small parses into fully memoized parses.
          @memo[pos][shared_key] = [outcome, delta]
        end

        outcome
      end

      def scoped_cache_key(atom, must_consume_all)
        return shared_cache_key(atom) if @parslet_compatibility

        must_consume_all ? strict_cache_key(atom) : shared_cache_key(atom)
      end

      def strict_cache_key(atom)
        -atom.object_id
      end

      def shared_cache_key(atom)
        atom.object_id
      end

      # True when a non-strict attempt may fall back to a shared
      # prefix-success entry for this atom. A strict (consume-all)
      # attempt must never replay a shared entry: parslet semantics
      # re-execute the ordered choice, and only a fresh parse can take
      # a longer alternative when the prefix replay starves the
      # consume-all recheck (parsanol-ruby#22).
      def prefix_success_fallback?(atom, must_consume_all)
        !must_consume_all && share_prefix_success_cache?(atom)
      end

      def successful_prefix_entry?(entry)
        entry && entry[0].is_a?(Array) && entry[0].first == true
      end

      # Entity, Named, and Ignored delegate to wrapped atoms before this cache
      # lookup, so only cache-participating built-ins belong in this whitelist.
      def share_prefix_success_cache?(atom)
        atom.instance_of?(Parsanol::Atoms::Alternative) ||
          atom.instance_of?(Parsanol::Atoms::Repetition) ||
          atom.instance_of?(Parsanol::Atoms::Sequence)
      end

      # Lookup cached result (uses object_id for speed)
      def lookup(atom, pos)
        @memo[pos][atom.object_id]
      end

      # Store result in cache
      def set(atom, pos, val)
        @memo[pos][atom.object_id] = val
      end
    end
  end
end
