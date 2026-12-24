# frozen_string_literal: true

module Parsanol
  module PARG
    # Visitor over the PARG IR (OCP): transformations and analyses walk the
    # tree through #visit instead of hand-rolled case statements.
    class Visitor
      # Deep-frozen shareable (the nested arrays too): a Visitor walk
      # inside a non-main Ractor reads it (ruby#719).
      CHILDREN = Parsanol::RactorSupport.shareable_value(
        {
          lit: [], class: [], category: [], named_class: [], shorthand: [],
          boundary: [], re: [], ref: [],
          seq: :a, alt: :a, rep: %i[a], opt: %i[a], lazy_rep: %i[a],
          lazy_opt: %i[a], pred: %i[b], cap: %i[b],
          table: []
        },
      ).freeze

      def initialize(node)
        @node = node
      end

      # Yields every node (self first, depth-first), or returns an
      # Enumerator without a block.
      def each(&block)
        return enum_for(:each) unless block

        walk(@node, block)
      end

      def map(&)
        rewrite(@node, &)
      end

      private

      def walk(node, block)
        return unless node.is_a?(Node)

        block.call(node)
        child_nodes(node).each { |child| walk(child, block) }
      end

      def child_nodes(node)
        case (accessors = CHILDREN[node.kind])
        when :a then node.a
        when Array then accessors.map { |sym| node.public_send(sym) }
        else []
        end
      end

      # Rebuilds the tree: the block returns a replacement node or nil to
      # keep the original; children are rewritten first (bottom-up).
      def rewrite(node, &)
        return node unless node.is_a?(Node)

        case node.kind
        when :seq, :alt
          Node.new(node.kind, node.a.map { |child| rewrite(child, &) }, node.b, node.c)
        when :rep, :lazy_rep, :opt, :lazy_opt
          Node.new(node.kind, rewrite(node.a, &), node.b, node.c)
        when :pred, :cap
          Node.new(node.kind, node.a, rewrite(node.b, &), node.c)
        else
          yield(node) || node
        end
      end
    end
  end
end
