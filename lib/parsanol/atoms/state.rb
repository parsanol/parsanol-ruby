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

        bytes = expected.bytesize
        actual = source.peek(bytes)
        return [false, nil] if actual != expected

        [true, source.consume_bytes(bytes)]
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

        [true, source.consume_bytes(bytes)]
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

    # Map slot write (#644): `set slot.key = "literal"` or
    # `set slot.key = ( expr )`. Stores the value under the key of a
    # map slot (absent reads as the empty map). A slot of another kind
    # fails the atom without mutating.
    class StateMapSet < StateBase
      def initialize(slot, key, value: nil, atom: nil)
        super()
        @slot = slot
        @key = key.to_s
        @value = value
        @atom = atom
      end

      attr_reader :slot, :key, :value, :atom

      def try(source, context, _consume_all)
        mark_unsafe(context)
        current = lookup(context, @slot)
        map =
          if current.nil?
            {}
          elsif current.is_a?(Hash)
            current.dup
          else
            return context.err(self, source, "set(#{@slot}.#{@key}) on a non-map slot")
          end

        if @atom.nil?
          map[@key] = @value
          context.captures[@slot] = map
          return [true, ""]
        end

        start = source.bytepos
        outcome = @atom.apply(source, context, false)
        return outcome unless outcome.first

        span = source.input.byteslice(start, source.bytepos - start)
        map[@key] = span
        context.captures[@slot] = map
        outcome
      end

      def to_s_inner(_prec)
        "set #{@slot}.#{@key}=#{@value || '…'}"
      end
    end

    # Map slot entry match (#644): `state slot.key` matches the stored
    # map value verbatim at the position and consumes it.
    class StateMapMatch < StateBase
      def initialize(slot, key)
        super()
        @slot = slot
        @key = key.to_s
      end

      attr_reader :slot, :key

      def try(source, context, _consume_all)
        mark_unsafe(context)
        current = lookup(context, @slot)
        return [false, nil] if current.nil?
        unless current.is_a?(Hash)
          return context.err(self, source, "state(#{@slot}.#{@key}) on a non-map slot")
        end

        expected = current[@key]
        return context.err(self, source, "state(#{@slot}.#{@key}): unset key") if expected.nil?

        bytes = expected.bytesize
        actual = source.peek(bytes)
        unless actual == expected
          return context.err(self, source, "state(#{@slot}.#{@key}) mismatch")
        end

        [true, source.consume_bytes(bytes)]
      end

      def to_s_inner(_prec)
        "state(#{@slot}.#{@key})"
      end
    end

    # Map slot entry equality (#644): zero-width predicate that
    # `slot.key` holds the literal text value.
    class StateMapEq < StateBase
      def initialize(slot, key, value)
        super()
        @slot = slot
        @key = key.to_s
        @value = value
      end

      attr_reader :slot, :key, :value

      def try(source, context, _consume_all)
        mark_unsafe(context)
        current = lookup(context, @slot)
        if current.nil?
          return context.err(self, source, "eq(#{@slot}.#{@key}): unset map slot")
        end
        unless current.is_a?(Hash)
          return context.err(self, source, "eq(#{@slot}.#{@key}) on a non-map slot")
        end

        actual = current[@key]
        if actual.nil?
          return context.err(self, source, "eq(#{@slot}.#{@key}): unset key")
        end
        unless actual == @value
          return context.err(self, source,
                             "eq(#{@slot}.#{@key})=#{@value.inspect} (was #{actual.inspect})")
        end

        [true, ""]
      end

      def to_s_inner(_prec)
        "eq(#{@slot}.#{@key}=#{@value})"
      end
    end

    # Conditional state switch (#644): ordered condition arms evaluated
    # against the slot value (or a map entry when `key` is present).
    #
    # Each arm is a Hash: `op` (eq/ne/lt/le/gt/ge), `kind` (:text,
    # :int, or :slot), `value` (literal text/integer or the other slot
    # name), and `rule`. The first matching arm dispatches to its rule;
    # `default` is used when none matches; otherwise the atom fails.
    class StateSwitchCond < StateBase
      def initialize(slot, key, arms, default, resolver)
        super()
        @slot = slot
        @key = key
        @arms = arms
        @default = default
        @resolver = resolver
      end

      attr_reader :slot, :key, :arms, :default

      def resolve(rule_name)
        @resolver.call(rule_name)
      end

      def try(source, context, consume_all)
        mark_unsafe(context)
        base = switch_base(context)
        return context.err(self, source, base[1]) if base[0] == :invalid

        selected = @arms.find { |arm| arm_matches?(context, base, arm) }
        rule_name = selected ? selected[:rule] : @default
        if rule_name.nil?
          target = @key ? "#{@slot}.#{@key}" : @slot
          return context.err(self, source, "switch(#{target}): no matching arm")
        end

        @resolver.call(rule_name).apply(source, context, consume_all)
      end

      def to_s_inner(_prec)
        target = @key ? "#{@slot}.#{@key}" : @slot
        "switch(#{target})"
      end

      private

      # [:text, value] / [:int, value] / [:absent, nil] / [:invalid, msg]
      def switch_base(context)
        current = lookup(context, @slot)
        if @key
          return [:absent, nil] if current.nil?
          unless current.is_a?(Hash)
            return [:invalid, "switch(#{@slot}.#{@key}) on a non-map slot"]
          end

          value = current[@key]
          return [:absent, nil] if value.nil?

          return [:text, value]
        end
        case current
        when nil then [:absent, nil]
        when String then [:text, current]
        when Integer then [:int, current]
        else [:invalid, "switch(#{@slot}) on a non-scalar slot"]
        end
      end

      def arm_matches?(context, base, arm)
        operand = arm_operand(context, base, arm)
        return false if operand == :skip

        condition_holds?(arm[:op], operand[0], operand[1])
      end

      # Resolves the arm's left (the slot) and right (operand) values in
      # a common value space, or :skip when the kinds cannot match.
      def arm_operand(context, base, arm)
        case arm[:kind]
        when :text
          return :skip unless base[0] == :text

          [base[1], arm[:value]]
        when :int
          base_value =
            case base[0]
            when :int then base[1]
            when :absent then 0
            else return :skip
            end
          [base_value, arm[:value]]
        when :slot
          other =
            case (raw = lookup(context, arm[:value].to_sym))
            when Integer then [:int, raw]
            when String then [:text, raw]
            else return :skip
            end
          base =
            if base[0] == :absent
              return :skip unless other[0] == :int

              [:int, 0]
            else
              base
            end
          return :skip unless base[0] == other[0]

          [base[1], other[1]]
        else
          :skip
        end
      end

      def condition_holds?(operator, left, right)
        case operator
        when "eq" then left == right
        when "ne" then left != right
        when "lt" then comparable?(left, right) && left < right
        when "le" then comparable?(left, right) && left <= right
        when "gt" then comparable?(left, right) && left > right
        when "ge" then comparable?(left, right) && left >= right
        else false
        end
      end

      def comparable?(left, right)
        left.is_a?(Integer) && right.is_a?(Integer)
      end
    end

    # Seeds declared state-slot defaults (#644): the entry-root wrapper
    # installs each default into the fresh parse's capture store, then
    # delegates to the entry's root atom. One wrapper per entry keeps
    # defaults per-parse (no state survives across parses) and lets
    # older engines reject the unknown atom loudly instead of silently
    # ignoring the declared initial values.
    class StateSeed < StateBase
      def initialize(atom, defaults)
        super()
        @atom = atom
        @defaults = defaults
      end

      attr_reader :atom, :defaults

      def try(source, context, consume_all)
        mark_unsafe(context)
        @defaults.each do |slot, value|
          context.captures[slot.to_sym] = seed_copy(value)
        end
        @atom.apply(source, context, consume_all)
      end

      def to_s_inner(_prec)
        "seed(#{@defaults.keys.join(', ')})"
      end

      private

      def seed_copy(value)
        case value
        when Array, Hash then value.dup
        else value
        end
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
