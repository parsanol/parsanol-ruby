# frozen_string_literal: true

require "digest/sha2"
require "json"
require "yaml"

module Parsanol
  module PARG
    # A compiled artifact envelope: load, verify checksum, parse inputs.
    #
    # The envelope's grammar section is the portable JSON the native engines
    # consume; the embedded PARG source lets a Ruby runtime recompile the atom
    # tree locally without any other dependency.
    class Artifact
      class << self
        # JSON loads verify the canonical checksum through the engine
        # when the extension carries the packed doors; the Ruby walk
        # stays the verifier when this is false (or when there is no
        # engine, or it refuses what it is handed). A load's acceptance
        # is the same in both routes.
        #
        # A non-main Ractor may not write a class instance variable, so
        # its setting lives in its own Context (ruby#721).
        def verify_json_with_engine
          local = Parsanol::Context.current.artifact_verify_json_with_engine
          return local unless local.nil?

          @verify_json_with_engine
        end

        def verify_json_with_engine=(value)
          if Parsanol::RactorSupport.main_ractor?
            @verify_json_with_engine = value
          else
            Parsanol::Context.current.artifact_verify_json_with_engine = value
          end
        end
      end
      @verify_json_with_engine = true

      attr_reader :path, :tables_dir, :imports_dir, :import_map

      # The whole envelope, exactly the tree a JSON load holds. A packed
      # load assembles it once, here: until then it holds the small
      # envelope (no grammar bodies), the readers below stay on that
      # view, and an entry's grammar comes off the engine door.
      def envelope
        assemble_packed_envelope! if @packed_handle && !@packed_assembled
        @envelope
      end

      def self.load(path, tables_dir: nil, imports_dir: nil, import_map: nil)
        # A packed artifact (format v2) opens with its magic: the engine
        # verifies the digest over the bytes and hands back the envelope.
        if Packed.packed?(File.binread(path, 8))
          return from_bytes(File.binread(path), path: path,
                                                tables_dir: tables_dir || File.dirname(path),
                                                imports_dir: imports_dir,
                                                import_map: import_map)
        end

        # The bake writes <stem>.pargc beside <stem>.json. When it is
        # there and not older than the JSON, it is what loads: a packed
        # load costs a fraction of the JSON walk (the digest instead of
        # the canonical checksum). A stale sibling -- a JSON re-baked
        # without --pack -- is skipped and the JSON reads as before; a
        # sibling without the packed magic is ignored too.
        sibling = packed_sibling_of(path)
        if sibling && Packed.packed?(File.binread(sibling, 8))
          return from_bytes(File.binread(sibling), path: path,
                                                   tables_dir: tables_dir || File.dirname(path),
                                                   imports_dir: imports_dir,
                                                   import_map: import_map)
        end

        text = PARG.read_utf8(path)
        envelope = JSON.parse(text)
        new(envelope, path, tables_dir || File.dirname(path),
            imports_dir: imports_dir, raw_text: text, import_map: import_map)
      end

      # The <stem>.pargc beside a <stem>.json, when it exists and is not
      # older than it (equal mtimes count: the bake writes both at once,
      # and coarse filesystem clocks make equal common).
      def self.packed_sibling_of(path)
        return nil unless path.to_s.match?(/\.json\z/i)

        sibling = path.to_s.sub(/\.json\z/i, ".pargc")
        return nil unless File.file?(sibling)
        return nil unless File.mtime(sibling) >= File.mtime(path.to_s)

        sibling
      end
      private_class_method :packed_sibling_of

      def self.from_json(text, tables_dir: nil, imports_dir: nil, import_map: nil)
        new(JSON.parse(text), nil, tables_dir, imports_dir: imports_dir,
                                               raw_text: text, import_map: import_map)
      end

      # A packed artifact (format v2, engine >= 1.7.1): the extension
      # verifies one digest over +data+ and decodes the small envelope.
      # The canonical checksum is not walked again in Ruby -- the engine
      # verified it before the artifact was packed, and the digest over
      # the bytes carries that proof (the bake's exact JSON text, which
      # the byte tier compares, is not in a packed file). An entry's
      # grammar comes off the engine on the first use of that entry, and
      # +envelope+ assembles the whole tree on its first read. Raises
      # Packed::Error when the engine refuses the data or the extension
      # predates the doors.
      def self.from_bytes(data, path: nil, tables_dir: nil, imports_dir: nil,
                          import_map: nil)
        source = data.b
        unless Packed.packed?(source)
          raise ArtifactError,
                "not a packed artifact: the data does not open with the " \
                "PARGBIN1 magic (JSON text loads through .from_json or .load)"
        end

        handle = Packed.load(source)
        begin
          envelope = JSON.parse(Packed.small_envelope_json(handle))
        rescue StandardError
          Packed.release(handle)
          raise
        end
        new(envelope, path, tables_dir || (path && File.dirname(path)),
            imports_dir: imports_dir, packed: { source: source, handle: handle },
            import_map: import_map)
      end

      # A JSON artifact as packed bytes (format v2): the engine verifies
      # +text+ with its own JSON load first, then packs it. Deterministic --
      # the same artifact, the same bytes. Raises Packed::Error when the
      # artifact does not verify or the engine predates the ABI.
      def self.pack(text)
        Packed.pack(text)
      end

      SUPPORTED_SHAPE = "parsanol-tree/v2"

      # The explicit envelope schema version (parsanol-rs#1007):
      # MAJOR.MINOR.PATCH. Absent/null marks a legacy artifact and is
      # accepted; when present the major must be one this runtime
      # implements.
      SUPPORTED_SCHEMA_MAJOR = 1
      SCHEMA_VERSION_PATTERN = /\A(\d+)\.(\d+)\.(\d+)\z/

      # Edition 2 (named trees + explicit spans) is the only edition —
      # edition-1 artifacts are rejected with the fix named.
      SUPPORTED_EDITIONS = [2].freeze

      # Grow-with-minor (rs#147): the envelope's binding_version is the
      # contract level the artifact relies on. 1 = the v1 vocabulary
      # (table_lookup); 2 = the v1.1 ops (const_map,
      # default_when_absent, rename). Future levels refuse loudly so a
      # new step can never be mis-executed by an old engine.
      SUPPORTED_BINDING_VERSIONS = [1, 2].freeze

      # The header and envelope spellings that have shipped: the quoted
      # v-form stays loadable so artifacts baked before the numeric
      # surface remain readable.
      EDITION_ALIASES = {
        2 => 2, "2" => 2, "v2" => 2
      }.freeze

      # +raw_text+ is the JSON text the artifact was loaded from (the byte
      # tier's proof); +packed+ carries a packed load's bytes and engine
      # handle (+source+, +handle+).
      def initialize(envelope, path, tables_dir, imports_dir: nil, raw_text: nil, # rubocop:disable Metrics/ParameterLists -- artifact-load options
                      packed: nil, import_map: nil)
        unless envelope["shape"] == SUPPORTED_SHAPE
          raise ArtifactError,
                "unsupported artifact shape #{envelope['shape'].inspect} " \
                "(this runtime implements #{SUPPORTED_SHAPE.inspect}; the " \
                "contract is docs/PARSANOL-SHAPE-v2.md in parsanol-rs — " \
                "a shape bump requires a new engine family, artifacts " \
                "declaring #{SUPPORTED_SHAPE.inspect} parse identically forever)"
        end
        validate_schema_version!(envelope["schema_version"])
        bindings = envelope["bindings"]
        validate_bindings!(bindings) unless bindings.nil?
        version = envelope.fetch("binding_version", 1)
        unless SUPPORTED_BINDING_VERSIONS.include?(version)
          raise ArtifactError,
                "artifact declares binding_version #{version.inspect}; this " \
                "runtime supports #{SUPPORTED_BINDING_VERSIONS.inspect} — " \
                "upgrade the engine to load artifacts using newer preprocess ops"
        end
        @envelope = envelope
        # The declared edition must be one this runtime understands.
        # Absent field = a pre-1.3.109 edition-1 artifact — rejected.
        edition = EDITION_ALIASES[envelope.fetch("edition", 2)]
        unless SUPPORTED_EDITIONS.include?(edition)
          raise ArtifactError,
                "artifact declares edition #{envelope['edition'].inspect}; edition 1 " \
                "was removed — recompile the grammar with edition \"v2\""
        end
        @path = path
        @tables_dir = tables_dir
        # parsanol-ruby#208: `use`-importing grammars need the imported
        # sources when the pure-Ruby path recompiles the embedded source;
        # in-memory artifacts (path nil) pass the directory explicitly.
        @imports_dir = imports_dir
        # Package-aware imports (parsanol-ruby#649): the manifest used to
        # resolve pinned `use` imports when the pure-Ruby path recompiles
        # the embedded source; discovered beside the artifact when absent.
        @import_map = import_map
        @raw_text = raw_text
        @packed_source = packed && packed[:source]
        if packed && packed[:handle]
          # The digest over the bytes is the verification of a packed
          # load; the canonical walk would redo it in Ruby, at the price
          # of the whole tree.
          @packed_handle = packed[:handle]
          @packed_bodies = {}
          ObjectSpace.define_finalizer(self, Packed.finalizer(packed[:handle]))
        else
          verify_checksum!
        end
      end

      def version = @envelope["version"]

      # The edition the artifact's trees carry (always 2). Legacy
      # artifacts that spell the field "v2" normalize here.
      def edition
        EDITION_ALIASES.fetch(@envelope.fetch("edition", 2))
      end

      # Freshness (parsanol-ruby#209): what source revision and compiler
      # produced this artifact. `source_hash` is the SHA-256 of the .parg
      # text at compile time; nil on artifacts baked before the field
      # existed, so `fresh_against?` answers false rather than guessing.
      def source_hash = @envelope["source_hash"]

      def compiler_version = @envelope["compiler_version"]

      # The behavior fingerprint (ruby#377): stable across producer
      # metadata, so freshness gates can tell "re-baked by a newer
      # compiler" from "the grammar changed". nil on artifacts baked
      # before the field existed.
      def semantics_hash = @envelope["semantics_hash"]

      def fresh_against?(source_text)
        return false if source_hash.nil?

        source_hash == Digest::SHA256.hexdigest(source_text.to_s)
      end

      # The portable extension boundary (parsanol-ruby#647): a host-only
      # artifact carries a host extension such as a `custom` atom
      # binding. New host-runtime bakes declare `"host_only": true`
      # beside `"customs"`; the `customs` check keeps pre-marker
      # artifacts classified honestly. Portable compiles never emit
      # either field.
      def portable?
        !@envelope["host_only"] && !@envelope["customs"]
      end

      def host_only?
        !portable?
      end

      # The declared per-target binding artifact for this parse artifact
      # (parsanol-ruby#432): the entry binding records extracted into
      # their own checksummed artifact, pinned to this grammar by source
      # hash. Targets: ruby, rs, ts, python.
      def bindings_artifact(target)
        Bindings::Artifact.emit(@envelope, target)
      end

      def bindings_artifact_json(target)
        Bindings::Artifact.emit_json(@envelope, target)
      end

      def entries = @envelope["entries"].keys

      # An entry's declaration, its grammar body included. On a packed
      # load the body comes off the engine on the first read of that
      # entry (the member order is the bake's again once +envelope+
      # assembles the whole tree).
      def entry(name)
        load_packed_entry!(name) if @packed_handle
        @envelope["entries"].fetch(name) do
          raise ArtifactError, "unknown entry #{name.inspect}"
        end
      end

      # Parse via the native engine: the envelope's grammar section is the
      # exact portable JSON the Rust side registers, so the artifact parse
      # path is a straight register-and-run — no Ruby recompilation. The
      # Ruby atom runtime (mode: :ruby) remains available explicitly, and
      # serves as the fallback on platforms without the extension.
      #
      # Dynamic artifacts (runtime state, custom atoms — #129) route to
      # the Ruby engine: the envelope carries the PARG source precisely
      # so a Ruby runtime can rebuild the live atom tree; the closures
      # are not portable JSON.
      # diagnostics_policy (ruby#520): the native failure-diagnostics
      # storage policy, threaded to the engine's parse call — :legacy
      # (default) or :pending (rs#498 v2). Observable output is
      # identical by contract; :pending drops the successful-parse
      # allocation. Applies to the native modes (:native,
      # :reference); :ruby runs the pure-Ruby runtime, which has no
      # policy surface.
      def parse(entry_name, input, mode: :native, diagnostics_policy: :legacy)
        unless %i[legacy pending].include?(diagnostics_policy)
          raise ArgumentError, "diagnostics policy must be :legacy or :pending"
        end

        case mode
        when :native
          if Native.available?
            # Fast lane (parsanol-ruby#162): Native.parse with the
            # per-instance root atom registers the grammar once
            # (GRAMMAR_CACHE / HANDLE_CACHE keyed on the stable root
            # atom) and every parse after the first runs the native
            # engine by handle — the same path a DSL parser's
            # mode: :native takes. Atoms::Base#parse must NOT carry
            # this lane: it ignores :mode, so it would silently run
            # the pure-Ruby VM and its interpreter fallback (the
            # 5-7x real-document gap in #162, and the root-position
            # diagnostics in #171 before the wire fallback).
            #
            # Dynamic-flagged artifacts parse natively too (rs#204):
            # the state atoms (StateSet/StateMatch/StateSwitch)
            # evaluate in the engine, riding the capture store's
            # rollback discipline. Reaching a CustomRef aborts the
            # native pass outright — Native.parse's error path then
            # re-runs the interpreter, so customs stay Ruby-tier with
            # identical trees.
            #
            # Before that lane, a sealed artifact whose stored entry
            # grammar is provably what this runtime would compile parses
            # by a handle registered from that stored JSON, so the first
            # parse skips re-reading and recompiling the PARG source.
            stored = parse_stored_grammar(entry_name, input,
                                          diagnostics_policy: diagnostics_policy)
            return stored unless stored.equal?(NOT_STORED)

            return Native.parse(root_atom(entry_name), input,
                                diagnostics_policy: diagnostics_policy)
          end

          root_atom(entry_name).parse(input)
        when :reference
          # The plain recursive relation (TODO.sota/8 B1): same shaping
          # pipeline, no VM, no memo tables, no fused scans. Never falls
          # back to :ruby — a reference result produced by another
          # engine would defeat the differential. Deliberately slow.
          unless Native.reference_available?
            raise NotImplementedError, "reference mode requires the native " \
                                       "extension with parsanol >= 0.18.18"
          end

          Native.parse_reference(root_atom(entry_name), input)
        when :ruby
          # The stored VM-program fast path (ruby#783): a sealed
          # artifact whose carried program proves to be this release's
          # compilation of the stored grammar runs it instead of
          # recompiling the PARG source. A miss/failure falls through to
          # the atom lane unchanged.
          stored = parse_stored_vm(entry_name, input)
          return stored unless stored.equal?(NOT_STORED)

          # Deepest-failure reporting parity with the native engine: the
          # default Tree reporter keeps the most recent (root) failure,
          # which reports position 1:1 for grammars with entry wrappers.
          # `rule_name` seeds rule_path with the entry root rule
          # (parsanol-ruby#646).
          root_atom(entry_name).parse(input, reporter: ErrorReporter::Deepest.new,
                                             rule_name: entry(entry_name)["root"])
        else
          raise ArgumentError, "unknown mode #{mode.inspect} (use :native, :reference or :ruby)"
        end
      end

      def apply_bindings(entry_name, shape)
        Bindings.apply(self, entry(entry_name), shape)
      end

      # Render the identifier string from a bound attribute map (F6).
      def render(_entry_name, bound, variant: "default")
        Render.apply(@envelope["render"] || {}, variant, bound)
      end

      def render_string(entry_name, input, variant: "default")
        render(entry_name, parse_and_bind(entry_name, input), variant: variant)
      end

      # Evaluate a named derive spec against a bound map (F6).
      def derive(name, bound)
        Derive.apply(@envelope["derive"] || {}, name, bound)
      end

      def derive_string(entry_name, input, name)
        derive(name, parse_and_bind(entry_name, input))
      end

      def parse_and_bind(entry_name, input, mode: :native)
        apply_bindings(entry_name, parse(entry_name, input, mode: mode))
      end

      # Re-run the grammar's in-file tests against this artifact. Returns
      # the failure descriptions; empty means every test passes.
      def run_tests(mode: :native)
        unless @envelope.key?("tests")
          raise ArtifactError,
                "artifact carries no embedded tests: the compile-time " \
                "metadata was stripped (recompile without --strip-metadata " \
                "to run them)"
        end

        run_test_list(@envelope["tests"], mode: mode)
      end

      # Run an external test list (suite files yield Document::Test
      # structs; embedded tests are artifact-shaped hashes).
      # parse_with overrides how the input is turned into a shape
      # (the envelope self-test drives the baked grammar JSON natively
      # instead of root_atom's source rebuild); bindings and
      # expectations still flow through the standard surface.
      def run_test_list(tests, mode: :native, parse_with: nil)
        tests.filter_map do |test|
          hash = test.is_a?(Document::Test) ? test_to_hash(test) : test
          entry_name = hash["entry"] || entries.first
          input = hash["input"]
          begin
            shape = parse_with ? parse_with.call(input) : parse(entry_name, input, mode: mode)
            artifact_passing_or_failure(hash, entry_name, shape)
          rescue Parsanol::ParseFailed => e
            if hash["kind"] == "reject"
              artifact_rejection_failure(hash, entry_name, e, input)
            else
              TestFailure.new(
                code: "test.parse_failed", kind: hash["kind"].to_s, entry: entry_name,
                input: input, offset: TestDiagnostics.failure_offset(e),
                rule: diagnostic_rule_for(entry_name, input),
                message: "test #{input.inspect}: expected the input to parse"
              )
            end
          end
        end
      end

      def artifact_passing_or_failure(hash, entry_name, shape)
        kind = hash["kind"]
        input = hash["input"]
        expected = hash["expect"]
        case kind
        when "reject"
          TestFailure.new(
            code: "test.reject_accepted", kind: "reject", entry: entry_name,
            input: input,
            message: "test #{input.inspect}: expected the input to be rejected"
          )
        when "shape"
          actual = Bindings.canonical(shape)
          canonical_expected = Bindings.canonical(expected)
          return nil if actual == canonical_expected

          TestFailure.new(
            code: "test.shape_mismatch", kind: "shape", entry: entry_name,
            input: input, expected: canonical_expected, actual: actual,
            message: "test #{input.inspect}: expected shape #{canonical_expected.inspect}, " \
                     "got #{actual.inspect}"
          )
        when "example"
          bound = apply_bindings(entry_name, shape)
          mismatched = TestChecks.example_mismatches(bound, expected)
          return nil if mismatched.empty?

          TestFailure.new(
            code: "test.example_mismatch", kind: "example", entry: entry_name,
            input: input,
            expected: Bindings.canonical(mismatched),
            actual: Bindings.canonical(bound),
            message: "test #{input.inspect}: expected captures " \
                     "#{mismatched.transform_values(&:inspect).inspect}, got #{bound.inspect}"
          )
        when "capture"
          mismatched, actuals = TestChecks.capture_mismatches(shape, expected)
          return nil if mismatched.empty?

          TestFailure.new(
            code: "test.capture_mismatch", kind: "capture", entry: entry_name,
            input: input,
            expected: Bindings.canonical(mismatched),
            actual: Bindings.canonical(actuals),
            message: "test #{input.inspect}: expected captures " \
                     "#{mismatched.transform_values(&:inspect).inspect}, got #{actuals.inspect}"
          )
        when "bind"
          bound = apply_bindings(entry_name, shape)
          actual = Bindings.canonical(bound)
          canonical_expected = Bindings.canonical(expected)
          return nil if actual == canonical_expected

          TestFailure.new(
            code: "test.bind_mismatch", kind: "bind", entry: entry_name,
            input: input, expected: canonical_expected, actual: actual,
            message: "test #{input.inspect}: expected bound " \
                     "#{canonical_expected.inspect}, got #{actual.inspect}"
          )
        end
      end

      # A rejected input satisfies `reject "x"`; `{ offset: N, rule: "r" }`
      # pins the failure offset and innermost failing rule
      # (parsanol-ruby#648). Rule attribution needs the Ruby atom map;
      # native runs diagnose it through a Ruby parse of the same input.
      def artifact_rejection_failure(hash, entry_name, error, input)
        expect = hash["expect"] || {}
        return nil if expect.empty?

        offset = TestDiagnostics.failure_offset(error)
        expected = {}
        actual = {}
        mismatches = []
        offset_ok = true
        if expect.key?("offset") || expect.key?(:offset)
          want = expect.key?("offset") ? expect["offset"] : expect[:offset]
          expected["offset"] = want
          actual["offset"] = offset
          if offset != want
            offset_ok = false
            mismatches << "expected failure offset #{want}, got #{offset.inspect}"
          end
        end
        if expect.key?("rule") || expect.key?(:rule)
          want = (expect.key?("rule") ? expect["rule"] : expect[:rule]).to_s
          got = diagnostic_rule_for(entry_name, input)
          expected["rule"] = want
          actual["rule"] = got
          mismatches << "expected failure in rule #{want.inspect}, got #{got.inspect}" if got != want
        end
        return nil if mismatches.empty?

        TestFailure.new(
          code: offset_ok ? "test.reject_rule_mismatch" : "test.reject_offset_mismatch",
          kind: "reject", entry: entry_name, input: input,
          offset: offset, rule: actual["rule"], expected: expected, actual: actual,
          message: "test #{input.inspect}: #{mismatches.join('; ')}"
        )
      end

      # The innermost rule owning the atom that failed this input, via a
      # Ruby diagnostic parse (native causes carry no atom identity).
      def diagnostic_rule_for(entry_name, input)
        reporter = TestDiagnostics::RuleReporter.new
        root_atom(entry_name).parse(input, reporter: reporter)
        nil
      rescue Parsanol::ParseFailed => e
        TestDiagnostics.failure_rule(e, reporter, compiler)
      rescue PARG::Error, Parsanol::ParseError, KeyError
        nil
      end

      # Best-effort recovery (TODO.sota/1, R1): on success returns
      # {"ok": true, "shape": tree}; on ParseFailed returns
      # {"ok": false, "error": {"offset", "message"}, "captures":
      # {name => [values...]}} — the captures observed before the
      # failure, from a journaling re-parse on the Ruby engine (tree
      # parity with the native engine is enforced by the differential
      # specs). The journal is best-effort: it may include captures
      # from branches that later failed.
      def parse_recovering(entry_name, input, mode: :native)
        shape = parse(entry_name, input, mode: mode)
        { "ok" => true, "shape" => shape }
      rescue Parsanol::ParseFailed => e
        # The journaling re-parse fails at the same point with the
        # interpreter's deepest cause — report ITS error, not the
        # initial parse's (the native FFI's coarse failure position
        # loses the deepest offset).
        captures, reparse_error = recovery_journal(entry_name, input, mode)
        # The spine boundary, not the failure offset, is where the
        # resync scan starts (rs#304 convergence): junk frequently lies
        # BEFORE the deepest failure (the failed iteration consumed its
        # own prefix), and the scan from the failure offset can never
        # match it. When no iteration matched, the boundary is 0 —
        # recovery still runs (rs#304 Gap B: a declared pattern is
        # usable from the start).
        stash = Parsanol::Recovery.take_partial
        partial = recovery_partial(entry_name, stash)
        boundary = stash&.first || 0
        resyncs = []
        if reparse_error
          root_name = entry(entry_name)["root"].to_sym
          items = partial&.values&.first
          created_partial = items.nil?
          items ||= []
          extended, resyncs = resync_extension(entry_name, input, boundary)
          items.concat(extended)
          # Recovered iterations with no prior partial form the partial
          # (the rs engine's stash exists from offset 0).
          partial = { root_name => items } if created_partial && !items.empty?
        end
        { "ok" => false,
          "error" => reparse_error || recovery_error(e),
          "captures" => captures,
          "partial" => partial,
          "resyncs" => resyncs }
      end

      # R2 (TODO.sota/1), inferred resync on the interpreter — the same
      # policy as the rs engine (parsanol-rs#280): from the failure
      # offset, scan forward for the next byte position where a
      # spine-body iteration matches with progress; the skipped span is
      # annotated and the recovered items join the partial tree.
      # Bounded (8 rounds, each must advance) so recovery stays linear.
      # Returns [items, resyncs]; [nil, []] when the grammar has no
      # resolvable spine.
      def resync_extension(entry_name, input, cursor)
        body_rule = spine_body_rule(entry_name)
        return [[], []] unless body_rule

        body_atom = compiler.atom_for(body_rule)
        # R2 declared form: the baked resync pattern owns the skip
        # spans (author-deterministic — no trial scanning). Falls back
        # to the inferred trial scan when the rule declares none.
        pattern_atom = compiler.resync_atom_for(body_rule) ||
          compiler.resync_atom_for(entry(entry_name)["root"])
        max = input.length
        resyncs = []
        items = []
        rounds = 0
        while rounds < 8
          attempt = try_iteration(body_atom, input, cursor)
          if attempt
            items << root_atom(entry_name).flatten(attempt[0])
            cursor = attempt[1]
            until cursor >= max
              attempt = try_iteration(body_atom, input, cursor)
              break unless attempt

              items << root_atom(entry_name).flatten(attempt[0])
              cursor = attempt[1]
            end
            break if cursor >= max
          end
          if pattern_atom
            # Declared: the pattern match (gap + delimiter) is the
            # annotated error span.
            span = scan_pattern(pattern_atom, input, cursor)
            break unless span

            resume = span[1]
            resyncs << {
              "offset" => cursor,
              "skipped" => input[cursor...resume],
              "resumed_at" => resume,
            }
          else
            # Inferred: scan for the next viable iteration start.
            found = nil
            scan = cursor
            while scan < max
              attempt = try_iteration(body_atom, input, scan)
              if attempt && attempt[1] > scan
                found = [scan, attempt[1], attempt[0]]
                break
              end
              scan += 1
            end
            break unless found

            skip_start, resume, value = found
            resyncs << {
              "offset" => cursor,
              "skipped" => input[cursor...skip_start],
              "resumed_at" => skip_start,
            }
            items << root_atom(entry_name).flatten(value)
          end
          cursor = resume
          rounds += 1
        end
        [items, resyncs]
      end

      # Scan forward from `from` for the first position where the
      # declared pattern matches with progress: [match_start, match_end].
      def scan_pattern(pattern_atom, input, from)
        scan = from
        while scan < input.length
          attempt = try_iteration(pattern_atom, input, scan)
          return [scan, attempt[1]] if attempt

          scan += 1
        end
        nil
      end

      # Apply the body atom at one position: [value, end_pos] on a
      # progressing match, nil otherwise.
      def try_iteration(atom, input, pos)
        source = Parsanol::Source.new(input)
        source.bytepos = pos
        context = Parsanol::Atoms::Context.new(nil, parser_class: atom.class)
        success, value = atom.apply(source, context, false)
        success && source.bytepos > pos ? [value, source.bytepos] : nil
      end

      # The root rule's repetition-body rule name, when the grammar is
      # a repetition spine (root = rep of a single rule reference).
      # Conservative: anything but rep/opt/cap wrapping a bare ref
      # returns nil and resync is skipped.
      SPINE_UNWRAP_KINDS = %i[rep opt cap].freeze

      def spine_body_rule(entry_name)
        root_rule = entry(entry_name)["root"]
        node = compiler.document.rules[root_rule.to_sym] ||
          compiler.document.rules[root_rule]
        while node.is_a?(Parsanol::PARG::Node) &&
            SPINE_UNWRAP_KINDS.include?(node.kind)
          node = node.a
        end
        node.is_a?(Parsanol::PARG::Node) && node.kind == :ref ? node.a : nil
      end

      # R1.5 (TODO.sota/1): the deepest repetition prefix the failed
      # journaling pass matched, shaped like the root (the item array
      # under the root rule's name). Nil when nothing matched.
      def recovery_partial(entry_name, stash = Parsanol::Recovery.take_partial)
        return nil if stash.nil?

        _end_pos, items, _tag = stash
        # The stash holds raw per-iteration results; the root atom's
        # flatten (the same laws the success shape goes through) turns
        # sequence-tagged iterations into their shaped values.
        flattened = items.map { |item| root_atom(entry_name).flatten(item) }
        root_name = entry(entry_name)["root"].to_sym
        { root_name => flattened }
      end

      # Recovery error wire — the rs engine's F7 shape (offset, line,
      # column, expected at the deepest position, ranked distinct
      # positions deepest-first), computed from the interpreter's cause
      # tree. `message` rides along for consumers that surface the
      # rendered text (lutaml-lml digs line/column from it).
      # Parity with parsanol::portable::parser::MAX_RANKED_FAILURES.
      MAX_RANKED_FAILURES = 8

      def recovery_error(err)
        cause = err.parse_failure_cause
        return { "offset" => nil, "message" => err.message } unless cause

        ranks = collect_ranks(cause)
        offset = ranks.keys.max
        line, column = cause.source&.line_and_column(offset)
        diagnostic = Parsanol::ParseDiagnostic.from_cause(cause)
        {
          "offset" => offset,
          "line" => line,
          "column" => column,
          # The deepest entry mirrors ranked's head — same as the rs
          # wire, where failure_wire and ranked[0] agree.
          "expected" => ranks[offset] || [],
          "ranked" => ranks.sort_by { |pos, _| -pos }
            .first(MAX_RANKED_FAILURES)
            .map { |pos, labels| [pos, labels] },
          "message" => err.message,
          # Structured-diagnostics fields (parsanol-ruby#646): the
          # machine-readable code and rule path alongside the legacy
          # prose expected/ranked lists.
          "code" => diagnostic.code,
          "rule_path" => diagnostic.rule_path,
          "severity" => diagnostic.severity,
        }
      end

      def deepest_position(cause)
        max = cause.position
        Array(cause.children).each do |child|
          next if child.nil?

          max = [max, deepest_position(child)].max
        end
        max
      end

      # Distinct failure positions with the labels expected at each —
      # every cause node contributes its position and message; deeper
      # duplicates of the same position merge. Capped like the rs wire
      # (MAX_RANKED_FAILURES) at the reader, deepest first.
      def collect_ranks(cause, into = {})
        labels = into[cause.position] ||= []
        text = cause.message.to_s
        labels << text unless labels.include?(text)
        Array(cause.children).each do |child|
          next if child.nil?

          collect_ranks(child, into)
        end
        into
      end

      # Journaling re-parse — always on the Ruby engine (journaling
      # rides the interpreter's diagnostic reparse; the native engine
      # has no journal). Tree parity with the native engine is enforced
      # by the differential specs, so the observed captures agree.
      def recovery_journal(entry_name, input, _mode)
        Parsanol::Recovery.start_journal
        reparse_error = nil
        begin
          parse(entry_name, input, mode: :ruby)
        rescue Parsanol::ParseFailed => e
          # expected: the journaling pass fails at the same point
          reparse_error = recovery_error(e)
        end
        captures = Parsanol::Recovery.stop_journal.each_with_object({}) do |(name, value), out|
          # Both the initial attempt and the diagnostic re-parse journal
          # into the shared thread-local; identical observations dedupe.
          wire = value.is_a?(Slice) ? slice_wire(value) : value
          (out[name.to_s] ||= []) << wire
          out[name.to_s].uniq!
        end
        [captures, reparse_error]
      end

      def slice_wire(slice)
        { "value" => slice.to_s, "offset" => slice.offset,
          "length" => slice.content.length }
      end

      def test_to_hash(test)
        {
          "entry" => test.entry,
          "kind" => test.kind.to_s,
          "input" => test.input,
          "expect" => test.expect,
        }
      end

      # Rule documentation embedded from ## doc comments.
      def rule_docs = @envelope.fetch("docs", {})

      # Capture-path introspection (parsanol-ruby#645): the explicit `as`
      # captures of an entry's grammar as a deterministic schema --
      # dot-joined nesting paths, unique labels, and leaf/composite
      # classification. Computed from the artifact's embedded grammar
      # (no envelope field: nothing changes on the cross-engine wire).
      # With no argument, every entry keyed by name. This describes the
      # grammar-authored captures (the binding layer's vocabulary);
      # edition-2 implicit Named wrappers are structural and not listed.
      def capture_paths(entry_name = nil)
        if entry_name.nil?
          entries.to_h { |name| [name, capture_paths(name)] }
        else
          # No entry body is needed (the schema comes from the source), so
          # a packed load is not forced into materializing one.
          unless @envelope["entries"].key?(entry_name)
            raise ArtifactError, "unknown entry #{entry_name.inspect}"
          end

          derived[:capture_paths] ||= {}
          derived[:capture_paths][entry_name] ||=
            CapturePaths.for_entry(compiler.document, entry_name)
        end
      end

      # Structured parse diagnostics (PN 2): {offset, message} for the
      # deepest failure of the most recent parse attempt on this entry.
      # Structured parse diagnostics — the flat v1 wire format every
      # backend agrees on (parsanol-rs#145): offset, the expected-symbol
      # list, and a message, fetched out-of-band so success paths pay
      # nothing. Full cause trees stay a Ruby-side diagnostic.
      def parse_with_diagnostics(entry_name, input, mode: :native)
        shape = parse(entry_name, input, mode: mode)
        { "ok" => true, "offset" => nil, "expected" => [],
          "message" => nil, "shape" => shape }
      rescue Parsanol::ParseFailed => e
        cause = deepest_cause(e.parse_failure_cause)
        { "ok" => false, "offset" => cause&.position,
          "expected" => expected_labels_for(cause),
          "message" => cause&.message || e.message, "shape" => nil }
      end

      def expected_labels_for(cause)
        return [] unless cause.respond_to?(:expected)

        Array(cause.expected)
      end

      # Structured diagnostic for one parse attempt
      # (parsanol-ruby#646): the ParseDiagnostic or nil on acceptance.
      # Equals the `#diagnostic` attached to the raised ParseFailed.
      def parse_diagnostic(entry_name, input, mode: :native)
        parse(entry_name, input, mode: mode)
        nil
      rescue Parsanol::ParseFailed => e
        e.diagnostic ||
          Parsanol::ParseDiagnostic.from_cause(e.parse_failure_cause, message: e.message)
      end

      # Envelope form for editors/CLI JSON (parsanol-ruby#646):
      # {"ok" => true, "diagnostic" => nil, "shape" => shape} on
      # acceptance; {"ok" => false, "diagnostic" => {...}, "shape" => nil}
      # on rejection, where `diagnostic` is ParseDiagnostic#to_h
      # (code, offset, line, column, expected, rule_path, message,
      # severity).
      def parse_with_diagnostic(entry_name, input, mode: :native)
        shape = parse(entry_name, input, mode: mode)
        { "ok" => true, "diagnostic" => nil, "shape" => shape }
      rescue Parsanol::ParseFailed => e
        diagnostic = e.diagnostic ||
          Parsanol::ParseDiagnostic.from_cause(e.parse_failure_cause, message: e.message)
        { "ok" => false, "diagnostic" => diagnostic.to_h, "shape" => nil }
      end

      def deepest_cause(cause)
        return cause if cause.nil? || cause.children.empty?

        deepest = cause.children.filter_map { |child| deepest_cause(child) }
          .max_by { |node| node.position.to_i }
        (deepest&.position.to_i >= cause.position.to_i ? deepest : cause)
      end

      def table_rows(name)
        cache = derived[:table_cache] ||= {}
        return cache[name] if cache.key?(name)

        declared = @envelope["tables"].fetch(name) do
          raise ArtifactError, "artifact does not declare table #{name.inspect}"
        end
        if declared.is_a?(Hash) && declared.key?("rows")
          return cache[name] = declared["rows"]
        end

        file = declared
        path = File.join(@tables_dir.to_s, file)
        raw = path.end_with?(".json") ? JSON.parse(PARG.read_utf8(path)) : YAML.safe_load(PARG.read_utf8(path), aliases: true)
        rows = case raw
               when Hash
                 raw.map { |key, value| { "name" => key.to_s }.merge(value.to_h.transform_keys(&:to_s)) }
               when Array then raw.map { |row| row.to_h.transform_keys(&:to_s) }
               else raise ArtifactError, "table #{name.inspect} must be a map or array"
               end
        cache[name] = rows
      end

      # The envelope's optional grammar-to-model bindings section
      # (envelope v2, parsanol-rs#143): capture name -> model attribute
      # paths, type casts, cardinality, and preprocessing step refs,
      # declared once and consumed identically by every tier's binder.
      # Phase 1 validates the section's shape and exposes it as data.
      def bindings
        @envelope["bindings"]
      end

      # The explicit schema version (parsanol-rs#1007): absent or null
      # is a legacy artifact and accepted; present must be a
      # MAJOR.MINOR.PATCH string whose major this runtime implements.
      def validate_schema_version!(schema_version)
        return if schema_version.nil?

        match = schema_version.is_a?(String) && SCHEMA_VERSION_PATTERN.match(schema_version)
        unless match
          raise ArtifactError,
                "artifact schema_version #{schema_version.inspect} is malformed " \
                "(want MAJOR.MINOR.PATCH; this runtime supports " \
                "#{SUPPORTED_SCHEMA_MAJOR}.x.y)"
        end
        return if match[1].to_i == SUPPORTED_SCHEMA_MAJOR

        raise ArtifactError,
              "artifact schema_version #{schema_version.inspect} is not supported " \
              "by this runtime (supports #{SUPPORTED_SCHEMA_MAJOR}.x.y) — upgrade " \
              "parsanol or recompile the grammar"
      end

      BINDINGS_ALLOWED_KEYS = %w[captures entries version].freeze

      def validate_bindings!(bindings)
        unless bindings.is_a?(Hash)
          raise ArtifactError, "bindings section must be a map (got #{bindings.class})"
        end

        unknown = bindings.keys - BINDINGS_ALLOWED_KEYS
        unless unknown.empty?
          raise ArtifactError, "bindings section has unknown keys: #{unknown.inspect}"
        end

        (bindings["captures"] || {}).each do |name, spec|
          unless spec.is_a?(Hash) && spec["path"].is_a?(String)
            raise ArtifactError,
                  "bindings capture #{name.inspect} must declare a string :path"
          end
        end
      rescue ArtifactError
        raise
      rescue StandardError => e
        raise ArtifactError, "malformed bindings section: #{e.class}: #{e.message}"
      end

      # Returned by #parse_stored_grammar when the stored lane does not
      # apply or declines an input; the caller then takes the atom lane.
      NOT_STORED = Object.new.freeze

      # The stored-grammar lane. Each entry's "grammar" is the JSON the
      # compiler produced when the artifact was baked, and it is
      # byte-identical to what this runtime would serialize from the
      # rebuilt atom tree when nothing the rebuild reads has changed:
      #   - the same compiler release baked it;
      #   - no lookup tables (their files are read again from tables_dir);
      #   - no `use` imports (their sources are merged again at load);
      #   - no custom atoms (CustomRef is Ruby-tier, never native);
      #   - no runtime state atoms (kept on the atom lane, unchanged).
      # Any other artifact keeps the atom lane exactly as before.
      #
      # Successes come straight from the engine. A native refusal returns
      # NOT_STORED, so the atom lane re-runs the input and the caller
      # sees the same failure (and diagnostics) as before this lane.
      def parse_stored_grammar(entry_name, input, diagnostics_policy: :legacy)
        json = stored_grammar_json(entry_name)
        return NOT_STORED unless json

        keys = derived[:stored_handle_keys] ||= {}
        key = keys[entry_name] ||= [:artifact_grammar, Object.new].freeze
        attempts = 0
        begin
          handle = Native::Parser.json_handle(key, json)
          raw = if diagnostics_policy == :pending
                  Native._parse_handle_with_compatibility(handle, input, "strict", "pending")
                else
                  Native._parse_handle(handle, input)
                end
          Native::BatchDecoder.decode_and_flatten(raw, input, Parsanol::Slice)
        rescue ArgumentError
          # Handle released Rust-side (cache cleared): re-register once.
          Native::Parser.invalidate_handle(handle)
          attempts += 1
          retry if attempts == 1
          NOT_STORED
        rescue RuntimeError
          NOT_STORED
        end
      end

      def stored_grammar_json(entry_name)
        cache = derived[:stored_grammar_json] ||= {}
        return cache[entry_name] if cache.key?(entry_name)

        cache[entry_name] =
          if @packed_source
            require_open!
            # The engine's serialization of the entry's grammar: the wire
            # reaches the parse lane without a Ruby round trip.
            Packed.entry_grammar_json(@packed_handle, entry_name) if stored_grammar_usable?
          elsif stored_grammar_usable?
            grammar = entry(entry_name)["grammar"]
            JSON.generate(grammar).freeze if grammar.is_a?(Hash)
          end
      end

      def stored_grammar_usable?
        state = derived
        return state[:stored_grammar_usable] if state.key?(:stored_grammar_usable)

        # Native.available? loads the extension before the check, so the
        # answer never depends on whether a parse ran first — and it is
        # this Ractor's answer, so the memo is this Ractor's (Context).
        state[:stored_grammar_usable] =
          Native.available? && Native::Parser.extension_loaded? &&
          @envelope["compiler_version"] == Parsanol::VERSION &&
          @envelope.fetch("tables", {}).empty? &&
          !@envelope["customs"] && !@envelope["host_only"] &&
          !@envelope["dynamic"] &&
          !source_uses_imports?
      end

      # Comments and string literals, matched the way the PARG lexer
      # reads them (leftmost first, strings may span lines).
      NON_CODE = /\#[^\n]*|"(?:[^"\\]|\\.)*"/

      # True when the PARG source may have a `use` import: any `use`
      # word left once comments and strings are removed. A false hit
      # (a rule named `use`) only sends the artifact to the atom lane,
      # which is always correct. One linear pass, unlike the full lexer.
      def source_uses_imports?
        @envelope.fetch("source", "").gsub(NON_CODE, " ").match?(/\buse\b/)
      rescue StandardError
        true
      end

      # The :ruby lane's stored-program fast path (parsanol-ruby#783).
      # A sealed artifact baked with the VM program (vm_program: true)
      # carries the compiled instruction stream of every entry; when the
      # runtime can prove the record is its own compilation of the
      # stored grammar the :ruby lane runs it directly — no PARG source
      # reparse, no atom rebuild, no VM compile.

      # The stored [program, heavy] pair for +entry_name+, or nil when
      # the envelope carries none this runtime can trust. Trust needs
      # what the native stored-grammar lane needs — the same compiler
      # release baked it (compiler_version) and the rebuild reads
      # nothing outside the envelope (no lookup tables, no `use`
      # imports, no custom or runtime-state atoms, no dynamic grammar)
      # — plus the record's grammar digest still matching the entry's
      # stored portable grammar JSON, which binds the program to the
      # stored grammar it was compiled from.
      def stored_vm_program(entry_name)
        cache = derived[:stored_vm_programs] ||= {}
        return cache[entry_name] if cache.key?(entry_name)

        cache[entry_name] = load_stored_vm_program(entry_name)
      end

      def load_stored_vm_program(entry_name)
        section = @envelope["vm"]
        return nil unless stored_vm_usable?(section)

        record = section.fetch("entries", {})[entry_name.to_s]
        return nil unless record.is_a?(Hash)
        return nil unless record["grammar_digest"] == stored_grammar_digest(entry_name)

        program = Parsanol::VM.decode_program(record["program"])
        [program, record["heavy"] == true].freeze
      rescue StandardError
        # A malformed record or program is just a miss: the atom lane
        # compiles from source exactly as before this fast path.
        nil
      end

      def stored_vm_usable?(section)
        section.is_a?(Hash) &&
          section["version"] == Parsanol::VM::PROGRAM_SECTION_VERSION &&
          @envelope["compiler_version"] == Parsanol::VERSION &&
          @envelope.fetch("tables", {}).empty? &&
          !@envelope["customs"] && !@envelope["host_only"] &&
          !@envelope["dynamic"] &&
          !source_uses_imports?
      end

      # The digest of an entry's stored portable grammar JSON (the same
      # value the bake recorded beside the VM program).
      def stored_grammar_digest(entry_name)
        grammar = entry(entry_name)["grammar"]
        return nil unless grammar.is_a?(Hash)

        "sha256:#{Digest::SHA256.hexdigest(JSON.generate(grammar))}"
      end

      # Runs the stored VM program for +entry_name+ (ruby#783). Returns
      # the flattened parse result, or NOT_STORED when the lane does not
      # apply (no record, a bail, or a clean non-match — the atom lane
      # then produces the interpreter's cause tree and diagnostics).
      def parse_stored_vm(entry_name, input)
        return NOT_STORED unless input.is_a?(String)

        # A worker Ractor takes the VM path only when the main Ractor
        # loaded the VM (ruby#729) — the same gate Atoms::Base#parse
        # uses; a Ruby < 3.4 worker cannot autoload inside its Ractor.
        vm_ready = Parsanol::RactorSupport.main_ractor? || Parsanol.autoload?(:VM).nil?
        return NOT_STORED unless vm_ready

        stored = stored_vm_program(entry_name)
        return NOT_STORED unless stored
        return NOT_STORED if (derived[:stored_vm_disabled] ||= {})[entry_name]

        program, heavy = stored
        result = begin
          Parsanol::VM.run_stored(program, input, heavy: heavy)
        rescue ArgumentError, TypeError
          Parsanol::VM::BAIL
        end
        if result.equal?(Parsanol::VM::BAIL)
          # Internal bail: skip the stored lane for this entry in this
          # Context and let the atom lane serve the grammar.
          derived[:stored_vm_disabled][entry_name] = true
          return NOT_STORED
        end
        return NOT_STORED unless result.is_a?(Array) && result.first

        Parsanol::VM.finalize_result(result[1])
      end

      def compiler
        derived[:compiler] ||= begin
          source = @envelope["source"]
          if source.nil?
            raise ArtifactError,
                  "artifact carries no embedded PARG source: the compile-time " \
                  "metadata was stripped (--strip-metadata), so the pure-Ruby " \
                  "atom lane cannot rebuild the grammar — use the native " \
                  "stored-grammar lane or recompile without --strip-metadata"
          end
          document = Parser.new(source).parse
          # `use`-importing grammars carry dotted cross-grammar rule
          # references that only resolve once the imported sources merge;
          # without this the pure-Ruby path fails on artifacts whose
          # native atom graphs inline everything. The imported sources
          # sit beside the artifact (vendors ship them together).
          dirs = [path ? File.dirname(path) : nil, @imports_dir]
            .compact
            .select { |dir| File.directory?(dir) }
          # Package-aware imports (parsanol-ruby#649): re-resolve pinned
          # imports through the manifest — explicit, else discovered
          # beside the artifact/imports dir.
          map = @import_map || ImportMap.discover_in(dirs)
          if document.uses.any? && (map || dirs.any?)
            Imports.merge!(document, dirs, map: map)
          end
          Compiler.new(document, @tables_dir)
        end
      end

      # The artifact's derived state is Context information (the Ractor
      # law): the envelope is global read-only, what the runtime derives
      # from it is per Ractor — keyed by this artifact in
      # `Parsanol::Context.current`, so a shareable (frozen) artifact never
      # takes an instance-variable write.
      def derived
        Parsanol::Context.current.artifact_state[self] ||= {}
      end
      private :derived

      def root_atom(entry_name)
        rule = entry(entry_name).fetch("root")
        compiled = derived[:compiled] ||= {}
        compiled[rule] ||= compiler.entry_root_atom(rule)
      end

      # Whether this artifact was loaded from packed bytes (format v2).
      def packed?
        !@packed_source.nil?
      end

      # This artifact as packed bytes (format v2): a packed load answers
      # with the bytes it came from; a JSON load packs the text it was
      # loaded from (a sealed artifact verifies against its exact text, so
      # the original text is what packs). Raises Packed::Error without the
      # engine's packed ABI, ArtifactError for an artifact built without
      # its text.
      def to_pack
        return @packed_source if @packed_source
        raise ArtifactError, "an artifact built without its text cannot pack" if @raw_text.nil?

        Packed.pack(@raw_text)
      end

      # Release a packed load's engine handle (the bytes stay engine-side
      # until then). A no-op on a JSON load, safe to call more than once;
      # a finalizer releases it when the artifact is collected. The small
      # envelope stays readable; a grammar the artifact had not yet taken
      # from the engine no longer loads.
      def close
        handle = @packed_handle
        @packed_handle = nil
        Packed.release(handle) if handle
        nil
      end

      # A packed load holds an entry without its grammar body: the first
      # read of that entry takes the body off the engine door, once.
      def load_packed_entry!(name)
        # After the whole tree assembled there is no body left to take.
        return unless @packed_bodies
        return if @packed_bodies.key?(name)

        require_open!
        body = JSON.parse(Packed.entry_body_json(@packed_handle, name))
        @envelope["entries"][name].merge!(body) if @envelope["entries"].key?(name)
        @packed_bodies[name] = true
      end

      # The whole tree of a packed load, assembled by the engine once (in
      # the bake's member order) and held from here on.
      def assemble_packed_envelope!
        require_open!
        @envelope = JSON.parse(Packed.whole_envelope_json(@packed_handle))
        @packed_bodies = nil
        @packed_assembled = true
      end

      def require_open!
        return unless @packed_source && @packed_handle.nil?

        raise ArtifactError,
              "packed artifact closed: its engine handle was released (close())"
      end

      # Two tiers. FAST: when the bake sealed the file, a zero-hole
      # sha256 over the raw bytes proves byte integrity without parsing
      # semantics — O(bytes), no canonicalization. DEEP: the canonical
      # checksum (cross-engine content equality), which also covers
      # artifacts baked before byte_checksum existed — through the
      # engine when it is reachable (+engine_verifies_checksum?), a
      # fraction of the Ruby walk), otherwise the walk itself. A sealed
      # artifact loaded with its raw text verifies BOTH; a bare envelope
      # (direct construction) verifies canonical only.
      def verify_checksum!
        verify_byte_checksum! if @envelope["byte_checksum"]
        return if engine_verifies_checksum?

        stored = @envelope["checksum"]
        computed = Compiler.checksum(@envelope)
        return if stored == computed

        raise ArtifactError,
              "artifact checksum mismatch: stored #{stored.inspect}, " \
              "computed #{computed.inspect}"
      end

      # The engine's own JSON load verifies the canonical checksum — a
      # fraction of the Ruby walk (the ieee bake: ~5 ms against ~10 ms).
      # False when there is no raw text, the switch is off, the
      # extension predates the doors, or the engine refused the
      # artifact: the walk above then verifies (and raises on a genuine
      # mismatch), so what a load accepts is exactly what it accepted
      # before.
      def engine_verifies_checksum?
        return false unless @raw_text && self.class.verify_json_with_engine
        return false unless Packed.available?

        Packed.pack(@raw_text)
        true
      rescue Packed::Error
        false
      end

      # The bake computed the digest over the file bytes with the
      # digest's own 64-hex region zeroed (Compiler.seal_json). Any
      # flipped bit anywhere else in the file mismatches — corrupted
      # distribution, wrong file, hand-edited payload: all rejected
      # before any parse work.
      def verify_byte_checksum!
        stored = @envelope["byte_checksum"]
        return if stored.nil? || @raw_text.nil?

        placeholder = Compiler::BYTE_CHECKSUM_PLACEHOLDER
        zeroed = @raw_text.sub(stored.to_s, placeholder)
        computed = "sha256:#{Digest::SHA256.hexdigest(zeroed)}"
        return if stored == computed

        raise ArtifactError,
              "artifact byte checksum mismatch: stored #{stored.inspect}, " \
              "computed #{computed.inspect} — the file bytes are not the " \
              "sealed bake output"
      end
    end
  end
end
