# frozen_string_literal: true

require "json"

module Parsanol
  module PARG
    # Registry of compile-time lints (OCP): each lint is a class with
    # `errors(document, compiler)` and `warnings(document, compiler)` —
    # both pure (data in, data out; no side effects). The compiler runs
    # every registered lint; adding a lint never touches the pipeline.
    # Lints use the compiler only as an analysis facade (find_left_cycle,
    # first_set, nullable?).
    module Lints
      # Advisory warnings are author guidance — they never ride the
      # envelope. The envelope's lint.order_warnings is a wire contract:
      # recompiling an unchanged grammar must reproduce it byte-for-byte,
      # so style/authoring findings (which fire on perfectly valid
      # grammars) stay out of it.
      Advisory = Struct.new(:message) do
        def to_s = message
      end

      # Structured lint finding (parsanol-ruby#639). `to_s` is the
      # human message the text CLI prints; `to_h` is the stable JSON
      # record. `fingerprint` is the reviewed-baseline key: it names
      # the finding class without branch numbers or positions, so a
      # reviewed suppression survives branch renumbering.
      class Diagnostic
        attr_reader :code, :severity, :rule, :branch, :branches, :reason,
                    :message, :count
        attr_accessor :line, :column

        # rubocop:disable Metrics/ParameterLists -- one keyword per
        # diagnostic field is the point: the JSON record mirrors them.
        def initialize(code:, severity:, message:, rule: nil, branch: nil,
                       branches: nil, reason: nil, count: nil, line: nil,
                       column: nil, advisory: false)
          @code = code
          @severity = severity
          @rule = rule&.to_s
          @branch = branch
          @branches = branches
          @reason = reason
          @message = message
          @count = count
          @line = line
          @column = column
          @advisory = advisory
        end
        # rubocop:enable Metrics/ParameterLists

        def error?
          severity == :error
        end

        # Advisory findings never ride the envelope (see Lints::Advisory).
        def advisory?
          @advisory
        end

        def to_s
          message
        end

        def fingerprint
          [code, rule, reason].compact.join("|")
        end

        def to_h
          {
            "code" => code,
            "severity" => severity.to_s,
            "rule" => rule,
            "branch" => branch,
            "branches" => branches || [],
            "line" => line,
            "column" => column,
            "message" => message,
            "reason" => reason,
            "count" => count,
            "fingerprint" => fingerprint,
          }
        end
      end

      # A reviewed-baseline / annotation suppression set (#639): a
      # warning is suppressed when its fingerprint is listed in the
      # baseline file, or when the rule's inline annotation allows its
      # code (`# parg-lint: allow order-dependence` above the rule).
      class Suppressions
        ALIASES = {
          "order-dependence" => "lint.alternatives.order_dependent",
          "order_dependent" => "lint.alternatives.order_dependent",
          "order-dependent" => "lint.alternatives.order_dependent",
        }.freeze

        def self.expand_code(token)
          ALIASES.fetch(token, token)
        end

        def self.load_baseline(path)
          data = JSON.parse(File.read(path, encoding: "UTF-8"))
          entries =
            case data
            when Array then data
            when Hash then Array(data["fingerprints"]) + Array(data["suppressions"])
            else []
            end
          entries.filter_map do |entry|
            case entry
            when String then entry
            when Hash then entry["fingerprint"]
            end
          end
        end

        attr_reader :fingerprints, :inline_codes

        def initialize(fingerprints: [], inline_codes: {})
          @fingerprints = fingerprints.to_a.to_set
          @inline_codes = inline_codes
        end

        def suppressed?(diagnostic)
          return false if diagnostic.severity == :error
          return true if fingerprints.include?(diagnostic.fingerprint)

          codes = inline_codes[diagnostic.rule.to_s]
          codes ? codes.include?(diagnostic.code) : false
        end
      end

      class << self
        # Rule definitions -> [1-based line, 1-based column]. Works on
        # source that does not parse (same regex as the LSP hover model).
        def rule_positions(source)
          positions = {}
          source.to_s.lines.each_with_index do |line, index|
            match = line.match(/\A(\s*)(?:atomic\s+)?([A-Za-z_][A-Za-z0-9_.]*)\s*=/)
            next unless match

            positions[match[2]] ||= [index + 1, match.begin(2) + 1]
          end
          positions
        end

        # Inline suppression annotations: a comment block directly above
        # a rule declaration containing `parg-lint: allow <codes>` maps
        # that rule to the allowed codes. Returns { rule => Set(codes) }.
        def inline_suppressions(source)
          lines = source.to_s.lines
          result = {}
          lines.each_with_index do |line, index|
            match = line.match(/\A(\s*)(?:atomic\s+)?([A-Za-z_][A-Za-z0-9_.]*)\s*=/)
            next unless match

            codes = []
            cursor = index - 1
            while cursor >= 0 && lines[cursor].lstrip.start_with?("#")
              directive = lines[cursor].match(/#+\s*parg-lint:\s*allow\s+(.+?)\s*\z/)
              if directive
                directive[1].split(/[,\s]+/).each do |token|
                  next if token.empty?

                  codes << Suppressions.expand_code(token)
                end
              end
              cursor -= 1
            end
            next if codes.empty?

            result[match[2]] = (result[match[2]] || Set.new) | codes
          end
          result
        end

        # Structured findings for a document + compiler, in the text
        # CLI's order: every error across strategies, then warnings,
        # upgrades, and the dead-capture report. Strategy findings that
        # are already Diagnostic keep their branch/reason payload.
        def diagnostics(document, compiler, captures: false,
                        suggest_upgrades: false, warnings: true,
                        suppressions: nil)
          positions = rule_positions(document.source)
          findings = []
          strategies.each do |name, strategy|
            strategy.errors(document, compiler).each do |message|
              findings << normalize_finding(name, message, :error, positions)
            end
          end
          if warnings
            strategies.each do |name, strategy|
              strategy.warnings(document, compiler).each do |warning|
                finding = warning.is_a?(Diagnostic) ? warning : normalize_finding(name, warning, :warning, positions)
                fill_position(finding, positions)
                next if suppressions&.suppressed?(finding)

                findings << finding
              end
            end
          end
          if suggest_upgrades
            CoreRuleDuplicates.new.warnings(document, compiler).each do |message|
              finding = normalize_finding(:core_rule_duplicates, message, :info, positions,
                                          code: "lint.upgrade.core_rule_duplicate")
              next if suppressions&.suppressed?(finding)

              findings << finding
            end
          end
          if captures
            strategies[:binding_coverage].report(document).each do |rule, list|
              list.each do |capture|
                message = "rule #{rule}: capture #{capture.inspect} is not " \
                          "referenced by any bindings path"
                finding = Diagnostic.new(code: "lint.capture_unreferenced",
                                         severity: :warning, rule: rule.to_s,
                                         line: positions.dig(rule.to_s, 0),
                                         column: positions.dig(rule.to_s, 1),
                                         message: message)
                fill_position(finding, positions)
                next if suppressions&.suppressed?(finding)

                findings << finding
              end
            end
          end
          findings
        end

        def normalize_finding(strategy, item, severity, positions, code: nil)
          if item.is_a?(Diagnostic)
            fill_position(item, positions)
            return item
          end

          message = item.to_s
          rule = rule_for(message)
          line, column = positions[rule] if rule
          Diagnostic.new(code: code || code_for(strategy, message),
                         severity: severity, rule: rule, line: line,
                         column: column, message: message)
        end

        def fill_position(diagnostic, positions)
          return unless diagnostic.rule && diagnostic.line.nil?

          line, column = positions[diagnostic.rule.to_s]
          return unless line

          diagnostic.line = line
          diagnostic.column = column
        end

        RULE_PATTERNS = [
          /\Arule "?([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)"?/,
          /\Abinding on "([^"]+)"/,
          /\Aleft recursion detected: ([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)/,
        ].freeze

        def rule_for(message)
          return nil unless message

          RULE_PATTERNS.each do |pattern|
            match = message.match(pattern)
            return match[1] if match
          end
          nil
        end

        # 1-based [line, column] for a character offset.
        def line_column(source, offset)
          return [nil, nil] unless offset

          consumed = 0
          source.to_s.lines.each_with_index do |line, index|
            return [index + 1, offset - consumed + 1] if offset < consumed + line.length

            consumed += line.length
          end
          [source.to_s.lines.length, 1]
        end

        # A parse/compile failure rendered as one structured diagnostic.
        def error_diagnostic(source, error)
          rule = rule_for(error.message)
          line = nil
          column = nil
          if error.respond_to?(:offset) && error.offset
            line, column = line_column(source, error.offset)
          elsif rule
            line, column = rule_positions(source)[rule]
          end
          code = case error
                 when ParseError then "parse_error"
                 when CompileError then "compile_error"
                 else "error"
                 end
          Diagnostic.new(code: code, severity: :error, rule: rule,
                         line: line, column: column, message: error.message)
        end

        def code_for(strategy, message)
          case strategy.to_sym
          when :left_recursion then "lint.left_recursion"
          when :alternatives then alternative_code(message)
          when :core_rule_style then "lint.core_rule_style"
          when :authoring_contracts then authoring_code(message)
          when :binding_coverage then "lint.binding_coverage"
          when :binding_paths then "lint.binding_paths"
          when :repetitions then "lint.repetitions"
          when :rule_usage
            message.include?("referenced by no rule") ? "lint.rule_usage.dead" : "lint.rule_usage.inline_candidate"
          when :entry_placement then "lint.entry_placement"
          else "lint.#{strategy}"
          end
        end

        def alternative_code(message)
          if message.include?("are identical")
            "lint.alternatives.identical"
          elsif message.include?("can never match")
            "lint.alternatives.case_shadow"
          elsif message.include?("can match empty input")
            "lint.alternatives.empty_shadow"
          elsif message.include?("shadows branch")
            "lint.alternatives.shadow"
          elsif message.include?("unreachable")
            "lint.alternatives.dead_nullable"
          elsif message.include?("order-dependent")
            "lint.alternatives.order_dependent"
          else
            "lint.alternatives"
          end
        end

        def authoring_code(message)
          if message.include?("without a test section")
            "lint.authoring.unpinned"
          elsif message.include?("without a ## doc")
            "lint.authoring.undocumented"
          else
            "lint.authoring_contracts"
          end
        end

        def register(name, strategy)
          strategies[name.to_sym] = strategy
        end

        def errors(document, compiler)
          strategies.values.flat_map { |strategy| strategy.errors(document, compiler) }
        end

        def warnings(document, compiler)
          strategies.values.flat_map { |strategy| strategy.warnings(document, compiler) }
        end

        # The envelope-carried subset: strategies that are not advisory.
        def envelope_warnings(document, compiler)
          strategies.values
            .reject { |strategy| strategy.respond_to?(:advisory?) && strategy.advisory? }
            .flat_map { |strategy| strategy.warnings(document, compiler) }
            .grep_v(Advisory)
            .reject { |warning| warning.is_a?(Diagnostic) && warning.advisory? }
        end

        # GLOBAL READ-ONLY (the Ractor law): built at load, frozen and
        # shareable below — every Ractor reads it; registration after
        # load is not supported.
        def strategies
          @strategies ||= {}
        end
      end

      # Left recursion (direct + indirect, leftmost positions) rejects
      # the compile: every PEG engine would loop forever.
      class LeftRecursion
        def errors(document, compiler)
          document.rules.filter_map do |name, _node|
            cycle = compiler.find_left_cycle(name)
            "left recursion detected: #{cycle.join(' -> ')}" if cycle
          end
        end

        def warnings(_document, _compiler) = []
      end

      # Ordered-choice hazards: the class of silent failures PEGs are
      # known for, turned into build failures plus recorded warnings.
      class Alternatives
        UNKNOWN_REASON = "first set not statically known"
        SHARED_REASON = "shared first bytes; ordered choice is decisive"
        ORDER_CODE = "lint.alternatives.order_dependent"
        REPRESENTATIVE_PAIRS = 3
        MAX_TOKEN_CLASS = 256
        UNWRAP_KINDS = %i[cap ref].freeze

        def errors(document, compiler)
          checked(document, compiler).flat_map { |result| result[:errors] }
        end

        def warnings(document, compiler)
          checked(document, compiler).flat_map { |result| result[:warnings] }
        end

        private

        # The alternatives walk runs once per compile; its result is
        # Context information (it lives with the compile, never on this
        # stateless, shareable strategy).
        def checked(document, compiler)
          compiler.lint_memo(:alternatives) do
            results = []
            document.rules.each do |name, node|
              next unless node.kind == :alt

              results.concat(check_alternatives(name, node, document, compiler))
            end
            results
          end
        end

        def check_alternatives(name, node, document, compiler)
          results = []
          branches = node.a
          # One finding per (rule, reason) group: an N-branch alternation
          # emits one grouped warning instead of N*(N-1)/2 pair lines.
          buckets = { UNKNOWN_REASON => [], SHARED_REASON => [] }
          branches.each_with_index do |branch, index|
            if compiler.nullable?(branch) && index < branches.length - 1
              later = branches[(index + 1)..]
              results << if later.all? { |candidate| compiler.nullable?(candidate) }
                           # Both sides always succeed: the later branches are dead
                           # code, but acceptance is identical. Imported grammars
                           # legitimately produce this (unordered ABNF choice), so
                           # it is a warning, not the shadowing hazard.
                           { errors: [],
                             warnings: [dead_nullable_diagnostic(name, index + 1)] }
                         else
                           { errors: [empty_shadow_error(name, index + 1)], warnings: [] }
                         end
            end

            branches[(index + 1)..].each_with_index do |later, j|
              earlier_n = index + 1
              later_n = index + j + 2
              outcome = compare_branches(name, branch, earlier_n, later, later_n, document, compiler)
              case outcome[:kind]
              when :error
                results << { errors: [outcome[:message]], warnings: [] }
              when :warning
                buckets[outcome[:reason]] << [earlier_n, later_n]
              end
            end
          end
          [UNKNOWN_REASON, SHARED_REASON].each do |reason|
            pairs = buckets[reason]
            next if pairs.empty?

            results << { errors: [],
                         warnings: [order_diagnostic(name, pairs, reason, branches.length)] }
          end
          results
        end

        def empty_shadow_error(name, branch_number)
          "rule #{name}: branch #{branch_number} can match empty input and " \
            "shadows all later branches"
        end

        def dead_nullable_diagnostic(name, branch_number)
          message = "rule #{name}: branches after #{branch_number} are unreachable " \
                    "(that branch always succeeds) — dead code, acceptance unchanged"
          Diagnostic.new(code: "lint.alternatives.dead_nullable",
                         severity: :warning, rule: name.to_s,
                         branch: branch_number, branches: [branch_number],
                         message: message, reason: "nullable branch always succeeds",
                         advisory: true)
        end

        # rubocop:disable Metrics/ParameterLists -- the lint pair walk
        # carries both branch positions plus the analysis facade.
        def compare_branches(name, earlier, earlier_n, later, later_n, document, compiler)
          earlier_lit = literal_string(earlier)
          later_lit = literal_string(later)
          earlier_fold = literal_fold(earlier)
          if earlier_lit && later_lit
            if earlier_lit == later_lit
              return { kind: :error,
                       message: "rule #{name}: branches #{earlier_n} and #{later_n} are identical" }
            elsif later_lit.start_with?(earlier_lit)
              return { kind: :error,
                       message: shadow_error(name, earlier_n, earlier_lit, later_n, later_lit) }
            elsif earlier_fold && earlier_lit.casecmp(later_lit).zero?
              # A case-insensitive earlier literal matches every casing
              # the later literal could: the later branch is dead (same
              # class as the prefix shadow above).
              return { kind: :error,
                       message: case_shadow_error(name, earlier_n, earlier_lit, later_n, later_lit) }
            end
          end
          return { kind: :none } if guarded_pair_safe?(earlier, later, document, compiler)

          first_earlier = compiler.first_set(earlier) - [Compiler::EPS]
          first_later = compiler.first_set(later) - [Compiler::EPS]
          if first_earlier.include?(Compiler::ANY) || first_later.include?(Compiler::ANY)
            return { kind: :warning, reason: UNKNOWN_REASON }
          end
          return { kind: :none } if !first_earlier.intersect?(first_later)

          { kind: :warning, reason: SHARED_REASON }
        end
        # rubocop:enable Metrics/ParameterLists

        def order_diagnostic(name, pairs, reason, branch_count)
          if pairs.length == 1
            earlier, later = pairs.first
            message = "rule #{name}: branches #{earlier} and #{later} are order-dependent (#{reason})"
            Diagnostic.new(code: ORDER_CODE, severity: :warning, rule: name.to_s,
                           branch: earlier, branches: [earlier, later], count: 1,
                           message: message, reason: reason)
          else
            reps = pairs.first(REPRESENTATIVE_PAIRS)
              .map { |a, b| "branches #{a} and #{b}" }.join(", ")
            message = "rule #{name}: #{pairs.length} branch pairs are order-dependent (#{reason}) " \
                      "among #{branch_count} branches; e.g. #{reps}"
            Diagnostic.new(code: ORDER_CODE, severity: :warning, rule: name.to_s,
                           branch: pairs.first[0],
                           branches: pairs.first(REPRESENTATIVE_PAIRS).flatten.uniq,
                           count: pairs.length, message: message, reason: reason)
          end
        end

        def shadow_error(name, earlier_n, earlier_lit, later_n, later_lit)
          "rule #{name}: branch #{earlier_n} (#{earlier_lit.inspect}) shadows " \
            "branch #{later_n} (#{later_lit.inspect}) — reorder longest-first or " \
            "the shorter always wins"
        end

        def literal_fold(node)
          node.kind == :lit ? node.b : nil
        end

        def case_shadow_error(name, earlier_n, earlier_lit, later_n, later_lit)
          "rule #{name}: branch #{later_n} (#{later_lit.inspect}) can never match -- " \
            "branch #{earlier_n} is case-insensitive and already matches " \
            "#{earlier_lit.inspect} in every casing"
        end

        def literal_string(node)
          case node.kind
          when :lit then node.a
          when :seq
            node.a.map { |child| literal_string(child) }.join if node.a.all? { |child| child.kind == :lit }
          end
        end

        # ---- word-boundary guarded literal tokens (#639) -----------------
        #
        # A branch of the shape `... token !guard`, where token is a fixed
        # sequence of one-character sets and `!guard` is a negative
        # lookahead rejecting a character class, is a "guarded word"
        # (EXPRESS's keyword rules: shared whitespace skip, then
        # `%x41 / %x61 ...` letters, then `!([A-Za-z0-9_])`). Between two
        # such branches ordering is irrelevant when their first token
        # character sets are disjoint, or when the shorter word is a
        # prefix of the longer and its guard rejects the longer word's
        # next character set. Leading nullable items (the shared
        # whitespace skip) are peeled before the token analysis.
        def guarded_pair_safe?(earlier, later, document, compiler)
          w1 = guarded_word(earlier, document, compiler)
          return false if w1.nil?

          w2 = guarded_word(later, document, compiler)
          return false if w2.nil?

          p1 = w1[:positions]
          p2 = w2[:positions]
          return true unless p1[0].intersect?(p2[0])

          both_guarded = !w1[:guard].nil? && !w2[:guard].nil?
          if both_guarded
            shared = [p1.length, p2.length].min
            return true if (0...shared).any? { |i| !p1[i].intersect?(p2[i]) }
          end

          if p1.length == p2.length
            false
          elsif p1.length < p2.length
            p1 == p2[0, p1.length] &&
              !w1[:guard].nil? && (p2[p1.length] - w1[:guard]).empty?
          else
            p2 == p1[0, p2.length] &&
              !w2[:guard].nil? && (p1[p2.length] - w2[:guard]).empty?
          end
        end

        def guarded_word(node, document, compiler)
          seen = Set.new
          node = unwrap_analysis_node(node, document, seen)
          return nil if node.nil?

          units =
            if node.kind == :seq
              items = node.a
              return nil if items.empty?

              index = 0
              index += 1 while index < items.length - 1 && compiler.nullable?(items[index])
              items[index..].each_with_object([]) do |item, acc|
                parsed = token_units(item, document, compiler, seen)
                return nil if parsed.nil?

                acc.concat(parsed)
              end
            else
              token_units(node, document, compiler, seen)
            end
          return nil if units.nil? || units.empty?

          positions = []
          guard = nil
          units.each_with_index do |unit, position|
            if unit[:kind] == :chars
              return nil if guard

              positions << unit[:set]
            else
              return nil unless position == units.length - 1

              guard = unit[:set]
            end
          end
          return nil if positions.empty?

          { positions: positions, guard: guard }
        end

        def token_units(node, document, compiler, seen)
          node = unwrap_analysis_node(node, document, seen)
          return nil if node.nil?

          case node.kind
          when :lit
            node.a.each_char.map do |ch|
              { kind: :chars, set: literal_char_set(ch, node.b) }
            end
          when :class
            set = range_set(node.a)
            set.nil? ? nil : [{ kind: :chars, set: set }]
          when :alt
            union = Set.new
            node.a.each do |branch|
              units = token_units(branch, document, compiler, seen)
              return nil unless units && units.length == 1 && units[0][:kind] == :chars

              union |= units[0][:set]
            end
            [{ kind: :chars, set: union }]
          when :seq
            node.a.each_with_object([]) do |item, acc|
              units = token_units(item, document, compiler, seen)
              return nil if units.nil?

              acc.concat(units)
            end
          when :pred
            return nil unless node.a == false && node.c != :behind

            guard = char_class_set(node.b, document, seen)
            guard.nil? ? nil : [{ kind: :guard, set: guard }]
          end
        end

        def unwrap_analysis_node(node, document, seen)
          while node && UNWRAP_KINDS.include?(node.kind)
            if node.kind == :cap
              node = node.b
            else
              name = node.a
              return nil if seen.include?(name)

              seen << name
              node = document.rules[name]
            end
          end
          node
        end

        def literal_char_set(char, fold)
          set = Set.new([char.ord])
          if fold
            char.upcase.each_char { |c| set << c.ord }
            char.downcase.each_char { |c| set << c.ord }
          end
          set
        end

        def range_set(ranges)
          total = ranges.inject(0) { |acc, (lo, hi)| acc + (hi - lo + 1) }
          return nil if total > MAX_TOKEN_CLASS

          ranges.inject(Set.new) do |acc, (lo, hi)|
            acc + lo.upto(hi).to_set
          end
        end

        def char_class_set(node, document, seen)
          node = unwrap_analysis_node(node, document, seen)
          return nil if node.nil?

          case node.kind
          when :class then range_set(node.a)
          when :lit
            return nil unless node.a.length == 1

            literal_char_set(node.a, node.b)
          when :alt
            set = Set.new
            node.a.each do |branch|
              branch_set = char_class_set(branch, document, seen)
              return nil if branch_set.nil?

              set |= branch_set
            end
            set
          end
        end
      end

      # TODO.sota/9 T1/T2 lints (ruby#307): the core-rule prelude and
      # the brace form both carry a migration path — the lint carries
      # the suggestion. Core-rule shadows are deliberate-compatibility
      # (a local rule wins), so they are warnings, never errors.
      class CoreRuleStyle
        def advisory? = true

        CORE_NAMES = (
          Compiler::BUILTIN_CLASSES.keys + Compiler::STRUCTURED_CORE_RULE_NAMES
        ).freeze

        def warnings(document, _compiler)
          authored = document.authored_rules || document.rules.keys
          shadows = authored.select { |name| CORE_NAMES.include?(name) }
          shadow_warnings = shadows.map do |name|
            "rule #{name}: shadows the RFC 5234 core rule — drop the local " \
              "definition unless the narrowing is deliberate"
          end
          shadow_warnings + style_mixing_warning(document)
        end

        def errors(_document, _compiler) = []

        private

        def style_mixing_warning(document)
          brace = document.brace_rules.size
          line = document.rules.size - brace
          return [] if brace.zero? || line.zero?
          return [] if document.rules.size < 4

          ["grammar mixes brace (#{brace}) and line (#{line}) rule bodies — " \
           "pick one style per grammar"]
        end
      end

      register :left_recursion, LeftRecursion.new
      register :core_rule_style, CoreRuleStyle.new

      # ruby#307: authoring-contract lints. Each flags a grammar whose
      # artifact ships without something its consumers will want: pins,
      # docs, or a canonical entry placement. All warnings — the
      # constructs are legal; the omissions are the hazard.
      class AuthoringContracts
        def advisory? = true

        def warnings(document, compiler)
          unpinned(document) + undocumented(document, compiler)
        end

        def errors(_document, _compiler) = []

        private

        def unpinned(document)
          return [] unless document.tests.empty?

          ["grammar ships without a test section — an unpinned grammar is " \
           "unpinned behavior (accept/reject/capture tests ride the artifact " \
           "to every engine)"]
        end

        def undocumented(document, _compiler)
          # Injected core rules and left-recursion tier rules are
          # compiler-generated: they are reachable and necessarily
          # undocumented, and flagging them would be noise.
          injected = Compiler::BUILTIN_CLASSES.keys +
            Compiler::STRUCTURED_CORE_RULE_NAMES
          authored = document.authored_rules
          prefix = Compiler::LEFT_RECURSION_PREFIX
          entry_reachable(document).filter_map do |name|
            next if authored && !authored.include?(name)
            next if document.docs.key?(name)
            next if injected.include?(name)
            next if name.to_s.start_with?(prefix)

            "rule #{name}: entry-reachable without a ## doc comment — the " \
              "artifact ships docs for LSP hovers; a public rule without one " \
              "is a missing contract"
          end
        end

        # Rules reachable from any entry root through rule references.
        def entry_reachable(document)
          reachable = []
          seen = {}
          walk = lambda do |node|
            case node.kind
            when :ref
              name = node.a
              next if seen[name]

              seen[name] = true
              reachable << name
              walk.call(document.rules[name]) if document.rules.key?(name)
            when :alt, :seq then node.a.each { |child| walk.call(child) }
            when :cap, :pred then walk.call(node.b)
            when :state_push, :set then walk.call(node.b) if node.b.is_a?(Node)
            when :state_scope, :rep, :opt, :lazy_rep, :lazy_opt then walk.call(node.a)
            when :switch
              node.b.each do |pair|
                rule = pair[1]
                walk.call(document.rules[rule]) if document.rules.key?(rule)
              end
            end
          end
          document.entries.each_value do |root|
            walk.call(document.rules[root]) if document.rules.key?(root)
          end
          reachable
        end
      end

      register :authoring_contracts, AuthoringContracts.new
      # ruby#308 first slice: the two halves of binding coverage.
      # A binding that names a capture the grammar never produces binds
      # nothing; a capture no binding consumes is dead weight. Both are
      # advisory: the grammar compiles either way.
      class BindingCoverage
        def advisory? = true

        def warnings(document, _compiler)
          all_captures = produced_captures(document)
          bound = []
          document.bindings.each_value do |list|
            Array(list).each { |binding| bound << binding.capture }
          end

          # No bindings section = the author opted out of binding (a
          # parse-only grammar): uncovered captures are not oversights.
          # The orphan half moved to BindingPaths, whose resolution
          # failures fail the build (ruby#308 v2) -- a warning could
          # never fire past that error.
          dead = document.bindings.empty? ? [] : all_captures - bound.uniq
          dead.map do |capture|
            "capture #{capture.inspect} is bound by no bindings section -- " \
              "ship the binding beside the capture, or drop the capture"
          end
        end

        def errors(_document, _compiler) = []

        # ruby#461: the `parg lint --captures` report — for every rule,
        # the captures its own body produces that no bindings path
        # references. Unlike the advisory above, this fires on demand
        # (including on grammars that opted out of binding), scopes
        # findings to the rule whose bindings section can reference
        # them, and never follows rule references: a capture belongs to
        # the rule whose body declares it.
        def report(document)
          bound = []
          document.bindings.each_value do |list|
            Array(list).each { |binding| bound << binding.capture }
          end

          document.rules.filter_map do |rule, node|
            captures = []
            collect_captures(node, document, captures, { rule => true }, follow_refs: false)
            dead = captures.uniq.reject { |capture| bound.include?(capture) }
            [rule, dead] unless dead.empty?
          end.to_h
        end

        private

        def produced_captures(document)
          captures = []
          seen = {}
          document.rules.each_value do |node|
            collect_captures(node, document, captures, seen)
          end
          captures.uniq
        end

        def collect_captures(node, document, captures, seen, follow_refs: true)
          case node.kind
          when :cap
            captures << node.a
            collect_captures(node.b, document, captures, seen, follow_refs: follow_refs)
          when :ref
            return unless follow_refs

            rule = node.a
            return if seen[rule]

            seen[rule] = true
            target = document.rules[rule]
            collect_captures(target, document, captures, seen, follow_refs: follow_refs) if target
          when :alt, :seq
            node.a.each { |child| collect_captures(child, document, captures, seen, follow_refs: follow_refs) }
          when :pred
            collect_captures(node.b, document, captures, seen, follow_refs: follow_refs)
          when :state_push, :set
            if node.b.is_a?(Node)
              collect_captures(node.b, document, captures, seen, follow_refs: follow_refs)
            end
          when :state_scope, :rep, :opt, :lazy_rep, :lazy_opt
            collect_captures(node.a, document, captures, seen, follow_refs: follow_refs)
          end
        end
      end

      register :alternatives, Alternatives.new
      register :binding_coverage, BindingCoverage.new

      # ruby#308 v2: compile-time binding resolution. The CAPTURE a
      # binding reads must exist in its rule's capture subtree (the
      # orphan check, now with teeth); a `x[]...` path needs that
      # capture to sit under a repetition (the flattening presumes
      # iteration). The path's names are output naming -- free -- but
      # its SHAPE is a contract: one `[]` level, one dotted-free leaf,
      # and a nested path always carries the marker. Anything the
      # runtime would silently bind as nothing fails the build instead,
      # naming the rule, the path, and the offending segment.
      class BindingPaths
        def errors(document, _compiler)
          document.bindings.flat_map do |rule, bindings|
            tree = CaptureTree.new(document, rule)
            Array(bindings).flat_map { |binding| resolve(rule, binding, tree) }
          end
        end

        def warnings(_document, _compiler) = []
        def advisory? = false

        private

        # The validated language is what the runtime honors today:
        # `capture` and `capture[].leaf` -- one repetition level, one
        # leaf. Anything else fails the build instead of silently
        # binding nothing (the runtime's leaf lookup would miss).
        def resolve(rule, binding, tree)
          capture = binding.capture.to_s
          path = binding.path.to_s
          return [unresolvable(rule, path, path)] if path.include?(".") && !path.include?("[]")

          scope = tree.scope
          return [unresolvable(rule, capture, capture)] unless scope.key?(capture)
          return [] unless path.include?("[]")

          levels = path.split("[]", -1)
          return [unresolvable(rule, path, "[]")] if levels.size > 2

          leaf = levels[1].to_s.delete_prefix(".")
          return [unresolvable(rule, path, "[]")] unless scope[capture][0]
          return [unresolvable(rule, path, leaf)] if leaf.empty? || leaf.include?(".")

          []
        end

        def unresolvable(rule, path, segment)
          "binding on #{rule.inspect}: path #{path.inspect} does not resolve -- " \
            "segment #{segment.inspect} names no capture at that position " \
            "(supported: capture, capture[].leaf)"
        end
      end

      # The capture TREE a binding path resolves against: per capture,
      # whether it sits under a repetition and which captures its
      # subtree contains (transitively -- the runtime's capture lookup
      # is subtree-wide too).
      class CaptureTree
        def initialize(document, rule)
          @document = document
          @scope = Hash.new { |hash, name| hash[name] = [false, []] }
          walk(document.rules[rule], { rule => true }) if document.rules.key?(rule)
        end

        def scope
          @scope
        end

        def walk(node, seen, under_rep: false, inside: [])
          case node.kind
          when :cap
            entry = @scope[node.a]
            # `1*x as n` compiles to cap(n, rep): the capture WRAPS its
            # repetition, so a repetition in either position makes the
            # capture repeated.
            repeated = under_rep || %i[rep lazy_rep].include?(node.b&.kind)
            entry[0] ||= repeated
            inside.each { |parent| entry[1] |= [parent] unless entry[1].include?(parent) }
            walk(node.b, seen, under_rep: repeated, inside: inside + [node.a])
          when :ref
            rule = node.a
            return if seen[rule]

            seen[rule] = true
            target = @document.rules[rule]
            walk(target, seen, under_rep: under_rep, inside: inside) if target
          when :alt, :seq
            node.a.each { |child| walk(child, seen, under_rep: under_rep, inside: inside) }
          when :pred
            walk(node.b, seen, under_rep: under_rep, inside: inside)
          when :state_push, :set
            walk(node.b, seen, under_rep: under_rep, inside: inside) if node.b.is_a?(Node)
          when :state_scope, :opt, :lazy_opt
            walk(node.a, seen, under_rep: under_rep, inside: inside)
          when :rep, :lazy_rep
            walk(node.a, seen, under_rep: true, inside: inside)
          end
        end
      end

      register :binding_paths, BindingPaths.new

      # parsanol-ruby#645: an explicit `as` capture name repeated in one
      # sequence merges right-biased at runtime (and warns "Duplicate
      # subtrees while merging result"); the grammar is rejected at
      # compile time instead, naming the rule and both line/column
      # positions. Edition-2's compiler-introduced Named wrappers are
      # exempt: a rule referenced twice in one sequence (`sep ":" sep`)
      # is ordinary structure, not an author-declared capture collision
      # -- its duplicate keys still merge by V1 (right-biased).
      class DuplicateCaptures
        Capture = Struct.new(:name, :offset)

        # A file-level opt-out for legacy generated grammars (parsanol-ruby#670,
        # the Semalume lite tier): a comment with `parg-lint: allow
        # duplicate-captures` anywhere in the source disables this error for
        # the whole file. Everything else stays a hard error.
        OPT_OUT = /#+\s*parg-lint:\s*allow\b[^\n]*\bduplicate[-_]captures?\b/

        def errors(document, _compiler)
          return [] if opted_out?(document)

          Walker.new(document).findings
        end

        # The opt-out keeps the grammar compiling (parsanol-ruby#670), but
        # the duplicate keys still merge right-biased at runtime and the
        # outer capture is dropped from the result (parsanol-rs#1048):
        # report the findings as advisory warnings instead of discarding
        # them.
        def warnings(document, _compiler)
          return [] unless opted_out?(document)

          Walker.new(document).findings.map { |message| Advisory.new(message) }
        end

        private

        def opted_out?(document)
          document.source.to_s.match?(OPT_OUT)
        end

        # The per-compile walk -- Context information (the Ractor law):
        # the strategy itself is global read-only, frozen and shareable;
        # the walk state lives in this per-call object.
        class Walker
          def initialize(document)
            @document = document
            @source = document.source
            @memo = {}
          end

          def findings
            findings = []
            @document.rules.each do |rule_name, node|
              check(node, rule_name, [rule_name], findings)
            end
            findings
          end

          private

          # Top-level capture keys an expression contributes to its
          # enclosing map (first occurrence per name), following rule
          # references. Repetitions contribute no map keys: their maps
          # are array elements (V3).
          def top_map(node, stack)
            return {} if node.nil?

            case node.kind
            when :cap
              { node.a.to_s => Capture.new(node.a.to_s, node.c) }
            when :ref
              name = node.a
              return {} unless @document.rules.key?(name)
              return @memo[name] if @memo.key?(name)
              return {} if stack.include?(name)

              @memo[name] = top_map(@document.rules[name], stack + [name])
            when :alt, :seq
              node.a.each_with_object({}) do |child, out|
                top_map(child, stack).each { |key, capture| out[key] ||= capture }
              end
            when :opt
              top_map(node.a, stack)
            when :state_push
              node.b.is_a?(Node) ? top_map(node.b, stack) : {}
            else
              {}
            end
          end

          def check(node, rule_name, stack, errors)
            return if node.nil?

            case node.kind
            when :seq
              seen = {}
              node.a.each do |child|
                top_map(child, stack).each do |key, capture|
                  if (first = seen[key])
                    errors << duplicate_message(rule_name, capture, first)
                  else
                    seen[key] = capture
                  end
                end
                check(child, rule_name, stack, errors)
              end
            when :alt
              node.a.each { |child| check(child, rule_name, stack, errors) }
            when :cap
              check(node.b, rule_name, stack, errors)
            when :rep, :opt
              check(node.a, rule_name, stack, errors)
            when :state_push
              check(node.b, rule_name, stack, errors) if node.b.is_a?(Node)
            end
          end

          def duplicate_message(rule_name, capture, first)
            message = "rule #{rule_name}: duplicate capture name " \
                      "#{capture.name.inspect} in one sequence"
            duplicate_line, duplicate_column = position(capture.offset)
            first_line, first_column = position(first.offset)
            if duplicate_line
              message += " at line #{duplicate_line}, column #{duplicate_column}"
              if first_line
                message += " (first occurrence at line #{first_line}, column #{first_column})"
              end
            end
            "#{message} -- rename one capture (duplicate keys merge right-biased at runtime)"
          end

          # 1-based line/column for a character offset into the document
          # source; nil when the offset is unknown (imported rules carry
          # no position in the merged source).
          def position(offset)
            return nil if offset.nil? || @source.nil?

            offset = @source.length if offset > @source.length
            prefix = @source[0, offset]
            line = prefix.count("\n") + 1
            last_newline = prefix.rindex("\n")
            column = last_newline ? offset - last_newline : offset + 1
            [line, column]
          end
        end
      end

      register :duplicate_captures, DuplicateCaptures.new

      # An unbounded repetition whose body can match empty input is an
      # INVALID GRAMMAR: the parse can never terminate, and any VM that
      # tolerates it allocates without bound. Rejected at compile time —
      # unboundedness is a grammar-validity property, not a runtime
      # hazard to be hardened against.
      class Repetitions
        def errors(document, compiler)
          document.rules.flat_map do |name, node|
            walk(name, node, compiler)
          end
        end

        def warnings(_document, _compiler) = []

        private

        def walk(name, node, compiler)
          return [] if node.nil?

          kind = node.kind
          errors =
            if %i[rep lazy_rep].include?(kind) && node.c.nil? && compiler.nullable?(node.a)
              ["rule #{name}: repetition body can match empty input — " \
               "unbounded repetition is an invalid grammar"]
            else
              []
            end
          children =
            case kind
            when :pred, :cap then [node.b]
            when :state_push, :set then node.b.is_a?(Node) ? [node.b] : []
            when :rep, :opt, :lazy_rep, :lazy_opt, :state_scope then [node.a]
            when :seq, :alt then node.a
            else []
            end
          errors + children.flat_map { |child| walk(name, child, compiler) }
        end
      end
      register :repetitions, Repetitions.new

      # ruby#307 lint completion: a rule no other rule references is
      # dead weight (unless it carries an entry); a rule referenced
      # exactly once is an inline candidate. Both advisory -- the
      # grammar is correct either way. Entry roots, the injected core
      # rules, and the left-recursion tier rules are exempt.
      class RuleUsage
        def advisory? = true

        def warnings(document, _compiler)
          counts = Hash.new(0)
          document.rules.each do |name, node|
            collect_refs(node, document, { name => true }, counts)
          end

          injected = Compiler::BUILTIN_CLASSES.keys +
            Compiler::STRUCTURED_CORE_RULE_NAMES
          resync_prefix = Compiler::LEFT_RECURSION_PREFIX
          document.rules.filter_map do |name, _node|
            next if injected.include?(name)
            next if name.to_s.start_with?(resync_prefix)
            next if document.entries.value?(name)

            case counts[name]
            when 0
              "rule #{name.inspect} is referenced by no rule -- dead " \
              "unless it is a future entry; drop it or wire it in"
            when 1
              "rule #{name.inspect} has exactly one reference -- inline " \
              "candidate (keep it if the name carries the domain)"
            end
          end
        end

        def errors(_document, _compiler) = []

        private

        def collect_refs(node, document, seen, counts)
          case node.kind
          when :ref
            rule = node.a
            counts[rule] += 1
            return if seen[rule]

            seen[rule] = true
            target = document.rules[rule]
            collect_refs(target, document, seen, counts) if target
          when :alt, :seq
            node.a.each { |child| collect_refs(child, document, seen, counts) }
          when :cap, :pred
            collect_refs(node.b, document, seen, counts)
          when :state_push, :set
            collect_refs(node.b, document, seen, counts) if node.b.is_a?(Node)
          when :state_scope, :rep, :opt, :lazy_rep, :lazy_opt
            collect_refs(node.a, document, seen, counts)
          when :switch
            node.b.each { |pair| counts[pair[1]] += 1 }
          end
        end
      end
      register :rule_usage, RuleUsage.new

      # ruby#307: canonical entry placement. Every corpus grammar and
      # the guide's canonical demo declare entries at the FOOT of the
      # grammar block, after the rules they root; an entry above its
      # rule reads as a forward table-of-contents and breaks the
      # reading order. Advisory — placement is style, resolution is
      # order-independent.
      class EntryPlacement
        def advisory? = true

        def warnings(document, _compiler)
          index = {}
          document.declaration_order.each_with_index do |(kind, name), i|
            index[[kind, name]] = i
          end
          document.entries.filter_map do |name, rule|
            entry_at = index[[:entry, name]]
            rule_at = index[[:rule, rule]]
            next if entry_at.nil? || rule_at.nil? || entry_at > rule_at

            "entry #{name.inspect} is declared before the rule #{rule.inspect} it " \
              "roots -- canonical placement: entries at the foot of the grammar block"
          end
        end

        def errors(_document, _compiler) = []
      end
      register :entry_placement, EntryPlacement.new

      # ruby#307 B5 --suggest-upgrades: machine-applicable authoring
      # upgrades. NOT registered -- its output is a suggestion surface
      # (parg lint --suggest-upgrades), never a compile diagnostic and
      # never part of the envelope.
      class CoreRuleDuplicates
        def warnings(document, _compiler)
          document.rules.filter_map do |name, node|
            next if Compiler::BUILTIN_CLASSES.key?(name)

            core = core_rule_for(node)
            next if core.nil?

            "rule #{name.inspect} duplicates the core rule #{core} -- " \
              "reference #{core} instead (or keep the local spelling deliberate)"
          end
        end

        def errors(_document, _compiler) = []
        def advisory? = true

        private

        def core_rule_for(node)
          case node.kind
          when :class
            Compiler::BUILTIN_CLASSES.find { |_, ranges| normalized(ranges) == normalized(node.a) }&.first
          when :seq
            crlf?(node) ? "CRLF" : nil
          end
        end

        def crlf?(node)
          parts = node.a
          parts.length == 2 &&
            parts.all? { |part| part.kind == :class } &&
            normalized(parts[0].a) == [[0x0D, 0x0D]] &&
            normalized(parts[1].a) == [[0x0A, 0x0A]]
        end

        def normalized(ranges)
          ranges.map(&:sort).sort
        end
      end

      # GLOBAL READ-ONLY (the Ractor law): the registry and its stateless
      # strategies are frozen and shareable once loaded, so every Ractor
      # reads them without an isolation error. `register` is a load-time
      # act — after this line the registry is closed.
      RactorSupport.shareable_value(strategies)
    end
  end
end
