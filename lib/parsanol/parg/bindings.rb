# frozen_string_literal: true

require "json"

module Parsanol
  module PARG
    # Applies an entry's artifact bindings to a parsanol-shape parse tree,
    # producing the attribute hash that fills a lutaml-model class:
    # capture collection -> preprocessing -> type cast -> path assignment.
    module Bindings
      # The declared per-target binding artifact (parsanol-ruby#432).
      autoload :Artifact, "parsanol/parg/bindings/artifact"

      module_function

      def apply(artifact, entry, shape)
        bindings = entry["bindings"] || []
        captures = collect_captures(shape)
        # Snapshot before the assignment pass: reading a missing key off
        # `captures` inserts it (default-proc hash), which would make the
        # #413 lost-check below see phantom presence. Presence means a
        # NON-NIL value somewhere in the tree: a fired-but-empty optional
        # capture binds null in the parslet shape, and binding nothing for
        # null is legitimate optionality, not loss (parsanol-ruby#418 —
        # CIE trailing_lang, JIS reaffirmed).
        present = captures.keys.select do |key|
          captures[key].any? { |value| !value.nil? }
        end
        out = {}
        scalar, arrays = bindings.partition { |binding| !binding["path"].to_s.include?("[]") }
        scalar.each do |binding|
          validate_path!(binding)
          assign_scalar(out, artifact, binding, captures)
        end
        arrays.group_by { |binding| binding["path"].split("[]").first }.each do |prefix, group|
          assign_array(out, artifact, prefix, group, captures, shape)
        end
        # Every declared capture that the tree carries must reach the
        # bound map (parsanol-ruby#413): a capture present in the parse
        # but bound nowhere is silent data loss, the one case the
        # binding layer's other checks miss. Absence in the TREE is
        # legitimate optionality and never raises. Delivery is EITHER
        # the binding's own leaf/prefix reaching the map (the capture
        # may rename on the way — capture "doc_year" binds under path
        # "year", parsanol-ruby#434) OR the capture name appearing as a
        # key anywhere in the map: a `(raw)` binding carries its entire
        # subtree, so captures nested inside a raw-bound ancestor are
        # delivered through it (parsanol-ruby#427 — BS 9113
        # bundled_list).
        bound_keys = {}
        walk_keys = lambda do |node|
          case node
          when Hash
            node.each_key { |key| bound_keys[key.to_sym] = true }
            node.each_value { |value| walk_keys.call(value) }
          when Array then node.each(&walk_keys)
          end
        end
        walk_keys.call(out)
        lost = bindings.select do |binding|
          capture = binding["capture"].to_sym
          present.include?(capture) && !bound?(out, binding) && !bound_keys.key?(capture)
        end
        unless lost.empty?
          raise BindError,
                "entry #{entry['name'].inspect}: capture #{lost.map { |b| b['capture'].inspect }.join(', ')} " \
                "is present in the parse tree but bound nowhere"
        end
        out
      end

      # Did this binding contribute anything to the bound map? Scalars
      # bind under their leaf key; array groups bind under their prefix.
      # The leaf is the PATH's tail, so a capture-to-path rename reads
      # as delivered when its own path landed (parsanol-ruby#434).
      def bound?(out, binding)
        path = binding["path"].to_s
        if path.include?("[]")
          prefix = path.split("[]").first.to_sym
          rows = out[prefix]
          rows.is_a?(Array) && rows.any? do |row|
            row.is_a?(Hash) && row.key?(leaf_key(binding))
          end
        else
          out.key?(leaf_key(binding))
        end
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

      def collect_captures(shape)
        found = Hash.new { |hash, key| hash[key] = [] }
        queue = [shape]
        until queue.empty?
          node = queue.shift
          case node
          when Hash
            node.each do |key, value|
              found[key.to_sym] << value
              queue << value
            end
          when Array then queue.concat(node)
          end
        end
        found
      end

      def assign_scalar(out, artifact, binding, captures)
        value = captures[binding["capture"].to_sym].first
        return if value.nil?

        out[leaf_key(binding)] = finalize(artifact, binding, value)
      end

      def assign_array(out, artifact, prefix, group, captures, shape = nil)
        # Position-aware pairing (parsanol-ruby#381): when the shape
        # nests the group's instances under the PREFIX KEY, each
        # instance's subtree owns its captures — pairing by OCCURRENCE
        # index landed a sparse capture (one that fires in only some
        # instances) on the wrong instance. Per-instance collection
        # fixes the pairing and is identical to the old flat pairing
        # when every instance fires every capture.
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
        instances = shape && group_instances(shape, prefix)
        if instances
          # parsanol-rs#370: a repetition that fired zero iterations
          # binds no key — the recorded native expectations and the
          # pubid builders rely on the absent reading.
          return if instances.empty?

          list = []
          instances.each do |instance|
            found = collect_captures(instance)
            element = {}
            group.each do |binding|
              value = found[binding["capture"].to_sym].first
              next if value.nil?

              element[leaf_key(binding)] = finalize(artifact, binding, value)
            end
            list << element
          end
          out[prefix.to_sym] = list
          return
        end

        count = group.map { |binding| captures[binding["capture"].to_sym].length }.max || 0
        return if count.zero?

        # Field names are symbols everywhere else (scalar bindings, element
        # fields); the array prefix must match or `example` lookups miss it.
        list = (out[prefix.to_sym] ||= [])
        count.times do |index|
          element = {}
          group.each do |binding|
            value = captures[binding["capture"].to_sym][index]
            next if value.nil?

            element[leaf_key(binding)] = finalize(artifact, binding, value)
          end
          list << element
        end
      end

      # The `prefix[]` group's instance subtrees: the array under a key
      # naming the prefix, walked in collect_captures' BFS order. There
      # is deliberately NO fallback for a repetition-root entry — a bare
      # top array cannot be told apart from per-token rule siblings
      # (#408/#412), so claiming it is magic; those shapes pair by
      # occurrence instead.
      def group_instances(shape, prefix)
        queue = [shape]
        until queue.empty?
          node = queue.shift
          case node
          when Hash
            node.each do |key, value|
              return value if key.to_s == prefix && value.is_a?(Array)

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

      def finalize(artifact, binding, value)
        cast(preprocess(artifact, binding, value), binding["type"])
      end

      def preprocess(artifact, binding, value)
        return value if binding["preprocess"].nil?

        steps = artifact.envelope["preprocess"].fetch(binding["preprocess"]) do
          raise ArtifactError,
                "preprocess step #{binding['preprocess'].inspect} not declared"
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
        value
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
      # assign_scalar/assign_array skip them upstream).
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
