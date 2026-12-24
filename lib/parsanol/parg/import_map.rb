# frozen_string_literal: true

require "digest/sha2"
require "json"
require "pathname"
require "strscan"
require "yaml"

module Parsanol
  module PARG
    # Package-aware import maps (parsanol-ruby#649): an `imports` manifest
    # beside a grammar (or passed with `--map`) pins every `use <name>` to
    # a source path, optional version constraint, and optional source
    # checksum. Resolution is deterministic: an explicit map entry always
    # wins over directory search, and the map's own `import_dirs` extend
    # the call-site directories in declared order.
    #
    # Manifest shape (JSON or YAML):
    #
    #   {
    #     "version": 1,
    #     "import_dirs": ["vendor"],
    #     "imports": {
    #       "base": {
    #         "path": "../base/base.parg",
    #         "version": ">=1.0.0 <2.0.0",
    #         "checksum": "sha256:<64 hex>"
    #       }
    #     }
    #   }
    #
    # Paths resolve relative to the manifest's directory. The checksum is
    # the SHA-256 of the decoded UTF-8 source with LF line endings.
    class ImportMap
      Entry = Struct.new(:name, :path, :version, :checksum, keyword_init: true)

      DEFAULT_MANIFEST = "parg-imports.json"
      MANIFEST_CANDIDATES = %w[
        parg-imports.json
        parg-imports.yaml
        parg-imports.yml
      ].freeze

      # A version constraint over dotted numeric versions: comparators
      # (`=`, `>`, `>=`, `<`, `<=`, `~>` Ruby pessimistic, `^` caret)
      # separated by commas or whitespace. A bare version means exact.
      class VersionConstraint
        def self.parse(spec)
          text = spec.to_s.strip
          raise CompileError, "empty version constraint" if text.empty?

          terms = []
          scanner = StringScanner.new(text)
          until scanner.eos?
            scanner.skip(/\s+/)
            break if scanner.eos?

            scanner.skip(/,/)
            scanner.skip(/\s+/)
            break if scanner.eos?

            op = scanner.scan(/>=|<=|~>|>|<|=|\^/) || "="
            scanner.skip(/\s*/)
            version = scanner.scan(/\*|[0-9A-Za-z][0-9A-Za-z.\-+]*/)
            unless version
              raise CompileError,
                    "invalid version constraint #{spec.inspect} near #{scanner.rest.inspect}"
            end
            terms << [op, version]
          end
          raise CompileError, "empty version constraint #{spec.inspect}" if terms.empty?

          new(terms)
        end

        # Compare two dotted versions. Numeric core parts compare
        # numerically and missing trailing parts are zero (1.2 == 1.2.0);
        # a pre-release (`-...`) sorts before its release; build metadata
        # (`+...`) is ignored.
        def self.compare(left, right)
          left_core, left_pre = split_version(left)
          right_core, right_pre = split_version(right)
          left_parts = core_parts(left_core)
          right_parts = core_parts(right_core)
          size = [left_parts.size, right_parts.size].max
          size.times do |index|
            cmp = compare_part(left_parts[index] || 0, right_parts[index] || 0)
            return cmp unless cmp.zero?
          end
          return 0 if left_pre.nil? && right_pre.nil?
          return 1 if left_pre.nil?
          return -1 if right_pre.nil?

          compare_prerelease(left_pre, right_pre)
        end

        def self.split_version(version)
          text = version.to_s.strip
          text = text[1..] if text.start_with?("v", "V")
          text = text.split("+", 2).first.to_s
          core, pre = text.split("-", 2)
          [core.to_s, pre]
        end

        def self.core_parts(core)
          raise CompileError, "invalid version (empty)" if core.strip.empty?

          core.split(".").map do |part|
            part.match?(/\A\d+\z/) ? part.to_i : part
          end
        end

        def self.compare_part(left, right)
          return left <=> right if left.is_a?(Integer) && right.is_a?(Integer)
          return -1 if left.is_a?(Integer)
          return 1 if right.is_a?(Integer)

          left.to_s <=> right.to_s
        end

        def self.compare_prerelease(left, right)
          left_parts = left.split(".")
          right_parts = right.split(".")
          size = [left_parts.size, right_parts.size].max
          size.times do |index|
            left_part = left_parts[index]
            right_part = right_parts[index]
            return -1 if left_part.nil?
            return 1 if right_part.nil?

            cmp = compare_identifier(left_part, right_part)
            return cmp unless cmp.zero?
          end
          0
        end

        def self.compare_identifier(left, right)
          left_num = left.match?(/\A\d+\z/)
          right_num = right.match?(/\A\d+\z/)
          if left_num && right_num
            left.to_i <=> right.to_i
          elsif left_num
            -1
          elsif right_num
            1
          else
            left <=> right
          end
        end

        attr_reader :terms

        def initialize(terms)
          @terms = terms
        end

        def satisfied_by?(version)
          terms.all? { |op, target| compare_op(op, version, target) }
        end

        private

        def compare_op(operator, version, target)
          case operator
          when "=" then self.class.compare(version, target).zero?
          when ">" then self.class.compare(version, target).positive?
          when ">=" then self.class.compare(version, target) >= 0
          when "<" then self.class.compare(version, target).negative?
          when "<=" then self.class.compare(version, target) <= 0
          when "~>" then pessimistic?(version, target)
          when "^" then caret?(version, target)
          else raise CompileError, "unknown version operator #{operator.inspect}"
          end
        end

        def pessimistic?(version, target)
          return false if self.class.compare(version, target).negative?

          parts = numeric_parts(target, "~>")
          upper =
            if parts.size == 1
              [parts[0] + 1]
            else
              bound = parts[0..-2].dup
              bound[-1] += 1
              bound
            end
          self.class.compare(version, upper.join(".")).negative?
        end

        def caret?(version, target)
          return false if self.class.compare(version, target).negative?

          parts = numeric_parts(target, "^")
          index = parts.index { |part| part != 0 } || (parts.size - 1)
          upper =
            if index == parts.size - 1
              parts.dup
            else
              parts[0..index]
            end
          upper[-1] += 1
          self.class.compare(version, upper.join(".")).negative?
        end

        def numeric_parts(version, operator)
          core, = self.class.split_version(version)
          parts = core.split(".")
          unless parts.any? && parts.all? { |part| part.match?(/\A\d+\z/) }
            raise CompileError,
                  "version #{version.inspect} is not numeric (cannot apply `#{operator}` constraint)"
          end
          parts.map(&:to_i)
        end
      end

      attr_reader :base_dir, :source_path, :import_dirs, :entries

      def self.load(path)
        unless File.file?(path)
          raise CompileError, "import map #{path} not found"
        end

        text = PARG.read_utf8(path)
        data = parse_manifest_text(path, text)
        unless data.is_a?(Hash)
          raise CompileError, "import map #{path}: expected a JSON/YAML object"
        end

        new(data, base_dir: File.dirname(File.expand_path(path)), source_path: path)
      rescue JSON::ParserError, Psych::Exception => e
        raise CompileError, "import map #{path}: invalid syntax: #{e.message}"
      end

      def self.parse_manifest_text(path, text)
        if path.to_s.downcase.end_with?(".json")
          JSON.parse(text)
        else
          YAML.safe_load(text, aliases: true)
        end
      end

      # Discover a manifest beside a grammar: parg-imports.json, then the
      # YAML spellings, in a fixed order. Returns nil when none exists.
      def self.discover(dir)
        return nil if dir.nil?

        MANIFEST_CANDIDATES.each do |name|
          candidate = File.join(dir, name)
          return load(candidate) if File.file?(candidate)
        end
        nil
      end

      def self.discover_in(dirs)
        Array(dirs).each do |dir|
          map = discover(dir)
          return map if map
        end
        nil
      end

      # The canonical source checksum: sha256 over the decoded UTF-8 text
      # with CRLF normalized to LF (the parser's input form).
      def self.source_checksum(text)
        "sha256:#{Digest::SHA256.hexdigest(normalize_text(text))}"
      end

      def self.normalize_text(text)
        text.to_s.gsub("\r\n", "\n")
      end

      def initialize(data, base_dir:, source_path: nil)
        @base_dir = File.expand_path(base_dir.to_s)
        @source_path = source_path
        @entries = {}
        @import_dirs = []
        parse!(data)
      end

      def [](name)
        @entries[name.to_s]
      end

      def key?(name)
        @entries.key?(name.to_s)
      end

      def resolve_path(entry)
        File.expand_path(entry.path, @base_dir)
      end

      # A path as recorded in provenance: relative to the manifest
      # directory when possible, always with forward slashes — never a
      # machine-specific absolute path inside the artifact (unless the
      # map itself declared one).
      def display_path(path)
        relative = Pathname.new(File.expand_path(path.to_s))
          .relative_path_from(Pathname.new(@base_dir)).to_s
        relative.tr("\\", "/")
      rescue ArgumentError
        path.to_s.tr("\\", "/")
      end

      private

      def source_label
        source_path ? " #{source_path}" : ""
      end

      def parse!(data)
        unless data.is_a?(Hash)
          raise CompileError, "import map#{source_label}: expected an object"
        end

        data = data.transform_keys(&:to_s)
        unknown = data.keys - %w[version import_dirs imports]
        unless unknown.empty?
          raise CompileError,
                "import map#{source_label}: unknown key(s) " \
                "#{unknown.map(&:inspect).join(', ')} " \
                "(supported: version, import_dirs, imports)"
        end
        if data.key?("version") && data["version"] != 1
          raise CompileError,
                "import map#{source_label}: unsupported version " \
                "#{data['version'].inspect} (supported: 1)"
        end
        parse_import_dirs(data.fetch("import_dirs", []))
        raw = data["imports"]
        unless raw.is_a?(Hash)
          raise CompileError, "import map#{source_label}: missing \"imports\" object"
        end

        raw.each { |name, spec| @entries[name.to_s] = parse_entry(name.to_s, spec) }
      end

      def parse_import_dirs(dirs)
        unless dirs.is_a?(Array) && dirs.all?(String)
          raise CompileError,
                "import map#{source_label}: \"import_dirs\" must be an array of paths"
        end
        @import_dirs = dirs.map { |dir| File.expand_path(dir, @base_dir) }
      end

      def parse_entry(name, spec)
        spec = { "path" => spec } if spec.is_a?(String)
        unless spec.is_a?(Hash)
          raise CompileError,
                "import map#{source_label}: entry for `use #{name}` must be a " \
                "path string or an object with \"path\""
        end

        spec = spec.transform_keys(&:to_s)
        unknown = spec.keys - %w[path version checksum]
        unless unknown.empty?
          raise CompileError,
                "import map#{source_label}: entry for `use #{name}` has unknown key(s) " \
                "#{unknown.map(&:inspect).join(', ')} (supported: path, version, checksum)"
        end
        path = spec["path"]
        unless path.is_a?(String) && !path.empty?
          raise CompileError,
                "import map#{source_label}: entry for `use #{name}` requires a \"path\" string"
        end
        version = spec["version"]
        unless version.nil? || (version.is_a?(String) && !version.strip.empty?)
          raise CompileError,
                "import map#{source_label}: entry for `use #{name}`: " \
                "\"version\" must be a constraint string"
        end
        VersionConstraint.parse(version) if version
        checksum = spec["checksum"]
        checksum = normalize_checksum(name, checksum) unless checksum.nil?
        Entry.new(name: name, path: path, version: version, checksum: checksum)
      end

      def normalize_checksum(name, checksum)
        unless checksum.is_a?(String)
          raise CompileError,
                "import map#{source_label}: entry for `use #{name}`: " \
                "\"checksum\" must be a string (\"sha256:<64 hex>\")"
        end

        match = checksum.strip.match(/\A(?:sha256:)?([0-9a-fA-F]{64})\z/)
        unless match
          raise CompileError,
                "import map#{source_label}: entry for `use #{name}`: invalid " \
                "checksum #{checksum.inspect} (expected \"sha256:<64 hex>\")"
        end
        "sha256:#{match[1].downcase}"
      end
    end
  end
end
