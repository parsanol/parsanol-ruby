# frozen_string_literal: true

require "json"

module Parsanol
  module PARG
    # Command-line tool for authoring and testing PARG grammars without any
    # language binding: compile, run the in-file tests, parse inputs
    # interactively, and read the rule documentation.
    #
    #   parsanol parg compile grammars/iso.parg -o iso.json
    #   parsanol parg test grammars/iso.parg
    #   parsanol parg parse grammars/iso.parg "ISO 8601-1:2019"
    #   parsanol parg repl iso.json
    #   parsanol parg doc grammars/iso.parg publisher
    class CLI
      USAGE = <<~TEXT
        usage: parsanol parg <command> <grammar> [arguments]

        commands:
          compile <file.parg> [-o out.json] [--bindings TARGET|all] [--lint-sidecar] [--host]
                                            compile to an artifact envelope;
                                            portable by default (host-only
                                            custom atoms are rejected with a
                                            diagnostic); --host compiles a
                                            host-runtime grammar and marks the
                                            artifact host_only; --portable
                                            asserts the default;
                                            --bindings also writes one
                                            checksummed per-target binding
                                            artifact beside it (#432);
                                            --model-bindings FILE embeds a
                                            rule -> model sidecar (JSON/YAML)
                                            in the artifact;
                                            --lint-sidecar keeps the
                                            compile-time lint payload out of
                                            the artifact and writes it to
                                            OUT.meta.json (grammars#35)
          bindings <artifact.json>          dump the embedded rule -> model
                                            binding table as JSON (coradoc#307)
          test    <file.parg|artifact.json>   run the grammar's test section
          parse   <file> [--entry E] INPUT  parse one input; prints the tree
                                            and the bound captures
          check   --source x.parg --artifact y.json
                                            verify the artifact was compiled
                                            from that source (source hash +
                                            compiler version); exit 1 stale
          repl    <file> [--entry E]        interactive parse loop (blank
                                            line quits, :quit exits)
          doc     <file> [rule]             print rule documentation
          export  <file|artifact.json> --target xgrammar [--recovery]
          fmt     <file> [--check] | --stdin
                                            lower the compiled artifact to a
                                            decoder-facing grammar (ruby#321)
          generate <file|artifact.json> --variant V --model model.json
                                            emit the render variant against a
                                            bound attribute map (parsanol-rs#459)
          lint    <file> [--captures] [--suggest-upgrades]
                                            print lint errors (exit 1) and
                                            warnings; --captures adds the
                                            dead-capture report (captures no
                                            bindings path references);
                                            --suggest-upgrades adds
                                            machine-applicable upgrades

        options:
          --tables DIR   directory for alt-from-table data (default:
                         the grammar file's directory)
          --map FILE     package-aware import map (JSON/YAML) pinning
                         `use` imports to paths, versions, checksums
                         (default: parg-imports.json in the grammar dir)
      TEXT

      def self.run(argv)
        new(argv).run
      end

      def initialize(argv)
        # Under a non-UTF-8 locale ARGV arrives as BINARY; inputs are UTF-8.
        @argv = argv.map { |arg| arg.dup.force_encoding(Encoding::UTF_8) }
        @tables_dir = nil
        @map_path = nil
      end

      def run
        if (index = @argv.index("--tables"))
          @tables_dir = @argv.delete_at(index + 1)
          @argv.delete_at(index)
        end
        if (index = @argv.index("--map"))
          @map_path = @argv.delete_at(index + 1)
          @argv.delete_at(index)
        end
        @json = !!@argv.delete("--json")
        @captures = !!@argv.delete("--captures")
        @suggest_upgrades = !!@argv.delete("--suggest-upgrades")
        @lint_sidecar = !!@argv.delete("--lint-sidecar")
        @host = !!@argv.delete("--host")
        @portable_flag = !!@argv.delete("--portable")
        command = @argv.shift
        case command
        when "compile" then compile
        when "test" then test
        when "schema" then schema
        when "parse" then parse
        when "check" then check
        when "repl" then repl
        when "doc" then doc
        when "lint" then lint
        when "export" then export_grammar
        when "generate" then generate_grammar
        when "fmt" then fmt_source
        when "diff" then diff_artifacts
        when "bindings" then dump_bindings
        when "lsp" then Lsp.new.run && 0
        else
          warn USAGE
          1
        end
      rescue Parsanol::PARG::Error, Parsanol::ParseFailed => e
        # The diagnostic always reaches stderr, tty or not (ruby#462):
        # bake gates capture pipes, and a bare non-zero exit tells the
        # author nothing. With --json the same payload also lands on
        # stdout as one machine-readable line, so gates print structured
        # diagnostics instead of scraping text.
        warn "#{e.class}: #{e.message}"
        if @json
          payload = { "error" => { "class" => e.class.name, "message" => e.message } }
          diagnostic = error_diagnostic(e)
          payload["diagnostic"] = diagnostic if diagnostic
          puts JSON.generate(payload)
        end
        1
      end

      private

      # The structured diagnostic hash for a CLI error, when available
      # (parsanol-ruby#646): ParseFailed carries one; grammar-source
      # errors do not (their offset lives in the message).
      def error_diagnostic(error)
        return nil unless error.respond_to?(:diagnostic)

        diagnostic = error.diagnostic
        return nil if diagnostic.nil?

        diagnostic.respond_to?(:to_h) ? diagnostic.to_h : diagnostic
      end

      # parsanol-tree/v2 JSON: leaves become {value, line, column, offset,
      # length}; Ruby atom-runtime leaves are Parsanol::Slice (to_s is the
      # captured text, positions unknown at this layer).
      def json_shape(node)
        case node
        when Hash then node.to_h { |k, v| [k.to_s, json_shape(v)] }
        when Array then node.map { |item| json_shape(item) }
        when Parsanol::Slice then { "value" => node.to_s }
        else node
        end
      end

      # `parg export FILE --target xgrammar`: the decoder-facing
      # lowering (ruby#321). Reads a .parg (compiling it) or an
      # artifact json, prints the target grammar on stdout.
      def export_grammar
        source = @argv.shift
        target = (flag_value("--target") || "xgrammar").to_sym
        recovery = !!@argv.delete("--recovery")
        json = if source.end_with?(".json")
                 File.read(source)
               else
                 JSON.generate(compile_source(source).envelope)
               end
        print Export.call(json, target: target, recovery: recovery)
        0
      end

      # `parg fmt FILE [--check]` / `parg fmt --stdin`: the canonical
      # formatter (ruby#494). In place by default; --check exits 1 and
      # writes nothing when the text is not canonical; --stdin reads
      # the source and prints the canonical form. An unparseable file
      # raises the parser's error — never a partial reformat.
      def fmt_source
        if @argv.delete("--stdin")
          formatted = Formatter.format($stdin.read)
          return 0 if @argv.include?("--check")

          print formatted
          return 0
        end
        path = @argv.shift
        text = PARG.read_utf8(path)
        formatted = Formatter.format(text)
        if @argv.delete("--check")
          return 0 if text == formatted

          warn "#{path}: not canonical (run parg fmt #{path} to fix)"
          1
        else
          File.write(path, formatted)
          0
        end
      end

      # `parg generate FILE --model model.json`: emit a render variant
      # against a bound attribute map (rs#459 slice 2) — generation
      # without a source input. --variant selects the spec (default).
      def generate_grammar
        source = @argv.shift
        model_path = flag_value("--model")
        unless model_path
          warn "generate requires --model MODEL.json (the bound attribute map)"
          return 1
        end
        variant = (flag_value("--variant") || "default").to_s
        bound = JSON.parse(File.read(model_path))
        print artifact_for(source).render(nil, bound, variant: variant)
        0
      end

      # `parg lint FILE`: the lint suite on one grammar — errors
      # first (exit 1), then every warning including the advisory
      # strategies. --suggest-upgrades adds the machine-applicable
      # upgrade suggestions on top.
      def lint
        source = @argv.shift
        tables = @tables_dir || default_tables_dir(source)
        document = Parsanol::PARG::Parser.new(PARG.read_utf8(source)).parse
        Parsanol::PARG::Imports.merge!(document, [File.dirname(source)],
                                       map: import_map_for(source))
        compiler = Parsanol::PARG::Compiler.new(document, tables)
        document.rules.each_key { |rule| compiler.atom_for(rule) }

        errors = Lints.errors(document, compiler)
        errors.each { |error| puts "error: #{error}" }
        return 1 unless errors.empty?

        Lints.warnings(document, compiler).each { |warning| puts "warning: #{warning}" }
        if @suggest_upgrades
          Lints::CoreRuleDuplicates.new.warnings(document, compiler)
            .each { |upgrade| puts "upgrade: #{upgrade}" }
        end
        # ruby#461: --captures is the dead-capture report — the converse
        # of the compile-time binding validation. A binding naming a
        # capture the grammar never produces fails the build; a capture
        # no bindings path references becomes visible here, on demand.
        if @captures
          Lints.strategies[:binding_coverage].report(document).each do |rule, captures|
            captures.each do |capture|
              puts "rule #{rule}: capture #{capture.inspect} is not referenced by any bindings path"
            end
          end
        end
        0
      rescue Parsanol::PARG::ParseError, Parsanol::PARG::Error => e
        warn "#{e.class}: #{e.message}"
        1
      end

      def compile
        if @host && @portable_flag
          warn "compile: --host and --portable are mutually exclusive"
          return 1
        end
        source = @argv.shift
        out = flag_value("-o") || default_artifact_name(source)
        # parsanol-ruby#647: the artifact bake is the portable contract —
        # portable by default; --host is the escape hatch for a
        # host-runtime grammar (artifact marked host_only).
        result = compile_source(source, lint: @lint_sidecar ? :omit : :inline,
                                        portable: !@host)
        envelope = result.envelope
        if (sidecar = flag_value("--model-bindings"))
          envelope = ModelBindings.embed(envelope, ModelBindings.load(sidecar))
        end
        # Seal: the exact text written is the exact text the byte-level
        # checksum covers (Compiler.seal_json includes the trailing
        # newline).
        File.write(out, Compiler.seal_json(envelope), encoding: Encoding::UTF_8)
        warnings = result.lint_meta["order_warnings"].size
        puts "#{out}  #{envelope['checksum']}  warnings=#{warnings}"
        if @lint_sidecar
          # semalume/grammars#35: compile-time lint payload beside the
          # runtime artifact, bound to it by artifact_checksum.
          meta_path = lint_meta_path(out)
          File.write(meta_path, Compiler.lint_meta_json(envelope, result.lint_meta),
                     encoding: Encoding::UTF_8)
          puts "#{meta_path}  #{envelope['checksum']}  warnings=#{warnings}"
        end
        bindings_targets.each do |target|
          # The declared per-target binding artifacts (#432): one
          # checksummed bindings payload per target, written beside the
          # artifact. `--bindings all` expands to the full target set.
          artifact = Artifact.from_json(JSON.generate(envelope))
          path = out.sub(/\.json\z/i, ".bindings.#{target}.json")
          File.write(path, "#{artifact.bindings_artifact_json(target)}\n", encoding: Encoding::UTF_8)
          puts "#{path}  #{artifact.bindings_artifact(target).payload['checksum']}"
        end
        0
      end

      # `parg bindings ARTIFACT`: the embedded rule -> model table as JSON.
      def dump_bindings
        path = @argv.shift
        unless path
          warn "usage: parsanol parg bindings ARTIFACT.json"
          return 2
        end
        envelope = ModelBindings.read_envelope(path)
        puts ModelBindings.dump(envelope)
        0
      end

      # Every --bindings flag value, `all` expanded to the target set.
      # Empty when the flag is absent (compile emits no binding artifacts).
      def bindings_targets
        values = []
        while (value = flag_value("--bindings"))
          values.concat(value == "all" ? Bindings::Artifact::TARGETS.dup : [value])
        end
        values.uniq
      end

      # Freshness (parsanol-ruby#209): verify an artifact was compiled
      # from the given source. The stale-shipped-artifact incident class
      # (an old artifact silently taking precedence over the corrected
      # grammar) is undetectable without the recorded source hash.
      # Exit 0 fresh, 1 stale or unrecorded.
      def check
        source = flag_value("--source")
        artifact_path = flag_value("--artifact")
        unless source && artifact_path && File.file?(source) && File.file?(artifact_path)
          warn USAGE
          return 1
        end
        artifact = Artifact.load(artifact_path)
        if artifact.source_hash.nil?
          puts "STALE?  #{artifact_path}: no source hash recorded (pre-freshness artifact)"
          return 1
        end
        if artifact.fresh_against?(PARG.read_utf8(source))
          puts "FRESH   #{artifact_path} == #{source} (compiler #{artifact.compiler_version})"
          0
        else
          puts "STALE   #{artifact_path} does not match #{source} " \
               "(built from #{artifact.source_hash[0, 12]}… by #{artifact.compiler_version})"
          1
        end
      end

      def test
        target = @argv.shift
        if File.directory?(target)
          return batch(target) { |file| artifact_for(file).run_tests }
        end

        artifact = artifact_for(target)
        failures = artifact.run_tests
        suite_dir = flag_value("--suite")
        suites = suite_dir ? Parsanol::PARG::Suite.load(suite_dir) : {}
        suites.each_value do |tests|
          failures.concat(artifact.run_test_list(tests))
        end
        if failures.empty?
          if @json
            puts JSON.generate({ "ok" => true, "failures" => [] })
          else
            puts suites.empty? ? "all tests pass" : "all tests pass (#{suites.keys.join(', ')})"
          end
          0
        else
          if @json
            puts JSON.generate({ "ok" => false, "failures" => failures })
          else
            failures.each { |failure| warn failure }
          end
          1
        end
      end

      def schema
        ts = @argv.delete("--ts")
        ruby = @argv.delete("--ruby")
        rust = @argv.delete("--rust")
        artifact = artifact_for(@argv.shift)
        schema = Parsanol::PARG::Schema.from_artifact(artifact)
        if ts
          puts Parsanol::PARG::Schema.to_typescript(schema)
        elsif ruby
          puts Parsanol::PARG::Schema.to_ruby(schema)
        elsif rust
          puts Parsanol::PARG::Schema.to_rust(schema)
        else
          puts JSON.pretty_generate(schema)
        end
        0
      end

      # parg diff OLD.artifact.json NEW.artifact.json [--json] [--suggest-bump] [--check LEVEL]
      # Semantic classification of a grammar change (ruby#306): majors
      # break consumers, minors extend them, patches preserve behavior.
      def diff_artifacts
        old_path = @argv.shift
        new_path = @argv.shift
        unless old_path && new_path
          warn "usage: parsanol parg diff OLD.artifact.json NEW.artifact.json [--json] [--suggest-bump] [--check minor]"
          return 2
        end
        suggest = !!@argv.delete("--suggest-bump")
        check = @argv.delete("--check")
        check_level = check && check.split("=", 2).last&.to_sym

        old_env = JSON.parse(File.read(old_path))
        new_env = JSON.parse(File.read(new_path))
        findings = Diff.diff(old_env, new_env)
        level = Diff.level(findings)

        if @json
          payload = {
            level: level.to_s,
            findings: findings.map { |f| { level: f.level.to_s, kind: f.kind.to_s, detail: f.detail } },
          }
          payload[:suggested] = Diff.suggest_bump(findings) if suggest
          puts JSON.generate(payload)
        else
          if findings.empty?
            puts "no semantic changes (#{level})"
          else
            findings.each { |f| puts "#{f.level.upcase} #{f.kind}: #{f.detail}" }
            puts "level: #{level}"
          end
          puts Diff.suggest_bump(findings) if suggest
        end

        if check_level
          ok = Diff::SEVERITY[level] >= Diff::SEVERITY[check_level]
          warn "check: #{level} is #{ok ? 'at least' : 'BELOW'} #{check_level}" unless @json
          return ok ? 0 : 3
        end
        0
      end

      def parse
        file = @argv.shift
        entry = flag_value("--entry")
        trace = @argv.delete("--trace")
        input = @argv.join(" ")
        if input.empty?
          warn "usage: parsanol parg parse <file> [--entry E] [--trace] INPUT"
          return 1
        end
        artifact = artifact_for(file)
        entry_name = entry || artifact.entries.first
        begin
          shape =
            if trace
              # C5 --trace: the pure-Ruby tier (VM, interpreter fallback)
              # streams one pc/pos/op line per dispatch step to stderr.
              # The native tier has no Ruby VM to trace.
              begin
                Parsanol::VM.trace_destination = $stderr
                artifact.parse(entry_name, input, mode: :ruby)
              ensure
                Parsanol::VM.trace_destination = nil
              end
            else
              artifact.parse(entry_name, input)
            end
        rescue Parsanol::ParseFailed => e
          raise unless @json

          diagnostic = e.diagnostic ||
            Parsanol::ParseDiagnostic.from_cause(e.parse_failure_cause, message: e.message)
          puts JSON.generate({
                               "ok" => false,
                               "entry" => entry_name,
                               "error" => { "class" => e.class.name, "message" => e.message },
                               "diagnostic" => diagnostic.to_h,
                             })
          return 1
        end
        if @json
          puts JSON.generate({
                               "ok" => true,
                               "entry" => entry_name,
                               "shape" => json_shape(shape),
                               "bound" => artifact.apply_bindings(entry_name, shape),
                             })
        else
          puts "tree: #{shape.inspect}"
          puts "captures: #{artifact.apply_bindings(entry_name, shape).inspect}"
        end
        0
      end

      def repl
        file = @argv.shift
        entry = flag_value("--entry")
        artifact = artifact_for(file)
        entry_name = entry || artifact.entries.first
        puts "parsanol parg repl — #{file} entry #{entry_name.inspect}; blank line quits"
        loop do
          print "> "
          input = $stdin.gets&.force_encoding(Encoding::UTF_8)
          break if input.nil? || input.strip.empty?

          begin
            shape = artifact.parse(entry_name, input.rstrip)
            puts "tree: #{shape.inspect}"
            puts "captures: #{artifact.apply_bindings(entry_name, shape).inspect}"
          rescue Parsanol::ParseFailed => e
            puts "parse failed: #{e.message[0, 160]}"
          end
        end
        0
      end

      def doc
        file = @argv.shift
        rule = @argv.shift
        docs = artifact_for(file).rule_docs
        selected = rule ? { rule => docs[rule] } : docs
        if selected.values.all?(&:nil?)
          warn "no documentation#{" for #{rule.inspect}" if rule}"
          return 1
        end
        selected.each do |name, text|
          puts "#{name}:"
          text.to_s.split("\n").each { |line| puts "  #{line}" }
        end
        0
      end

      def for_source_or_artifact
        file = @argv.shift
        artifact = artifact_for(file)
        yield artifact
      end

      def artifact_for(file)
        map = import_map_for(file)
        if file.end_with?(".json")
          Parsanol::PARG::Artifact.load(file, tables_dir: @tables_dir || default_tables_dir(file),
                                              imports_dir: File.dirname(file),
                                              import_map: map)
        else
          artifact = compile_source(file)
          Parsanol::PARG::Artifact.from_json(JSON.generate(artifact.envelope),
                                             tables_dir: @tables_dir || default_tables_dir(file),
                                             imports_dir: File.dirname(file),
                                             import_map: map)
        end
      end

      # Local commands (test/parse/doc/export) compile host-capable so a
      # Ruby-host grammar with `custom` atoms still runs; only the
      # artifact bake (`compile`) defaults to portable (parsanol-ruby#647).
      def compile_source(file, lint: :inline, portable: false)
        tables = @tables_dir || default_tables_dir(file)
        document = Parsanol::PARG::Parser.new(PARG.read_utf8(file)).parse
        Parsanol::PARG::Imports.merge!(document, [File.dirname(file)],
                                       map: import_map_for(file))
        Parsanol::PARG::Compiler.compile(document, tables_dir: tables,
                                                   lint: lint, portable: portable)
      end

      # The lint sidecar beside an artifact: OUT.sub(/\.json\z/, ".meta.json")
      # (express.parg.json -> express.parg.meta.json); a non-.json OUT
      # appends rather than clobbering itself.
      def lint_meta_path(out)
        out.end_with?(".json") ? out.sub(/\.json\z/, ".meta.json") : "#{out}.meta.json"
      end

      # Package-aware import map: --map when given, else the manifest
      # discovered beside the grammar (parg-imports.json/.yaml/.yml).
      def import_map_for(file)
        return Parsanol::PARG::ImportMap.load(@map_path) if @map_path

        Parsanol::PARG::ImportMap.discover(File.dirname(file))
      end

      def default_artifact_name(source)
        "#{File.basename(source, '.parg')}.artifact.json"
      end

      # Batch mode: run a command over every *.parg in a directory.
      def batch(target)
        failures = {}
        Dir.glob(File.join(target, "*.parg")).each do |file|
          result = yield artifact_for(file)
          failures[file] = result unless result.empty?
        end
        if failures.empty?
          puts "all flavors pass"
          0
        else
          failures.each { |file, list| list.each { |f| warn "#{file}: #{f}" } }
          1
        end
      end

      # Tables conventionally live in a "tables" directory beside the
      # grammar (as a sibling of the grammars directory).
      def default_tables_dir(file)
        dir = File.dirname(file)
        candidate = File.join(dir, "tables")
        candidate = File.join(File.dirname(dir), "tables") unless File.directory?(candidate)
        File.directory?(candidate) ? candidate : dir
      end

      def flag_value(flag)
        @argv.delete_at(@argv.index(flag) + 1).tap { @argv.delete(flag) } if @argv.include?(flag)
      end
    end
  end
end
