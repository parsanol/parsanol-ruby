# frozen_string_literal: true

module Parsanol
  module PARG
    # Test-driven coverage report for PARG rules and captures
    # (parsanol-ruby#648).
    #
    # Rules are traced live: each rule reference atom records attempts and
    # matches while the grammar's test section (and optional suites) run.
    # Captures are reported from the parsed test trees (`observed`) and
    # from the expectations that mention them (`asserted`), so a grammar
    # author sees both dead grammar surface and untested assertions.
    module Coverage
      ASSERTION_KINDS = %i[capture example bind].freeze

      # Accumulated rule invocation counters for one coverage run.
      Trace = Struct.new(:attempted, :matched) do
        def self.new_trace
          new(Hash.new(0), Hash.new(0))
        end
      end

      # A rule reference atom that records its rule's invocation. Created
      # only by the coverage compiler — ordinary compiles keep the plain
      # Entity atom.
      class TracedEntity < Parsanol::Atoms::Entity
        def initialize(name, trace, &)
          super(name, &)
          @trace = trace
        end

        def try(source, context, consume_all)
          name = rule_name.to_s
          trace = @trace
          trace.attempted[name] += 1
          result = super
          trace.matched[name] += 1 if result.first
          result
        end
      end

      # Compiler whose rule references are traced (Compiler#build_entity
      # is the extension point).
      class TracingCompiler < Compiler
        def initialize(document, tables_dir, trace)
          super(document, tables_dir)
          @trace = trace
        end

        private

        def build_entity(name, &)
          TracedEntity.new(name, @trace, &)
        end
      end

      module_function

      def report(document, tables_dir: nil, extra_tests: [])
        document.authored_rules ||= document.rules.keys.map(&:to_s)
        trace = Trace.new_trace
        compiler = TracingCompiler.new(document, tables_dir, trace)
        build_all_atoms(compiler, document)
        tests = document.tests + Array(extra_tests)
        observed = []
        parse_failures = 0
        default = default_entry(document)
        tests.each do |test|
          entry_name = test.entry || default
          rule = document.entries[entry_name]
          next unless rule

          root_name = rule.to_s
          trace.attempted[root_name] += 1
          begin
            atom = compiler.atom_for(rule)
            # The VM executes compiled atoms without calling Entity#try;
            # the interpreter path invokes the traced atoms.
            Parsanol::VM.disable_for!(atom)
            shape = atom.parse(test.input)
            trace.matched[root_name] += 1
            observed.concat(Bindings.collect_captures(shape).keys.map(&:to_s))
          rescue Parsanol::ParseFailed
            parse_failures += 1
          end
        end

        authored = authored_rules(document)
        declared = declared_captures(document)
        asserted = asserted_captures(document, tests, declared)
        observed.uniq!
        rules_report = rules_section(document, authored, trace)
        {
          "grammar" => document.grammar_name,
          "rules" => rules_report,
          "captures" => {
            "declared" => declared.sort,
            "observed" => observed.sort,
            "asserted" => asserted.sort,
            "unobserved" => (declared - observed).sort,
            "unasserted" => (declared - asserted).sort,
          },
          "tests" => {
            "total" => tests.size,
            "parse_failures" => parse_failures,
          },
        }
      end

      def build_all_atoms(compiler, document)
        seen = {}
        loop do
          pending = document.rules.keys.reject { |name| seen[name] }
          break if pending.empty?

          pending.each do |name|
            seen[name] = true
            compiler.atom_for(name)
          end
        end
      end

      def default_entry(document)
        own = document.own_entries
        return own.first if own && own.size == 1
        return document.entries.keys.first if document.entries.size == 1

        nil
      end

      def authored_rules(document)
        names = (document.authored_rules || document.rules.keys).map(&:to_s)
        names.reject { |name| name.start_with?(Compiler::LEFT_RECURSION_PREFIX) }.sort
      end

      def rules_section(document, authored, trace)
        covered = authored.select do |name|
          trace.attempted[name].positive? || trace.matched[name].positive?
        end
        entries = document.entries.values.map(&:to_s) + Array(document.own_entries).map(&:to_s)
        details = authored.to_h do |name|
          [name, {
            "entry" => entries.include?(name),
            "attempted" => trace.attempted[name],
            "matched" => trace.matched[name],
          }]
        end
        {
          "total" => authored.size,
          "covered" => covered.size,
          "uncovered" => (authored - covered),
          "details" => details,
        }
      end

      def declared_captures(document)
        captures = []
        document.rules.each_value { |node| collect_capture_names(node, captures) }
        captures.uniq
      end

      def collect_capture_names(node, out)
        return unless node.is_a?(Node)

        case node.kind
        when :cap
          out << node.a.to_s
          collect_capture_names(node.b, out)
        when :alt, :seq
          node.a.each { |child| collect_capture_names(child, out) }
        when :rep, :opt
          collect_capture_names(node.a, out)
        when :pred
          collect_capture_names(node.b, out)
        when :state_push
          collect_capture_names(node.b, out) if node.b.is_a?(Node)
        end
      end

      def asserted_captures(document, tests, declared)
        declared_set = declared.to_h { |name| [name, true] }
        bindings = document.bindings.values.flatten
        asserted = []
        tests.each do |test|
          next unless ASSERTION_KINDS.include?(test.kind)

          TestChecks.expectation_keys(test.expect).each do |key|
            segments = TestChecks.key_segments(key)
            segments.each do |segment|
              asserted << segment if declared_set.key?(segment)
            end
            bindings.each do |binding|
              capture = binding.capture.to_s
              next unless declared_set.key?(capture)

              leaf = binding.path.to_s.split("].").last.to_s.split(".").last.to_s
              if binding.path.to_s == key || leaf == key ||
                  segments.include?(capture) || segments.include?(leaf)
                asserted << capture
              end
            end
          end
        end
        asserted.uniq
      end
    end
  end
end
