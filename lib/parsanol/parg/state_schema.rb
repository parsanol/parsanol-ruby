# frozen_string_literal: true

module Parsanol
  module PARG
    # Compile-time validation of a grammar's state-machine program
    # against its slot declarations (#644).
    #
    # Checks every state atom in every rule:
    # - the slot is declared (`state <slot>: <type>`)
    # - the operation matches the slot's declared kind (scalar text,
    #   stack, counter, map)
    # - `copy` connects same-kind slots
    # - `switch` arms are reachable (no duplicate literal arm, no arm
    #   after the `_` default, no duplicate default) and their
    #   condition operands match the switched slot's kind
    # - switch arm rules resolve
    #
    # Findings carry the enclosing rule and the source line/column
    # (resolved from the parser-recorded node offsets). All findings in
    # one pass are reported together on the raised CompileError's
    # `diagnostics`.
    class StateSchema
      Diagnostic = Struct.new(:rule, :line, :column, :message) do
        def location
          rule ? "rule #{rule}: line #{line}, column #{column}" : "line #{line}, column #{column}"
        end

        def to_s
          "#{location}: #{message}"
        end

        def to_h
          { rule: rule, line: line, column: column, message: message }
        end
      end

      TEXT_OPS = %w[eq ne].freeze
      COUNTER_OPS = %w[eq ne lt le gt ge].freeze

      def initialize(document)
        @document = document
        @kinds = document.states.transform_values { |type| Document::STATE_KINDS[type] }
        @diagnostics = []
      end

      def validate!
        @document.rules.each { |rule, node| walk(rule, node) }
        return if @diagnostics.empty?

        raise CompileError.new(
          @diagnostics.join("\n"),
          diagnostics: @diagnostics.map(&:to_h),
        )
      end

      # The reported findings (empty after a clean validate!).
      attr_reader :diagnostics

      private

      def walk(rule, node)
        return unless node.is_a?(Node)

        case node.kind
        when :seq, :alt then node.a.each { |child| walk(rule, child) }
        when :rep, :opt, :state_scope then walk(rule, node.a)
        when :pred, :cap then walk(rule, node.b)
        when :set
          check_slot_access(rule, node, node.a, node.c, :string, "set")
          walk(rule, node.b) if node.b.is_a?(Node)
        when :state_push
          check_slot(rule, node, node.a, :stack, "push")
          walk(rule, node.b) if node.b.is_a?(Node)
        when :state_pop, :state_peek, :state_shift
          check_slot(rule, node, node.a, :stack, node.kind.to_s.delete_prefix("state_"))
        when :state_inc, :state_dec, :state_count
          check_slot(rule, node, node.a, :counter, node.kind.to_s.delete_prefix("state_"))
        when :state_copy
          src_kind = check_slot(rule, node, node.a, nil, "copy")
          dst_kind = check_slot(rule, node, node.b, nil, "copy")
          if src_kind && dst_kind && src_kind != dst_kind
            report(rule, node, "copy #{node.a} -> #{node.b}: slot kind mismatch " \
                               "(#{src_kind} -> #{dst_kind})")
          end
        when :state_eq
          check_slot_access(rule, node, node.a, node.c, :string, "eq")
        when :state_match
          check_slot_access(rule, node, node.a, node.b, :string, "state")
        when :switch
          check_switch(rule, node)
        end
      end

      # A slot path access: a scalar slot (no key) or a map slot entry
      # (key present). `expected` is the required kind for a scalar
      # access; map accesses require a map slot.
      def check_slot_access(rule, node, slot, key, expected, op_name)
        if key
          check_slot(rule, node, slot, :map, "#{op_name}(#{slot}.#{key})")
        else
          check_slot(rule, node, slot, expected, op_name)
        end
      end

      # Returns the canonical kind when the slot is declared, nil when
      # the slot is undeclared (reported). When `expected` is non-nil a
      # kind mismatch is reported.
      def check_slot(rule, node, slot, expected, op_name)
        kind = @kinds[slot.to_s]
        if kind.nil?
          report(rule, node,
                 "#{op_name}: undeclared state slot #{slot.inspect} " \
                 "(declare it in the grammar header as `state #{slot}: <type>`)")
          return nil
        end
        if expected && kind != expected
          report(rule, node,
                 "#{op_name}: slot #{slot.inspect} is declared #{@document.states[slot.to_s]}, " \
                 "but this operation requires a #{expected} slot")
        end
        kind
      end

      def check_switch(rule, node)
        slot = node.a
        key = node.c
        base_kind = base_switch_kind(rule, node, slot, key)
        arms = node.b
        offsets = @document.switch_arm_offsets[node] || []
        seen_default = false
        literals = {}
        seen_conditions = {}

        arms.each_with_index do |(matcher, arm_rule), index|
          arm_offset = offsets[index] || @document.node_offsets[node]
          check_arm_rule(rule, arm_rule, arm_offset)

          if matcher == :default
            if seen_default
              report_at(rule, arm_offset, "duplicate `_` default switch arm")
            end
            seen_default = true
            next
          end

          if seen_default
            report_at(rule, arm_offset,
                      "unreachable switch arm -> #{arm_rule}: arms after the `_` default are dead")
            next
          end

          if matcher.is_a?(String)
            check_literal_arm(rule, base_kind, matcher, literals, arm_offset)
          elsif matcher.is_a?(Array) && matcher.first == :cond
            check_condition_arm(rule, base_kind, matcher, seen_conditions, arm_offset)
          else
            report_at(rule, arm_offset, "malformed switch arm matcher #{matcher.inspect}")
          end
        end
      end

      def base_switch_kind(rule, node, slot, key)
        kind = @kinds[slot.to_s]
        if kind.nil?
          report(rule, node,
                 "switch(#{slot}): undeclared state slot #{slot.inspect} " \
                 "(declare it in the grammar header as `state #{slot}: <type>`)")
          return nil
        end
        if key
          if kind != :map
            report(rule, node,
                   "switch(#{slot}.#{key}): slot #{slot.inspect} is declared " \
                   "#{@document.states[slot.to_s]}, but a keyed switch requires a map slot")
            return nil
          end
          return :string
        end
        unless %i[string counter].include?(kind)
          report(rule, node,
                 "switch(#{slot}): cannot switch on a #{kind} slot" \
                 "#{' without a key (`slot.key`)' if kind == :map}")
          return nil
        end
        kind
      end

      def check_arm_rule(rule, arm_rule, offset)
        return if @document.rules.key?(arm_rule)
        return if Compiler::BUILTIN_CLASSES.key?(arm_rule)
        return if @document.customs.key?(arm_rule)

        report_at(rule, offset, "switch arm references unknown rule #{arm_rule.inspect}")
      end

      def check_literal_arm(rule, base_kind, literal, literals, offset)
        if base_kind == :counter
          report_at(rule, offset,
                    "literal switch arm #{literal.inspect} on a counter slot — " \
                    "use an integer condition (e.g. `== 0`)")
          return
        end
        return unless base_kind == :string # base error already reported

        if literals.key?(literal)
          report_at(rule, offset,
                    "unreachable switch arm #{literal.inspect}: a duplicate arm " \
                    "already matches (the later arm is dead)")
        else
          literals[literal] = true
        end
      end

      def check_condition_arm(rule, base_kind, matcher, seen_conditions, offset)
        _tag, op, operand_kind, value = matcher
        unless (TEXT_OPS + %w[lt le gt ge]).include?(op)
          report_at(rule, offset, "unknown switch condition operator #{op.inspect}")
          return
        end
        return if base_kind.nil?

        case operand_kind
        when :text
          if base_kind != :string
            report_at(rule, offset,
                      "text condition #{op} #{value.inspect} on a #{base_kind} slot")
            return
          end
          unless TEXT_OPS.include?(op)
            report_at(rule, offset,
                      "comparison #{op} is not supported on text slots — use `==` or `!=`")
            return
          end
        when :int
          unless base_kind == :counter
            report_at(rule, offset,
                      "integer condition #{op} #{value} on a #{base_kind} slot")
            return
          end
        when :slot
          other_kind = @kinds[value.to_s]
          if other_kind.nil?
            report_at(rule, offset,
                      "switch condition compares against undeclared state slot " \
                      "#{value.inspect} (declare it in the grammar header)")
            return
          end
          if other_kind != base_kind
            report_at(rule, offset,
                      "switch condition compares a #{base_kind} slot against " \
                      "#{value.inspect} (#{other_kind})")
            return
          end
          if base_kind == :string && !TEXT_OPS.include?(op)
            report_at(rule, offset,
                      "comparison #{op} is not supported on text slots — use `==` or `!=`")
            return
          end
        else
          report_at(rule, offset, "malformed switch condition operand #{operand_kind.inspect}")
          return
        end

        signature = [op, operand_kind, value]
        if seen_conditions.key?(signature)
          report_at(rule, offset,
                    "unreachable switch arm: an identical condition appeared earlier")
        else
          seen_conditions[signature] = true
        end
      end

      def report(rule, node, message)
        report_at(rule, @document.node_offsets[node], message)
      end

      def report_at(rule, offset, message)
        line, column = @document.position_for(offset)
        @diagnostics << Diagnostic.new(rule, line, column, message)
      end
    end
  end
end
