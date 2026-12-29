# frozen_string_literal: true

module Parsanol
  # The pure-Ruby lexer pass for the PARG lexer token layer (rs#1105): a
  # `tokens { ... }` block's ordered token rules per mode, run once over
  # the input before the parser, and the token table the parser's Token
  # atoms read.
  #
  # The semantics are the Rust engine's (portable/token_layer.rs):
  #
  # - **Longest match across the active mode's token rules.** A rule's
  #   top-level Alternative arms are separate candidates (ANTLR's
  #   maximal munch across a rule's alternatives); inside an arm PEG
  #   semantics apply. Ties break by declaration order. A zero-length
  #   match never wins.
  # - **Commands** run in order after the match: `skip` drops the matched
  #   text, `more` continues the current token (the next match appends —
  #   the token spans from the first `more` rule's start), `type(T)` sets
  #   the emitted token's type, `channel(C)` sends the token to channel
  #   `C` (any channel but the default is invisible to the parser),
  #   `mode(M)`/`pushMode(M)`/`popMode` change the mode (the push stack is
  #   unbounded; a `popMode` on an empty stack keeps the current mode). Of
  #   `skip`/`more`, the last one listed wins.
  # - **Error token.** A position no rule matches lexes a one-code-point
  #   error token: it is not skipped and no Token atom matches it, so the
  #   parse fails there.
  # - **Hidden and skipped spans** are invisible to the parser: a Token
  #   atom advances over them (before and after its token).
  # - **`EOF`** is the reserved end-of-stream token: a zero-length token
  #   at the end of the default-channel stream, so `Token("EOF")`
  #   succeeds after any trailing hidden tokens and consumes nothing.
  class TokenTable
    EOF_TOKEN_NAME = "EOF"
    # The channel names `channel(…)` treats as the parser-visible default
    # channel, as the Rust engine's `is_default_channel` does.
    DEFAULT_CHANNELS = ["", "DEFAULT_TOKEN_CHANNEL", "DEFAULT", "0"].freeze
    # The row kinds a parser can see (and a Token atom answers): hidden
    # and skipped spans are walked over.
    VISIBLE_KINDS = %i[token error].freeze

    # One lexed span of the input: [start, finish) bytes with a kind.
    # :token (parser-visible; +name+ is its token type), :hidden (a
    # non-default channel token), :skipped (a `-> skip` match or the text
    # a `more` chain dropped), :error (a one-code-point error token).
    Row = Struct.new(:start, :finish, :kind, :name)

    attr_reader :rows, :names, :input_len

    # Lex +input+ under +layer+ (an Atoms::Tokens::Layer), returning the
    # token table for this parse.
    def self.lex(layer, input)
      Lexer.new(layer, input).lex
    end

    def initialize(rows, names, input_len)
      @rows = rows
      @names = names
      @input_len = input_len
      @next_visible = compute_next_visible(rows)
    end

    # The start of the first parser-visible row at or after +pos+, when
    # +pos+ is exactly a row boundary: hidden and skipped spans are walked
    # over. nil when +pos+ is not a row start (inside a token or past the
    # input) — no token begins there.
    def visible_start(pos)
      index = row_at(pos)
      return nil unless index

      row = @rows[index]
      return pos if VISIBLE_KINDS.include?(row.kind)

      following = @next_visible[index]
      following.nil? ? @input_len : @rows[following].start
    end

    # The token starting exactly at +pos+: its type name and finish offset.
    # nil when no parser-visible token starts there (a hidden/skipped
    # span, an error row, the middle of a token, or past the input).
    def token_at(pos)
      index = row_at(pos)
      return nil unless index

      row = @rows[index]
      row.kind == :token ? [row.name, row.finish] : nil
    end

    # The number of lexed rows (including hidden/skipped/error/EOF).
    def row_count
      @rows.size
    end

    private

    # The index of the row starting exactly at +pos+, if any. Rows
    # partition [0, input_len], so their starts are strictly increasing
    # and a binary search is exact.
    def row_at(pos)
      return nil if pos.negative? || pos > @input_len

      low = 0
      high = @rows.size - 1
      while low <= high
        mid = (low + high) / 2
        start = @rows[mid].start
        if start == pos
          return mid
        elsif start < pos
          low = mid + 1
        else
          high = mid - 1
        end
      end
      nil
    end

    # Per row: the index of this row or the next parser-visible row
    # (:token / :error), nil when none follows; computed backwards.
    def compute_next_visible(rows)
      next_visible = Array.new(rows.size)
      following = nil
      (rows.size - 1).downto(0) do |index|
        following = index if VISIBLE_KINDS.include?(rows[index].kind)
        next_visible[index] = following
      end
      next_visible
    end

    # Runs the layer's rules over the input, producing the TokenTable.
    class Lexer
      # The in-progress token of a `more` chain.
      Pending = Struct.new(:start, :type_override, :last_name)

      def initialize(layer, input)
        @layer = layer
        @input = input
        @input_len = input.bytesize
        @modes = {}
        layer.modes.each { |mode| @modes[mode.name.to_s] = mode.rules }
        @names = []
      end

      def lex
        validate_layer!
        source = Parsanol::Source.new(@input)
        context = Parsanol::Atoms::Context.new(nil)
        rows = []
        mode = @layer.default_mode.to_s
        stack = []
        pos = 0
        pending = nil

        while pos < @input_len
          rules = @modes[mode]
          raise Parsanol::GrammarError, "unknown lexer mode #{mode.inspect}" unless rules

          end_pos, rule = best_match(rules, source, context, pos)
          unless rule
            # No rule matched: a one-code-point error token (an open `more`
            # chain's span becomes the error token too).
            finish = next_char_boundary(pos)
            start = pending ? pending.start : pos
            pending = nil
            rows << Row.new(start, finish, :error, nil)
            pos = finish
            next
          end

          state = pending || Pending.new(pos, nil, "")
          pending = nil
          emission, mode, hidden = apply_commands(rule, state, mode, stack)
          case emission
          when :more
            state.last_name = rule.name.to_s
            pending = state
          when :skip
            rows << Row.new(state.start, end_pos, :skipped, nil)
          else
            name = state.type_override || rule.name.to_s
            intern(name)
            rows << Row.new(state.start, end_pos,
                            hidden ? :hidden : :token, name)
          end
          pos = end_pos
        end

        # A `more` chain still open at end of input emits with the last
        # `more` rule's type (or its `type()` override).
        if pending
          name = pending.type_override || pending.last_name
          intern(name)
          rows << Row.new(pending.start, @input_len, :token, name)
        end

        # The reserved zero-length EOF token at the end of the stream.
        intern(EOF_TOKEN_NAME)
        rows << Row.new(@input_len, @input_len, :token, EOF_TOKEN_NAME)
        TokenTable.new(rows, @names, @input_len)
      end

      private

      # Check the layer's wiring before lexing: the default mode exists,
      # no rule carries the reserved EOF name, and no token rule body
      # reaches a Token/Tokens atom (a token rule is character-level).
      def validate_layer!
        unless @modes.key?(@layer.default_mode.to_s)
          raise Parsanol::GrammarError,
                "lexer default mode #{@layer.default_mode.inspect} is not defined"
        end

        @modes.each do |mode_name, rules|
          rules.each do |rule|
            if rule.name.to_s == EOF_TOKEN_NAME
              raise Parsanol::GrammarError,
                    "lexer rule in mode #{mode_name.inspect} uses the reserved " \
                    "token name #{EOF_TOKEN_NAME.inspect}"
            end
            next unless reaches_token_atom?(rule.atom)

            raise Parsanol::GrammarError,
                  "lexer rule #{rule.name.to_s.inspect} body reaches a " \
                  "Token/Tokens atom: a token rule is character-level"
          end
        end
      end

      # Longest match across the active mode's rules; ties keep the first
      # rule (strict `>`). Returns [end_pos, rule] or [nil, nil].
      def best_match(rules, source, context, pos)
        best_end = nil
        best_rule = nil
        rules.each do |rule|
          end_pos = longest_match(source, context, rule.atom, pos)
          next unless end_pos && end_pos > pos && (best_end.nil? || end_pos > best_end)

          best_end = end_pos
          best_rule = rule
        end
        return [nil, nil] unless best_rule

        [best_end, best_rule]
      end

      # The longest match of one token rule at +pos+, nil when the rule
      # cannot match there. The rule's top-level Alternative arms are
      # separate candidates (maximal munch across a rule's alternatives);
      # the candidates run on a scratch source/context so token rule
      # evaluation never touches the parse's captures or reporter.
      def longest_match(source, context, rule_atom, pos)
        best = nil
        rule_candidates(rule_atom).each do |candidate|
          source.bytepos = pos
          success, = candidate.apply(source, context, false)
          next unless success

          end_pos = source.bytepos
          best = end_pos if end_pos > pos && (best.nil? || end_pos > best)
        end
        best
      end

      # The alternative candidates of a token rule body: the Entity/Named
      # wrapper chain is followed, and a reached top-level Alternative
      # contributes its arms.
      def rule_candidates(rule_atom)
        current = rule_atom
        seen = {}.compare_by_identity
        until seen[current]
          seen[current] = true
          case current
          when Parsanol::Atoms::Entity, Parsanol::Atoms::Named
            current = current.parslet
          else
            break
          end
        end
        if current.is_a?(Parsanol::Atoms::Alternative)
          current.alternatives
        else
          [current]
        end
      end

      # Runs the matched rule's commands in order; returns the emission,
      # the (possibly switched) mode, and whether the token is hidden.
      def apply_commands(rule, state, mode, stack)
        emission = :emit
        hidden = false
        rule.commands.each do |command|
          case command.kind
          when :skip then emission = :skip
          when :more then emission = :more
          when :type then state.type_override = command.arg.to_s
          when :channel then hidden = !default_channel?(command.arg.to_s)
          when :mode
            mode = known_mode!(command.arg.to_s)
          when :push_mode
            stack.push(mode)
            mode = known_mode!(command.arg.to_s)
          when :pop_mode
            previous = stack.pop
            mode = previous if previous
          else
            raise Parsanol::GrammarError,
                  "unknown lexer command #{command.kind.inspect}"
          end
        end
        [emission, mode, hidden]
      end

      def intern(name)
        @names << name unless @names.include?(name)
      end

      def default_channel?(channel)
        DEFAULT_CHANNELS.include?(channel)
      end

      def known_mode!(mode)
        return mode if @modes.key?(mode)

        raise Parsanol::GrammarError, "unknown lexer mode #{mode.inspect}"
      end

      # The end of the code point at +pos+ (one character, or input end).
      def next_char_boundary(pos)
        rest = @input.byteslice(pos, @input_len - pos)
        character = rest && rest[0]
        finish = character ? pos + character.bytesize : pos + 1
        [finish, @input_len].min
      end

      # Whether +start+ reaches a Token or Tokens atom through the grammar
      # graph (bounded by the identity visited set, so a malformed cyclic
      # chain terminates).
      def reaches_token_atom?(start)
        stack = [start]
        seen = {}.compare_by_identity
        until stack.empty?
          atom = stack.pop
          next if seen[atom]

          seen[atom] = true
          case atom
          when Parsanol::Atoms::Token, Parsanol::Atoms::Tokens
            return true
          when Parsanol::Atoms::Sequence
            stack.concat(atom.parslets)
          when Parsanol::Atoms::Alternative
            stack.concat(atom.alternatives)
          when Parsanol::Atoms::Repetition, Parsanol::Atoms::Named,
               Parsanol::Atoms::Entity, Parsanol::Atoms::Cut
            stack << atom.parslet
          when Parsanol::Atoms::Lookahead
            stack << atom.bound_parslet
          when Parsanol::Atoms::Ignored
            stack << atom.wrapped_atom if atom.wrapped_atom
          when Parsanol::Atoms::Capture
            stack << atom.inner_atom
          when Parsanol::Atoms::Scope
            inner = begin
              atom.block.call
            rescue StandardError
              nil
            end
            stack << inner if inner
          end
        end
        false
      end
    end
  end
end
