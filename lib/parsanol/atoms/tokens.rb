# frozen_string_literal: true

module Parsanol
  module Atoms
    # PARG lexer token layer atoms (parsanol-rs#1105 / parsanol-ruby#1105).
    # The wire contract is the Rust engine's: the `Token` atom matches the
    # token a `Tokens` layer's lex produced for a named token type, and the
    # `Tokens` wrapper installs that layer before delegating to the entry
    # root. Both are pure data — the native engine executes them; the pure
    # Ruby interpreter does not implement the lexer yet and fails loudly.
    class Token < Base
      attr_reader :name

      def initialize(name)
        super()
        @name = name.to_s
      end

      def cached?
        false
      end

      def try(_source, _context, _consume_all)
        raise NotImplementedError,
              "token(#{@name}) requires the native engine's lexer token layer; " \
              "the pure Ruby interpreter does not implement PARG token " \
              "references yet — parse with mode: :native"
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

      def try(_source, _context, _consume_all)
        raise NotImplementedError,
              "the PARG token layer (mode #{@layer.default_mode}) requires the " \
              "native engine's lexer; the pure Ruby interpreter does not " \
              "implement it yet — parse with mode: :native"
      end

      def to_s_inner(_prec)
        "tokens(#{@layer.default_mode})"
      end
    end
  end
end
