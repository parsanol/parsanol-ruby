# frozen_string_literal: true

module Parsanol
  module PARG
    # Capture-path introspection (parsanol-ruby#645): a deterministic
    # schema of the explicit `as` captures an entry's grammar produces,
    # derived from the compiled artifact's grammar (no envelope field,
    # so nothing crosses the cross-engine wire; engine parity is the
    # artifact's own).
    #
    # Each capture path is the dot-joined chain of enclosing capture
    # names (`section.name`, `pair.number`), sorted by path. `kind` is
    # `"leaf"` when the capture's value carries no nested capture and
    # `"composite"` when it does. `repeated` mirrors the binding-path
    # validation predicate (Lints::CaptureTree): true when the capture
    # sits under a repetition or directly wraps one. Edition-2 implicit
    # `Named` wrappers are compiler structure, not grammar-authored
    # captures, and are not listed.
    module CapturePaths
      module_function

      # Schema for one entry of a document.
      def for_entry(document, entry_name)
        rule = document.entries.fetch(entry_name)
        Introspector.new(document, rule).schema(entry_name)
      end

      # Schema per entry, in the document's entry declaration order.
      def for_document(document)
        document.entries.keys.to_h do |entry_name|
          [entry_name.to_s, for_entry(document, entry_name)]
        end
      end

      # Walks a rule expression keeping the enclosing-capture path and
      # the repetition context, collecting every explicit capture.
      class Introspector
        def initialize(document, root_rule)
          @document = document
          @root_rule = root_rule
          @captures = {}
          @visited = {}
        end

        def schema(entry_name)
          walk(rule_body(@root_rule), nil, false)
          sorted_paths = @captures.keys.sort
          captures = sorted_paths.map do |path|
            record = @captures[path]
            composite = sorted_paths.any? { |other| other.start_with?("#{path}.") }
            {
              "path" => path,
              "name" => record["name"],
              "kind" => composite ? "composite" : "leaf",
              "repeated" => record["repeated"],
            }
          end
          {
            "entry" => entry_name.to_s,
            "root" => @root_rule.to_s,
            "captures" => captures,
            "labels" => captures.map { |capture| capture["name"] }.uniq.sort,
          }
        end

        private

        def rule_body(name)
          @document.rules[name]
        end

        def record(path, name, repeated)
          slot = (@captures[path] ||= { "path" => path, "name" => name, "repeated" => false })
          slot["repeated"] ||= repeated
        end

        # `path` is the enclosing capture chain (nil at the entry root);
        # `under_rep` is the repetition context (V3: a repetition's maps
        # are array elements, so the captures inside stay under it).
        def walk(node, path, under_rep)
          return if node.nil?

          case node.kind
          when :cap
            name = node.a.to_s
            full = path ? "#{path}.#{name}" : name
            repeated = under_rep || node.b&.kind == :rep
            record(full, name, repeated)
            walk(node.b, full, repeated)
          when :ref
            target = node.a
            return unless @document.rules.key?(target)

            state = [target, path, under_rep]
            return if @visited[state]

            @visited[state] = true
            walk(@document.rules[target], path, under_rep)
          when :seq, :alt
            node.a.each { |child| walk(child, path, under_rep) }
          when :pred
            walk(node.b, path, under_rep)
          when :state_push
            walk(node.b, path, under_rep) if node.b.is_a?(Node)
          when :rep
            walk(node.a, path, true)
          when :opt
            walk(node.a, path, under_rep)
          end
        end
      end
    end
  end
end
