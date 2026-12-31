# frozen_string_literal: true

module Parsanol
  module Atoms
    # Continuation-viability predicate (rs#1210): the PARG `~` atom.
    #
    # Zero-width: succeeds without consuming input and yields nil. It
    # succeeds iff the *enclosing continuation* — the pending tail of
    # every enclosing sequence and repetition (another iteration or the
    # loop exit), up through the root — can complete the parse from the
    # current position. The Rust engines implement the predicate over
    # their continuation-frame stack; the pure-Ruby interpreter carries
    # no frame stack and refuses it loudly rather than guessing.
    class Viable < Base
      def try(_source, _context, _consume_all)
        raise NotImplementedError,
              "the continuation-viability predicate (~) is implemented by " \
              "the native engines; parse with mode: :native"
      end

      def to_s_inner(_prec)
        "~"
      end
    end
  end
end
