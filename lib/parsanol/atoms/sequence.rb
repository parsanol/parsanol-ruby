# frozen_string_literal: true

# Sequential composition - matches parsers in left-to-right order.
# All parsers must succeed for the sequence to succeed.
#
# @example Sequence of matches
#   str('a') >> str('b')  # matches 'a' then 'b'
#
module Parsanol
  module Atoms
    class Sequence < Parsanol::Atoms::Base
      # @return [Array<Parsanol::Atoms::Base>] sequence members
      attr_reader :parslets

      # Creates a new sequence.
      #
      # @param components [Array<Parsanol::Atoms::Base>] parsers to sequence
      def initialize(*components)
        super()
        @parslets = components
        # The failure message renders LAZILY (error_msgs): constructing
        # sequences is hot-path work for the builder/injector, and
        # stringifying the whole subtree eagerly is exponential on
        # shared cross-referencing grammars (parsanol-ruby#180 side
        # observation: a 25-rule Fibonacci-shaped grammar took 6s).
        @fail_msg = nil
      end

      # Error messages hash (for compatibility)
      def error_msgs
        { failed: fail_msg }
      end

      # Rendered lazily (see initialize); construction is hot-path
      # builder/injector work and stringifying the whole subtree
      # eagerly is exponential on shared cross-referencing grammars
      # (parsanol-ruby#180 side observation).
      def fail_msg
        message = @fail_msg || "Failed to match sequence (#{inspect})"
        # A shareable (frozen) atom cannot take the memo write.
        @fail_msg = message unless frozen? || @fail_msg
        message
      end

      # Appends a parser to this sequence with flattening.
      #
      # @param parser [Parsanol::Atoms::Base] parser to append
      # @return [Parsanol::Atoms::Sequence] new flattened sequence
      def >>(other)
        # Flatten nested sequences
        expanded = if other.is_a?(Parsanol::Atoms::Sequence)
                     @parslets + other.parslets
                   else
                     @parslets + [other]
                   end

        # Merge adjacent string literals
        merged = merge_adjacent_strings(expanded)

        self.class.new(*merged)
      end

      # Executes all parsers in sequence.
      #
      # @param source [Parsanol::Source] input
      # @param context [Parsanol::Atoms::Context] context
      # @param consume_all [Boolean] require full consumption
      # @return [Array(Boolean, Object)] result
      def try(source, context, consume_all)
        components = @parslets
        count = components.size
        mark = context.captures.checkpoint

        # Lazy repetition (parsanol-ruby#641): a sequence containing a
        # lazy repetition (directly or through Entity/Named wrappers)
        # searches minimal-first and expands when the continuation fails.
        if components.any? { |child| Parsanol::Atoms::Repetition.lazy_spine(child) }
          return try_lazy_sequence(components, source, context, consume_all)
        end

        # Dispatch based on size for optimization
        outcome =
          case count
          when 1
            match_single(components[0], source, context, consume_all)
          when 2
            match_pair(components[0], components[1], source, context, consume_all)
          when 3
            match_triple(components[0], components[1], components[2], source,
                         context, consume_all)
          else
            match_general(components, source, context, consume_all)
          end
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

      precedence SEQUENCE

      # String representation.
      #
      # @param prec [Integer] precedence
      # @return [String]
      def to_s_inner(prec)
        # Injected trivia is invisible in diagnostics: a failed
        # sequence describes what the grammar asks for, not the skip
        # machinery interleaved around it.
        @parslets.grep_v(Parsanol::Atoms::Trivia)
          .map { |p| p.to_s(prec) }.join(" ")
      end

      # FIRST set is first element's FIRST set (with epsilon propagation).
      #
      # @return [Set]
      def compute_first_set
        return Set.new if @parslets.empty?

        result = Set.new
        @parslets.each do |parser|
          first = parser.first_set
          result.merge(first.reject { |x| x == Parsanol::FirstSet::EPSILON })
          break unless first.include?(Parsanol::FirstSet::EPSILON)
        end
        result
      end

      private

      # Continuation-aware lazy sequence execution (parsanol-ruby#641).
      # Returns ok([:sequence, *values]) or a failure tuple.
      def try_lazy_sequence(components, source, context, consume_all)
        success, values = match_lazy_range(components, 0, source, context, consume_all)
        if success
          ok([:sequence, *values])
        else
          failure = values.nil? ? [] : [values]
          context.err(self, source, fail_msg, failure)
        end
      end

      # Parse components[idx..]. A lazy repetition element enumerates
      # k = min, min+1, ... (incremental body matches, reused across
      # attempts) and accepts the first k whose remainder succeeds.
      # Returns [true, values] or [false, error_value_or_nil].
      def match_lazy_range(components, idx, source, context, consume_all)
        if idx == components.size
          return [!consume_all || source.chars_left.zero?, []]
        end

        atom = components[idx]
        spine = Parsanol::Atoms::Repetition.lazy_spine(atom)
        return match_lazy_element(components, idx, spine, source, context, consume_all) if spine

        must_consume = consume_all && idx == components.size - 1
        start = source.bytepos
        success, value = atom.apply(source, context, must_consume)
        return [false, value] unless success

        ok_rest, rest = match_lazy_range(components, idx + 1, source, context, consume_all)
        unless ok_rest
          source.bytepos = start
          return [false, rest]
        end

        [true, [value] + rest]
      end

      def match_lazy_element(components, idx, spine, source, context, consume_all)
        rep, names = spine
        body = rep.parslet
        start_pos = source.bytepos
        min = rep.min
        max = rep.max
        tag = rep.result_tag

        values = []
        positions = [start_pos]
        zero_width_stopped = false
        body_error = nil

        # Mandatory minimum iterations (failure propagates).
        while values.size < min
          prev = source.bytepos
          success, value = body.apply(source, context, false)
          unless success
            source.bytepos = start_pos
            return [false, value]
          end
          values << value
          new_pos = source.bytepos
          positions << new_pos
          if new_pos == prev
            zero_width_stopped = true
            break
          end
        end

        if values.size < min
          source.bytepos = start_pos
          return [false, body_error]
        end

        k = values.size
        last_error = nil
        loop do
          rep_value = [tag, *values]
          wrapped = rep_value
          names.reverse_each { |name| wrapped = { name => flatten(wrapped, true) } }

          source.bytepos = positions[k]
          ok_rest, rest = match_lazy_range(components, idx + 1, source, context, consume_all)
          return [true, [wrapped] + rest] if ok_rest

          last_error = rest if rest
          source.bytepos = positions[k]
          break if max && k >= max
          break if zero_width_stopped

          prev = source.bytepos
          success, value = body.apply(source, context, false)
          if success
            values << value
            new_pos = source.bytepos
            positions << new_pos
            k += 1
            zero_width_stopped = true if new_pos == prev
          else
            body_error = value
            source.bytepos = prev
            break
          end
        end

        source.bytepos = start_pos
        [false, last_error || body_error]
      end

      # Single element sequence
      def match_single(parser, source, context, consume_all)
        success, value = parser.apply(source, context, consume_all)
        return context.err(self, source, fail_msg, [value]) unless success

        ok([:sequence, value])
      end

      # Two-element sequence
      def match_pair(p1, p2, source, context, consume_all)
        success, v1 = p1.apply(source, context, false)
        return context.err(self, source, fail_msg, [v1]) unless success

        success, v2 = p2.apply(source, context, consume_all)
        return context.err(self, source, fail_msg, [v2]) unless success

        ok([:sequence, v1, v2])
      end

      # Three-element sequence
      def match_triple(p1, p2, p3, source, context, consume_all)
        success, v1 = p1.apply(source, context, false)
        return context.err(self, source, fail_msg, [v1]) unless success

        success, v2 = p2.apply(source, context, false)
        return context.err(self, source, fail_msg, [v2]) unless success

        success, v3 = p3.apply(source, context, consume_all)
        return context.err(self, source, fail_msg, [v3]) unless success

        ok([:sequence, v1, v2, v3])
      end

      # General case for N elements
      def match_general(components, source, context, consume_all)
        n = components.size
        result = Array.new(n + 1)
        result[0] = :sequence

        last_idx = n - 1
        idx = 0

        while idx <= last_idx
          must_consume = consume_all && (idx == last_idx)
          success, value = components[idx].apply(source, context, must_consume)

          unless success
            return context.err(self, source, fail_msg, [value])
          end

          result[idx + 1] = value
          idx += 1
        end

        ok(result)
      end

      # Merges adjacent string atoms using Rope for efficiency
      def merge_adjacent_strings(components)
        result = []
        idx = 0

        while idx < components.size
          current = components[idx]

          if current.is_a?(Parsanol::Atoms::Str)
            rope = Parsanol::Rope.new.append(current.str)
            next_idx = idx + 1

            while next_idx < components.size && components[next_idx].is_a?(Parsanol::Atoms::Str)
              rope.append(components[next_idx].str)
              next_idx += 1
            end

            result << (next_idx > idx + 1 ? Parsanol::Atoms::Str.new(rope.to_s) : current)
            idx = next_idx
          else
            result << current
            idx += 1
          end
        end

        result
      end
    end
  end
end
