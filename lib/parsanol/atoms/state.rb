# frozen_string_literal: true

module Parsanol
  module Atoms
    # PARG runtime-state atoms (parsanol-ruby#129): per-parse mutable
    # slots living in the parse context's capture store, so capture
    # rollback, scope discipline and the dispatch semantics are the
    # proven dynamic-callback ones. All four are pure data — they
    # serialize as structured tags and rebuild identically in any
    # runtime that implements the state machine.
    class StateBase < Base
      def cached?
        false
      end

      private

      # Slots and captures may live in a parent scope frame (an earlier
      # element's frame); Scope#[] only reads the active one.
      def lookup(context, key)
        context.captures.fetch(key)
      rescue Parsanol::Scope::UndefinedVariable
        nil
      end

      def mark_unsafe(context)
        # The atom reads mutable parse state (captures), so no enclosing
        # composite result may be memoized — replaying it would skip the
        # re-evaluation (same contract as Atoms::Dynamic).
        context.mark_cache_unsafe!
      end
    end

    # Writes a state slot. Two forms: a literal value (always succeeds,
    # consumes nothing) or an inline expression — the expression matches
    # at the position and the slot stores its consumed text (the
    # block_open pattern: match the delimiter, remember it).
    class StateSet < StateBase
      def initialize(slot, value: nil, atom: nil)
        super()
        @slot = slot
        @value = value
        @atom = atom
      end

      attr_reader :slot, :value, :atom

      def try(source, context, _consume_all)
        mark_unsafe(context)
        if @atom.nil?
          context.captures[@slot] = @value
          return [true, ""]
        end

        start = source.bytepos
        outcome = @atom.apply(source, context, false)
        return outcome unless outcome.first

        span = source.input.byteslice(start, source.bytepos - start)
        context.captures[@slot] = span
        outcome
      end

      def to_s_inner(_prec)
        "set #{@slot}=#{@value || '…'}"
      end
    end

    # Matches the state slot's current value verbatim at the position —
    # the block-delimiter comparison ("exactly what was captured above").
    class StateMatch < StateBase
      def initialize(slot)
        super()
        @slot = slot
      end

      attr_reader :slot

      def try(source, context, _consume_all)
        mark_unsafe(context)
        expected = lookup(context, @slot)
        return [false, nil] if expected.nil?

        actual = source.peek(expected.length)
        return [false, nil] if actual != expected

        source.bytepos += expected.length
        [true, actual]
      end

      def to_s_inner(_prec)
        "state(#{@slot})"
      end
    end

    # Dispatches on the slot's current value to a rule reference. The
    # resolver maps a rule name to its atom lazily (rules may still be
    # under construction when this atom is built). A nil arm fails the
    # atom — the native dynamic-callback parity.
    class StateSwitch < StateBase
      def initialize(slot, arms, default, resolver)
        super()
        @slot = slot
        @arms = arms
        @default = default
        @resolver = resolver
      end

      attr_reader :slot, :arms, :default

      # Resolve an arm/default rule name to its atom through the
      # compiler resolver (#1001: the serializer needs the resolved
      # target atom to emit its wire id).
      def resolve(rule_name)
        @resolver.call(rule_name)
      end

      def try(source, context, consume_all)
        mark_unsafe(context)
        current = lookup(context, @slot)
        rule_name = @arms[current] || @default
        return [false, nil] if rule_name.nil?

        @resolver.call(rule_name).apply(source, context, consume_all)
      end

      def to_s_inner(_prec)
        "switch(#{@slot})"
      end
    end

    # Appends a state stack/queue entry (#994). Same two forms as
    # StateSet: a literal value (always succeeds, consumes nothing) or
    # an inline expression whose consumed text is pushed. A slot of
    # another kind (text/counter) fails the atom.
    class StatePush < StateBase
      def initialize(slot, value: nil, atom: nil)
        super()
        @slot = slot
        @value = value
        @atom = atom
      end

      attr_reader :slot, :value, :atom

      def try(source, context, _consume_all)
        mark_unsafe(context)
        current = lookup(context, @slot)
        unless current.nil? || current.is_a?(Array)
          return context.err(self, source, "push(#{@slot}) on a non-stack slot")
        end

        items = current || []
        if @atom.nil?
          context.captures[@slot] = items + [@value]
          return [true, ""]
        end

        start = source.bytepos
        outcome = @atom.apply(source, context, false)
        return outcome unless outcome.first

        span = source.input.byteslice(start, source.bytepos - start)
        context.captures[@slot] = items + [span]
        outcome
      end

      def to_s_inner(_prec)
        "push #{@slot}=#{@value || '…'}"
      end
    end

    # Shared matching for the stack/queue consumers: matches the
    # selected stack entry verbatim at the position (the StateMatch
    # comparison), returns the matched slice and advances.
    class StateStackConsume < StateBase
      def initialize(slot)
        super()
        @slot = slot
      end

      attr_reader :slot

      private

      def stack_of(context)
        current = lookup(context, @slot)
        return current if current.is_a?(Array) && !current.empty?

        nil
      end

      def match_text(source, context, text)
        unless text.is_a?(String)
          return context.err(self, source, "#{op_name}(#{@slot}) is not text")
        end

        bytes = text.bytesize
        actual = source.peek(bytes)
        unless actual == text
          return context.err(self, source, "#{op_name}(#{@slot}) mismatch")
        end

        source.bytepos += bytes
        [true, actual]
      end
    end

    # Matches and removes the stack's TOP (most recently pushed) entry.
    class StatePop < StateStackConsume
      def try(source, context, _consume_all)
        mark_unsafe(context)
        stack = stack_of(context)
        return context.err(self, source, "pop(#{@slot}): empty or non-stack") if stack.nil?

        success, actual = match_text(source, context, stack.last)
        return [false, actual] unless success

        context.captures[@slot] = stack[0...-1]
        [true, actual]
      end

      def to_s_inner(_prec)
        "pop(#{@slot})"
      end

      private

      def op_name = "pop"
    end

    # Matches the stack's TOP without removing it.
    class StatePeek < StateStackConsume
      def try(source, context, _consume_all)
        mark_unsafe(context)
        stack = stack_of(context)
        return context.err(self, source, "peek(#{@slot}): empty or non-stack") if stack.nil?

        match_text(source, context, stack.last)
      end

      def to_s_inner(_prec)
        "peek(#{@slot})"
      end

      private

      def op_name = "peek"
    end

    # Matches and removes the OLDEST pushed entry — FIFO queue order
    # (the heredoc resolution order).
    class StateShift < StateStackConsume
      def try(source, context, _consume_all)
        mark_unsafe(context)
        stack = stack_of(context)
        return context.err(self, source, "shift(#{@slot}): empty or non-stack") if stack.nil?

        success, actual = match_text(source, context, stack.first)
        return [false, actual] unless success

        context.captures[@slot] = stack[1..] || []
        [true, actual]
      end

      def to_s_inner(_prec)
        "shift(#{@slot})"
      end

      private

      def op_name = "shift"
    end

    # Shared counter access: absent reads as zero; a slot of another
    # kind (text/stack) fails.
    class StateCounterBase < StateBase
      def initialize(slot)
        super()
        @slot = slot
      end

      attr_reader :slot

      private

      def counter_value(context)
        current = lookup(context, @slot)
        return 0 if current.nil?
        return current if current.is_a?(Integer)

        nil
      end
    end

    # Increments the integer counter slot (zero-width, always succeeds
    # on a counter/absent slot).
    class StateInc < StateCounterBase
      def try(source, context, _consume_all)
        mark_unsafe(context)
        current = counter_value(context)
        return context.err(self, source, "inc(#{@slot}) on a non-counter slot") if current.nil?

        context.captures[@slot] = current + 1
        [true, ""]
      end

      def to_s_inner(_prec)
        "inc(#{@slot})"
      end
    end

    # Decrements the integer counter slot (zero-width).
    class StateDec < StateCounterBase
      def try(source, context, _consume_all)
        mark_unsafe(context)
        current = counter_value(context)
        return context.err(self, source, "dec(#{@slot}) on a non-counter slot") if current.nil?

        context.captures[@slot] = current - 1
        [true, ""]
      end

      def to_s_inner(_prec)
        "dec(#{@slot})"
      end
    end

    # Zero-width assertion that the integer counter equals a value
    # (absent reads as zero).
    class StateCount < StateCounterBase
      def initialize(slot, value)
        super(slot)
        @value = value
      end

      attr_reader :value

      def try(source, context, _consume_all)
        mark_unsafe(context)
        current = counter_value(context)
        return context.err(self, source, "count(#{@slot}) on a non-counter slot") if current.nil?
        unless current == @value
          return context.err(self, source, "count(#{@slot})=#{@value} (was #{current})")
        end

        [true, ""]
      end

      def to_s_inner(_prec)
        "count(#{@slot}=#{@value})"
      end
    end

    # Copies a state slot's value into another slot (#1002), consuming
    # nothing. Any slot value kind (text, stack, counter) is copied
    # verbatim. A missing source fails the atom without mutating the
    # destination — the save/restore pattern for nested delimiters.
    class StateCopy < StateBase
      def initialize(src, dst)
        super()
        @src = src.to_sym
        @dst = dst.to_sym
      end

      attr_reader :src, :dst

      def try(source, context, _consume_all)
        mark_unsafe(context)
        value = lookup(context, @src)
        if value.nil?
          return context.err(self, source, "copy(#{@src}): unset source")
        end

        context.captures[@dst] = value
        [true, ""]
      end

      def to_s_inner(_prec)
        "copy #{@src}->#{@dst}"
      end
    end

    # Zero-width text equality predicate (#1002): succeeds when the
    # scalar text slot equals the literal, fails otherwise. A missing
    # slot or a slot holding another kind (stack/counter) fails without
    # mutating state.
    class StateEq < StateBase
      def initialize(slot, value)
        super()
        @slot = slot.to_sym
        @value = value
      end

      attr_reader :slot, :value

      def try(source, context, _consume_all)
        mark_unsafe(context)
        current = lookup(context, @slot)
        if current.nil?
          return context.err(self, source, "eq(#{@slot}): unset slot")
        end
        unless current.is_a?(String)
          return context.err(self, source, "eq(#{@slot}) on a non-text slot")
        end
        unless current == @value
          return context.err(self, source, "eq(#{@slot})=#{@value.inspect} (was #{current.inspect})")
        end

        [true, ""]
      end

      def to_s_inner(_prec)
        "eq(#{@slot}=#{@value})"
      end
    end

    # A foreign atom: a class resolved from the artifact's customs
    # binding at compile time. The instance runs as-is on the Ruby
    # engine; the serialized tag carries the binding so any runtime can
    # decide support loudly.
    class CustomRef < Base
      def initialize(name, klass)
        super()
        @name = name
        @atom = klass.new
      end

      attr_reader :name

      def cached?
        false
      end

      def try(source, context, consume_all)
        @atom.try(source, context, consume_all)
      end

      def to_s_inner(_prec)
        "custom(#{@name})"
      end
    end
  end
end
