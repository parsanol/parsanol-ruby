# frozen_string_literal: true

module Parsanol
  module PARG
    # PARG intermediate representation node.
    #
    # kind + payload slots:
    #   [:lit,   string, fold]            literal; fold = case-insensitive
    #   [:class, ranges, fold]            byte ranges [[lo, hi], ...]
    #   [:category, code, fold]           %p{…} general category
    #   [:named_class, name, fold]        %c{…} named character class
    #   [:shorthand, letter, fold]        \w \W \d \D \s \S
    #   [:boundary, positive]             \b / \B word boundary predicate
    #   [:seq,   items]
    #   [:alt,   branches]                ordered choice
    #   [:rep,   child, min, max]         max nil = unbounded (greedy)
    #   [:lazy_rep, child, min, max]      lazy: minimal match, expands on
    #                                     continuation failure (ruby#641)
    #   [:opt,   child]                   maybe (0..1)
    #   [:lazy_opt, child]                lazy maybe: absent until the
    #                                     continuation fails (ruby#641)
    #   [:pred,  positive, child]         &x / !x
    #   [:viable]                         ~ the continuation-viability
    #                                     predicate (rs#1210): zero-width,
    #                                     succeeds iff the enclosing
    #                                     continuation (the pending tail of
    #                                     every enclosing sequence and
    #                                     repetition up to the root) can
    #                                     complete the parse from here
    #   [:cap,   name, child, offset]     x as name (offset = name token)
    #   [:ref,   name]                    rule reference
    #   [:table, table, column, ignore_case]  alternatives expanded from
    #                                     data; ignore_case = match each
    #                                     value as a folded `%i`-style literal
    Node = Struct.new(:kind, :a, :b, :c)
  end
end
