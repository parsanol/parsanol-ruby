# frozen_string_literal: true

module Parsanol
  module PARG
    # Structured lint diagnostics (parsanol-ruby#648): the lint registry
    # returns human strings; this module classifies them with a stable
    # `code`, a severity, the rule they belong to, and a 1-based source
    # position, for `parg lint --json` and the LSP.
    module Diagnostics
      Finding = Struct.new(:code, :severity, :rule, :line, :column, :message,
                           keyword_init: true) do
        def error?
          severity == :error
        end

        def to_h
          {
            "code" => code,
            "severity" => severity.to_s,
            "rule" => rule,
            "line" => line,
            "column" => column,
            "message" => message,
          }
        end
      end

      SEVERITY_RANK = { error: 1, warning: 2, info: 3 }.freeze

      module_function

      # Structured findings for a document + compiler, in the same order
      # the text CLI lists them: every error across strategies first, then
      # warnings, upgrades, and the dead-capture report. `warnings: false`
      # keeps the LSP surface to errors only.
      def lint(document, compiler, captures: false, suggest_upgrades: false,
               warnings: true)
        positions = rule_positions(document.source)
        findings = []
        Lints.strategies.each do |name, strategy|
          strategy.errors(document, compiler).each do |message|
            findings << finding(name, message, :error, positions)
          end
        end
        if warnings
          Lints.strategies.each do |name, strategy|
            strategy.warnings(document, compiler).each do |warning|
              findings << finding(name, warning.to_s, :warning, positions)
            end
          end
        end
        if suggest_upgrades
          Lints::CoreRuleDuplicates.new.warnings(document, compiler).each do |upgrade|
            findings << finding(:core_rule_duplicates, upgrade, :info, positions,
                                code: "lint.upgrade.core_rule_duplicate")
          end
        end
        if captures
          Lints.strategies[:binding_coverage].report(document).each do |rule, list|
            list.each do |capture|
              message = "rule #{rule}: capture #{capture.inspect} is not " \
                        "referenced by any bindings path"
              line, column = positions[rule.to_s]
              findings << Finding.new(code: "lint.capture_unreferenced",
                                      severity: :warning, rule: rule.to_s,
                                      line: line, column: column, message: message)
            end
          end
        end
        findings
      end

      # A parse/compile failure rendered as one diagnostic; `line`/`column`
      # map the error's character offset when it carries one.
      def for_error(source, error)
        line = nil
        column = nil
        if error.is_a?(ParseError) && error.offset
          line, column = line_column(source, error.offset)
        end
        code = case error
               when ParseError then "parse_error"
               when CompileError then "compile_error"
               else "error"
               end
        Finding.new(code: code, severity: :error, rule: nil,
                    line: line, column: column, message: error.message)
      end

      def finding(strategy, message, severity, positions, code: nil)
        rule = rule_for(strategy, message)
        line, column = positions[rule.to_s] if rule
        Finding.new(code: code || code_for(strategy, message),
                    severity: severity, rule: rule,
                    line: line, column: column, message: message)
      end

      def code_for(strategy, message)
        case strategy
        when :left_recursion
          "lint.left_recursion"
        when :alternatives
          alternative_code(message)
        when :core_rule_style
          "lint.core_rule_style"
        when :authoring_contracts
          authoring_code(message)
        when :binding_coverage
          "lint.binding_coverage"
        when :binding_paths
          "lint.binding_paths"
        when :repetitions
          "lint.repetitions"
        when :rule_usage
          message.include?("referenced by no rule") ? "lint.rule_usage.dead" : "lint.rule_usage.inline_candidate"
        when :entry_placement
          "lint.entry_placement"
        else
          "lint.#{strategy}"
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

      RULE_PATTERNS = [
        /\Arule "?([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)"?/,
        /\Abinding on "([^"]+)"/,
        /\Aleft recursion detected: ([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)/,
      ].freeze

      def rule_for(_strategy, message)
        RULE_PATTERNS.each do |pattern|
          match = message.match(pattern)
          return match[1] if match
        end
        nil
      end

      # Rule definitions -> [1-based line, 1-based column]. Works on source
      # that does not parse (same regex as the LSP hover model).
      def rule_positions(source)
        @rule_positions ||= {}
        @rule_positions[source] ||= begin
          positions = {}
          source.to_s.lines.each_with_index do |line, index|
            match = line.match(/\A(\s*)(?:atomic\s+)?([A-Za-z_][A-Za-z0-9_.]*)\s*=/)
            next unless match

            positions[match[2]] ||= [index + 1, match.begin(2) + 1]
          end
          positions
        end
      end

      # 1-based [line, column] for a character offset.
      def line_column(source, offset)
        consumed = 0
        source.to_s.lines.each_with_index do |line, index|
          return [index + 1, offset - consumed + 1] if offset < consumed + line.length

          consumed += line.length
        end
        [source.to_s.lines.length, 1]
      end
    end
  end
end
