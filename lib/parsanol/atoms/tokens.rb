# frozen_string_literal: true

module Parsanol
  module Atoms
    # PARG lexer token layer atoms (parsanol-rs#1105 / parsanol-ruby#1105).
    # The wire contract is the Rust engine's: the `Token` atom matches the
    # token a `Tokens` layer's lex produced for a named token type, and the
    # `Tokens` wrapper installs that layer before delegating to the entry
    # root. The pure-Ruby interpreter runs the lexer pass itself
    # (Parsanol::TokenTable); the bytecode VM declines token-layer
    # grammars and falls back to the interpreter.
    class Token < Base
      attr_reader :name

      def initialize(name)
        super()
        @name = name.to_s
      end

      def cached?
        false
      end

      # Matches the token at the current position (hidden and skipped
      # spans before it are walked over) when the named token type
      # produced it; the match consumes through the hidden tokens that
      # follow and yields the token's text. `"EOF"` is the reserved
      # zero-width end-of-stream token. A position no token begins at, or
      # a token of another type, fails the parse.
      def try(source, context, _consume_all)
        table = context.token_table
        unless table
          raise Parsanol::GrammarError,
                "Token(#{@name.inspect}) reached without a lexer token " \
                "layer: the grammar carries no Tokens wrapper"
        end

        pos = source.bytepos
        start = table.visible_start(pos)
        entry = start && table.token_at(start)
        if entry && entry[0] == @name
          token_end = entry[1]
          content = source.input.byteslice(start, token_end - start)
          source.bytepos = table.visible_start(token_end) || token_end
          return ok(source.slice(start, content))
        end

        fail_pos = start || pos
        context.err_at(self, source, "expected token #{@name}", fail_pos)
      end

      # Canonical expected-terminal label: the token type name, as the
      # Rust engine reports it.
      def failure_label
        @name
      end

      def to_s_inner(_prec)
        "token(#{@name})"
      end
    end

    # A grammar's lexer token layer: ordered token rules per mode, run
    # before the parser. The layer's rules carry the compiled body atoms
    # (the Ruby atoms built from the token rule bodies) so the serializer
    # emits the same atom graph the Rust frontend flattens.
    class Tokens < Base
      # One compiled token rule: name, compiled body atom, lexer commands.
      Rule = Struct.new(:name, :atom, :commands)
      # One mode's rules in declaration order.
      Mode = Struct.new(:name, :rules)
      # The layer: starting mode and modes in declaration order.
      Layer = Struct.new(:default_mode, :modes)

      attr_reader :atom, :layer

      def initialize(atom, layer)
        super()
        @atom = atom
        @layer = layer
      end

      def cached?
        false
      end

      # Lexes the input once for this parse (the table lives on the parse
      # context, so backtracking and repeated entries reuse it), then
      # delegates to the entry root atom.
      def try(source, context, consume_all)
        context.token_table ||= Parsanol::TokenTable.lex(@layer, source.input)
        @atom.apply(source, context, consume_all)
      end

      def to_s_inner(_prec)
        "tokens(#{@layer.default_mode})"
      end
    end
  end
end
