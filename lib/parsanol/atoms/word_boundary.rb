# frozen_string_literal: true

module Parsanol
  module Atoms
    # Word-boundary predicate (parsanol-ruby#642): `\b` / `\B` in PARG.
    #
    # Zero-width: succeeds without consuming input and yields nil.
    # At a position between the code point before and the code point
    # after (either side may be absent at input start/end):
    #
    #   boundary holds  iff  word(left) != word(right)
    #
    # An absent side counts as a non-word character. "Word" is the
    # documented PARG word-character set — the same Unicode set the
    # `\w` shorthand matches:
    #
    #   [\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}]
    #
    # The definition is identical in every engine (Rust walker, Rust
    # bytecode VM, and this Ruby atom): combining marks stay inside a
    # word run, and scripts beyond ASCII are word characters.
    class WordBoundary < Base
      # The documented PARG word-character set (UTS#18 word
      # characters: Alphabetic + M + Nd + Pc + Join_Control).
      WORD_CHAR_PATTERN = '[\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}]'

      # One code point against the word set. Frozen so it is shareable: a
      # non-main Ractor applies boundary atoms too (Context law — global
      # read-only content is shared; ruby#719).
      WORD_CHAR = Regexp.new("\\A#{WORD_CHAR_PATTERN}\\z").freeze

      attr_reader :positive

      def initialize(positive: true)
        super()
        @positive = positive
      end

      def try(source, context, _consume_all)
        at = source.bytepos
        input = source.input
        before = input.byteslice(0, at)
        after = input.byteslice(at, input.bytesize - at)
        matched = word_char?(before&.[](-1)) != word_char?(after&.[](0))
        return ok(nil) if matched == @positive

        message = @positive ? "expected a word boundary" : "expected no word boundary"
        context.err_at(self, source, message, at)
      end

      def to_s_inner(_prec)
        @positive ? "\\b" : "\\B"
      end

      private

      def word_char?(char)
        !char.nil? && WORD_CHAR.match?(char)
      end
    end
  end
end
