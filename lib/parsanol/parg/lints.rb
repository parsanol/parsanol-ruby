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
        GROUP_PAIR_THRESHOLD = 600

        Branch = Struct.new(:literal, :fold, :word, :any,
                            :first_key, :beh_key, :positions_key, :guard_key,
                            :category)

        Stat = Struct.new(:total, :small)

        Bucket = Struct.new(:total, :pairs) do
          def initialize(total = 0, pairs = [])
            super
          end

          def add_pairs(new_pairs)
            return if new_pairs.empty?

            self.pairs = (pairs + new_pairs).sort.first(REPRESENTATIVE_PAIRS)
          end
        end

        class PairCounter
          attr_reader :products, :escape_counts

          def initialize
            @buckets = { unknown: Bucket.new, shared: Bucket.new }
            @products = []
            @escape_counts = {}
          end

          def bucket(key)
            @buckets.fetch(key)
          end
        end

        WordNode = Struct.new(:set, :key, :depth, :children, :ending,
                              :ending_beh, :ending_guard_beh, :cont, :sub) do
          def initialize(set, key, depth)
            super(set, key, depth, {}, [], {}, {}, {}, {})
          end
        end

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
          branches = node.a
          branch_count = branches.length
          facts = branches.map { |branch| analyse_branch(branch, document, compiler) }
          nullable_findings = nullable_results(name, branches, compiler)
          errors_by_index, error_keys = literal_error_pairs(name, facts)
          counter = PairCounter.new
          error_skip = error_skip_proc(error_keys, branch_count)
          aggregate_warnings(counter, facts, error_skip)

          # The error pairs skip the warning buckets entirely: subtract
          # each one from the bucket the candidate aggregation put it in
          # (the generators already skip them for the representative
          # pairs).
          errors_by_index.each do |i, entries|
            entries.each do |entry|
              outcome = candidate_warning_for(facts, i, entry[0])
              counter.bucket(outcome).total -= 1 if outcome
            end
          end
          representative_pairs(counter)

          results = []
          branch_count.times do |index|
            results << nullable_findings[index] if nullable_findings[index]
            entries = errors_by_index[index]
            next if entries.nil? || entries.empty?

            entries.sort_by!(&:first)
            entries.each { |entry| results << { errors: [entry[1]], warnings: [] } }
          end
          [UNKNOWN_REASON, SHARED_REASON].each do |reason|
            bucket = counter.bucket(reason == UNKNOWN_REASON ? :unknown : :shared)
            pairs = bucket.pairs
            next if bucket.total <= 0 || pairs.empty?

            results << { errors: [],
                         warnings: [order_diagnostic(name, pairs, reason,
                                                     branch_count, bucket.total)] }
          end
          results
        end

        # ---- branch analysis ------------------------------------------------
        #
        # Branch facts used to be rebuilt inside the O(k^2) pair walk: the
        # literal string, the guarded word (with one Set per character) and
        # the first set. Each branch is now analysed once; the warning
        # buckets are aggregated from groups of branches sharing the facts
        # that decide a pair's outcome (parsanol-ruby#805).

        def analyse_branch(branch, document, compiler)
          word = guarded_word(branch, document, compiler)
          first = compiler.first_set(branch) - [Compiler::EPS]
          any = first.include?(Compiler::ANY)
          fs_key = any ? :any : first.to_a.sort
          category = if word.nil? then :n
                     elsif word[:guard].nil? then :u
                     else :g
                     end
          positions = word&.fetch(:positions)
          guard = word&.fetch(:guard)
          Branch.new(literal_string(branch), literal_fold(branch), word, any,
                     positions ? positions[0].to_a.sort : nil, fs_key,
                     positions&.map { |set| set.to_a.sort },
                     guard&.to_a&.sort,
                     category)
        end

        def nullable_results(name, branches, compiler)
          results = Array.new(branches.length)
          nullable = branches.map { |branch| compiler.nullable?(branch) }
          # all_later[i] is true when every branch after index i is nullable.
          all_later = Array.new(branches.length + 1, true)
          (branches.length - 1).downto(0) do |index|
            all_later[index] = nullable[index] && all_later[index + 1]
          end
          last = branches.length - 1
          branches.each_with_index do |_branch, index|
            next if index >= last
            next unless nullable[index]

            results[index] = if all_later[index + 1]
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
          results
        end

        # Literal-shadow errors, computed without the pairwise walk: exact
        # duplicates via a hash, prefix shadows via a character trie, and
        # case shadows via the case-folded literal index. Each pair whose
        # literals trigger an error is recorded once, in (earlier, later)
        # order; `error_keys` lets the warning aggregation skip them.
        def literal_error_pairs(name, facts)
          literal_indices = []
          facts.each_with_index { |fact, index| literal_indices << index if fact.literal }
          errors_by_index = Hash.new { |hash, key| hash[key] = [] }
          error_keys = {}
          return [errors_by_index, error_keys] if literal_indices.empty?

          by_string = Hash.new { |hash, key| hash[key] = [] }
          literal_indices.each { |index| by_string[facts[index].literal] << index }

          # Identical literals.
          by_string.each_value do |indices|
            indices.each_with_index do |earlier, position|
              ((position + 1)...indices.length).each do |other|
                later = indices[other]
                errors_by_index[earlier] << [later,
                                             "rule #{name}: branches #{earlier + 1} and #{later + 1} are identical"]
                error_keys[(earlier * facts.length) + later] = true
              end
            end
          end

          # Prefix shadows: a shorter earlier literal that prefixes a later one.
          trie = literal_prefix_trie(by_string)
          literal_indices.each do |later|
            later_lit = facts[later].literal
            node = trie
            # The empty string prefixes every non-empty literal.
            next if later_lit.empty?

            node[:terminal].each do |earlier|
              next unless earlier < later
              next unless later_lit.start_with?(facts[earlier].literal)

              record_shadow(name, errors_by_index, error_keys, facts, earlier, later)
            end
            later_lit.each_char.with_index do |char, position|
              node = node[:children][char]
              break if node.nil?
              next unless position + 1 < later_lit.length

              node[:terminal].each do |earlier|
                next unless earlier < later

                record_shadow(name, errors_by_index, error_keys, facts, earlier, later)
              end
            end
          end

          # Case shadows: an earlier case-insensitive literal matching a later
          # literal in every casing.
          folded = Hash.new { |hash, key| hash[key] = [] }
          literal_indices.each do |later|
            later_lit = facts[later].literal
            candidates = folded[later_lit.downcase(:fold)]
            candidates&.each do |earlier|
              earlier_lit = facts[earlier].literal
              next if earlier_lit == later_lit
              next if later_lit.start_with?(earlier_lit)
              next unless earlier_lit.casecmp(later_lit).zero?

              errors_by_index[earlier] << [later,
                                           case_shadow_error(name, earlier + 1, earlier_lit,
                                                             later + 1, later_lit)]
              error_keys[(earlier * facts.length) + later] = true
            end
            folded[later_lit.downcase(:fold)] << later if facts[later].fold
          end
          [errors_by_index, error_keys]
        end

        def record_shadow(name, errors_by_index, error_keys, facts, earlier, later)
          earlier_lit = facts[earlier].literal
          later_lit = facts[later].literal
          errors_by_index[earlier] << [later,
                                       shadow_error(name, earlier + 1, earlier_lit,
                                                    later + 1, later_lit)]
          error_keys[(earlier * facts.length) + later] = true
        end

        def literal_prefix_trie(by_string)
          root = { terminal: [], children: {} }
          by_string.each do |literal, indices|
            node = root
            literal.each_char do |char|
              node = (node[:children][char] ||= { terminal: [], children: {} })
            end
            node[:terminal].concat(indices)
          end
          root
        end

        def error_skip_proc(error_keys, branch_count)
          return nil if error_keys.empty?

          lambda do |i, j|
            i, j = j, i if i > j
            error_keys.key?((i * branch_count) + j)
          end
        end

        def representative_pairs(counter)
          counter.products.each do |bucket, list_a, list_b, same, skip|
            next if bucket.total <= 0

            pairs = smallest_pairs(list_a, list_b, same, REPRESENTATIVE_PAIRS, skip)
            next if pairs.empty?

            bucket.add_pairs(pairs.map { |i, j| [i + 1, j + 1] })
          end
        end

        # Lexicographically smallest pairs of an index product (left x right,
        # or left's combinations when `same`), skipping the excluded pairs.
        def smallest_pairs(left, right, same, limit, skip)
          out = []
          return out if left.empty? || right.empty?

          if same
            left.each_with_index do |i, position|
              return out if out.length >= limit

              ((position + 1)...left.length).each do |other|
                j = left[other]
                next if skip&.call(i, j)

                out << [i, j]
                return out if out.length >= limit
              end
            end
            return out
          end

          ia = 0
          ib = 0
          la = left.length
          lb = right.length
          while ia < la || ib < lb
            if ib >= lb || (ia < la && left[ia] < right[ib])
              i = left[ia]
              jpos = ib
              while jpos < lb
                j = right[jpos]
                unless skip&.call(i, j)
                  out << [i, j]
                  return out if out.length >= limit
                end
                jpos += 1
              end
              ia += 1
            else
              i = right[ib]
              jpos = ia
              while jpos < la
                j = left[jpos]
                unless skip&.call(i, j)
                  out << [i, j]
                  return out if out.length >= limit
                end
                jpos += 1
              end
              ib += 1
            end
          end
          out
        end

        # ---- warning aggregation -------------------------------------------

        def aggregate_warnings(counter, facts, error_skip)
          n_indices = []
          u_indices = []
          g_indices = []
          facts.each_with_index do |fact, index|
            case fact.category
            when :n then n_indices << index
            when :u then u_indices << index
            when :g then g_indices << index
            end
          end
          w_indices = (u_indices + g_indices).sort
          collect_n_unknown(counter, n_indices, w_indices, facts, error_skip)
          collect_n_shared(counter, facts, error_skip)
          u_groups = group_by_pos_and_beh(u_indices, facts)
          collect_u_u(counter, u_groups, error_skip)
          g_groups = group_by_pos_and_beh(g_indices, facts)
          register_escapes(counter, u_indices, g_groups, facts)
          collect_u_g(counter, u_groups, g_groups, facts, error_skip)
          collect_guarded(counter, g_indices, facts)
        end

        def collect_n_unknown(counter, n_indices, w_indices, facts, error_skip)
          n_any, n_fin = n_indices.partition { |index| facts[index].any }
          w_any, w_fin = w_indices.partition { |index| facts[index].any }
          add_indices_product(counter, n_any, n_any, same: true, outcome: :unknown, skip: error_skip)
          add_indices_product(counter, n_any, n_fin, same: false, outcome: :unknown, skip: error_skip)
          add_indices_product(counter, n_any, w_any, same: false, outcome: :unknown, skip: error_skip)
          add_indices_product(counter, n_any, w_fin, same: false, outcome: :unknown, skip: error_skip)
          add_indices_product(counter, n_fin, w_any, same: false, outcome: :unknown, skip: error_skip)
        end

        # Pairs with at least one non-word branch and both first sets finite
        # share a warning when the first sets intersect.
        def collect_n_shared(counter, facts, error_skip)
          groups = {}
          facts.each_with_index do |fact, index|
            next if fact.any

            entry = (groups[fact.beh_key] ||= { n: [], w: [] })
            (fact.category == :n ? entry[:n] : entry[:w]) << index
          end
          keys = groups.keys
          intersecting_key_pairs(keys).each do |a, b|
            ga = groups[keys[a]]
            gb = groups[keys[b]]
            if a == b
              add_indices_product(counter, ga[:n], ga[:n], same: true, outcome: :shared, skip: error_skip)
              add_indices_product(counter, ga[:n], ga[:w], same: false, outcome: :shared, skip: error_skip)
            else
              add_indices_product(counter, ga[:n], gb[:n], same: false, outcome: :shared, skip: error_skip)
              add_indices_product(counter, ga[:n], gb[:w], same: false, outcome: :shared, skip: error_skip)
              add_indices_product(counter, ga[:w], gb[:n], same: false, outcome: :shared, skip: error_skip)
            end
          end
        end

        def group_by_pos_and_beh(indices, facts)
          groups = {}
          indices.each do |index|
            fact = facts[index]
            by_beh = (groups[fact.first_key] ||= {})
            (by_beh[fact.beh_key] ||= []) << index
          end
          groups
        end

        def collect_u_u(counter, u_groups, error_skip)
          keys = u_groups.keys
          intersecting_key_pairs(keys).each do |a, b|
            if a == b
              by_beh = u_groups[keys[a]]
              beh_keys = by_beh.keys
              beh_keys.each_with_index do |ka, position|
                list_a = by_beh[ka]
                outcome = beh_outcome(ka, ka)
                if outcome
                  add_indices_product(counter, list_a, list_a, same: true, outcome: outcome,
                                                               skip: error_skip)
                end
                ((position + 1)...beh_keys.length).each do |other|
                  kb = beh_keys[other]
                  outcome = beh_outcome(ka, kb)
                  next unless outcome

                  add_indices_product(counter, list_a, by_beh[kb], same: false, outcome: outcome,
                                                                   skip: error_skip)
                end
              end
            else
              u_groups[keys[a]].each do |ka, list_a|
                u_groups[keys[b]].each do |kb, list_b|
                  outcome = beh_outcome(ka, kb)
                  next unless outcome

                  add_indices_product(counter, list_a, list_b, same: false, outcome: outcome,
                                                               skip: error_skip)
                end
              end
            end
          end
        end

        def collect_u_g(counter, u_groups, g_groups, facts, error_skip)
          u_keys = u_groups.keys
          g_keys = g_groups.keys
          cross_intersecting_key_pairs(u_keys, g_keys).each do |ui, gi|
            ku = u_keys[ui]
            kg = g_keys[gi]
            u_groups[ku].each do |beh_u, list_u|
              g_groups[kg].each do |beh_g, list_g|
                outcome = beh_outcome(beh_u, beh_g)
                next unless outcome

                escapes = counter.escape_counts[[ku, kg, beh_u, beh_g]] || 0
                count = (list_u.length * list_g.length) - escapes
                next if count <= 0

                skip = if escapes.zero?
                         error_skip
                       else
                         lambda do |i, j|
                           error_skip&.call(i, j) || escape_pair?(i, j, facts)
                         end
                       end
                add_indices_product(counter, list_u, list_g, same: false, outcome: outcome,
                                                             skip: skip, count: count)
              end
            end
          end
        end

        # rubocop:disable-next Metrics/ParameterLists -- one keyword per product attribute
        def add_indices_product(counter, list_a, list_b, same:, outcome:, skip: nil,
                                count: nil)
          return if list_a.empty? || list_b.empty? || (same && list_a.length < 2)

          size = count || if same
                            list_a.length * (list_a.length - 1) / 2
                          else
                            list_a.length * list_b.length
                          end
          return if size <= 0

          bucket = counter.bucket(outcome)
          bucket.total += size
          counter.products << [bucket, list_a, list_b, same, skip]
        end

        def beh_outcome(beh_a, beh_b)
          return :unknown if beh_a == :any || beh_b == :any

          keys_intersect?(beh_a, beh_b) ? :shared : nil
        end

        def keys_intersect?(left, right)
          i = 0
          j = 0
          while i < left.length && j < right.length
            if left[i] == right[j]
              return true
            elsif left[i] < right[j]
              i += 1
            else
              j += 1
            end
          end
          false
        end

        def intersecting_key_pairs(keys)
          pairs = []
          keys.each_with_index do |a, i|
            (i...keys.length).each do |j|
              pairs << [i, j] if keys_intersect?(a, keys[j])
            end
          end
          pairs
        end

        def cross_intersecting_key_pairs(keys_a, keys_b)
          pairs = []
          keys_a.each_with_index do |a, i|
            keys_b.each_with_index do |b, j|
              pairs << [i, j] if keys_intersect?(a, b)
            end
          end
          pairs
        end

        # The warning bucket a pair belongs to if it is not an error pair.
        def candidate_warning_for(facts, earlier_index, later_index)
          a = facts[earlier_index]
          b = facts[later_index]
          if a.category == :n || b.category == :n
            return :unknown if a.any || b.any

            return keys_intersect?(a.beh_key, b.beh_key) ? :shared : nil
          end
          return nil unless keys_intersect?(a.first_key, b.first_key)
          return :unknown if a.any || b.any

          keys_intersect?(a.beh_key, b.beh_key) ? :shared : nil
        end

        # ---- guarded-word pairs --------------------------------------------

        def build_word_trie(indices, facts)
          root = WordNode.new(nil, nil, 0)
          indices.each do |index|
            fact = facts[index]
            node = root
            fact.positions_key.each_with_index do |key, position|
              node = (node.children[key] ||= WordNode.new(fact.word[:positions][position],
                                                          key, position + 1))
            end
            node.ending << index
          end
          finish_word_trie(root, facts)
          root
        end

        def finish_word_trie(root, facts)
          order = []
          stack = [root]
          until stack.empty?
            node = stack.pop
            order << node
            stack.concat(node.children.values)
          end
          order.reverse_each do |node|
            node.ending.each do |index|
              fact = facts[index]
              add_stat(node.ending_beh, fact.beh_key, index)
              by_guard = (node.ending_guard_beh[fact.guard_key] ||= {})
              add_stat(by_guard, fact.beh_key, index)
            end
            node.cont = merge_stat_maps(node.children.values.map(&:sub))
            node.sub = merge_stat_maps([node.cont, node.ending_beh])
          end
        end

        def add_stat(map, key, index)
          stat = map[key]
          if stat
            stat.total += 1
            stat.small = (stat.small + [index]).sort.first(REPRESENTATIVE_PAIRS)
          else
            map[key] = Stat.new(1, [index])
          end
        end

        def merge_stat_maps(maps)
          result = {}
          maps.each do |map|
            map.each do |key, stat|
              existing = result[key]
              result[key] = if existing
                              Stat.new(existing.total + stat.total,
                                       (existing.small + stat.small).sort.first(REPRESENTATIVE_PAIRS))
                            else
                              Stat.new(stat.total, stat.small)
                            end
            end
          end
          result
        end

        # Pairs of trie nodes whose exact position sets intersect (a self
        # pair requires a non-empty set: an empty set is disjoint from
        # itself, which is the guarded-pair rule's first-position test).
        def intersect_node_pairs(nodes)
          pairs = []
          if nodes.length <= GROUP_PAIR_THRESHOLD
            nodes.each_with_index do |a, i|
              (i...nodes.length).each do |j|
                pairs << [a, nodes[j]] if keys_intersect?(a.key, nodes[j].key)
              end
            end
            return pairs
          end

          index = Hash.new { |hash, key| hash[key] = [] }
          nodes.each_with_index { |node, i| node.key.each { |value| index[value] << i } }
          seen = {}
          index.each_value do |list|
            list.each_with_index do |i, position|
              ((position + 1)...list.length).each do |other|
                j = list[other]
                pair = i < j ? [i, j] : [j, i]
                code = (pair[0] * nodes.length) + pair[1]
                next if seen[code]

                seen[code] = true
                pairs << [nodes[pair[0]], nodes[pair[1]]]
              end
            end
          end
          nodes.each_with_index do |node, _i|
            pairs << [node, node] unless node.key.empty?
          end
          pairs
        end

        def collect_guarded(counter, g_indices, facts)
          return if g_indices.length < 2

          root = build_word_trie(g_indices, facts)
          stack = intersect_node_pairs(root.children.values).map do |node_a, node_b|
            [node_a, node_b, node_a.equal?(node_b)]
          end
          until stack.empty?
            node_a, node_b, same_node = stack.pop
            process_word_node_pair(node_a, node_b, same_node, facts, counter) do |ca, cb|
              stack << [ca, cb, ca.equal?(cb)]
            end
          end
        end

        def process_word_node_pair(node_a, node_b, same_node, facts, counter, &)
          if same_node
            add_map_within(counter, node_a.ending_beh)
            node_a.ending_guard_beh.each_value do |by_beh|
              guard = facts[by_beh.values.first.small.first].word[:guard]
              node_a.children.each_value do |child|
                next if (child.set - guard).empty?

                add_map_cross(counter, by_beh, child.sub)
              end
            end
            intersect_node_pairs(node_a.children.values).each(&)
          else
            add_map_cross(counter, node_a.ending_beh, node_b.ending_beh)
            add_map_cross(counter, node_a.ending_beh, node_b.cont)
            add_map_cross(counter, node_b.ending_beh, node_a.cont)
            node_a.children.each_value do |ca|
              node_b.children.each_value do |cb|
                yield(ca, cb) if keys_intersect?(ca.key, cb.key)
              end
            end
          end
        end

        def add_map_within(counter, map)
          keys = map.keys
          keys.each_with_index do |ka, position|
            stat_a = map[ka]
            add_stat_product(counter, stat_a, stat_a, same: true, beh_a: ka, beh_b: ka)
            ((position + 1)...keys.length).each do |other|
              kb = keys[other]
              add_stat_product(counter, stat_a, map[kb], same: false, beh_a: ka, beh_b: kb)
            end
          end
        end

        def add_map_cross(counter, map_a, map_b)
          map_a.each do |ka, stat_a|
            map_b.each do |kb, stat_b|
              add_stat_product(counter, stat_a, stat_b, same: false, beh_a: ka, beh_b: kb)
            end
          end
        end

        def add_stat_product(counter, stat_a, stat_b, same:, beh_a:, beh_b:)
          outcome = beh_outcome(beh_a, beh_b)
          return if outcome.nil?

          count = same ? stat_a.total * (stat_a.total - 1) / 2 : stat_a.total * stat_b.total
          return if count <= 0

          bucket = counter.bucket(outcome)
          bucket.total += count
          pairs = smallest_pairs(stat_a.small, stat_b.small, same, REPRESENTATIVE_PAIRS, nil)
          bucket.add_pairs(pairs.map { |i, j| [i + 1, j + 1] }) unless pairs.empty?
        end

        # ---- unguarded/guarded prefix escapes -------------------------------

        # A shorter guarded word escapes a longer unguarded word when the
        # longer word has the guard's word as an exact prefix and its next
        # position is rejected by the guard. Counted per behaviour group so
        # the candidate products can subtract them without enumerating the
        # escaping pairs.
        def register_escapes(counter, u_indices, g_groups, facts)
          return if u_indices.empty? || g_groups.empty?

          root = build_word_trie(u_indices, facts)
          words = {}
          g_groups.each_value do |by_beh|
            by_beh.each do |beh_key, list|
              list.each do |index|
                word_key = [facts[index].positions_key, facts[index].guard_key]
                (words[word_key] ||= []) << [index, beh_key]
              end
            end
          end
          words.each do |(positions_key, _guard_key), members|
            first = facts[members.first[0]]
            guard = first.word[:guard]
            node = root
            positions_key.each do |key|
              node = node.children[key]
              break if node.nil?
            end
            next if node.nil?

            pos_key = first.first_key
            by_beh_g = Hash.new(0)
            members.each { |member| by_beh_g[member[1]] += 1 }
            node.children.each_value do |child|
              next unless (child.set - guard).empty?

              child.sub.each do |beh_u, stat_u|
                by_beh_g.each do |beh_g, count_g|
                  key = [pos_key, pos_key, beh_u, beh_g]
                  counter.escape_counts[key] =
                    (counter.escape_counts[key] || 0) + (stat_u.total * count_g)
                end
              end
            end
          end
        end

        def escape_pair?(first_index, second_index, facts)
          a = facts[first_index]
          b = facts[second_index]
          if a.category == :g && b.category == :u
            guarded = a
            unguarded = b
          elsif b.category == :g && a.category == :u
            guarded = b
            unguarded = a
          else
            return false
          end

          pg = guarded.word[:positions]
          pu = unguarded.word[:positions]
          return false unless pg.length < pu.length
          return false unless (0...pg.length).all? { |k| pg[k] == pu[k] }

          (pu[pg.length] - guarded.word[:guard]).empty?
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

        def order_diagnostic(name, pairs, reason, branch_count, count = pairs.length)
          if count == 1
            earlier, later = pairs.first
            message = "rule #{name}: branches #{earlier} and #{later} are order-dependent (#{reason})"
            Diagnostic.new(code: ORDER_CODE, severity: :warning, rule: name.to_s,
                           branch: earlier, branches: [earlier, later], count: 1,
                           message: message, reason: reason)
          else
            reps = pairs.first(REPRESENTATIVE_PAIRS)
              .map { |a, b| "branches #{a} and #{b}" }.join(", ")
            message = "rule #{name}: #{count} branch pairs are order-dependent (#{reason}) " \
                      "among #{branch_count} branches; e.g. #{reps}"
            Diagnostic.new(code: ORDER_CODE, severity: :warning, rule: name.to_s,
                           branch: pairs.first[0],
                           branches: pairs.first(REPRESENTATIVE_PAIRS).flatten.uniq,
                           count: count, message: message, reason: reason)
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
        # (guarded_pair_safe? moved to the grouped/trie aggregation above)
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

        # Every warning this lint emits is an Advisory, never part of the
        # envelope's lint payload: the envelope pass can skip the strategy
        # instead of calling it again only to filter the advisories out
        # (parsanol-ruby#805).
        def advisory? = true

        # A file-level opt-out for legacy generated grammars (parsanol-ruby#670,
        # the Semalume lite tier): a comment with `parg-lint: allow
        # duplicate-captures` anywhere in the source disables this error for
        # the whole file. Everything else stays a hard error.
        OPT_OUT = /#+\s*parg-lint:\s*allow\b[^\n]*\bduplicate[-_]captures?\b/

        def errors(document, compiler)
          return [] if opted_out?(document)

          findings(document, compiler)
        end

        # The opt-out keeps the grammar compiling (parsanol-ruby#670), but
        # the duplicate keys still merge right-biased at runtime and the
        # outer capture is dropped from the result (parsanol-rs#1048):
        # report the findings as advisory warnings instead of discarding
        # them.
        def warnings(document, compiler)
          return [] unless opted_out?(document)

          findings(document, compiler).map { |message| Advisory.new(message) }
        end

        private

        def opted_out?(document)
          document.source.to_s.match?(OPT_OUT)
        end

        # One walk per compile: the same findings back the strict errors
        # and the opted-out advisories, and the compiler runs the strategy
        # from both the warnings and the envelope-warnings passes
        # (parsanol-ruby#805).
        def findings(document, compiler)
          compiler.lint_memo(:duplicate_captures) do
            Walker.new(document).findings
          end
        end

        # The per-compile walk -- Context information (the Ractor law):
        # the strategy itself is global read-only, frozen and shareable;
        # the walk state lives in this per-call object.
        class Walker
          def initialize(document)
            @document = document
            @source = document.source
            @memo = {}
            @newlines = nil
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
          # no position in the merged source). The newline positions are
          # indexed once: rescanning the whole prefix per finding was
          # quadratic on large grammars with many duplicate captures
          # (parsanol-ruby#805).
          def position(offset)
            return nil if offset.nil? || @source.nil?

            offset = @source.length if offset > @source.length
            newlines = (@newlines ||= newline_offsets)
            following = newlines.bsearch_index { |at| at >= offset } || newlines.length
            line = following + 1
            last_newline = following.zero? ? nil : newlines[following - 1]
            column = last_newline ? offset - last_newline : offset + 1
            [line, column]
          end

          def newline_offsets
            offsets = []
            at = -1
            while (at = @source.index("\n", at + 1))
              offsets << at
            end
            offsets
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
          direct = Hash.new(0)
          owner = {}
          referenced_by_other = {}
          document.rules.each do |body_name, node|
            direct_refs(node, body_name, direct, owner, referenced_by_other)
          end

          injected = Compiler::BUILTIN_CLASSES.keys +
            Compiler::STRUCTURED_CORE_RULE_NAMES
          resync_prefix = Compiler::LEFT_RECURSION_PREFIX
          document.rules.filter_map do |name, _node|
            next if injected.include?(name)
            next if name.to_s.start_with?(resync_prefix)
            next if document.entries.value?(name)

            case reference_count(name, direct, owner, referenced_by_other)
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

        # The number of references the rule-usage report sees, capped at 2:
        # 0, 1, or 2 ("more than one"). The original walk started from every
        # rule and followed references transitively, re-walking each
        # reachable body once per root — quadratic on the large
        # token-layer grammars (parsanol-ruby#805). A body's references
        # contribute once per root that reaches the body: the body's own
        # rule itself, plus every other rule that can reach it — which
        # happens exactly when another rule references the body directly.
        # Only 0/1/many matters, so a single direct reference in a body
        # that another rule references already counts as many.
        def reference_count(name, direct, owner, referenced_by_other)
          count = direct[name]
          return count unless count == 1

          referenced_by_other[owner[name]] ? 2 : 1
        end

        # Direct reference occurrences per rule body, scanned once per
        # body: `:ref` nodes (which also create reachability edges) and
        # `:switch` arms (which count without being followed).
        def direct_refs(node, body_name, direct, owner, referenced_by_other)
          case node.kind
          when :ref
            rule = node.a
            direct[rule] += 1
            owner[rule] = body_name if direct[rule] == 1
            referenced_by_other[rule] = true if rule != body_name
          when :alt, :seq
            node.a.each { |child| direct_refs(child, body_name, direct, owner, referenced_by_other) }
          when :cap, :pred
            direct_refs(node.b, body_name, direct, owner, referenced_by_other)
          when :state_push, :set
            direct_refs(node.b, body_name, direct, owner, referenced_by_other) if node.b.is_a?(Node)
          when :state_scope, :rep, :opt, :lazy_rep, :lazy_opt
            direct_refs(node.a, body_name, direct, owner, referenced_by_other)
          when :switch
            node.b.each do |pair|
              rule = pair[1]
              direct[rule] += 1
              owner[rule] = body_name if direct[rule] == 1
            end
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
