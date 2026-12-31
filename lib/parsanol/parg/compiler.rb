# frozen_string_literal: true

require "digest/sha2"
require "json"
require "yaml"

module Parsanol
  module PARG
    # Compiles a Document to executable atoms and an artifact envelope.
    #
    # Responsibilities:
    # - build the parsanol atom tree (lazy Entity web; recursive grammars OK)
    # - reject left recursion at compile time (would hang every PEG engine)
    # - reject shadowed alternatives; warn on order-dependent first-set overlap
    # - expand `alt from_table` data-driven alternatives (longest-first)
    # - emit the artifact envelope: portable Grammar JSON (the same format the
    #   native engines register), bindings, preprocess steps, checksum
    # - enforce the portable extension boundary (parsanol-ruby#647): portable
    #   output refuses host-only `custom` atoms; host-runtime compilation
    #   marks the artifact `host_only`
    class Compiler
      EPS = :eps
      ANY = :any

      # The lexer commands that name a target mode (`tokens` block,
      # rs#1105): their target must be a declared mode at compile time.
      TOKEN_MODE_SWITCH_COMMANDS = %i[mode push_mode].freeze

      # The envelope schema version (parsanol-rs#1007): an explicit
      # contract marker beside shape/edition/binding_version. Loaders
      # accept pre-field (legacy) artifacts and reject unknown majors;
      # the parsed major must match what this runtime implements.
      SCHEMA_VERSION = "1.0.0"

      # The lint sidecar's envelope kind (semalume/grammars#35): the
      # compile-time lint payload moved out of the runtime artifact.
      LINT_META_KIND = "parg.lint-meta"

      # `lint:` compile modes: :inline keeps the lint payload in the
      # envelope (default, backward compatible); :omit drops the "lint"
      # key so the artifact ships runtime data only (the payload still
      # lands on Result#lint_meta for a sidecar).
      LINT_MODES = %i[inline omit].freeze

      # The compile-time-only envelope members (parsanol-ruby#640): never
      # read while parsing. `metadata: :strip` removes all four from the
      # runtime artifact; mirrors parsanol-rs#1009's METADATA_FIELDS.
      METADATA_FIELDS = %w[lint source docs tests].freeze

      # `metadata:` compile modes: :inline keeps the compile-time metadata
      # in the envelope (default, backward compatible); :strip omits
      # lint/source/docs/tests from the runtime artifact (the sidecar
      # carries them). :omit is accepted as an alias for :strip.
      METADATA_MODES = %i[inline strip omit].freeze

      Result = Struct.new(:atoms, :warnings, :envelope, :lint_meta, :metadata)

      def self.compile(document, tables_dir: nil, lint: :inline, portable: false, # rubocop:disable Metrics/ParameterLists -- compile options
                       metadata: :inline, strip_metadata: false, enforce_tests: true,
                       vm_program: false)
        new(document, tables_dir, lint: lint, portable: portable,
                                  metadata: metadata, strip_metadata: strip_metadata,
                                  vm_program: vm_program)
          .compile(enforce_tests: enforce_tests)
      end

      # Canonical checksum over an envelope (everything except the
      # checksum itself and the byte-level checksum — the byte digest
      # attests the FILE serialization, which is producer-specific and
      # must never enter the cross-engine canonical payload). Used both
      # when building an artifact and when verifying one.
      def self.checksum(envelope)
        payload = envelope.except("checksum", "byte_checksum")
        "sha256:#{Digest::SHA256.hexdigest(JSON.generate(canonicalize(payload)))}"
      end

      # The byte-level checksum's placeholder: a fixed-width zero region,
      # so the sealed bytes and the verification bytes differ only inside
      # that region (sha256 hex is 64 chars — same width).
      BYTE_CHECKSUM_PLACEHOLDER = ("0" * 64).freeze
      BYTE_CHECKSUM_TRAILING = "\n"

      # Strip the compile-time-only metadata fields from an envelope and
      # re-derive the canonical checksum over the runtime payload
      # (parsanol-ruby#640; mirrors parsanol-rs#1009 `strip_runtime`).
      # Removed: `lint`, `source`, `docs`, `tests` plus the byte-tier
      # `byte_checksum` (the bytes it attested no longer exist). Stripping
      # is a representation change, not a grammar change: `semantics_hash`
      # and `source_hash` are preserved verbatim. Returns a new envelope.
      def self.strip_metadata(envelope)
        stripped = envelope.except(*METADATA_FIELDS, "byte_checksum")
        stripped["checksum"] = checksum(stripped) if envelope.key?("checksum")
        stripped
      end

      # Seal an envelope for writing: stamp the byte-level checksum over
      # the exact file bytes (the final serialization with a trailing
      # newline and the digest's own region zeroed) and return the exact
      # text to write. No sidecar — the integrity travels inside the
      # artifact. The canonical `checksum` is untouched: it attests
      # content, `byte_checksum` attests bytes.
      def self.seal_json(envelope)
        sealed = envelope.merge("byte_checksum" => BYTE_CHECKSUM_PLACEHOLDER)
        text = JSON.generate(sealed) + BYTE_CHECKSUM_TRAILING
        digest = Digest::SHA256.hexdigest(text)
        sealed["byte_checksum"] = "sha256:#{digest}"
        JSON.generate(sealed) + BYTE_CHECKSUM_TRAILING
      end

      # Producer metadata: the checksum pins the exact producer, but the
      # semantics hash (ruby#377) skips these fields so a re-bake by a
      # newer compiler — or a different Ruby patch stamping
      # unicode_tables — is byte-stable when the grammar's behavior is
      # unchanged. Mirrors the cross-engine parity view.
      SEMANTICS_EXCLUDED = %w[checksum byte_checksum compiler_version
                              unicode_tables semantics_hash validated
                              model_bindings schema_version vm].freeze

      def self.semantics_hash(envelope)
        payload = envelope.except(*SEMANTICS_EXCLUDED)
        "sha256:#{Digest::SHA256.hexdigest(JSON.generate(canonicalize(payload)))}"
      end

      # The sealed sidecar text for a compile whose compile-time metadata
      # was kept out of the runtime artifact (parsanol-ruby#640): the same
      # `<id>.meta.json` object as lint_meta_json, extended with every
      # omitted field present in +metadata+ (lint/source/docs/tests).
      # Sorted-key JSON plus a trailing newline; artifact_checksum binds
      # the sidecar to the exact runtime artifact it describes. The Rust
      # strip_metadata_with_lint_sidecar (parsanol-rs#1009) emits the
      # lint-only form (artifact_checksum, kind, lint, schema_version);
      # consumers read the optional members leniently.
      def self.metadata_sidecar_json(envelope, metadata)
        payload = {
          "kind" => LINT_META_KIND,
          "schema_version" => SCHEMA_VERSION,
          "artifact_checksum" => envelope["checksum"],
        }
        METADATA_FIELDS.each do |field|
          payload[field] = metadata[field] if metadata.key?(field)
        end
        "#{JSON.generate(canonicalize(payload))}\n"
      end

      # The sealed sidecar text for a compile whose lint payload was
      # kept out of the envelope (lint: :omit, semalume/grammars#35):
      # deterministic sorted-key JSON plus a trailing newline.
      # artifact_checksum binds the sidecar to the exact envelope it
      # describes.
      def self.lint_meta_json(envelope, lint_meta)
        metadata_sidecar_json(envelope, { "lint" => lint_meta })
      end

      def self.canonicalize(obj)
        case obj
        when Hash then obj.sort.to_h.transform_values { |value| canonicalize(value) }
        when Array then obj.map { |value| canonicalize(value) }
        else obj
        end
      end

      # Read access for recovery tooling (the artifact's inferred
      # resync walks the rule graph to find the spine body).
      attr_reader :document

      def initialize(document, tables_dir, bindings: nil, lint: :inline, portable: false, # rubocop:disable Metrics/ParameterLists -- compile options
                     metadata: :inline, strip_metadata: false, vm_program: false)
        unless LINT_MODES.include?(lint)
          raise ArgumentError, "lint must be one of #{LINT_MODES.inspect} (got #{lint.inspect})"
        end

        metadata = :strip if strip_metadata
        unless METADATA_MODES.include?(metadata)
          raise ArgumentError,
                "metadata must be one of #{METADATA_MODES.inspect} (got #{metadata.inspect})"
        end
        metadata = :strip if metadata == :omit

        @document = document
        @tables_dir = tables_dir
        # Envelope v2 (parsanol-rs#143): grammar-to-model bindings bake
        # into the checksummed envelope so every tier consumes one
        # declaration. Data pass-through in phase 1.
        @bindings = bindings
        @lint = lint
        # parsanol-ruby#647: portable mode refuses host-only extensions
        # (`custom` atom bindings) before any host class is resolved.
        # Host-runtime compilation (the default, for backward
        # compatibility) marks its artifacts `host_only`.
        @portable = portable
        @metadata = metadata
        # parsanol-ruby#783: also bake the compiled Ruby-VM program
        # (the envelope's "vm" section) for the :ruby lane's stored
        # program fast path. Off by default: the section is derived
        # data, not part of the cross-engine envelope contract.
        @vm_program = vm_program
        @atom_cache = {}
        @first_cache = {}.compare_by_identity
        @ref_stack = []
        @dynamic = false
        @tables = {}
        @warnings = []
        @expanded = false
      end

      # Reserved prefix for the tier rules synthesized by the direct
      # left-recursion expansion (see expand_left_recursion!).
      LEFT_RECURSION_PREFIX = "__left_"

      # QoL shorthands (ABNF core rules): materialized on reference when
      # the grammar does not define its own rule of that name.
      # Character-class core rules (TODO.sota/9 T1, ruby#303): the RFC
      # 5234 prelude that is expressible as a class. A grammar's own
      # rule of the same name shadows these — fetch_rule checks the
      # document first. ALNUM/WORD/ANY predate the RFC set.
      # Unicode general categories (U3): one-letter groups plus the
      # two-letter codes grammars actually reach for. Both regex
      # engines carry the tables; this gate rejects misspellings at
      # compile time instead of silently matching nothing.
      GENERAL_CATEGORIES = %w[
        L Lu Ll Lt Lm Lo M Mn Mc Me N Nd Nl No P Pc Pd Ps Pe Pi Pf Po
        S Sm Sc Sk So Z Zs Zl Zp C Cc Cf Co Cn
      ].freeze

      BUILTIN_CLASSES = Parsanol::RactorSupport.shareable_value({
        "DIGIT" => [[0x30, 0x39]],
        "ALPHA" => [[0x41, 0x5A], [0x61, 0x7A]],
        "ALNUM" => [[0x30, 0x39], [0x41, 0x5A], [0x61, 0x7A]],
        "WORD" => [[0x30, 0x39], [0x41, 0x5A], [0x5F, 0x5F], [0x61, 0x7A]],
        "HEXDIG" => [[0x30, 0x39], [0x41, 0x46], [0x61, 0x66]],
        "ANY" => [[0x00, 0x10FFFF]],
        "BIT" => [[0x30, 0x31]],
        "CHAR" => [[0x01, 0x7F]],
        "CR" => [[0x0D, 0x0D]],
        "CTL" => [[0x00, 0x1F], [0x7F, 0x7F]],
        "DQUOTE" => [[0x22, 0x22]],
        "HTAB" => [[0x09, 0x09]],
        "LF" => [[0x0A, 0x0A]],
        "OCTET" => [[0x00, 0xFF]],
        "SP" => [[0x20, 0x20]],
        "VCHAR" => [[0x21, 0x7E]],
        "WSP" => [[0x20, 0x20], [0x09, 0x09]],
      }.freeze)

      # The portable extension contract (parsanol-ruby#647). `custom`
      # atoms bind a Ruby class that exists only in the Ruby host: the
      # compiled artifact carries a `CustomRef` atom (an unknown tag to
      # the Rust/Python/TS/wasm runtimes) plus the `customs` section.
      # Portable output refuses them, naming the atom, its host class,
      # and the portable replacement surface. The check runs before
      # atom building/resolution so a missing host class reports the
      # boundary, not a NameError.
      PORTABLE_REPLACEMENTS = "state slots (set/state/switch, " \
                              "push/pop/peek/shift, inc/dec/count, copy/eq) for context-sensitive " \
                              "matching, alt from_table for data-driven alternatives, and " \
                              "character classes/literals/predicates for lexical matchers"

      def validate_portable!
        return unless @portable

        customs = @document.customs
        return if customs.empty?

        listed = customs.map do |name, class_name|
          "#{name.inspect} (host class #{class_name.inspect})"
        end.join(", ")
        subject = customs.size == 1 ? "custom atom" : "custom atoms"
        verb = customs.size == 1 ? "is" : "are"
        raise CompileError,
              "#{subject} #{listed} #{verb} host-only and cannot be compiled " \
              "into a portable PARG artifact. Portable replacements: " \
              "#{PORTABLE_REPLACEMENTS}. Compile a host-runtime grammar " \
              "instead with portable: false (CLI: parsanol parg compile " \
              "--host); its artifact is marked host_only."
      end

      # Unicode-native shorthand classes (parsanol-ruby#642): `\w`/`\d`/
      # `\s` and their negations. Each pattern string IS the cross-engine
      # definition — every engine compiles it to the same Unicode
      # property/category set (Rust regex-syntax and Ruby Onigmo agree
      # on these properties; the newest-assigned codepoints follow each
      # engine's own Unicode table version, the U3 caveat). `\w` is the
      # UTS#18 word set (Alphabetic + M + Nd + Pc + Join_Control), so
      # combining marks stay inside a word run.
      UNICODE_SHORTHANDS = Parsanol::RactorSupport.shareable_value({
        "w" => '[\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}]',
        "W" => '[^\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}]',
        "d" => '[\p{Nd}]',
        "D" => '[^\p{Nd}]',
        "s" => '[\p{White_Space}]',
        "S" => '[^\p{White_Space}]',
      }.freeze)

      # Named character classes (`%c{name}`): documented Unicode sets,
      # emitted as the same property-based patterns the shorthands use.
      # `<name>` is the class name, not a general category (`%p{L}` is
      # the category form).
      NAMED_CLASSES = Parsanol::RactorSupport.shareable_value({
        "word" => UNICODE_SHORTHANDS["w"],
        "digit" => UNICODE_SHORTHANDS["d"],
        "space" => UNICODE_SHORTHANDS["s"],
        "alpha" => '[\p{Alphabetic}]',
        "alnum" => '[\p{Alphabetic}\p{Nd}]',
        "letter" => '[\p{L}]',
        "upper" => '[\p{Lu}]',
        "lower" => '[\p{Ll}]',
        "title" => '[\p{Lt}]',
        "mark" => '[\p{M}]',
        "number" => '[\p{N}]',
        "punct" => '[\p{P}]',
        "symbol" => '[\p{S}]',
        "separator" => '[\p{Z}]',
        "control" => '[\p{Cc}]',
        "blank" => '[\p{Zs}\t]',
        "xdigit" => "[0-9A-Fa-f]",
        "ascii" => '[\x00-\x7f]',
        "any" => '[\x00-\u{10ffff}]',
      }.freeze)

      # enforce_tests: false builds the envelope even when the in-file
      # tests fail, so `parg test --json` can report the structured
      # failures instead of only the CompileError text (parsanol-ruby#648).
      def compile(enforce_tests: true)
        validate_portable!
        StateSchema.new(@document).validate!
        validate_token_decls!
        inject_core_rules!
        expand_left_recursion!
        # Inline tables are validated even when unreferenced: a malformed
        # declaration is a build failure, not dormant data.
        @document.tables.each { |name, rows| validate_table!(name, rows) }
        @document.rules.each_key { |name| atom_for(name) }
        errors = Lints.errors(@document, self)
        raise CompileError, errors.join("\n") unless errors.empty?

        # The author sees every finding; the envelope carries only the
        # semantic subset (see Lints::Advisory).
        @warnings = Lints.warnings(@document, self).map(&:to_s)
        @envelope_warnings = Lints.envelope_warnings(@document, self)
        failures = run_tests
        raise CompileError, failures.join("\n") if enforce_tests && !failures.empty?

        envelope = build_envelope
        if enforce_tests
          failures = self.class.self_test(envelope, tables_dir: @tables_dir)
          raise CompileError, failures.join("\n") unless failures.empty?
        end

        # The validation receipt: what this bake actually checked, inside
        # the envelope the checksums cover. "valid/validated" is then an
        # inspectable field of the artifact, not an out-of-band claim.
        envelope["validated"] = {
          "lint_errors" => 0, # compile raises on lint errors before this
          "lint_warnings" => @envelope_warnings.size,
          "tests_total" => @document.tests.size,
          "tests_failures" => failures.size,
          "self_test" => enforce_tests && Native.available?,
        }
        # parsanol-ruby#783: the compiled Ruby-VM program section, only
        # on request (vm_program: true). Derived data — excluded from
        # the semantics hash, covered by the canonical checksum.
        envelope["vm"] = vm_section(envelope) if @vm_program
        if @metadata == :strip
          # parsanol-ruby#640: the runtime artifact ships without the
          # compile-time metadata fields; the checksum is re-derived over
          # the stripped payload and semantics_hash is kept verbatim
          # (it was computed over the full payload, like the unstripped
          # bake — same contract as parsanol-rs#1009's strip_runtime).
          envelope = Compiler.strip_metadata(envelope)
        else
          envelope["checksum"] = Compiler.checksum(envelope)
        end

        Result.new(@atom_cache, @warnings, envelope, lint_meta, metadata_meta)
      end

      # The envelope's "vm" section (parsanol-ruby#783): the compiled
      # Ruby-VM program of every entry, with the backtracking-prone
      # (heavy-memo) seed and the digest of the entry grammar JSON the
      # program was compiled from. The runtime trusts a record only when
      # the envelope's compiler_version is its own release and the
      # digest still matches the stored grammar
      # (Artifact#stored_vm_program).
      def vm_section(envelope)
        records = {}
        envelope.fetch("entries", {}).each do |name, entry|
          record = vm_record(entry)
          records[name.to_s] = record if record
        end
        { "version" => Parsanol::VM::PROGRAM_SECTION_VERSION, "entries" => records }
      end

      def vm_record(entry)
        grammar = entry["grammar"]
        return nil unless grammar.is_a?(Hash)

        program, heavy = Parsanol::VM.compile_with_analysis(
          entry_root_atom(entry.fetch("root")),
        )
        return nil unless program

        {
          "grammar_digest" => vm_grammar_digest(grammar),
          "heavy" => heavy,
          "program" => Parsanol::VM.encode_program(program),
        }
      rescue StandardError
        # A grammar the VM cannot compile (unsupported atoms, a shadowed
        # alternative the VM rejects) simply carries no program: the
        # :ruby lane compiles from source as before.
        nil
      end

      # The digest binding a stored VM program to the stored grammar
      # (the entry's portable atom JSON).
      def vm_grammar_digest(grammar)
        "sha256:#{Digest::SHA256.hexdigest(JSON.generate(grammar))}"
      end

      # The envelope-carried lint payload, kept on the Result in both
      # modes so a `lint: :omit` compile can seal it as a sidecar.
      def lint_meta
        @lint_meta ||= { "order_warnings" => @envelope_warnings.to_a.map(&:to_s).uniq }
      end

      # Every compile-time metadata field, kept on the Result in all
      # modes so a `metadata: :strip` compile can seal the full sidecar.
      def metadata_meta
        @metadata_meta ||= {
          "lint" => lint_meta,
          "source" => @document.source,
          "docs" => @document.docs,
          "tests" => tests_envelope,
        }
      end

      # Bake-time self-test (parsanol-ruby#223): replay the grammar's
      # embedded tests against the BAKED ENVELOPE atom JSON, not the
      # source this process just compiled. A bake that drops or
      # rewrites a member (the 1.3.91 ordered-choice class) makes the
      # envelope disagree with its own tests, and every Ruby-side
      # parse path would mask it — root_atom rebuilds from the
      # embedded source, so only the native engine's JSON registration
      # executes the atom graph a wasm/rs consumer actually runs.
      # Skips (empty) when the native engine is unavailable; the CI
      # and release bakes always have it. Returns failure descriptions.
      def self.self_test(envelope, tables_dir: nil)
        tests = envelope["tests"].to_a
        return [] if tests.empty?
        return [] unless Native.available?

        artifact = Artifact.from_json(JSON.generate(envelope), tables_dir: tables_dir)
        default = envelope["default_entry"] || artifact.entries.first
        # `Native.available?` is true under either engine tier, but the
        # JSON-grammar fast path rides the MRI C-API extension's
        # `_parse_raw` — an ffi-cdylib install is available without it.
        # Probe rather than assume (same doctrine as
        # Native.reference_available?): without the C-API symbol the
        # self-test runs through the artifact's own parse lane, which
        # picks native-or-pure-Ruby honestly instead of raising
        # NoMethodError mid-run.
        json_capable = Native.respond_to?(:_parse_raw)
        grammars = {}
        begin
          tests.filter_map do |test|
            entry = test["entry"] || default
            parse_with =
              if json_capable
                grammar_json = (grammars[entry] ||= JSON.generate(artifact.entry(entry)["grammar"]))
                ->(input) { Native.parse_json_grammar(grammar_json, input) }
              end
            artifact.run_test_list([test], parse_with: parse_with)
          end.flatten
        rescue ArgumentError => e
          # The installed engine refused the envelope's grammar JSON — an
          # atom variant newer than the engine (e.g. WordBoundary,
          # parsanol-ruby#642). The self-test is then unprovable on this
          # engine tier, same as when the native engine is unavailable;
          # the artifact targets engines that carry the variant.
          raise unless e.message.match?(/unknown variant|unknown atom/i)

          []
        end
      end

      # The structured core rules (TODO.sota/9 T1, ruby#303): CRLF and
      # LWSP are not character classes, so BUILTIN_CLASSES cannot serve
      # them — they inject as real rules when referenced and missing,
      # transitively (LWSP needs CRLF). Class-expressible members of
      # the RFC 5234 set ride BUILTIN_CLASSES above; a grammar's own
      # rule of the same name shadows either mechanism. Injected at the
      # front so definitions precede references for the order lint.
      STRUCTURED_CORE_RULES_SOURCE = <<~PARG
        grammar CoreRules version "1.0.0" {
          CRLF = %x0D.0A
          LWSP = *( WSP / CRLF WSP )
        }
      PARG

      STRUCTURED_CORE_RULE_NAMES = %w[CRLF LWSP].freeze

      def inject_core_rules!
        return if @core_rules_injected

        @core_rules_injected = true
        missing = STRUCTURED_CORE_RULE_NAMES.select do |name|
          !@document.rules.key?(name) &&
            @document.rules.each_value.any? { |node| references_atom?(node, name) }
        end
        return if missing.empty?

        # Snapshot before the prelude merges: lints distinguish an
        # authored shadow from an injected prelude rule.
        @document.authored_rules ||= @document.rules.keys
        prelude = Parser.new(STRUCTURED_CORE_RULES_SOURCE).parse
        injected = {}
        until missing.empty?
          name = missing.pop
          next if injected.key?(name) || @document.rules.key?(name)

          node = prelude.rules.fetch(name)
          injected[name] = node
          STRUCTURED_CORE_RULE_NAMES.each do |dep|
            missing << dep if !injected.key?(dep) && !@document.rules.key?(dep) &&
              references_atom?(node, dep)
          end
        end
        # rules is deliberately read-only on the document: prepend in place.
        @document.rules.replace(injected.merge(@document.rules))
      end

      def references_atom?(node, name)
        walk = lambda do |n|
          case n.kind
          when :ref then return true if n.a == name
          when :alt, :seq then n.a.each { |b| return true if references_atom?(b, name) }
          when :cap, :pred then return true if references_atom?(n.b, name)
          when :state_push, :set
            return true if n.b.is_a?(Node) && references_atom?(n.b, name)
          when :switch
            return true if n.b.any? { |_matcher, rule| rule == name }
          when :state_scope, :rep, :opt, :lazy_rep, :lazy_opt then return true if references_atom?(n.a, name)
          end
          false
        end
        walk.call(node) == true
      end

      def resolve_custom(name)
        class_name = @document.customs.fetch(name)
        klass = Object.const_get(class_name)
        Atoms::CustomRef.new(name, klass)
      rescue NameError
        raise CompileError,
              "custom atom #{name.inspect} cannot resolve #{class_name.inspect} " \
              "(bind the class before compiling, or fix the custom declaration)"
      end

      # The declared resync skip pattern for a rule, built as a raw
      # atom (no trivia injection). Nil when the rule declares none.
      def resync_atom_for(rule)
        pattern = @document.resyncs[rule.to_sym] || @document.resyncs[rule.to_s]
        return nil unless pattern

        expand_left_recursion! unless @expanded
        @resync_cache ||= {}
        @resync_cache[rule.to_sym] ||= build_atom(pattern)
      end

      # Modern mode (ruby#304, the #315 spec): every rule reference
      # that produces no capture is wrapped in Named(rule_name) at
      # compile time — the tree shape consumers read. Edition 2 is the
      # only edition, so the wrap is unconditional. Engines see
      # ordinary Named atoms; identity rides the differential corpus.
      def apply_modern_captures(atom, rule_name)
        # A glue rule's own body compiles unwrapped (parsanol-ruby#364):
        # the declaration means the tree never sees this subtree named,
        # inside or out.
        return atom if glue_rule?(rule_name)
        # A capture spans the rules it references (ruby#400): their
        # bodies compile unwrapped so the capture's value equals its
        # span-joined value.
        return atom if captured_reachable?(rule_name)

        wrap_uncaptured(atom)
      end

      # The `glue` declaration's verdict (parsanol-ruby#364): references
      # to declared glue rules never wrap — the trivia exemption's
      # "glue never becomes a capture", author-declared for rules that
      # eat more than whitespace.
      def glue_rule?(name)
        @document.glue_rules.include?(name.to_s)
      end

      # The rules a text capture transitively spans (ruby#400): a
      # capture on a reference captures the referenced rule's whole
      # match, so every rule under a capture atom — the direct
      # reference and everything its body transitively references —
      # compiles unwrapped. Edition 2's Named leaves then attach only
      # to non-captured structure, and a capture's value equals its
      # edition-1 value (`{num: "123"}`, never a leaf array).
      def captured_reachable?(name)
        @capture_reachable ||= begin
          seeds = []
          @document.rules.each_value do |node|
            collect_refs_under_captures(node, seeds)
          end
          reachable = []
          until seeds.empty?
            rule = seeds.pop
            next if reachable.include?(rule) || !@document.rules.key?(rule)

            reachable << rule
            collect_all_refs(@document.rules[rule], seeds)
          end
          reachable
        end
        @capture_reachable.include?(name.to_s)
      end

      def collect_refs_under_captures(node, out)
        walk = lambda do |n, in_capture|
          case n.kind
          when :ref then out << n.a if in_capture
          when :cap then walk.call(n.b, true)
          when :pred then walk.call(n.b, in_capture)
          when :state_push, :set
            walk.call(n.b, in_capture) if n.b.is_a?(Node)
          when :switch
            n.b.each { |pair| out << pair[1] if in_capture }
          when :alt, :seq then n.a.each { |child| walk.call(child, in_capture) }
          when :state_scope, :rep, :opt, :lazy_rep, :lazy_opt then walk.call(n.a, in_capture)
          end
        end
        walk.call(node, false)
      end

      def collect_all_refs(node, out)
        walk = lambda do |n|
          case n.kind
          when :ref then out << n.a
          when :alt, :seq then n.a.each { |child| walk.call(child) }
          when :cap, :pred then walk.call(n.b)
          when :state_push, :set then walk.call(n.b) if n.b.is_a?(Node)
          when :switch then n.b.each { |pair| out << pair[1] }
          when :state_scope, :rep, :opt, :lazy_rep, :lazy_opt then walk.call(n.a)
          end
        end
        walk.call(node)
      end

      def wrap_uncaptured(atom)
        case atom
        when Atoms::Named
          atom
        when Atoms::Entity
          # A rule that can only match whitespace is glue, not a
          # semantic capture (ruby#352): wrapping it named every gap
          # in the tree and broke consumers that fold captures into
          # parameters. Conservatively: the rule's body is literals
          # (through sequence/alternation/repetition composition) and
          # every literal strips to empty.
          # rubocop:disable Lint/DuplicateBranch -- trivia-glue and
          # capture-producing refs both stay unwrapped; the bodies
          # agree by design.
          if trivia_only?(atom.rule_name.to_s, { atom.rule_name.to_s => true }) ||
              glue_rule?(atom.rule_name.to_s) ||
              captured_reachable?(atom.rule_name.to_s) ||
              produces_capture?(atom.parslet)
            atom
          else
            Atoms::Named.new(atom, atom.rule_name.to_sym)
          end
          # rubocop:enable Lint/DuplicateBranch
        when Atoms::Sequence, Atoms::Alternative
          # rubocop:disable Lint/DuplicateBranch -- the two composites
          # rebuild with their own constructors; identical bodies,
          # different decisions
          kids = atom.respond_to?(:alternatives) ? atom.alternatives : atom.parslets
          atom.class.new(*kids.map { |child| wrap_uncaptured(child) })
        when Atoms::Repetition
          Atoms::Repetition.new(wrap_uncaptured(atom.parslet), atom.min, atom.max,
                                atom.result_tag, lazy: atom.lazy)
        else
          atom
        end
      end

      # Whether the named rule's body is provably whitespace-only:
      # literals strip to empty, character classes are whitespace-only;
      # sequence/alternation/repetition compose the verdict; references
      # resolve through the atom cache with a cycle set; anything else
      # (customs, authored captures) disqualifies.
      def trivia_only?(name, seen)
        return false unless @document.rules.key?(name)

        trivia_walk(atom_for(name), seen)
      end

      def trivia_walk(atom, seen)
        case atom
        when Atoms::Str
          atom.str.to_s.strip.empty?
        when Atoms::Re
          whitespace_class?(atom.match)
        when Atoms::Sequence, Atoms::Alternative
          kids = atom.respond_to?(:alternatives) ? atom.alternatives : atom.parslets
          kids.all? { |child| trivia_walk(child, seen) }
        when Atoms::Repetition
          trivia_walk(atom.parslet, seen)
        when Atoms::Entity
          name = atom.rule_name.to_s
          return false if seen[name]

          seen[name] = true
          trivia_only?(name, seen)
        else
          false
        end
      end

      # A class matches only whitespace when every codepoint it admits
      # strips to empty — the same verdict Atoms::Str gets. Compiled
      # classes are the dialect class_pattern emits: bracket bodies of
      # literal chars, \t\n\v\f\r, \xHH, \uXXXX and \u{...}, plus ranges
      # between them. Anything else disqualifies.
      def whitespace_class?(pattern)
        body = pattern.to_s[/\A\[(.*)\]\z/m, 1]
        return false if body.nil? || body.empty? || body.start_with?("^")

        ranges = class_ranges(body)
        ranges&.all? { |lo, hi| whitespace_range?(lo, hi) }
      end

      WHITESPACE_CODEPOINTS = [0x00, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20].freeze

      def whitespace_range?(low, high)
        return false if low > high

        union = WHITESPACE_CODEPOINTS.count { |code| code.between?(low, high) }
        union == high - low + 1
      end

      def class_ranges(body)
        slots = []
        pending_range = false
        index = 0
        while index < body.length
          if body[index] == "-" && !pending_range && !slots.empty?
            pending_range = true
            index += 1
            next
          end

          code, index = class_token(body, index)
          return nil unless code

          if pending_range
            previous = slots.pop
            slots << [previous[0], code].minmax
            pending_range = false
          else
            slots << [code, code]
          end
        end
        return nil if pending_range

        slots
      end

      def class_token(body, index)
        char = body[index]
        unless char == "\\"
          return [char.ord, index + 1]
        end

        escaped = body[index + 1]
        return nil if escaped.nil?

        case escaped
        when "x" then hex_token(body, index + 2, 2)
        when "u"
          if body[index + 2] == "{"
            close = body.index("}", index + 3)
            return nil unless close

            [body[(index + 3)...close].to_i(16), close + 1]
          else
            hex_token(body, index + 2, 4)
          end
        when "t" then [0x09, index + 2]
        when "n" then [0x0A, index + 2]
        when "v" then [0x0B, index + 2]
        when "f" then [0x0C, index + 2]
        when "r" then [0x0D, index + 2]
        else [escaped.ord, index + 2]
        end
      end

      def hex_token(body, start, length)
        hex = body[start, length]
        return nil unless hex&.match?(/\A\h{#{length}}\z/)

        [hex.to_i(16), start + length]
      end

      # Whether the atom's flattening surfaces any Named capture:
      # rule references resolve through (their own wrap pass already
      # ran — a wrapped ref produces a capture), trivia never
      # surfaces, everything else recurses structurally.
      def produces_capture?(atom, seen = [])
        return false if seen.include?(atom.object_id)

        seen << atom.object_id
        case atom
        when Atoms::Named then true
        when Atoms::Entity
          wrapped = atom.parslet.is_a?(Atoms::Named)
          wrapped || produces_capture?(atom.parslet, seen)
        when Atoms::Sequence, Atoms::Alternative
          kids = atom.respond_to?(:alternatives) ? atom.alternatives : atom.parslets
          kids.any? { |child| produces_capture?(child, seen) }
        when Atoms::Repetition
          produces_capture?(atom.parslet, seen)
        else
          false
        end
      end

      def atom_for(name)
        inject_core_rules!
        expand_left_recursion! unless @expanded
        @atom_cache[name] ||= begin
          atom = build_atom(fetch_rule(name))
          # Atomic rules build without injection entirely: token-shaped
          # rules match contiguously (no inter-iteration trivia, no
          # entry-boundary skips).
          if @document.skip_declaration && !skip_exempt_names.include?(name) &&
              !@document.atomic_rules.include?(name)
            atom = inject_skip_trivia(atom)
            # Entry points take leading and trailing skips: tail trivia
            # (the tail-comment case) has no following terminal to
            # trigger an injection, and full-consumption would reject
            # it; leading trivia has no preceding interleave either.
            if entry_rule?(name)
              atom = Atoms::Sequence.new(skip_maybe_atom, atom, skip_maybe_atom)
            end
          end
          # The modern wrap runs LAST — the guide's spec table: trivia
          # atoms are in place first, so the pass sees the final tree.
          # The unwrapped tree lands in the cache BEFORE the wrap (the
          # wrap's capture probes resolve rule references through
          # atom_for; a mutual-reference grammar must hit the cache,
          # not rebuild), then the cache takes the wrapped tree.
          @atom_cache[name] = atom
          atom = apply_modern_captures(atom, name)
          atom.diagnostic_rule_name = name if atom.respond_to?(:diagnostic_rule_name=)
          @atom_cache[name] = atom
          atom
        end
      end

      def entry_rule?(name)
        @document.entries.value?(name) || @document.own_entries&.include?(name)
      end

      # ---- the lexer token layer (rs#1105) --------------------------------

      # The token rules by name (nil-free after validation). An empty
      # `tokens { }` block carries no rule and leaves the grammar
      # untouched, like the Rust frontend's TokenDeclarations::is_empty.
      def token_decls?
        @token_rules_by_name ||= begin
          index = {}
          @document.token_modes.each do |mode|
            mode.rules.each { |rule| index[rule.name] ||= rule }
          end
          index
        end
        !@token_rules_by_name.empty?
      end

      def token_rule_exists?(name)
        token_decls?
        @token_rules_by_name.key?(name)
      end

      # Whether `name` is a token type a parser-side reference may name:
      # a token rule's name or a `type(NAME)` target (#1105).
      def token_type_exists?(name)
        @token_type_cache ||= {}
        return @token_type_cache[name] if @token_type_cache.key?(name)

        @token_type_cache[name] = token_rule_exists?(name) ||
          @document.token_modes.any? do |mode|
            mode.rules.any? do |rule|
              rule.commands.any? { |command| command.kind == :type && command.arg == name }
            end
          end
      end

      # Whether a parser-side reference to `name` compiles to the Token
      # atom (#1105): the grammar declares a token layer, `name` is a
      # token type (or the reserved EOF), and no parser rule owns it.
      def token_reference?(name)
        return false unless token_decls?
        return false if @document.rules.key?(name)

        name == Document::EOF_TOKEN_NAME || token_type_exists?(name)
      end

      def token_default_mode
        mode = @document.token_default_mode
        mode.nil? || mode.empty? ? Document::DEFAULT_TOKEN_MODE : mode
      end

      # Compile-time validation of the `tokens` block (#1105): a token
      # name is neither EOF nor a parser rule, is declared in at most one
      # mode, and every mode(…) / pushMode(…) target is a declared mode.
      def validate_token_decls!
        return unless token_decls?

        seen = {}
        @document.token_modes.each do |mode|
          mode.rules.each do |rule|
            validate_token_rule!(rule, seen)
          end
        end
      end

      def validate_token_rule!(rule, seen)
        if rule.name == Document::EOF_TOKEN_NAME
          raise CompileError,
                "token rule name #{Document::EOF_TOKEN_NAME.inspect} is reserved " \
                "for the end-of-stream token"
        end
        if @document.rules.key?(rule.name)
          raise CompileError,
                "#{rule.name.inspect} is declared as both a parser rule and a token rule"
        end
        if seen.key?(rule.name)
          raise CompileError, "token rule #{rule.name.inspect} is declared in more than one mode"
        end

        seen[rule.name] = true
        rule.commands.each do |command|
          next unless TOKEN_MODE_SWITCH_COMMANDS.include?(command.kind)

          target = command.arg
          known = target == token_default_mode ||
            @document.token_modes.any? { |mode| mode.name == target }
          next if known

          raise CompileError,
                "token rule #{rule.name.inspect} switches to undeclared mode #{target.inspect}"
        end
      end
      private :validate_token_rule!

      # A token rule body's atom (#1105): raw — no trivia injection, no
      # edition-2 wrap. A reference inside the body resolves to another
      # token rule's body (a fragment), never a parser rule.
      def token_atom_for(name)
        @token_atom_cache ||= {}
        return @token_atom_cache[name] if @token_atom_cache.key?(name)

        token_decls?
        rule = @token_rules_by_name[name]
        raise CompileError, "unknown token rule #{name.inspect}" unless rule

        @token_building ||= []
        raise CompileError, "left recursion detected: #{name.inspect}" if @token_building.include?(name)

        @token_building.push(name)
        previous = @building_token_body
        @building_token_body = true
        begin
          atom = build_atom(rule.node)
        ensure
          @building_token_body = previous
          @token_building.pop
        end
        @token_atom_cache[name] = atom
        atom
      end

      # The compiled token layer (#1105): modes in declaration order; the
      # serializer walks each rule body into the grammar's atom table.
      def token_layer
        @token_layer ||= begin
          modes = @document.token_modes.filter_map do |mode|
            next if mode.rules.empty?

            rules = mode.rules.map do |rule|
              Atoms::Tokens::Rule.new(rule.name, token_atom_for(rule.name), rule.commands)
            end
            Atoms::Tokens::Mode.new(mode.name, rules)
          end
          Atoms::Tokens::Layer.new(token_default_mode, modes)
        end
      end

      # The skip declaration's rule references (and their transitive
      # rule references) build without injection: the skip atom must
      # not contain itself.
      def skip_exempt_names
        @skip_exempt_names ||= begin
          names = Set.new
          walk_refs = lambda do |node|
            case node.kind
            when :ref then names << node.a
            when :alt, :seq then node.a.each { |b| walk_refs.call(b) }
            when :cap, :pred then walk_refs.call(node.b)
            when :state_push then walk_refs.call(node.b) if node.b.is_a?(Node)
            when :set then walk_refs.call(node.b) if node.b.is_a?(Node)
            when :state_scope then walk_refs.call(node.a)
            when :switch then node.b.each { |pair| names << pair[1] }
            when :rep, :opt, :lazy_rep, :lazy_opt then walk_refs.call(node.a)
            end
          end
          walk_refs.call(@document.skip_declaration) if @document.skip_declaration
          closed = Set.new
          until names.subset?(closed)
            (names - closed).each do |ref|
              closed << ref
              walk_refs.call(@document.rules[ref]) if @document.rules.key?(ref)
            end
            names += closed
          end
          names
        end
      end

      # parsanol-ruby#152: capturer rules are the rules transitively
      # referenced by the skip declaration whose leading literal is a
      # non-whitespace marker — the comment shapes ("//", "/*", ...).
      # Whitespace rules stay unrecorded trivia.
      def skip_capturer_markers
        @skip_capturer_markers ||= begin
          markers = {}
          seen = {}
          collect = lambda do |node|
            case node.kind
            when :ref
              next if seen[node.a]

              seen[node.a] = true
              literal = leading_literal(node.a)
              markers[literal] = node.a.to_sym if literal && !literal.strip.empty?
              collect.call(@document.rules[node.a]) if @document.rules.key?(node.a)
            when :alt, :seq then node.a.each { |b| collect.call(b) }
            when :rep, :opt, :lazy_rep, :lazy_opt then collect.call(node.a)
            when :cap, :pred then collect.call(node.b)
            end
          end
          collect.call(@document.skip_declaration)
          markers
        end
      end

      def leading_literal(rule_name)
        node = @document.rules[rule_name]
        return nil unless node

        literal = nil
        walk = lambda do |n|
          break if literal

          case n.kind
          when :lit then literal = n.a
          when :seq, :alt then n.a.each { |c| walk.call(c) unless literal }
          # :cap stores the capture NAME in `a` (a plain String) and the
          # captured node in `b`; :pred stores its flag in `a`. Walking
          # `a` on either crashes — descend through `b`.
          when :rep, :opt, :lazy_rep, :lazy_opt then walk.call(n.a) unless literal
          when :cap, :pred then walk.call(n.b) unless literal
          end
        end
        walk.call(node)
        literal
      end

      def skip_wrapper?(atom)
        @skip_wrapper_ids&.key?(atom)
      end

      def skip_maybe_atom
        @skip_maybe_atom ||= begin
          atom = build_atom(@document.skip_declaration)
          while atom.is_a?(Atoms::Entity)
            atom = atom.parslet
          end
          # the VM's internal compiler owns the ATOM-level nullability
          # analysis (the node-level nullable? here works on rule nodes)
          if Parsanol::VM::Compiler.new.nullable?(atom)
            raise CompileError,
                  "skip rule must be non-nullable: a skip that can match " \
                  "empty loops forever at injection points"
          end
          # Trivia: consumed but contributes nothing to the enclosing
          # sequence/repetition value — trivia never leaks into
          # span-joined captures — and failures inside it never surface
          # in diagnostics (rendered trees and deepest-failure
          # positions skip trivia causes).
          inner = Atoms::Repetition.new(atom, 0, 1)
          wrapper =
            if @document.skip_capture_key
              Atoms::TriviaCapture.new(inner, skip_capturer_markers)
            else
              Atoms::Trivia.new(inner)
            end
          (@skip_wrapper_ids ||= {}.compare_by_identity)[wrapper] = true
          wrapper
        end
      end

      # parsanol-ruby#134: inject an optional match of the declared skip
      # rule before every terminal of every rule. Injected skips are
      # capture-free (a bare Repetition contributes no Named results),
      # optional (ordered-choice/backtracking semantics preserved), and
      # leave first sets unchanged (an optional prefix is epsilon-able).
      def inject_skip_trivia(atom)
        return atom if @document.skip_declaration.nil?

        case atom
        # rubocop:disable Lint/DuplicateBranch -- pass-through is the
        # deliberate default; identical bodies, different decisions
        when Atoms::Sequence
          kids = atom.parslets.map { |child| inject_skip_trivia(child) }
          out = []
          kids.each do |child|
            # parsanol-ruby#192: no injected skip directly before a
            # lookahead — its contract is the raw next character. The
            # same raw-text contract holds for behind-guards and the
            # word-boundary predicate (#642): a skip before them would
            # move the position the predicate inspects.
            out << skip_maybe_atom unless skip_wrapper?(child) ||
              child.is_a?(Atoms::Lookahead) || child.is_a?(Atoms::Lookbehind) ||
              child.is_a?(Atoms::WordBoundary)
            out << child
          end
          out.length == 1 ? out.first : Atoms::Sequence.new(*out)
        when Atoms::Alternative
          Atoms::Alternative.new(*atom.alternatives.map { |a| inject_skip_trivia(a) })
        when Atoms::Repetition
          # Inside repetition bodies, trivia is injected only before
          # rule-reference children: structural iterations
          # (`( sep item )*`) still span trivia between iterations,
          # while char-scan spans (`( !"x" ANY )*` quoted-string bodies,
          # WORD runs, comment bodies) stay verbatim — injecting there
          # corrupted them (spaces inside strings eaten as whitespace,
          # `//` inside a URL read as a comment). A single-ref body
          # (`1*pair`) needs no interior injection: each iteration's own
          # rule-level leading injection consumes the trivia.
          body = atom.parslet
          if body.is_a?(Atoms::Sequence) &&
              body.parslets.any?(Atoms::Entity)
            kids = body.parslets.flat_map do |child|
              child.is_a?(Atoms::Entity) ? [skip_maybe_atom, child] : child
            end
            rebuilt = kids.length == 1 ? kids.first : Atoms::Sequence.new(*kids)
            Atoms::Repetition.new(rebuilt, atom.min, atom.max, atom.result_tag,
                                  lazy: atom.lazy)
          else
            atom
          end
        when Atoms::Named
          # Descend, keeping the capture's span clean: injected skips
          # are Ignored-wrapped, so the bytes they consume never join
          # span-joined captures. Composites must interleave around
          # their own children (refs included) — the old pass-through
          # relied on every referenced leaf self-injecting, which
          # `atomic` rules deliberately stop doing.
          Atoms::Named.new(inject_skip_trivia(atom.parslet), atom.name)
        when Atoms::Lookahead
          # parsanol-ruby#192: a lookahead's contract is the RAW text
          # ahead — injected separators inside would make keyword
          # boundary checks examine the wrong character. Interiors
          # stay injection-exempt, not even rule references re-scope.
          atom
        when Atoms::Str, Atoms::Re
          # bare terminal as a whole rule body: leading trivia position
          Atoms::Sequence.new(skip_maybe_atom, atom)
        # pass-through is the deliberate default; identical bodies,
        # different decisions
        else
          atom
        end
        # rubocop:enable Lint/DuplicateBranch
      end

      def record_warning(message)
        @warnings << message
      end

      # Exact least-fixed-point nullability: whether the node can match the
      # empty string. first_set over-approximates through a left-recursive
      # cycle (a cycle yields ANY + EPS), which turned non-nullable
      # repetitions over recursive rules into "repetition body can match
      # empty input" compile errors. The walk guards rule references already
      # on the stack (a ref in a cycle contributes false — the least fixed
      # point), the same convention the left-recursion analysis uses.
      #
      # The result for a fresh walk (no rule on the visiting stack) depends
      # only on the node, so it is memoized by node identity: the analysis
      # passes (leftmost refs, ordering lint, repetition lint) ask the same
      # shared sub-nodes repeatedly, and re-walking a recursive grammar per
      # question is quadratic in the grammar size (parsanol-ruby#805).
      def nullable?(node, visiting = {})
        return true if node.nil?

        if visiting.empty?
          @nullable_fresh ||= {}.compare_by_identity
          return @nullable_fresh[node] if @nullable_fresh.key?(node)

          @nullable_fresh[node] = compute_nullable(node, visiting)
        else
          compute_nullable(node, visiting)
        end
      end

      def compute_nullable(node, visiting)
        case node.kind
        when :lit then node.a.empty?
        when :class, :table then false
        when :seq then node.a.all? { |item| nullable?(item, visiting) }
        when :alt then node.a.any? { |branch| nullable?(branch, visiting) }
        when :rep, :lazy_rep then node.b.zero? || nullable?(node.a, visiting)
        when :opt, :lazy_opt, :viable then true
        when :cap then nullable?(node.b, visiting)
        when :state_scope then nullable?(node.a, visiting)
        when :ref
          name = node.a
          return false if visiting[name]
          # A parser-side token reference (rs#1105) names no rule body:
          # the node-level analysis treats it as non-nullable (the Rust
          # frontend's node_first_epsp finds no rule → false).
          return false if token_reference?(name)

          body = fetch_rule(name)
          return false if body.nil?

          visiting[name] = true
          begin
            nullable?(body, visiting)
          ensure
            visiting.delete(name)
          end
        else
          first_set(node).include?(EPS)
        end
      end
      private :compute_nullable

      def first_set(node)
        @first_cache[node] ||= compute_first(node)
      end

      def find_left_cycle(name)
        find_left_cycle_from(name, [], {})
      end

      # In-file test failures without raising: the LSP surfaces them as
      # diagnostics instead of failing a build.
      def test_failures
        run_tests
      end

      # Atom object -> owning rule name, innermost rule first
      # (parsanol-ruby#648). Used to attribute a failed parse to the rule
      # whose body built the failing atom.
      def rule_atom_owners
        @rule_atom_owners ||= begin
          owners = {}.compare_by_identity
          seen = {}
          loop do
            pending = @document.rules.keys.reject { |name| seen[name] }
            break if pending.empty?

            pending.each do |name|
              seen[name] = true
              walk_atom_owners(atom_for(name), name.to_s, [], owners)
            end
          end
          owners
        end
      end

      def rule_name_for_atom(atom)
        return nil if atom.nil?

        rule_atom_owners[atom]
      end

      # A per-compile memo slot for the (stateless, shareable) lint
      # strategies: the memo is Context information — it lives with this
      # compile, never on the global read-only strategy. Public by
      # contract: the strategies call it on the compiler they are given.
      def lint_memo(key, &)
        (@lint_memos ||= {})[key] ||= yield
      end

      private

      def walk_atom_owners(atom, current_rule, stack, owners)
        return if atom.nil?

        owners[atom] ||= current_rule
        return if stack.include?(atom.object_id)

        stack = stack + [atom.object_id]
        case atom
        when Atoms::Entity
          walk_atom_owners(atom.parslet, atom.rule_name.to_s, stack, owners)
        when Atoms::Named, Atoms::Repetition, Atoms::Cut
          walk_atom_owners(atom.parslet, current_rule, stack, owners)
        when Atoms::Sequence
          atom.parslets.each { |child| walk_atom_owners(child, current_rule, stack, owners) }
        when Atoms::Alternative
          atom.alternatives.each { |child| walk_atom_owners(child, current_rule, stack, owners) }
        when Atoms::Lookahead
          walk_atom_owners(atom.bound_parslet, current_rule, stack, owners)
        when Atoms::Ignored
          walk_atom_owners(atom.wrapped_atom, current_rule, stack, owners)
        when Atoms::Capture
          walk_atom_owners(atom.inner_atom, current_rule, stack, owners)
        when Atoms::StateSet, Atoms::StatePush
          walk_atom_owners(atom.atom, current_rule, stack, owners)
        end
      end

      # Hook for the coverage tracer (parsanol-ruby#648): the default rule
      # reference atom. A subclass may return a tracing Entity.
      def build_entity(name, &)
        Atoms::Entity.new(name, &)
      end

      # In-file grammar tests run at compile time: the build fails when an
      # accept/example test does not parse or an example's expected capture
      # pairs do not match the bound result.
      # Direct left recursion (owner decision 2026-10-21, parsanol-ruby#251):
      # rewrite `r = r op1 r / r op2 r / ... / primary` into a chain of
      # ordinary left-folding tier rules — the ANTLR 4 model. Branches in
      # source order are precedence tiers, earlier binding tighter; the
      # non-recursive alternatives are the primary (loosest operand). The
      # rewritten tiers are plain rules, so every engine inherits the
      # feature through the unchanged artifact format and the fold value is
      # exactly the flattening of the equivalent loop grammar (V1/V3).
      # Indirect left recursion keeps its compile error.
      def expand_left_recursion!
        return if @expanded

        @expanded = true
        if @document.rules.any? { |name, _| name.start_with?(LEFT_RECURSION_PREFIX) }
          raise CompileError,
                "rule names beginning with #{LEFT_RECURSION_PREFIX.inspect} are reserved " \
                "for the compiler's left-recursion expansion"
        end

        # Snapshot: expansion adds tier rules to @document.rules.
        @document.rules.dup.each_key do |name|
          body = @document.rules[name]
          next unless left_recursive_body?(name, body)

          expand_left_recursive_rule(name, body)
        end
        # The rewrite changed rule bodies: drop the analysis caches that
        # were computed against the pre-expansion grammar.
        @nullable_fresh = {}.compare_by_identity
        @leftmost_cache = {}.compare_by_identity
        @left_cycle_clean = {}
      end

      def left_recursive_body?(name, body)
        branches = body.kind == :alt ? body.a : [body]
        branches.any? { |branch| leftmost_refs(branch, foldable: true).include?(name) }
      end

      def expand_left_recursive_rule(name, body)
        branches = body.kind == :alt ? body.a : [body]
        left, primary =
          branches.partition { |branch| leftmost_refs(branch, foldable: true).include?(name) }
        if primary.empty?
          raise CompileError,
                "rule #{name.inspect} is left-recursive and has no " \
                "non-recursive alternative to anchor the rewrite"
        end

        rules = @document.rules
        prev = "#{LEFT_RECURSION_PREFIX}#{name}_primary"
        rules[prev] = primary.length == 1 ? primary.first : Node.new(:alt, primary)
        left.each_with_index do |branch, index|
          tier = "#{LEFT_RECURSION_PREFIX}#{name}_#{index + 1}"
          suffix = left_recursive_suffix(name, branch)
          suffix = substitute_refs(suffix, name, prev)
          rules[tier] = Node.new(:seq, [Node.new(:ref, prev), Node.new(:rep, suffix, 0, nil)])
          prev = tier
        end
        rules[name] = Node.new(:ref, prev)
      end

      # A left-recursive alternative must BEGIN with a bare reference to the
      # rule itself; everything after that reference is the per-iteration
      # suffix, which must consume input (a nullable suffix would loop
      # forever at the fold).
      def left_recursive_suffix(name, branch)
        if branch.kind == :ref
          raise CompileError,
                "left-recursive alternative in rule #{name.inspect} consists only of the " \
                "recursive reference and would loop forever"
        end
        unless branch.kind == :seq && (head = branch.a.first)&.kind == :ref && head.a == name
          raise CompileError,
                "left-recursive alternative in rule #{name.inspect} must begin with a " \
                "bare reference to #{name.inspect} (write `#{name} <rest>`; captures and " \
                "predicates around the leading reference are not supported)"
        end

        rest = branch.a[1..]
        rest_node = rest.length == 1 ? rest.first : Node.new(:seq, rest)
        if nullable?(rest_node)
          raise CompileError,
                "left-recursive alternative in rule #{name.inspect} can match empty after " \
                "the leading reference and would loop forever at the fold"
        end
        rest_node
      end

      def substitute_refs(node, from, to)
        if node.kind == :ref
          return Node.new(:ref, to) if node.a == from

          return node
        end
        case node.kind
        when :seq then Node.new(:seq, node.a.map { |child| substitute_refs(child, from, to) })
        when :alt then Node.new(:alt, node.a.map { |child| substitute_refs(child, from, to) })
        when :rep, :lazy_rep then Node.new(node.kind, substitute_refs(node.a, from, to), node.b, node.c)
        when :opt, :lazy_opt then Node.new(node.kind, substitute_refs(node.a, from, to))
        when :pred then Node.new(:pred, node.a, substitute_refs(node.b, from, to), node.c)
        when :cap then Node.new(:cap, node.a, substitute_refs(node.b, from, to), node.c)
        when :state_push
          if node.b.is_a?(Node)
            Node.new(:state_push, node.a, substitute_refs(node.b, from, to))
          else
            node
          end
        when :set
          if node.b.is_a?(Node)
            Node.new(:set, node.a, substitute_refs(node.b, from, to), node.c)
          else
            node
          end
        when :state_scope
          Node.new(:state_scope, substitute_refs(node.a, from, to))
        when :switch
          arms = node.b.map { |matcher, rule| [matcher, rule == from ? to : rule] }
          Node.new(:switch, node.a, arms, node.c)
        else node
        end
      end

      def run_tests
        return [] if @document.tests.empty?

        view = test_view
        @document.tests.filter_map do |test|
          entry_name = test.entry || default_entry
          rule = @document.entries.fetch(entry_name)
          reporter = TestDiagnostics::RuleReporter.new
          begin
            shape = entry_root_atom(rule).parse(test.input, reporter: reporter)
            passing_or_failure(test, entry_name, rule, view, shape)
          rescue Parsanol::ParseFailed => e
            if test.kind == :reject
              rejection_failure(test, entry_name, e, reporter)
            else
              parse_failure(test, entry_name, e, reporter)
            end
          end
        end
      end

      def passing_or_failure(test, entry_name, rule, view, shape)
        case test.kind
        when :reject
          TestFailure.new(
            code: "test.reject_accepted", kind: "reject", entry: entry_name,
            input: test.input,
            message: "test #{test.input.inspect}: expected the input to be rejected"
          )
        when :shape
          actual = Bindings.canonical(shape)
          expected = Bindings.canonical(test.expect)
          return nil if actual == expected

          TestFailure.new(
            code: "test.shape_mismatch", kind: "shape", entry: entry_name,
            input: test.input, expected: expected, actual: actual,
            message: "test #{test.input.inspect}: expected shape #{expected.inspect}, " \
                     "got #{actual.inspect}"
          )
        when :example
          bindings = binding_list(rule)
          if bindings.empty?
            raise CompileError,
                  "example tests need a bindings section (use `capture` " \
                  "for raw-capture assertions)"
          end
          bound = Bindings.apply(view, { "bindings" => bindings }, shape)
          mismatched = TestChecks.example_mismatches(bound, test.expect)
          return nil if mismatched.empty?

          TestFailure.new(
            code: "test.example_mismatch", kind: "example", entry: entry_name,
            input: test.input,
            expected: Bindings.canonical(mismatched),
            actual: Bindings.canonical(bound),
            message: "test #{test.input.inspect}: expected captures " \
                     "#{mismatched.transform_values(&:inspect).inspect}, got #{bound.inspect}"
          )
        when :capture
          mismatched, actuals = TestChecks.capture_mismatches(shape, test.expect)
          return nil if mismatched.empty?

          TestFailure.new(
            code: "test.capture_mismatch", kind: "capture", entry: entry_name,
            input: test.input,
            expected: Bindings.canonical(mismatched),
            actual: Bindings.canonical(actuals),
            message: "test #{test.input.inspect}: expected captures " \
                     "#{mismatched.transform_values(&:inspect).inspect}, got #{actuals.inspect}"
          )
        when :bind
          actual = Bindings.canonical(shape_bound_for(rule, view, shape))
          expected = Bindings.canonical(test.expect)
          return nil if actual == expected

          TestFailure.new(
            code: "test.bind_mismatch", kind: "bind", entry: entry_name,
            input: test.input, expected: expected, actual: actual,
            message: "test #{test.input.inspect}: expected bound " \
                     "#{expected.inspect}, got #{actual.inspect}"
          )
        end
      end

      def shape_bound_for(rule, view, shape)
        bindings = binding_list(rule)
        return {} if bindings.empty?

        Bindings.apply(view, { "bindings" => bindings }, shape)
      end

      def parse_failure(test, entry_name, error, reporter)
        TestFailure.new(
          code: "test.parse_failed", kind: test.kind.to_s, entry: entry_name,
          input: test.input, offset: TestDiagnostics.failure_offset(error),
          rule: TestDiagnostics.failure_rule(error, reporter, self),
          message: "test #{test.input.inspect}: expected the input to parse"
        )
      end

      # A rejected input satisfies `reject "x"`; with an expectation block
      # `{ offset: N, rule: "name" }` the failure offset (byte) and the
      # innermost failing rule are pinned too (parsanol-ruby#648).
      def rejection_failure(test, entry_name, error, reporter)
        expect = test.expect || {}
        return nil if expect.empty?

        offset = TestDiagnostics.failure_offset(error)
        expected = {}
        actual = {}
        mismatches = []
        offset_ok = true
        if expect.key?(:offset) || expect.key?("offset")
          want = expect.key?(:offset) ? expect[:offset] : expect["offset"]
          expected["offset"] = want
          actual["offset"] = offset
          if offset != want
            offset_ok = false
            mismatches << "expected failure offset #{want}, got #{offset.inspect}"
          end
        end
        if expect.key?(:rule) || expect.key?("rule")
          want = expect.key?(:rule) ? expect[:rule] : expect["rule"]
          got = TestDiagnostics.failure_rule(error, reporter, self)
          expected["rule"] = want.to_s
          actual["rule"] = got
          mismatches << "expected failure in rule #{want.to_s.inspect}, got #{got.inspect}" if got != want.to_s
        end
        return nil if mismatches.empty?

        TestFailure.new(
          code: offset_ok ? "test.reject_rule_mismatch" : "test.reject_offset_mismatch",
          kind: "reject", entry: entry_name, input: test.input,
          offset: offset, rule: actual["rule"], expected: expected, actual: actual,
          message: "test #{test.input.inspect}: #{mismatches.join('; ')}"
        )
      end

      # Only consulted when a test omits its entry: a multi-entry
      # grammar whose tests are all explicit must compile (parsanol-
      # ruby#216). Memoized so the raise happens once, on first need.
      def default_entry
        @default_entry ||= resolve_default_entry
      end

      def resolve_default_entry
        own = @document.own_entries
        return own.first if own && own.size == 1

        entries = @document.entries.keys
        return entries.first if entries.size == 1

        raise CompileError,
              "tests need an explicit entry (grammar has #{entries.size})"
      end

      # Bindings.apply needs the envelope-shaped preprocess/tables surface;
      # at compile time the document and loaded tables play that role.
      def test_view
        document = @document
        rows = ->(name) { table_rows(name) }
        @test_view ||= Object.new.tap do |view|
          view.define_singleton_method(:envelope) do
            { "preprocess" => document.preprocess }
          end
          view.define_singleton_method(:table_rows) { |name| rows.call(name) }
        end
      end

      def binding_list(rule)
        @document.bindings[rule].to_a.map do |binding|
          {
            "capture" => binding.capture,
            "path" => binding.path,
            "type" => binding.type,
            "card" => binding.card,
            "preprocess" => binding.preprocess,
          }
        end
      end

      def fetch_rule(name)
        # Customs are opaque terminals for the analysis passes (first
        # sets, left-recursion): a literal stand-in keeps them
        # non-nullable with a singleton first set.
        if !@document.rules.key?(name) && @document.customs.key?(name)
          return Node.new(:lit, "\u0001", false)
        end
        if !@document.rules.key?(name) && BUILTIN_CLASSES.key?(name)
          # QoL shorthand stand-in: the analysis passes see the class
          return Node.new(:class, BUILTIN_CLASSES[name])
        end

        @document.rules[name] || raise(CompileError, "unknown rule #{name.inspect}")
      end

      def build_atom(node)
        case node.kind
        when :lit
          if node.a.empty?
            raise CompileError,
                  "empty string literal: zero-width matches are not " \
                  "expressible — capture it (\"\" as name) to use it as " \
                  "a marker, or use [ … ] for optional content"
          end
          if node.b
            Atoms::Re.new("(?i:#{Regexp.escape(node.a)})")
          else
            Atoms::Str.new(node.a)
          end
        when :class then Atoms::Re.new(fold_pattern(class_pattern(node.a), node.b))
        when :category
          validate_category!(node.a)
          Atoms::Re.new(fold_pattern("[\\p{#{node.a}}]", node.b))
        when :named_class
          Atoms::Re.new(fold_pattern(named_class_pattern(node.a), node.b))
        when :shorthand
          Atoms::Re.new(fold_pattern(shorthand_pattern(node.a), node.b))
        when :boundary
          Atoms::WordBoundary.new(positive: node.a)
        when :until
          # QoL: (*( !terminal any_char )) — consume everything up to
          # (and excluding) the delimiter.
          any_char = Atoms::Re.new(class_pattern([[0x00, 0x10FFFF]]))
          Atoms::Repetition.new(
            Atoms::Sequence.new(Atoms::Lookahead.new(Atoms::Str.new(node.a), false),
                                any_char),
            0, nil
          )
        when :seq
          atoms = node.a.map { |child| build_atom(child) }
          atoms.length == 1 ? atoms.first : Atoms::Sequence.new(*atoms)
        when :alt
          Atoms::Alternative.new(*node.a.map { |child| build_atom(child) })
        when :rep
          Atoms::Repetition.new(build_atom(node.a), node.b, node.c)
        when :lazy_rep
          Atoms::Repetition.new(build_atom(node.a), node.b, node.c, lazy: true)
        when :lazy_opt
          Atoms::Repetition.new(build_atom(node.a), 0, 1, :maybe, lazy: true)
        when :opt
          # [ … ] is the OPTIONAL form; a bracket whose elements are all
          # character classes reads as an optional SEQUENCE of single
          # characters (matchable empty — captures come back nil), which
          # is almost certainly a mis-typed multi-range class
          # (parsanol-ruby#201). One class alone stays a legitimate
          # optional ([ %x0D ] — CRLF handling).
          if (content = node.a).kind == :seq && content.a.length > 1 &&
              content.a.all? { |el| el.kind == :class }
            raise CompileError,
                  "brackets contain a sequence of character classes: " \
                  "[ … ] is the optional form, so each class matches one " \
                  "character and the sequence can match empty (an as-capture " \
                  "over it yields nil). A multi-range character class is an " \
                  "alternation: (%x21-2f / %x3a-40 / …)"
          end
          Atoms::Repetition.new(build_atom(node.a), 0, 1, :maybe)
        when :pred
          if node.c == :behind
            build_lookbehind(node)
          else
            Atoms::Lookahead.new(build_atom(node.b), node.a)
          end
        when :viable
          # rs#1210: the continuation-viability predicate (engine wire
          # atom `Viable`); every atom containing it is memoized under
          # the continuation-frames fingerprint engine-side.
          Atoms::Viable.new
        when :cap
          # "" as name is the PARG spelling of Ruby parslet's
          # str("").as(:name): an always-succeeding zero-width marker
          # that records presence in the tree (oiml space_before_lang).
          inner = node.b
          if inner.kind == :lit && inner.a.empty?
            return Atoms::Named.new(Atoms::Str.new(""), node.a.to_sym)
          end

          Atoms::Named.new(build_atom(node.b), node.a.to_sym)
        when :state_scope
          # A scoped state block (#644): the inner atom's writes live
          # in a frame discarded at scope exit (success or failure),
          # the existing Scope wire atom both engines already carry.
          inner = build_atom(node.a)
          Atoms::Scope.new(-> { inner })
        when :set
          @dynamic = true
          slot = node.a.to_sym
          key = node.c
          value = node.b
          if key
            if value.is_a?(String)
              Atoms::StateMapSet.new(slot, key, value: value)
            else
              Atoms::StateMapSet.new(slot, key, atom: build_atom(value))
            end
          elsif value.is_a?(String)
            Atoms::StateSet.new(slot, value: value)
          else
            Atoms::StateSet.new(slot, atom: build_atom(value))
          end
        when :state_push
          @dynamic = true
          slot = node.a.to_sym
          value = node.b
          if value.is_a?(String)
            Atoms::StatePush.new(slot, value: value)
          else
            Atoms::StatePush.new(slot, atom: build_atom(value))
          end
        when :state_pop
          @dynamic = true
          Atoms::StatePop.new(node.a.to_sym)
        when :state_peek
          @dynamic = true
          Atoms::StatePeek.new(node.a.to_sym)
        when :state_shift
          @dynamic = true
          Atoms::StateShift.new(node.a.to_sym)
        when :state_inc
          @dynamic = true
          Atoms::StateInc.new(node.a.to_sym)
        when :state_dec
          @dynamic = true
          Atoms::StateDec.new(node.a.to_sym)
        when :state_count
          @dynamic = true
          Atoms::StateCount.new(node.a.to_sym, node.b)
        when :state_copy
          @dynamic = true
          Atoms::StateCopy.new(node.a.to_sym, node.b.to_sym)
        when :state_eq
          @dynamic = true
          slot = node.a.to_sym
          key = node.c
          if key
            Atoms::StateMapEq.new(slot, key, node.b)
          else
            Atoms::StateEq.new(slot, node.b)
          end
        when :state_match
          @dynamic = true
          slot = node.a.to_sym
          key = node.b
          if key
            Atoms::StateMapMatch.new(slot, key)
          else
            Atoms::StateMatch.new(slot)
          end
        when :switch
          @dynamic = true
          build_switch_atom(node)
        when :ref
          if @building_token_body
            # Inside a token rule body a reference names another token
            # rule (a fragment or an inlined rule) — a parser rule is
            # not in scope (rs#1105).
            if token_rule_exists?(node.a)
              build_entity(node.a) { token_atom_for(node.a) }
            elsif BUILTIN_CLASSES.key?(node.a)
              Atoms::Re.new(class_pattern(BUILTIN_CLASSES[node.a]))
            else
              raise CompileError, "unknown token rule #{node.a.inspect}"
            end
          elsif @document.customs.key?(node.a)
            @dynamic = true
            resolve_custom(node.a)
          elsif token_reference?(node.a)
            # A parser-side reference to a token rule — or the reserved
            # EOF — compiles to the Token atom (#1105).
            Atoms::Token.new(node.a)
          elsif !@document.rules.key?(node.a) && BUILTIN_CLASSES.key?(node.a)
            # QoL: character-class shorthands (ABNF core rules) — usable
            # unless the grammar defines its own rule of the same name.
            Atoms::Re.new(class_pattern(BUILTIN_CLASSES[node.a]))
          else
            build_entity(node.a) { atom_for(node.a) }
          end
        when :table
          ignore_case = node.c == true
          values = table_column(node.a, node.b, ignore_case: ignore_case)
          Atoms::Alternative.new(*values.map do |value|
            if ignore_case
              Atoms::Re.new("(?i:#{Regexp.escape(value)})")
            else
              Atoms::Str.new(value)
            end
          end)
        else
          raise CompileError, "unknown node kind #{node.kind.inspect}"
        end
      end

      # A `switch` node (#644): literal-only scalar switches compile to
      # the historical StateSwitch wire unchanged; condition arms or a
      # map-keyed switch compile to StateSwitchCond with an ordered arm
      # list (literals normalized to eq-text conditions).
      def build_switch_atom(node)
        slot = node.a.to_sym
        key = node.c
        default = nil
        entries = []
        has_condition = false
        node.b.each do |matcher, rule|
          if matcher == :default
            default = rule
          elsif matcher.is_a?(Array)
            has_condition = true
            _, op, kind, value = matcher
            entries << { op: op, kind: kind, value: kind == :slot ? value.to_s : value,
                         rule: rule }
          else
            entries << [matcher, rule]
          end
        end
        if !has_condition && key.nil?
          arms = entries.each_with_object({}) { |(match, rule), acc| acc[match] = rule }
          return Atoms::StateSwitch.new(slot, arms, default, method(:atom_for))
        end

        condensed = entries.map do |entry|
          if entry.is_a?(Array)
            { op: "eq", kind: :text, value: entry[0], rule: entry[1] }
          else
            entry
          end
        end
        Atoms::StateSwitchCond.new(slot, key&.to_s, condensed, default, method(:atom_for))
      end

      # `!<X` / `&<X` (parsanol-ruby#197, coradoc#281): the behind
      # guard consumes nothing and constrains only the text behind the
      # position. A case-sensitive literal is the fixed byte window
      # (Literal form); a character class, general category (`%p{L}`),
      # named or shorthand class, case-insensitive literal, or a
      # set/sequence of those — a multi-class union or a fixed class
      # sequence — is the end-anchored flanking regex (Regex form;
      # parsanol-ruby#642 widens the body). Anything else cannot be
      # expressed behind.
      def build_lookbehind(node)
        positive = node.a
        body = node.b
        if body.kind == :lit && !body.b
          return Atoms::Lookbehind.new(body.a.bytesize, body.a, positive: positive)
        end

        Atoms::Lookbehind.regex(lookbehind_source(body), positive: positive)
      end

      # The end-anchored regex source for a behind-guard body. Covers
      # the bounded class-like vocabulary: literals (optionally folded),
      # `%x` classes (optionally folded), `%p{…}` categories, `%c{…}`
      # named classes, shorthand classes, builtin class references, and
      # alternations/sequences of those (a union of single-codepoint
      # classes, or a fixed sequence of them).
      def lookbehind_source(node)
        case node.kind
        when :lit
          body = Regexp.escape(node.a)
          node.b ? "(?i:#{body})" : body
        when :class
          fold_pattern(class_pattern(node.a), node.b)
        when :category
          validate_category!(node.a)
          fold_pattern("[\\p{#{node.a}}]", node.b)
        when :named_class
          fold_pattern(named_class_pattern(node.a), node.b)
        when :shorthand
          fold_pattern(shorthand_pattern(node.a), node.b)
        when :ref
          if BUILTIN_CLASSES.key?(node.a)
            class_pattern(BUILTIN_CLASSES[node.a])
          else
            raise CompileError,
                  "lookbehind body must be a literal or character class " \
                  "(got rule #{node.a.inspect})"
          end
        when :alt
          branches = node.a.map { |branch| lookbehind_source(branch) }
          "(?:#{branches.join('|')})"
        when :seq
          node.a.map { |child| lookbehind_source(child) }.join
        else
          raise CompileError,
                "lookbehind body must be a literal or character class " \
                "(got #{node.kind.inspect})"
        end
      end

      def fold_pattern(pattern, fold)
        fold ? "(?i:#{pattern})" : pattern
      end

      def shorthand_pattern(letter)
        UNICODE_SHORTHANDS.fetch(letter) do
          raise CompileError, "unknown shorthand character class \\#{letter}"
        end
      end

      def named_class_pattern(name)
        NAMED_CLASSES.fetch(name) do
          raise CompileError,
                "unknown named character class %c{#{name}} -- use one of " \
                "#{NAMED_CLASSES.keys.join(' ')}"
        end
      end

      def validate_category!(code)
        return if GENERAL_CATEGORIES.include?(code)

        raise CompileError,
              "unknown general category %p{#{code}} -- use one of " \
              "#{GENERAL_CATEGORIES.join(' ')}"
      end

      def class_pattern(ranges)
        body = ranges.map do |lo, hi|
          if lo == hi
            escape_codepoint(lo)
          elsif hi - lo + 1 > 2
            "#{endpoint(lo)}-#{endpoint(hi)}"
          else
            lo.upto(hi).map { |code| escape_codepoint(code) }.join
          end
        end
        "[#{body.join}]"
      end

      # Range endpoints always use explicit escapes so the range operator
      # can never be ambiguous with an escaped literal.
      def endpoint(code)
        # Above the BMP the four-hex \uXXXX form cannot express the
        # codepoint; both engines accept the braced \u{...} form.
        return format("\\u{%x}", code) if code > 0xFFFF

        code < 0x7F ? format("\\x%02x", code) : format("\\u%04x", code)
      end

      def escape_codepoint(code)
        return format("\\x%02x", code) if code < 0x20 || code == 0x7F
        return format("\\u{%x}", code) if code > 0xFFFF
        return format("\\u%04x", code) if code > 0x7E
        return "\\#{code.chr}" if ["\\", "]", "[", "^", "-"].include?(code.chr)

        code.chr
      end

      def table_column(table, column, ignore_case: false)
        rows = table_rows(table)
        column_errors = []
        rows.each_with_index do |row, index|
          row_number = index + 1
          unless row.key?(column)
            column_errors << "table #{table.inspect} row #{row_number}: " \
                             "missing column #{column.inspect}"
            next
          end
          value = row[column]
          next unless value.nil? || value.to_s.empty?

          column_errors << "table #{table.inspect} row #{row_number}: " \
                           "column #{column.inspect} is empty"
        end
        unless column_errors.empty?
          unless rows.any? { |row| row.key?(column) }
            columns = rows.flat_map(&:keys).uniq
            raise CompileError,
                  "table #{table.inspect} has no column #{column.inspect} " \
                  "(columns: #{columns.inspect})"
          end
          raise CompileError, column_errors.join("\n")
        end

        values = rows.map { |row| row[column].to_s }
        seen = {}
        duplicate_errors = []
        values.each_with_index do |value, index|
          key = ignore_case ? value.downcase : value
          if seen.key?(key)
            first = seen[key]
            hint = if ignore_case && values[first - 1] != value
                     " (case-insensitive duplicate of #{values[first - 1].inspect})"
                   else
                     ""
                   end
            duplicate_errors << "table #{table.inspect} row #{index + 1} " \
                                "duplicates row #{first} in column " \
                                "#{column.inspect}: #{value.inspect}#{hint}"
          else
            seen[key] = index + 1
          end
        end
        raise CompileError, duplicate_errors.join("\n") unless duplicate_errors.empty?

        values.sort_by { |value| [-value.length, value] }
      end

      # Validate a table's row shape (inline or external): non-empty,
      # every row a non-empty mapping, and no exact duplicate rows. Row
      # positions are 1-based and named in every diagnostic.
      def validate_table!(name, rows)
        unless rows.is_a?(Array)
          raise CompileError, "table #{name.inspect} must be an array of rows (got #{rows.class})"
        end
        if rows.empty?
          raise CompileError,
                "table #{name.inspect} is empty — add rows or remove the " \
                "table reference"
        end

        errors = []
        seen_rows = {}
        rows.each_with_index do |row, index|
          row_number = index + 1
          unless row.is_a?(Hash)
            raise CompileError,
                  "table #{name.inspect} row #{row_number}: expected a " \
                  "mapping, got #{row.class}"
          end
          if row.empty?
            errors << "table #{name.inspect} row #{row_number}: empty row"
            next
          end
          if seen_rows.key?(row)
            errors << "table #{name.inspect} row #{row_number} duplicates " \
                      "row #{seen_rows[row]} — remove the duplicate row"
          else
            seen_rows[row] = row_number
          end
        end
        raise CompileError, errors.join("\n") unless errors.empty?

        rows
      end

      def table_rows(name)
        return @tables[name] if @tables.key?(name)

        if @document.tables.key?(name)
          rows = @document.tables[name]
          validate_table!(name, rows)
          return @tables[name] = rows
        end

        path = %w[.yaml .yml .json]
          .map { |ext| File.join(@tables_dir.to_s, "#{name}#{ext}") }
          .find { |candidate| File.file?(candidate) }
        if path.nil?
          raise CompileError,
                "table #{name.inspect} not found under #{@tables_dir.inspect}"
        end

        raw = begin
          if path.end_with?(".json")
            JSON.parse(PARG.read_utf8(path))
          else
            YAML.safe_load_file(path, aliases: true)
          end
        rescue Psych::Exception, JSON::ParserError => e
          raise CompileError,
                "table #{name.inspect} is malformed (#{File.basename(path)}): #{e.message}"
        end
        rows = normalize_table_rows(name, raw, path)
        validate_table!(name, rows)
        @tables[name] = rows
      end

      def normalize_table_rows(name, raw, path)
        case raw
        when Hash
          raw.each_with_index.map do |(key, value), index|
            row_number = index + 1
            converted =
              case value
              when nil then {}
              when Hash then value.to_h.transform_keys(&:to_s)
              else
                raise CompileError,
                      "table #{name.inspect} row #{row_number} (#{key.inspect}): " \
                      "expected a mapping, got #{value.class}"
              end
            { "name" => key.to_s }.merge(converted)
          end
        when Array
          raw.each_with_index.map do |row, index|
            row_number = index + 1
            unless row.is_a?(Hash)
              raise CompileError,
                    "table #{name.inspect} row #{row_number}: expected a " \
                    "mapping, got #{row.class}"
            end
            row.to_h.transform_keys(&:to_s)
          end
        else
          raise CompileError,
                "table #{name.inspect} must be a map or array " \
                "(#{File.basename(path)} has #{raw.class})"
        end
      end

      # ---- analysis ------------------------------------------------------

      def lint
        errors = []
        @document.rules.each do |name, node|
          if (cycle = find_left_cycle(name))
            errors << "left recursion detected: #{cycle.join(' -> ')}"
          end
          errors.concat(check_alternatives(name, node)) if node.kind == :alt
        end
        errors
      end

      def check_alternatives(name, node)
        errors = []
        branches = node.a
        branches.each_with_index do |branch, index|
          if nullable?(branch) && index < branches.length - 1
            errors << "rule #{name}: branch #{index + 1} can match empty input " \
                      "and shadows all later branches"
          end
          branches[(index + 1)..].each_with_index do |later, j|
            compare_branches(name, branch, index + 1, later, index + j + 2, errors)
          end
        end
        errors
      end

      def find_left_cycle_from(name, path, visiting)
        return path[(path.index(name))..] if path.include?(name)
        return nil if visiting[name] == :done

        # A rule proven to have no reachable left-recursion cycle is clean
        # for every subsequent search (parsanol-ruby#805): the lint asks
        # once per rule, and re-exploring the same clean sub-graph per rule
        # was quadratic on the large token-layer grammars.
        @left_cycle_clean ||= {}
        return nil if @left_cycle_clean.key?(name)

        # A parser-side token reference (rs#1105) names no rule body:
        # it cannot anchor a left-recursive cycle.
        return nil if token_reference?(name)

        visiting[name] = :active
        leftmost_refs(fetch_rule(name)).each do |dep|
          cycle = find_left_cycle_from(dep, path + [name], visiting)
          return cycle if cycle
        end
        visiting[name] = :done
        @left_cycle_clean[name] = true
        nil
      end

      # A self-reference under a predicate cannot anchor a fold (and the
      # lookbehind validation rejects rule bodies outright), so the
      # rewrite's scan stops there; cycle detection still walks through.
      # Memoized by node identity + foldable flag (parsanol-ruby#805): the
      # same rule bodies are scanned by expand_left_recursion! and by every
      # cycle search.
      def leftmost_refs(node, foldable: false)
        @leftmost_cache ||= {}.compare_by_identity
        slot = (@leftmost_cache[node] ||= {})
        return slot[foldable] if slot.key?(foldable)

        slot[foldable] = compute_leftmost_refs(node, foldable)
      end

      def compute_leftmost_refs(node, foldable)
        case node.kind
        when :ref then [node.a]
        when :seq
          refs = []
          node.a.each do |item|
            refs.concat(leftmost_refs(item, foldable: foldable))
            break unless nullable?(item)
          end
          refs.uniq
        when :alt then node.a.flat_map { |branch| leftmost_refs(branch, foldable: foldable) }.uniq
        when :rep, :opt, :lazy_rep, :lazy_opt, :state_scope then leftmost_refs(node.a, foldable: foldable)
        when :pred
          foldable ? [] : leftmost_refs(node.b)
        when :cap then leftmost_refs(node.b, foldable: foldable)
        when :set, :state_push
          node.b.is_a?(Node) ? leftmost_refs(node.b, foldable: foldable) : []
        else []
        end
      end

      def compute_first(node)
        case node.kind
        when :lit
          # The zero-width marker ("" as name) consumes nothing: EPS in
          # its first set marks the node nullable (the convention every
          # nullable? check uses).
          return Set.new([EPS]) if node.a.empty?

          set = Set.new(node.a[0].bytes)
          set += node.a[0].upcase.bytes + node.a[0].downcase.bytes if node.b
          set
        when :class
          total = node.a.inject(0) { |acc, (lo, hi)| acc + (hi - lo + 1) }
          if total > 256
            Set.new([ANY])
          else
            node.a.inject(Set.new) do |acc, (lo, hi)|
              acc + lo.upto(hi).to_set
            end
          end
        when :seq
          set = Set.new
          node.a.each do |item|
            item_first = first_set(item)
            set += item_first - [EPS]
            break if item_first.include?(ANY) || !item_first.include?(EPS)
          end
          set << EPS if node.a.all? { |item| first_set(item).include?(EPS) }
          set
        when :alt
          node.a.inject(Set.new) { |acc, branch| acc + first_set(branch) }
        when :rep, :lazy_rep
          set = first_set(node.a).dup
          set << EPS if node.b.zero?
          set
        when :opt, :lazy_opt then first_set(node.a) + [EPS]
        when :pred
          # A behind-guard constrains nothing ahead: its first set is
          # ANY for both signs.
          if node.c == :behind
            Set.new([ANY])
          else
            node.a ? first_set(node.b) : Set.new([ANY])
          end
        when :cap then first_set(node.b)
        when :viable then Set.new([EPS])
        when :state_scope then first_set(node.a)
        when :ref
          if @ref_stack.include?(node.a)
            Set.new([ANY, EPS])
          elsif token_reference?(node.a)
            # A token reference's first set is not statically known
            # (rs#1105): ANY, non-nullable (the Rust frontend's
            # first_set ref fallback).
            Set.new([ANY])
          else
            @ref_stack << node.a
            begin
              first_set(fetch_rule(node.a))
            ensure
              @ref_stack.pop
            end
          end
        when :table
          ignore_case = node.c == true
          values = begin
            table_column(node.a, node.b, ignore_case: ignore_case)
          rescue CompileError
            []
          end
          values.inject(Set.new) do |acc, value|
            next acc if value.empty?

            first = value[0]
            set = Set.new(first.bytes)
            set += first.upcase.bytes + first.downcase.bytes if ignore_case
            acc + set
          end
        else
          Set.new([ANY])
        end
      end

      # ---- artifact envelope ----------------------------------------------

      # Test expectations are JSON-shaped: pair expectations are maps with
      # symbol keys; `shape` expectations may be any value. Normalize keys
      # recursively so the envelope is plain JSON.
      def normalize_expect(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_s, normalize_expect(item)] }
        when Array then value.map { |item| normalize_expect(item) }
        else value
        end
      end

      def build_envelope
        @document.resyncs.each_key do |target|
          unless @document.rules.key?(target.to_sym) ||
              @document.rules.key?(target.to_s)
            raise CompileError, "resync declared for unknown rule #{target.inspect}"
          end
        end
        entries = @document.entries.to_h do |name, rule|
          [name, entry_envelope(rule)]
        end
        envelope = {
          "bindings" => @bindings,
          "version" => @document.version,
          "grammar" => @document.grammar_name,
          "shape" => "parsanol-tree/v2",
          "schema_version" => SCHEMA_VERSION,
          "binding_version" => binding_version,
          "entries" => entries,
          "preprocess" => @document.preprocess,
          "tables" => table_manifest,
          "default_entry" => begin
            resolve_default_entry
          rescue StandardError
            nil
          end,
          "render" => @document.render,
          "derive" => @document.derive,
          "tests" => tests_envelope,
          "docs" => @document.docs,
          "source" => @document.source,
          # Freshness (parsanol-ruby#209): what the artifact was compiled
          # from and with, so loaders can detect a stale artifact and fall
          # back to a reference implementation instead of failing obscurely
          # at parse time. Checksummed like the rest of the envelope.
          "source_hash" => Digest::SHA256.hexdigest(@document.source.to_s),
          # The U3 provenance stamp (rs#297): which Unicode table source
          # the compiling engine's categories compiled against. An
          # engine-specific stamp (checksummed here, excluded from the
          # cross-engine parity set like compiler_version); the
          # observable behavior stays pinned by the unicode corpus
          # fixtures.
          "unicode_tables" => "onigmo (Ruby #{RUBY_VERSION})",
          "compiler_version" => Parsanol::VERSION,
        }
        # ruby#304: the envelope always names the capture edition —
        # consumers read the tree-shape contract before parsing. The
        # numeric form is canonical: 2 = fully named trees + explicit
        # spans, the only edition.
        # semalume/grammars#35: the lint payload is compile-time only;
        # :omit keeps it off the runtime artifact (the caller seals it
        # into <id>.parg.meta.json from Result#lint_meta). In a
        # metadata: :strip compile the payload is included here so
        # semantics_hash matches the unstripped bake, then stripped with
        # the other metadata fields in #compile.
        envelope["lint"] = lint_meta if @lint == :inline || @metadata == :strip
        envelope["edition"] = 2
        if @document.skip_declaration
          # parsanol-ruby#134: declared trivia rule. Injection is baked
          # into the compiled trees (plain atom kinds), so consumers
          # without skip support still parse these artifacts correctly;
          # the field records the grammar-level declaration.
          envelope["skip"] = @document.skip_source
        end
        unless @document.customs.empty?
          # parsanol-ruby#647: a host-runtime artifact declares its
          # host-only extension explicitly (customs + host_only) —
          # portable compiles refuse customs, so any artifact carrying
          # them is host-only by contract and never looks portable.
          envelope["customs"] = @document.customs
          envelope["host_only"] = true
        end
        envelope["states"] = @document.states unless @document.states.empty?
        unless @document.state_defaults.empty?
          envelope["state_defaults"] = @document.state_defaults
        end
        envelope["dynamic"] = true if @dynamic
        # Package-aware import provenance (parsanol-ruby#649): additive and
        # present only when an ImportMap resolved imports — legacy `use`
        # artifacts stay byte-identical to the cross-engine parity corpus.
        # Sorted by qualified name so the envelope is deterministic
        # regardless of manifest key or traversal order.
        provenance = @document.import_provenance
        unless provenance.nil? || provenance.empty?
          envelope["imports"] = provenance.sort_by do |import|
            [import["qualified"].to_s, import["name"].to_s, import["path"].to_s]
          end
        end
        envelope["semantics_hash"] = Compiler.semantics_hash(envelope)
        envelope["checksum"] = Compiler.checksum(envelope)
        envelope
      end

      # The baked inline-test list: explicit entry, kind, input, expect.
      def tests_envelope
        @document.tests.map do |test|
          {
            # Baked explicitly: JSON object key order is not preserved by
            # every engine, so consumers cannot rederive the author's
            # default entry from the entries map.
            "entry" => test.entry || (@document.own_entries.first if @document.own_entries.size == 1),
            "kind" => test.kind.to_s,
            "input" => test.input,
            "expect" => normalize_expect(test.expect),
          }
        end
      end

      def entry_envelope(rule)
        envelope = {
          "root" => rule,
          "grammar" => JSON.parse(portable_json(rule)),
          "bindings" => binding_list(rule),
        }
        # R2 declared resync: the skip pattern bakes as its own
        # mini-grammar (same portable atoms shape) so every engine
        # matches identical error spans. Raw match — no trivia
        # injection: the pattern delimits junk, it is not syntax.
        if (pattern = @document.resyncs[rule.to_sym] || @document.resyncs[rule.to_s])
          envelope["resync"] =
            JSON.parse(Parsanol::Native::Parser.serialize_grammar(build_atom(pattern)))
        end
        envelope
      end

      # The atom a parse of `rule` starts from: the compiled rule body,
      # wrapped in a StateSeed when the grammar declares slot defaults
      # (#644) so every parse installs the declared initial values in
      # its fresh capture store, and in a Tokens wrapper when the grammar
      # declares a lexer token layer (#1105, outermost — the layer
      # installs before the entry root runs). Both the wire entry grammar
      # and the Ruby interpreter read this same root.
      def entry_root_atom(rule)
        root = atom_for(rule)
        defaults = @document.state_defaults
        return root if defaults.empty? && !token_decls?

        @entry_roots ||= {}
        @entry_roots[rule] ||= begin
          wrapped = root
          unless defaults.empty?
            @dynamic = true
            seed = defaults.each_with_object({}) do |(slot, value), acc|
              acc[slot.to_sym] = value
            end
            wrapped = Atoms::StateSeed.new(wrapped, seed)
          end
          wrapped = Atoms::Tokens.new(wrapped, token_layer) if token_decls?
          wrapped
        end
      end
      public :entry_root_atom

      def portable_json(rule)
        # Baked envelope wire: no `rule_names` side table, so the
        # canonical artifact bytes stay unchanged (parsanol-ruby#646).
        Parsanol::Native::Parser.serialize_grammar(entry_root_atom(rule),
                                                   include_rule_names: false)
      end

      # Grow-with-minor (rs#147 ruling): the envelope declares the
      # contract level the artifact RELIES on. v1 documents stay
      # byte-identical (1); any post-v1 preprocess op raises the
      # declared level to 2 so old engines refuse loudly instead of
      # mis-executing steps they do not know.
      def binding_version
        v1 = %w[table_lookup]
        used_ops = @document.preprocess.values.flatten.map { |step| step["op"] }
        used_ops.all? { |op| v1.include?(op) } ? 1 : 2
      end

      # Tables embed their resolved rows in the envelope (self-contained
      # artifacts): every engine - Ruby, Rust, wasm, TS - reads rows from
      # the artifact; no engine touches the filesystem, and the rows are
      # covered by the checksum.
      def table_manifest
        @document.rules.each_value { |node| collect_tables(node) }
        # Tables referenced only by a preprocess step still ship with the
        # artifact: every engine resolves table_lookup from these rows.
        @document.preprocess.each_value do |steps|
          Array(steps).each do |step|
            table = step["table"]
            table_rows(table) if table.is_a?(String) && !table.empty?
          end
        end
        @tables.keys.to_h do |name|
          [name, { "file" => "#{name}.yaml", "rows" => table_rows(name) }]
        end
      end

      def collect_tables(node)
        case node.kind
        when :table then table_rows(node.a)
        when :seq, :alt then node.a.each { |child| collect_tables(child) }
        when :rep, :opt, :lazy_rep, :lazy_opt, :state_scope then collect_tables(node.a)
        when :pred, :cap then collect_tables(node.b)
        when :state_push, :set then collect_tables(node.b) if node.b.is_a?(Node)
        end
      end
    end
  end
end
