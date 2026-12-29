# frozen_string_literal: true

require "json"

module Parsanol
  module PARG
    # Applies an entry's artifact bindings to a parsanol-shape parse tree,
    # producing the attribute hash that fills a lutaml class:
    # capture collection -> preprocessing -> type cast -> path assignment.
    module Bindings
      # The declared per-target binding artifact (parsanol-ruby#432).
      autoload :Artifact, "parsanol/parg/bindings/artifact"

      # One compiled binding operation (parsanol-rs#1145): the raw binding
      # record — string keys from the artifact JSON — is compiled once, so
      # the per-parse apply never calls String#to_sym or re-splits a path.
      #   capture      the declared capture name, a Symbol
      #   leaf         the bound map key (the path's tail), a Symbol
      #   type         the declared cast type
      #   preprocess   the declared preprocess step name (nil when none)
      #   steps        the resolved preprocess step list; MISSING_STEPS when
      #                the name is undeclared (the lazy raise stays lazy)
      #   capture_name the declared capture value (the loss-error text)
      #   prefix       the array group's prefix Symbol (nil for scalars)
      Op = Struct.new(:capture, :leaf, :type, :preprocess, :steps,
                      :capture_name, :prefix)

      # One `path[]` group: the prefix split out once — a String for the
      # shape key match, a Symbol for the bound-map key — with its ops in
      # binding order.
      ArrayGroup = Struct.new(:prefix, :prefix_sym, :ops)

      # The compiled per-entry binding program: scalar ops in binding order,
      # array groups in first-appearance order (the old group_by order), and
      # every op in binding order for the loud-loss check.
      Plan = Struct.new(:scalars, :groups, :checks)

      # A preprocess name the artifact does not declare: the ArtifactError
      # stays lazy — raised when a value actually flows through the binding,
      # as it was before the plan was compiled.
      MISSING_STEPS = Object.new.freeze

      module_function

      def apply(artifact, entry, shape)
        bindings = entry["bindings"]
        return {} if bindings.nil? || bindings.empty?

        plan = binding_plan(artifact, bindings)
        captures = collect_captures(shape)
        out = {}
        plan.scalars.each do |op|
          values = captures[op.capture]
          value = values&.first
          next if value.nil?

          out[op.leaf] = finalize_op(artifact, op, value)
        end
        plan.groups.each do |group|
          assign_group(out, artifact, group, captures, shape)
        end
        check_lost!(entry, plan, out, captures)
        out
      end

      # The compiled plan for one entry's bindings, computed once per
      # (artifact, bindings) pair (parsanol-rs#1145). It is a pure function
      # of the binding records and the artifact's preprocess table, so it is
      # Context information (the Ractor law): it lives in the running
      # Context's per-artifact state, keyed by artifact identity (a
      # shareable/frozen artifact never takes an instance-variable write),
      # and the entry's bindings array identity keys the plan — the
      # envelope's arrays are stable, crafted per-call entries compile fresh
      # instead of aliasing another array of equal records.
      def binding_plan(artifact, bindings)
        state = Parsanol::Context.current.artifact_state[artifact] ||= {}
        plans = state[:binding_plans] ||= plan_store
        plans[bindings] ||= compile_plan(artifact, bindings)
      end

      # Plan storage keyed by the bindings array's identity. An identity
      # hash — not ObjectSpace::WeakKeyMap, whose key equality would hash
      # the whole binding-record list on every lookup.
      def plan_store
        {}.compare_by_identity
      end

      # Compile the entry's binding records into a Plan: one pass over the
      # raw records — every string-key -> symbol conversion, path split and
      # preprocess lookup happens here, once.
      def compile_plan(artifact, bindings)
        scalars = []
        groups = []
        groups_by_prefix = {}
        checks = []
        bindings.each do |binding|
          path = binding["path"].to_s
          capture_name = binding["capture"]
          preprocess = binding["preprocess"]
          steps = preprocess.nil? ? nil : preprocess_steps(artifact, preprocess)
          if path.include?("[]")
            prefix = path.split("[]").first
            group = groups_by_prefix[prefix]
            unless group
              group = ArrayGroup.new(prefix, prefix.to_sym, [])
              groups_by_prefix[prefix] = group
              groups << group
            end
            op = Op.new(capture_name.to_sym, leaf_key(binding), binding["type"],
                        preprocess, steps, capture_name, group.prefix_sym)
            group.ops << op
          else
            validate_path!(binding)
            op = Op.new(capture_name.to_sym, path.to_sym, binding["type"],
                        preprocess, steps, capture_name, nil)
            scalars << op
          end
          checks << op
        end

        checks.each(&:freeze)
        groups.each do |group|
          group.ops.freeze
          group.freeze
        end
        Plan.new(scalars.freeze, groups.freeze, checks.freeze).freeze
      end

      # The preprocess step list the artifact's envelope declares under
      # +name+; MISSING_STEPS when the name is undeclared.
      def preprocess_steps(artifact, name)
        artifact.envelope["preprocess"].fetch(name, MISSING_STEPS)
      end

      # One bound value: preprocess (its steps resolved in the plan) then
      # the type cast. A binding whose preprocess name the artifact does
      # not declare raises here, when a value actually reaches it — the
      # pre-plan lazy behaviour.
      def finalize_op(artifact, operation, value)
        name = operation.preprocess
        unless name.nil?
          steps = operation.steps
          if steps.equal?(MISSING_STEPS)
            raise ArtifactError,
                  "preprocess step #{name.inspect} not declared"
          end

          # The vocabulary dispatches through the Preprocess registry (its
          # OCP contract: new ops register there; this apply path never
          # changes). ruby#487: the inline table_lookup case here shadowed
          # the registry, so v1.1 ops compiled but raised unknown-op at
          # first bind — and only in Ruby, diverging from the rs/wasm
          # executor.
          steps.each do |step|
            value = Preprocess.apply(step, value, artifact)
          end
        end
        cast(value, operation.type)
      end

      # The loud-loss check (parsanol-ruby#413): every declared capture the
      # tree carries with a NON-NIL value must reach the bound map. Presence
      # means a non-nil value somewhere in the tree: a fired-but-empty
      # optional capture binds null in the parslet shape, and binding
      # nothing for null is legitimate optionality, not loss
      # (parsanol-ruby#418 — CIE trailing_lang, JIS reaffirmed). Absence in
      # the TREE is legitimate optionality and never raises. Delivery is
      # EITHER the binding's own leaf/prefix reaching the map (the capture
      # may rename on the way — capture "doc_year" binds under path "year",
      # parsanol-ruby#434) OR the capture name appearing as a key anywhere
      # in the map: a `(raw)` binding carries its entire subtree, so
      # captures nested inside a raw-bound ancestor are delivered through
      # it (parsanol-ruby#427 — BS 9113 bundled_list).
      #
      # The map walk is deferred: it is only needed when some binding's own
      # delivery failed, which the normal path never does.
      def check_lost!(entry, plan, out, captures)
        present = {}
        captures.each do |capture, values|
          present[capture] = true if values.any? { |value| !value.nil? }
        end
        lost = nil
        plan.checks.each do |op|
          next unless present[op.capture]
          next if op_bound?(out, op)

          (lost ||= []) << op
        end
        return if lost.nil?

        bound_keys = bound_key_map(out)
        lost = lost.reject { |op| bound_keys.key?(op.capture) }
        return if lost.empty?

        raise BindError,
              "entry #{entry['name'].inspect}: capture " \
              "#{lost.map { |op| op.capture_name.inspect }.join(', ')} " \
              "is present in the parse tree but bound nowhere"
      end

      # Did this op's own binding contribute anything to the bound map?
      # Scalars bind under their leaf key; array groups bind under their
      # prefix. The leaf is the PATH's tail, so a capture-to-path rename
      # reads as delivered when its own path landed (parsanol-ruby#434).
      def op_bound?(out, operation)
        prefix = operation.prefix
        if prefix.nil?
          out.key?(operation.leaf)
        else
          rows = out[prefix]
          rows.is_a?(Array) && rows.any? do |row|
            row.is_a?(Hash) && row.key?(operation.leaf)
          end
        end
      end

      # Every hash key anywhere in the bound map (recursing through hash
      # values and arrays), interned to a Symbol — the raw-ancestor
      # coverage surface of the loud-loss check.
      def bound_key_map(out)
        keys = {}
        walk = lambda do |node|
          case node
          when Hash
            node.each do |key, value|
              keys[key.to_sym] = true
              walk.call(value)
            end
          when Array then node.each(&walk)
          end
        end
        walk.call(out)
        keys
      end

      # Canonical test-value form: one equality surface for capture and
      # example expectations on both sides of the comparison (Slice vs
      # source literal was comparing heterogeneous types). Terminals
      # reduce to their text; structure recurses; keys stringify.
      def canonical(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_s, canonical(item)] }
        when Array then value.map { |item| canonical(item) }
        when nil, true, false, Integer then value
        when Float then JSON.generate(value) # B6: the JSON number text
        else String(value)
        end
      end

      # Whether an expectation key is a capture path ("items[].n") rather
      # than a plain capture/attribute name (parsanol-ruby#648).
      def path_key?(key)
        key.to_s.include?(".") || key.to_s.include?("[")
      end

      # Resolve a capture path over a capture tree or bound map
      # (parsanol-ruby#648). Dot segments walk hash keys; a `name[]`
      # segment unwraps an array field; a plain segment descends arrays
      # transparently. Returns every matched value (empty when the path
      # resolves to nothing).
      def resolve_path(root, path)
        segments = path.to_s.split(".").reject(&:empty?)
        values = [root]
        segments.each do |segment|
          array = segment.end_with?("[]")
          name = array ? segment.delete_suffix("[]") : segment
          values = values.flat_map do |node|
            children = path_children(node, name)
            if array
              children.flat_map { |child| child.is_a?(Array) ? child : [child] }
            else
              children
            end
          end
        end
        values
      end

      def path_children(node, name)
        case node
        when Hash
          if node.key?(name)
            [node[name]]
          elsif node.key?(name.to_sym)
            [node[name.to_sym]]
          else
            []
          end
        when Array
          node.flat_map { |item| path_children(item, name) }
        else
          []
        end
      end

      # Breadth-first capture collection: every hash key contributes its
      # value to that key's ordered list (a key already a Symbol is used
      # as-is; a string converts once). A missing capture reads as nil —
      # the map carries no default proc, so lookups never insert.
      def collect_captures(shape)
        found = {}
        queue = [shape]
        index = 0
        while index < queue.length
          node = queue[index]
          index += 1
          case node
          when Hash
            node.each do |key, value|
              key = key.to_sym unless key.is_a?(Symbol)
              (found[key] ||= []) << value
              queue << value
            end
          when Array then queue.concat(node)
          end
        end
        found
      end

      # Apply one compiled array group: position-aware pairing
      # (parsanol-ruby#381) when the shape nests the group's instances
      # under the PREFIX KEY, each instance's subtree owning its captures
      # — pairing by OCCURRENCE index landed a sparse capture (one that
      # fires in only some instances) on the wrong instance. Per-instance
      # collection fixes the pairing and is identical to the old flat
      # pairing when every instance fires every capture.
      #
      # Identification is strictly keyed: the bare top array of a
      # repetition-root entry is NOT claimed as instances
      # (parsanol-ruby#408/#412 — that fallback claimed per-token rule
      # siblings as group instances, splitting paired captures into
      # single-field rows and sprouting phantom rows for unrelated
      # siblings). A capture outside a keyed instance array keeps the
      # legacy occurrence pairing. Phantom rows materialize as {}
      # (the #408 contract: the engines agree by always emitting the
      # row; the contracted phantom representation is {} , never nil).
      def assign_group(out, artifact, group, captures, shape)
        instances = shape && group_instances(shape, group.prefix, group.prefix_sym)
        if instances
          # parsanol-rs#370: a repetition that fired zero iterations
          # binds no key — the recorded native expectations and the
          # pubid builders rely on the absent reading.
          return if instances.empty?

          list = []
          instances.each do |instance|
            found = collect_captures(instance)
            element = {}
            group.ops.each do |op|
              values = found[op.capture]
              value = values&.first
              next if value.nil?

              element[op.leaf] = finalize_op(artifact, op, value)
            end
            list << element
          end
          out[group.prefix_sym] = list
          return
        end

        count = 0
        group.ops.each do |op|
          values = captures[op.capture]
          count = values.length if values && values.length > count
        end
        return if count.zero?

        # Field names are symbols everywhere else (scalar bindings, element
        # fields); the array prefix must match or `example` lookups miss it.
        list = (out[group.prefix_sym] ||= [])
        count.times do |index|
          element = {}
          group.ops.each do |op|
            values = captures[op.capture]
            value = values && values[index]
            next if value.nil?

            element[op.leaf] = finalize_op(artifact, op, value)
          end
          list << element
        end
      end

      # The `prefix[]` group's instance subtrees: the array under a key
      # naming the prefix, walked in collect_captures' BFS order. There
      # is deliberately NO fallback for a repetition-root entry — a bare
      # top array cannot be told apart from per-token rule siblings
      # (#408/#412), so claiming it is magic; those shapes pair by
      # occurrence instead. +prefix_sym+ is the compiled form of
      # +prefix.to_sym+ (the symbol-key fast path).
      def group_instances(shape, prefix, prefix_sym = nil)
        queue = [shape]
        index = 0
        while index < queue.length
          node = queue[index]
          index += 1
          case node
          when Hash
            node.each do |key, value|
              match = if prefix_sym && key.is_a?(Symbol)
                        key.equal?(prefix_sym)
                      else
                        key.to_s == prefix
                      end
              return value if match && value.is_a?(Array)

              queue << value if value.is_a?(Hash) || value.is_a?(Array)
            end
          when Array then queue.concat(node)
          end
        end
        nil
      end

      def validate_path!(binding)
        path = binding["path"].to_s
        return unless path.include?(".") || path.include?("[")

        raise ArtifactError,
              "binding #{binding['capture'].inspect}: nested path " \
              "#{path.inspect} is not supported; bind the components instead"
      end

      def leaf_key(binding)
        path = binding["path"].to_s
        leaf = path.include?("[]") ? path.split("].").last : path
        leaf.to_sym
      end

      def cast(value, type)
        case type
        when "integer" then Integer(value)
        when "float" then Float(value)
        when "string"
          # Parsanol::Slice (Ruby atom runtime) and native leaf objects are
          # the shape contract's capture leaves; their to_s is the text.
          scalar = value.nil? || value.is_a?(String) || value.is_a?(Numeric) ||
            value == true || value == false || value.is_a?(Parsanol::Slice)
          unless scalar
            raise ArtifactError,
                  "cannot bind a #{value.class} capture to (string); " \
                  "captures must be scalar"
          end

          value.to_s
        when "boolean" then value == true || value.to_s.casecmp("true").zero?
        when "any"
          # The ONE plain shape on every engine (ruby#383): scalars and
          # capture leaves render as their text, named groups as plain
          # string-keyed hashes, repeats as arrays — so (any)-bound keys
          # survive a cross-engine gate without consumer shims.
          plain(value)
        when "text"
          # The matched span as text (ruby#382): a capture whose body
          # carries inner captures binds a hash of them; (text) returns
          # the span those captures jointly matched while the inner
          # captures still fire as their own bindings.
          span_text(value)
        else value
        end
      end

      # The matched span of a capture value: the byte range from the
      # first to the last slice in the subtree, cut from the input the
      # slices carry. A plain Slice or String is already its span.
      def span_text(value)
        return value.to_s if value.is_a?(Parsanol::Slice) || value.is_a?(String)

        slices = []
        walk = lambda do |node|
          case node
          when Parsanol::Slice then slices << node
          when Hash then node.each_value { |item| Array(item).each(&walk) }
          when Array then node.each(&walk)
          end
        end
        walk.call(value)
        return plain(value) if slices.empty?

        start = slices.map(&:offset).min
        stop = slices.map { |slice| slice.offset + slice.content.bytesize }.max
        input = slices.first.input
        return plain(value) unless input

        span = input.byteslice(start, stop - start)
        span&.force_encoding(Encoding::UTF_8)
      end

      # The engine-neutral reduction behind (any): capture leaves
      # (Parsanol::Slice, native wire objects) and scalars render as
      # their text, hashes as string-keyed plain hashes, arrays
      # recurse. Nil passes through (absent captures stay absent —
      # bindings skip them upstream).
      def plain(value)
        case value
        when nil then nil
        when String then value
        when Hash
          value.to_h { |key, item| [key.to_s, plain(item)] }
        when Array then value.map { |item| plain(item) }
        else value.to_s
        end
      end
    end
  end
end
