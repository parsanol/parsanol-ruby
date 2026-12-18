# frozen_string_literal: true

module Parsanol
  module PARG
    # PARG intermediate representation node.
    #
    # kind + payload slots:
    #   [:lit,   string, fold]            literal; fold = case-insensitive
    #   [:class, ranges]                  byte ranges [[lo, hi], ...]
    #   [:seq,   items]
    #   [:alt,   branches]                ordered choice
    #   [:rep,   child, min, max]         max nil = unbounded
    #   [:opt,   child]                   maybe (0..1)
    #   [:pred,  positive, child]         &x / !x
    #   [:cap,   name, child]             x as name
    #   [:ref,   name]                    rule reference
    #   [:table, table, column, ignore_case]  alternatives expanded from
    #                                     data; ignore_case = match each
    #                                     value as a folded `%i`-style literal
    Node = Struct.new(:kind, :a, :b, :c)
  end
end
