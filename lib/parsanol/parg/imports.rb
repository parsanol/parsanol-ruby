# frozen_string_literal: true

module Parsanol
  module PARG
    # Cross-file imports (PN 1): `use <name>` at the top of a .parg file
    # loads <name>.parg from an import directory, prefixes every rule with
    # "<name>." (capture names are preserved — embedded grammars keep
    # their capture contract), and merges entries, bindings, preprocess
    # steps, tests, and docs. Cycles and missing files are compile
    # errors. The artifact bakes the expansion: consumers never see
    # imports.
    #
    # Package-aware imports (parsanol-ruby#649): when an ImportMap is
    # supplied (or discovered beside the grammar), a map entry pins the
    # import's path, version constraint, and source checksum. Missing,
    # ambiguous, cyclic, and duplicate imports raise actionable
    # CompileErrors naming the import and the candidates/cycle path; the
    # resolved imports' provenance (name, path, version, checksum) is
    # recorded on the document for the artifact envelope.
    module Imports
      module_function

      def merge!(document, import_dirs, merging = [], map: nil, provenance: nil)
        document.import_provenance ||= [] if document.respond_to?(:import_provenance=)
        provenance ||= document.import_provenance
        return document if document.uses.empty?

        seen = {}
        document.uses.each do |name|
          if seen[name]
            owner = document.grammar_name ? "grammar #{document.grammar_name}" : "the grammar"
            raise CompileError, "duplicate import `use #{name}` in #{owner}"
          end
          seen[name] = true

          raise CompileError, "import cycle: #{(merging + [name]).join(' -> ')}" if merging.include?(name)

          source, resolved = locate(name, import_dirs, map)
          text = read_source(source)
          checksum = verify_checksum!(name, source, text, map, resolved[:entry])
          used = parse_import(name, source, text)
          verify_version!(name, source, used, map, resolved[:entry])
          merge!(used, import_dirs, merging + [name], map: map, provenance: provenance)
          merge_used(document, used, "#{name}.")
          record_provenance(provenance, name, merging, source, used, map, resolved, checksum) if map
        end
        document.uses = []
        document
      end

      IMPORT_EXTENSIONS = %w[.yaml .parg .json].freeze

      # Resolution order is deterministic: an explicit import-map entry
      # wins; otherwise the map's `import_dirs` then the call-site
      # directories are searched in order. More than one distinct match
      # is an ambiguity error naming every candidate.
      def locate(name, import_dirs, map)
        if map && (entry = map[name])
          path = map.resolve_path(entry)
          unless File.file?(path)
            raise CompileError,
                  "import `use #{name}`: import map entry path #{entry.path.inspect} " \
                  "does not exist (resolved: #{path})"
          end
          return [path, { entry: entry, resolved_from: "map" }]
        end

        dirs = []
        dirs.concat(map.import_dirs) if map
        dirs.concat(Array(import_dirs))
        dirs = dirs.compact.uniq
        if dirs.empty?
          if map
            raise CompileError,
                  "import `use #{name}` not found: no import map entry for " \
                  "#{name.inspect} in #{map.source_path || 'the import map'} and no " \
                  "import directories configured"
          end
          raise CompileError, "no import directories configured for `use #{name}`"
        end

        candidates = find_candidates(name, dirs)
        if candidates.size > 1
          raise CompileError,
                "ambiguous import `use #{name}`: candidates: #{candidates.join(', ')} " \
                "(pin one in an import map entry with \"path\")"
        end
        if candidates.empty?
          message = "import `use #{name}` not found in #{dirs.inspect}"
          if map
            source = map.source_path ? "import map #{map.source_path}" : "import map"
            message += " (#{source} has no entry for #{name.inspect})"
          end
          raise CompileError, message
        end
        [candidates.first, { entry: nil, resolved_from: "dirs" }]
      end

      def find_candidates(name, dirs)
        seen = {}
        dirs.filter_map do |dir|
          candidate = File.join(dir, "#{name}.parg")
          next unless File.file?(candidate)

          expanded = File.expand_path(candidate)
          next if seen[expanded]

          seen[expanded] = true
          candidate
        end
      end

      def find_file(name, import_dirs)
        path, = locate(name, import_dirs, nil)
        path
      end

      def read_source(path)
        ImportMap.normalize_text(PARG.read_utf8(path))
      rescue SystemCallError => e
        raise CompileError, "import source #{path} unreadable: #{e.message}"
      end

      def parse_import(name, path, text)
        Parser.new(text).parse
      rescue ParseError => e
        raise ParseError.new("import `use #{name}` (#{path}) failed to parse: #{e.message}", e.offset)
      end

      # Verify the manifest-pinned source checksum (when present) and
      # return the computed canonical checksum.
      def verify_checksum!(name, path, text, map, entry)
        checksum = ImportMap.source_checksum(text)
        return checksum unless entry&.checksum
        return checksum if entry.checksum == checksum

        display = map ? map.display_path(path) : path
        raise CompileError,
              "import `use #{name}` checksum mismatch for #{display}: " \
              "expected #{entry.checksum}, computed #{checksum} " \
              "(the imported source changed; update the import map if intended)"
      end

      def verify_version!(name, path, used, map, entry)
        return unless entry&.version

        constraint = ImportMap::VersionConstraint.parse(entry.version)
        actual = used.version.to_s
        return if constraint.satisfied_by?(actual)

        display = map ? map.display_path(path) : path
        raise CompileError,
              "import `use #{name}` version #{actual.inspect} does not satisfy " \
              "constraint #{entry.version.inspect} for #{display}"
      end

      def record_provenance(provenance, name, merging, path, used, map, resolved, checksum) # rubocop:disable Metrics/ParameterLists -- import provenance row
        return unless provenance

        entry = resolved[:entry]
        record = {
          "name" => name,
          "qualified" => (merging + [name]).join("."),
          "path" => map ? map.display_path(path) : path.to_s.tr("\\", "/"),
          "version" => used.version.to_s,
          "checksum" => checksum,
          "resolved_from" => resolved[:resolved_from],
        }
        record["constraint"] = entry.version if entry&.version
        provenance << record
      end

      def merge_used(document, used, prefix)
        local_rules = used.rules
        used.rules.each do |name, node|
          qualified = "#{prefix}#{name}"
          raise CompileError, "imported rule #{qualified.inspect} collides" if document.rules.key?(qualified)

          document.rules[qualified] = copy(node, prefix, local_rules)
        end
        # The `atomic` exemption rides the rule name: a component's
        # atomic rules qualify with everything else, or the exemption
        # never matches post-merge.
        used.atomic_rules.each do |name|
          document.atomic_rules << "#{prefix}#{name}"
        end
        used.entries.each do |entry, rule|
          document.entries["#{prefix}#{entry}"] = "#{prefix}#{rule}"
        end
        used.bindings.each do |rule, list|
          document.bindings["#{prefix}#{rule}"] = list
        end
        used.preprocess.each do |name, steps|
          document.preprocess["#{prefix}#{name}"] = steps
        end
        # Inline table definitions: names are grammar-global (rules refer
        # to tables by name), so identical shared tables merge cleanly and
        # conflicting rows are a compile error.
        used.tables.each do |name, rows|
          if document.tables.key?(name)
            unless document.tables[name] == rows
              raise CompileError,
                    "imported inline table #{name.inspect} collides with an " \
                    "existing table of different rows"
            end
          else
            document.tables[name] = rows
          end
        end
        used.docs.each do |rule, text|
          document.docs["#{prefix}#{rule}"] = text
        end
        default_used_entry = used.entries.size == 1 ? used.entries.keys.first : nil
        used.tests.each do |test|
          entry = test.entry || default_used_entry
          document.tests << Document::Test.new(
            entry ? "#{prefix}#{entry}" : test.entry,
            test.kind, test.input, test.expect
          )
        end
      end

      def copy(node, prefix, local_rules = nil)
        return node unless node.is_a?(Node)

        case node.kind
        when :seq then Node.new(:seq, node.a.map { |child| copy(child, prefix, local_rules) })
        when :alt then Node.new(:alt, node.a.map { |child| copy(child, prefix, local_rules) })
        when :rep, :lazy_rep
          Node.new(node.kind, copy(node.a, prefix, local_rules), node.b, node.c)
        when :opt, :lazy_opt then Node.new(node.kind, copy(node.a, prefix, local_rules))
        when :pred
          Node.new(:pred, node.a, copy(node.b, prefix, local_rules), node.c)
        when :cap then Node.new(:cap, node.a, copy(node.b, prefix, local_rules))
        when :state_push
          Node.new(:state_push, node.a,
                   node.b.is_a?(Node) ? copy(node.b, prefix, local_rules) : node.b)
        when :set
          value = node.b.is_a?(Node) ? copy(node.b, prefix, local_rules) : node.b
          Node.new(:set, node.a, value, node.c)
        when :state_scope
          Node.new(:state_scope, copy(node.a, prefix, local_rules))
        when :switch
          arms = node.b.map { |matcher, rule| [matcher, qualify_ref(rule, prefix, local_rules)] }
          Node.new(:switch, node.a, arms, node.c)
        # A qualified reference (`other.rule`) already names its own
        # imported grammar — prefixing would double-qualify it
        # (cross-import references compose: the other grammar's rules
        # are prefixed by their own merge). A dotted name that IS a
        # local rule of the imported document came from its own nested
        # `use` merge and must ride this prefix too (`c.c` -> `b.c.c`).
        when :ref
          Node.new(:ref, qualify_ref(node.a.to_s, prefix, local_rules))
        else node
        end
      end

      def qualify_ref(name, prefix, local_rules = nil)
        name = name.to_s
        if local_rules&.key?(name) || !name.include?(".")
          "#{prefix}#{name}"
        else
          name
        end
      end
    end
  end
end
