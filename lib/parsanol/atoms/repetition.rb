# frozen_string_literal: true

# Repetition - matches a parser multiple times.
# Supports min/max bounds for various quantifier patterns.
#
# @example Quantifiers
#   str('a').repeat(1,3)  # 1 to 3 'a's
#   str('a').maybe        # optional 'a' (0 or 1)
#   str('a').repeat       # zero or more
#
module Parsanol
  module Atoms
    class Repetition < Parsanol::Atoms::Base
      # @return [Integer] minimum matches required
      attr_reader :min

      # @return [Integer, nil] maximum matches allowed
      attr_reader :max

      # @return [Parsanol::Atoms::Base] repeated parser
      attr_reader :parslet

      # @return [Symbol] result tag
      attr_reader :result_tag

      # @return [Boolean] lazy (minimal) repetition (parsanol-ruby#641)
      attr_reader :lazy

      # Alias for compatibility
      alias tag result_tag

      # Resolve an atom through Entity/Named wrappers to a lazy repetition.
      # Returns `[repetition, names]` (names outermost-first) or nil when
      # the spine is not a lazy repetition. Entities are transparent rule
      # references; Named wrappers contribute capture names in outer-to-
      # inner order.
      def self.lazy_spine(atom)
        names = []
        current = atom
        seen = {}
        steps = 0
        while steps < 64
          steps += 1
          case current
          when Parsanol::Atoms::Named
            names << current.name
            current = current.parslet
          when Parsanol::Atoms::Entity
            key = current.object_id
            return nil if seen[key]

            seen[key] = true
            nxt = begin
              current.parslet
            rescue StandardError
              nil
            end
            return nil if nxt.nil? || nxt.equal?(current)

            current = nxt
          when Parsanol::Atoms::Repetition
            return current.lazy ? [current, names] : nil
          else
            return nil
          end
        end
        nil
      end

      # Creates a new repetition.
      #
      # @param parser [Parsanol::Atoms::Base] parser to repeat
      # @param min_count [Integer] minimum repetitions
      # @param max_count [Integer, nil] maximum repetitions
      # @param tag [Symbol] result tag
      # @param lazy [Boolean] lazy (minimal) repetition (ruby#641): matches
      #   `min` iterations when standalone; a Sequence element expands when
      #   the continuation fails
      def initialize(parser, min_count, max_count, tag = :repetition, lazy: false)
        super()

        # Handle nil max_count (unbounded repetition)
        if max_count&.zero?
          raise ArgumentError, "Cannot repeat zero times: #{parser.inspect}"
        end

        @parslet = parser
        @min = min_count
        @max = max_count
        @result_tag = tag
        @lazy = lazy

        # Internal value for comparisons (nil becomes infinity)
        @max_internal = max_count || Float::INFINITY

        # Error messages render LAZILY (error_msgs): construction is
        # hot-path builder/injector work, and stringifying the whole
        # subtree eagerly is exponential on shared cross-referencing
        # grammars (the same class of cost Sequence's fail_msg had,
        # parsanol-ruby#180/#184).
        @extra_error = "Extra input after last repetition"
      end

      # Error messages hash (for compatibility)
      def error_msgs
        { minrep: min_error, unconsumed: @extra_error }
      end

      # Rendered lazily and memoized on first failure (see initialize).
      def min_error
        message = @min_error || "Expected at least #{@min} of #{@parslet.inspect}"
        # A shareable (frozen) atom cannot take the memo write.
        @min_error = message unless frozen? || @min_error
        message
      end
      private :min_error

      # Executes the repetition.
      #
      # @param source [Parsanol::Source] input
      # @param context [Parsanol::Atoms::Context] context
      # @param consume_all [Boolean] require full consumption
      # @return [Array(Boolean, Object)] result
      def try(source, context, consume_all)
        mark = context.captures.checkpoint
        outcome = try_repetition(source, context, consume_all)
        if outcome[0]
          context.captures.commit(mark)
        else
          context.captures.rollback(mark)
        end
        outcome
      rescue StandardError
        context.captures.rollback(mark)
        raise
      end

      def try_repetition(source, context, consume_all)
        # A lazy repetition is minimal when applied standalone (not as a
        # Sequence element, where Sequence drives the continuation
        # backtracking): match exactly `min` iterations.
        return try_lazy_minimal(source, context, consume_all) if @lazy

        return try_compatible(source, context, consume_all) if context.parslet_compatible?

        # Check for tree memoization support
        if context.use_tree_memoization?
          return with_tree_cache(source, context, consume_all)
        end

        # Maybe (0 or 1) - very common, optimize
        if @min.zero? && @max == 1
          return try_maybe(source, context,
                           consume_all)
        end

        # Exact count optimization
        if @min == @max && @max && @max <= 3
          return try_exact(source, context,
                           consume_all)
        end

        # General case
        try_general(source, context, consume_all)
      end

      # One repetition iteration under its own rollback checkpoint
      # (#644): a failed iteration's state/capture writes are discarded
      # before the next attempt (or after the repetition stops).
      def apply_repetition_body(parslet, source, context, consume_all)
        mark = context.captures.checkpoint
        success, value = parslet.apply(source, context, consume_all)
        if success
          context.captures.commit(mark)
        else
          context.captures.rollback(mark)
        end
        [success, value]
      rescue StandardError
        context.captures.rollback(mark)
        raise
      end

      precedence REPETITION

      # String representation.
      #
      # @param prec [Integer] precedence
      # @return [String]
      def to_s_inner(prec)
        suffix = if @min.zero? && @max == 1
                   "?"
                 else
                   "{#{@min}, #{@max}}"
                 end
        @parslet.to_s(prec) + suffix
      end

      # FIRST set includes EPSILON if min == 0.
      #
      # @return [Set]
      def compute_first_set
        first = @parslet.first_set.dup
        first.add(Parsanol::FirstSet::EPSILON) if @min.zero?
        first
      end

      # Legacy repetition checks all children as prefixes. A bounded success
      # returns before the outer consume-all guard; an exhausted optional
      # failure checks consume-all inside #try. Their raw memo answers differ.
      def try_compatible(source, context, consume_all)
        start_pos = source.bytepos
        result = [@result_tag]
        count = 0
        failure = nil
        loop do
          previous = source.bytepos
          success, value = apply_repetition_body(@parslet, source, context, false)
          unless success
            failure = value
            source.bytepos = previous
            break
          end

          count += 1
          result << value
          return ok(result) if @max && count >= @max
          # Retain the current engine's protection against empty loops.
          break if source.bytepos == previous
        end
        return context.err_at(self, source, min_error, start_pos, [failure]) if count < @min
        if consume_all && source.chars_left.positive?
          return context.err(self, source, @extra_error, [failure])
        end

        ok(result)
      end

      # Standalone lazy repetition (parsanol-ruby#641): the minimal match —
      # exactly `min` iterations. Continuation-aware expansion lives in
      # Sequence; everywhere else this is the whole semantics.
      def try_lazy_minimal(source, context, consume_all)
        start_pos = source.bytepos
        occurrence = 0
        result = Array.new(@min + 1)
        result[0] = @result_tag
        last_failure = nil

        while occurrence < @min
          iteration_start = source.bytepos
          success, value = @parslet.apply(source, context, false)
          unless success
            last_failure = value
            source.bytepos = iteration_start
            source.bytepos = start_pos
            return context.err_at(self, source, min_error, start_pos,
                                  failure_children(last_failure))
          end

          occurrence += 1
          result[occurrence] = value
          # A zero-width iteration counts once and ends the loop (C3);
          # fewer than `min` iterations then fail the repetition.
          break if source.bytepos == iteration_start
        end

        if occurrence < @min
          source.bytepos = start_pos
          return context.err_at(self, source, min_error, start_pos,
                                failure_children(last_failure))
        end

        if consume_all && source.chars_left.positive?
          Recovery.stash_partial(source.bytepos, result[1, occurrence], @result_tag)
          return context.err(self, source, @extra_error,
                             failure_children(last_failure))
        end

        ok(result)
      end

      # Optional match (0 or 1)
      def try_maybe(source, context, _consume_all)
        success, value = apply_repetition_body(@parslet, source, context, false)
        return ok([@result_tag, value]) if success

        ok(@result_tag == :repetition ? Parsanol::Atoms::Base::REP_TAG : [@result_tag])
      end

      # Exact count match (1, 2, or 3)
      def try_exact(source, context, consume_all)
        case @max
        when 1
          single_match(source, context, consume_all)
        when 2
          double_match(source, context, consume_all)
        when 3
          triple_match(source, context, consume_all)
        end
      end

      def single_match(source, context, consume_all)
        success, value = apply_repetition_body(@parslet, source, context, consume_all)
        return ok([@result_tag, value]) if success

        context.err_at(self, source, min_error, source.bytepos, [value])
      end

      def double_match(source, context, consume_all)
        success, v1 = apply_repetition_body(@parslet, source, context, false)
        unless success
          return context.err_at(self, source, min_error, source.bytepos,
                                [v1])
        end

        success, v2 = apply_repetition_body(@parslet, source, context, consume_all)
        return ok([@result_tag, v1, v2]) if success

        context.err_at(self, source, min_error, source.bytepos, [v2])
      end

      def triple_match(source, context, consume_all)
        success, v1 = apply_repetition_body(@parslet, source, context, false)
        unless success
          return context.err_at(self, source, min_error, source.bytepos,
                                [v1])
        end

        success, v2 = apply_repetition_body(@parslet, source, context, false)
        unless success
          return context.err_at(self, source, min_error, source.bytepos,
                                [v2])
        end

        success, v3 = apply_repetition_body(@parslet, source, context, consume_all)
        return ok([@result_tag, v1, v2, v3]) if success

        context.err_at(self, source, min_error, source.bytepos, [v3])
      end

      # General repetition: builds the tagged result Array in place so
      # finalize_result can flatten without an intermediate Buffer/LazyResult
      # materialization.
      def try_general(source, context, consume_all)
        start_pos = source.bytepos
        occurrence = 0
        # Pre-size for the tag + a modest run; Array growth is amortized.
        result = Array.new([@max || 8, 8].min + 1)
        result[0] = @result_tag
        last_failure = nil

        loop do
          iteration_start = source.bytepos
          success, value = apply_repetition_body(@parslet, source, context, false)

          unless success
            last_failure = value
            if ENV["PARSANOL_REP_TRACE"]
              warn "REP body FAIL at iter=#{occurrence} start=#{iteration_start} pos_after=#{source.bytepos} restoring"
            end
            # A failed iteration may have consumed input before its own
            # inner failure (an ordered choice's partial alternative);
            # the repetition owns the rollback — the rep ends at the
            # last SUCCESSFUL iteration's end (ruby#357).
            source.bytepos = iteration_start
            break
          end
          if ENV["PARSANOL_REP_TRACE"]
            warn "REP body OK at iter=#{occurrence} start=#{iteration_start} end=#{source.bytepos}"
          end

          occurrence += 1
          result[occurrence] = value

          # A body match that consumes nothing cannot make progress;
          # looping again would re-match empty forever. Count the empty
          # match, then stop — the min check below applies as usual.
          break if source.bytepos == iteration_start

          break if @max && occurrence >= @max
        end

        # Check minimum bound
        if occurrence < @min
          Recovery.stash_partial(source.bytepos, result[1, occurrence], @result_tag)
          source.bytepos = start_pos
          return context.err_at(self, source, min_error, start_pos,
                                failure_children(last_failure))
        end

        # Check complete consumption
        if consume_all && source.chars_left.positive?
          # R1.5: the partial run IS the best partial root — stash it
          # before reporting the leftover-input failure.
          Recovery.stash_partial(source.bytepos, result[1, occurrence], @result_tag)
          return context.err(self, source, @extra_error,
                             failure_children(last_failure))
        end

        # Trim to the actual filled length (tag + occurrence matches).
        result.pop(result.size - occurrence - 1) if result.size > occurrence + 1
        ok(result)
      end

      # Tree memoization for GPEG-style caching
      def with_tree_cache(source, context, consume_all)
        start_pos = source.bytepos
        cache_key = object_id

        # Check cache
        replayed_strict_miss = false
        cached = context.query_tree_memo(cache_key, start_pos)
        if cached
          values, end_pos = cached
          source.bytepos = end_pos
          if source.bytepos == end_pos
            unless consume_all && source.chars_left.positive?
              return ok([@result_tag] + values)
            end

            # The cached prefix cannot satisfy consume-all. Re-parse instead
            # of erroring from the replay so diagnostics match the uncached
            # path; remember not to re-store the entry we already have.
            replayed_strict_miss = true
          else
            # Entry points past the end of the current input — stale (context
            # reused across inputs). Evict it so the re-parsed result can be
            # stored and found by later parses instead of being shadowed.
            context.evict_tree_memo(cache_key, start_pos, end_pos)
          end
          source.bytepos = start_pos
        end

        # Parse and cache
        occurrence = 0
        result = Array.new([@max || 8, 8].min + 1)
        result[0] = @result_tag

        positions = context.acquire_array
        positions << start_pos
        unsafe_before = context.cache_unsafe_events
        last_failure = nil

        loop do
          iteration_start = source.bytepos
          success, value = apply_repetition_body(@parslet, source, context, false)

          unless success
            last_failure = value
            if ENV["PARSANOL_REP_TRACE"]
              warn "REP body FAIL at iter=#{occurrence} start=#{iteration_start} pos_after=#{source.bytepos} restoring"
            end
            # A failed iteration may have consumed input before its own
            # inner failure (an ordered choice's partial alternative);
            # the repetition owns the rollback — the rep ends at the
            # last SUCCESSFUL iteration's end (ruby#357).
            source.bytepos = iteration_start
            break
          end
          if ENV["PARSANOL_REP_TRACE"]
            warn "REP body OK at iter=#{occurrence} start=#{iteration_start} end=#{source.bytepos}"
          end

          occurrence += 1
          result[occurrence] = value
          positions << source.bytepos

          # Zero-width body match: count it, stop iterating (the min
          # check below applies as usual) — mirrors try_general.
          break if source.bytepos == iteration_start

          break if @max && occurrence >= @max
        end

        # Check minimum
        if occurrence < @min
          context.release_array(positions)
          source.bytepos = start_pos
          return context.err_at(self, source, min_error, start_pos,
                                failure_children(last_failure))
        end

        # Cache only after the repetition itself has succeeded. A partial prefix
        # below the minimum bound is not a valid repetition result to replay,
        # results computed across cache-unsafe events (dynamic/capture) must be
        # re-evaluated each time, and a strict-miss replay already has its
        # entry stored.
        if occurrence.positive? && !replayed_strict_miss &&
            context.cache_unsafe_events == unsafe_before
          end_pos = positions[occurrence]
          context.store_tree_memo(cache_key, start_pos,
                                  result[1, occurrence], end_pos)
        end
        context.release_array(positions)

        # Check minimum
        if occurrence < @min
          source.bytepos = start_pos
          return context.err_at(self, source, min_error, start_pos,
                                failure_children(last_failure))
        end

        # Check consumption
        if consume_all && source.chars_left.positive?
          return context.err(self, source, @extra_error,
                             failure_children(last_failure))
        end

        result.pop(result.size - occurrence - 1) if result.size > occurrence + 1
        ok(result)
      end

      # A max-bounded loop can end with no inner failure; only attach a child
      # cause when one exists (a success Slice is not a Cause and would break
      # ascii_tree rendering).
      def failure_children(last_failure)
        last_failure && [last_failure]
      end
    end
  end
end
