# frozen_string_literal: true

require "strscan"
# The whole atoms namespace, not only CanFlatten: `Parsanol::Atoms` is
# itself an autoload, and requiring one atom file while that is still
# pending leaves a half-populated Atoms module — atoms/base.rb then
# cannot find CanFlatten, so the VM could not be loaded on its own (a
# cold `Parsanol::VM` raised NameError until something else happened to
# load the atoms first). Requiring the namespace is order-independent.
require "parsanol/atoms"

module Parsanol
  # Bytecode VM for the pure-Ruby parse path.
  #
  # Compiles an atom tree once into a flat integer program and executes it
  # with a single dispatch loop. Terminals record packed span Integers
  # ((pos << 20) | len) instead of allocating Slices; composite values
  # mirror the interpreter's tagged arrays exactly. A bottom-up
  # materialization pass turns spans into Slices and Named markers into
  # their eagerly-flattened hashes, so output is byte-identical to the
  # tree interpreter (mode: :ruby).
  #
  # Design notes: TODO.perf/6-ruby-vm.md
  module VM
    HALT = 0
    STR = 1
    RE = 2
    ANY = 3
    SEQ_BEGIN = 4
    SEQ_END = 5
    CHOICE = 6
    POPBT = 7
    JMP = 8
    NAME_END = 9
    CALL = 10
    RET = 11
    LOOK_POS = 12
    LOOK_POS_END = 13
    LOOK_NEG = 14
    LOOK_NEG_END = 15
    DROP = 16
    FAIL = 17
    REP_INIT = 18
    REP_TEST = 19
    REP_STEP = 20
    REP_EXIT = 21
    MAYBE_RE = 22
    MAYBE_STR = 23
    RUN_RE = 24
    RUN_STR = 25
    SEQ_SIMPLE = 26
    BYTE_DISPATCH = 27
    # Lazy repetition (parsanol-ruby#641): minimal-first sequence matching.
    LAZY_INIT = 28
    LAZY_CHOICE = 29
    LAZY_COUNT = 30
    LAZY_EXIT = 31
    LAZY_EPOCH_BEGIN = 32
    LAZY_EPOCH_END = 33

    K_ALT = 0
    K_REP = 1
    K_LOOK_FAIL = 2
    K_NEG = 3
    K_EPOCH = 4

    SEQ_MARK = Object.new.freeze

    # Deferred Named wrapper; materialization produces
    # { name => flatten(inner, named: true) } like Named#apply.
    NamedValue = Struct.new(:name, :value)

    SINGLE_CLASS_RE = /\A(?:\^)?(?:\[[^\[\]]*\]|\\[dDwWsShH]|\\x[0-9a-fA-F]{2}|\\[0-7]{1,3}|[^\[\\\]|()?*+{}\^])\z/

    CHAR_WIDTH = Array.new(256, 0)
    (0...128).each { |b| CHAR_WIDTH[b] = 1 }
    (0xC2..0xDF).each { |b| CHAR_WIDTH[b] = 2 }
    (0xE0..0xEF).each { |b| CHAR_WIDTH[b] = 3 }
    (0xF0..0xF4).each { |b| CHAR_WIDTH[b] = 4 }
    # Ractor: a constant holding a mutable object cannot be accessed
    # from a non-main Ractor (Ractor::IsolationError).
    CHAR_WIDTH.freeze

    MAX_PACK_LEN = (1 << 20) - 1
    FRAME_STRIDE = 4 # count, end_pos, rbase, min
    BT_STRIDE = 6    # pc, pos, rlen, cbase, clen, kind
    # Returned (as the sole value) when the VM cannot complete a parse
    # for internal reasons — callers should fall back to the interpreter
    # and may skip the VM for this grammar afterwards. A clean
    # [false, nil] means the input genuinely does not parse.
    BAIL = Object.new.freeze
    # Step budget exhausted on the naive pass — internal to #run, which
    # retries once with packrat memoization before giving up.
    BUDGET = Object.new.freeze
    # Memo marker for a subroutine currently being evaluated at a given
    # position. Re-entry (left recursion) fails that path instead of
    # looping forever.
    PENDING = Object.new.freeze

    # C5 --trace: dispatch-step names for the trace destination.
    OP_NAMES = {
      HALT => "HALT", STR => "STR", RE => "RE", ANY => "ANY",
      SEQ_BEGIN => "SEQ_BEGIN", SEQ_END => "SEQ_END", CHOICE => "CHOICE",
      POPBT => "POPBT", JMP => "JMP", NAME_END => "NAME_END",
      CALL => "CALL", RET => "RET", LOOK_POS => "LOOK_POS",
      LOOK_POS_END => "LOOK_POS_END", LOOK_NEG => "LOOK_NEG",
      LOOK_NEG_END => "LOOK_NEG_END", DROP => "DROP", FAIL => "FAIL",
      REP_INIT => "REP_INIT", REP_TEST => "REP_TEST",
      REP_STEP => "REP_STEP", REP_EXIT => "REP_EXIT",
      MAYBE_RE => "MAYBE_RE", MAYBE_STR => "MAYBE_STR",
      RUN_RE => "RUN_RE", RUN_STR => "RUN_STR",
      SEQ_SIMPLE => "SEQ_SIMPLE", BYTE_DISPATCH => "BYTE_DISPATCH",
      LAZY_INIT => "LAZY_INIT", LAZY_CHOICE => "LAZY_CHOICE",
      LAZY_COUNT => "LAZY_COUNT", LAZY_EXIT => "LAZY_EXIT",
      LAZY_EPOCH_BEGIN => "LAZY_EPOCH_BEGIN", LAZY_EPOCH_END => "LAZY_EPOCH_END"
    }.freeze

    STEP_BUDGET_FACTOR = 200
    STEP_BUDGET_FIXED = 10_000
    MEMO_BUDGET_FACTOR = 4_096
    MEMO_BUDGET_CELLS_FACTOR = 16
    # Wall-clock ceiling for the memoized retry pass. Step budgets assume
    # sub-microsecond steps; pathological grammars make each step
    # expensive enough that a step budget alone mispredicts wall time by
    # orders of magnitude (parsanol-ruby#147: a 6-line skip-injected
    # document ground ~146s inside its memo budget where the interpreter
    # answers in milliseconds). Bounded wall time surrenders the grammar
    # to the interpreter, the source of truth, instead of burning CPU.
    MEMO_WALL_BUDGET_SECONDS = 5.0

    # Compiled-program and heavy-flag caches hold at most this many
    # grammars. A process rarely uses more than a handful concurrently;
    # the cap keeps worst-case retention explicit and bounded instead
    # of growing with every grammar ever parsed.
    PROGRAM_CACHE_LIMIT = 32

    # The envelope's "vm" section version (parsanol-ruby#783): a sealed
    # artifact carrying its compiled Ruby-VM program. The runtime reads
    # a section only at this version and only when the envelope's
    # compiler_version equals Parsanol::VERSION.
    PROGRAM_SECTION_VERSION = 1

    class << self
      # C5 --trace: when set to an IO, every VM dispatch step streams
      # `pc/pos/op` lines there for the duration of a parse. The CLI
      # sets it around a single parse and resets it; the hot path is
      # untouched while it is nil.
      #
      # A non-main Ractor may not write a class instance variable, so its
      # setting lives in its own Context (ruby#721); the main Ractor's IO
      # is not readable from a worker (unshareable), hence the guard.
      def trace_destination
        local = Parsanol::Context.current.vm_trace_destination
        return local unless local.nil?
        return nil unless Parsanol::RactorSupport.main_ractor?

        @trace_destination
      end

      def trace_destination=(destination)
        if Parsanol::RactorSupport.main_ractor?
          @trace_destination = destination
        else
          Parsanol::Context.current.vm_trace_destination = destination
        end
      end

      # Compiled-program and heavy-flag caches, keyed by the root atom
      # object itself (identity semantics — two structurally identical
      # grammars are distinct entries). This replaces the original
      # object_id-keyed plain Hash, where entries outlived their
      # grammars forever and a recycled object_id could serve a fresh
      # grammar another grammar's program. Holding the object as the
      # key does pin the grammar while cached — bounded by
      # PROGRAM_CACHE_LIMIT, FIFO eviction.
      # Compiled programs are Context information: `Context.current`
      # — one Context per Ractor (and Fiber), so a non-main Ractor never
      # writes a module instance variable (Ractor::IsolationError) and no
      # cache is shared across Ractors.
      def vm_caches
        Parsanol::Context.current.vm_caches
      end

      # Cached compile keyed by root-atom object identity. Atoms are
      # effectively immutable once constructed; nil caches grammars the
      # VM cannot handle so we do not re-walk them on every parse.
      #
      # A grammar whose VM run failed once (unsupported backtracking shape
      # or step budget) is marked :fallback so later parses skip the VM
      # attempt entirely — the interpreter result is identical.
      def program_for(atom)
        root = atom.is_a?(Parsanol::Parser) ? atom.root : atom
        cache = vm_caches[:programs]
        cached = cache[root]
        return nil if cached.equal?(:fallback)
        return cached if key?(cache, root)

        # Structure-hash probe (rs#166): a fresh parser instance (or a
        # rule called on one) misses the identity key above and would
        # silently recompile the ENTIRE grammar per call — the fresh-
        # parser recompile trap (25x table transforms in coradoc,
        # metanorma/coradoc#265). The structure hash — the same key
        # the native grammar cache uses — lets equivalent grammars
        # share the compiled program; identity stays as the fast
        # first level.
        hashed = vm_caches[:programs_by_hash]
        hash_key = begin
          Parsanol::Native::Parser.public_structure_hash(root)
        rescue NotImplementedError
          # A grammar with an unimplemented lazy rule (entities resolve
          # eagerly for hashing) has no stable structure yet; the
          # identity cache above still serves it.
          nil
        end
        if hash_key && (shared = hashed[hash_key]).is_a?(Array)
          # The shared program's compile-time analysis (heavy-memo
          # seeding) covered this structure; the fresh root inherits
          # it so its first parse memoizes like the original's.
          if vm_caches[:heavy_by_hash][hash_key]
            vm_caches[:heavy][root] = true
            trim_cache(vm_caches[:heavy])
          end
          cache[root] = shared
          trim_cache(cache)
          return shared
        end

        # Cross-Ractor share (parsanol-ruby#783): a worker Ractor reuses
        # the MAIN Ractor's compiled program for the same structure
        # instead of recompiling — the published snapshot is immutable,
        # shareable data (see {publish_programs!}).
        if hash_key && (published = published_programs[hash_key])
          shared, heavy = published
          hashed[hash_key] = shared
          vm_caches[:heavy_by_hash][hash_key] = heavy
          trim_hashed_cache(hashed)
          if heavy
            vm_caches[:heavy][root] = true
            trim_cache(vm_caches[:heavy])
          end
          cache[root] = shared
          trim_cache(cache)
          return shared
        end

        # A grammar the compiler cannot compile — e.g. one containing a
        # lazily resolved Entity that a select-first literal index would
        # never select — falls back to the interpreter, the source of
        # truth. The interpreter resolves such entities lazily, so an
        # unselected branch simply never raises.
        vm_caches[:last_compile_prone] = nil
        program =
          begin
            compile(atom)
          rescue NotImplementedError
            :fallback
          end
        cache[root] = program
        # Only real programs share. A symbol verdict (:fallback /
        # :oversize) is a property of this particular compile
        # attempt's path, not of the structure: serving it to a later
        # grammar with the same structure would silently send a
        # compile-capable grammar to the interpreter, unseeded — the
        # order-dependent vm_fail_dispatch failure. Verdicts stay
        # identity-local; a fresh root recompiles and re-derives
        # both the verdict and the heavy-memo seed naturally.
        if hash_key && program.is_a?(Array)
          hashed[hash_key] = program
          vm_caches[:heavy_by_hash][hash_key] = vm_caches[:last_compile_prone]
          trim_hashed_cache(hashed)
          publish_programs!
        end
        trim_cache(cache)
        # :fallback = VM-incompatible; :oversize even non-inlined means
        # the grammar is beyond the program cap — the interpreter
        # handles both.
        program.equal?(:fallback) || program.equal?(:oversize) ? nil : program
      end

      # Marks a grammar as VM-incompatible after a runtime failure.
      def disable_for!(atom)
        root = atom.is_a?(Parsanol::Parser) ? atom.root : atom
        vm_caches[:programs][root] = :fallback
        trim_cache(vm_caches[:programs])
      end

      def key?(cache, key) # rubocop:disable Naming/PredicateMethod -- mirrors Hash#key?
        cache.key?(key)
      end

      def clear_program_cache
        caches = vm_caches
        caches[:programs].clear
        caches[:programs_by_hash].clear
        caches[:heavy].clear
        caches[:heavy_by_hash].clear
        clear_published_programs! if Parsanol::RactorSupport.main_ractor?
      end

      # An immutable, shareable view of the MAIN Ractor's structure-hash
      # program table: structure hash => [program, heavy]. Readable from
      # every Ractor; written only by the main Ractor (a worker may not
      # write a module ivar). A worker that finds its grammar here
      # reuses the main Ractor's compiled program instead of compiling
      # its own copy (parsanol-ruby#783) — the program is deep-frozen
      # and shareable, so one compile serves every Ractor.
      EMPTY_PUBLISHED_PROGRAMS = {}.freeze

      def published_programs
        @published_programs || EMPTY_PUBLISHED_PROGRAMS
      end

      # Rebuild and publish {#published_programs}. Main Ractor only, as
      # in Native::Parser.publish_handles!: only the main Ractor's table
      # is the interning authority.
      def publish_programs!
        return unless Parsanol::RactorSupport.main_ractor?

        hashed = vm_caches[:programs_by_hash]
        heavy = vm_caches[:heavy_by_hash]
        snapshot = {}
        hashed.each do |hash_key, program|
          next unless program.is_a?(Array) && shareable_program?(program)

          snapshot[hash_key] = [program, heavy[hash_key] ? true : false].freeze
        end
        @published_programs = Parsanol::RactorSupport.shareable_value(snapshot)
      rescue StandardError
        nil
      end

      def clear_published_programs!
        @published_programs = EMPTY_PUBLISHED_PROGRAMS
      end

      def shareable_program?(program)
        !defined?(::Ractor) || ::Ractor.shareable?(program)
      end

      # FIFO eviction past the cache limit.
      def trim_cache(cache)
        cache.shift while cache.size > PROGRAM_CACHE_LIMIT
        nil
      end

      def trim_hashed_cache(hashed)
        hashed.shift while hashed.size > PROGRAM_CACHE_LIMIT
        nil
      end

      # Compiles the grammar rooted at +atom+. Returns the flat program
      # Array, or nil when the grammar uses unsupported atoms.
      def compile(atom)
        program = compile_with_inline(atom, true)
        # Inlining duplicates every non-recursive rule body at each
        # reference site; grammars with many cross-referencing rules
        # explode past the program cap even though the atom tree is
        # modest. Recompiling with inlining off (each rule a CALL/RET
        # subroutine) keeps the program O(atoms) at a small per-rule
        # dispatch cost — far better than refusing the grammar outright.
        return program unless program == :oversize

        compile_with_inline(atom, false)
      end

      # Compiles +atom+ and returns [program, backtracking_prone] — the
      # bake-side entry (ruby#783) that records the heavy-memo seed
      # beside the program. [nil, false] when the VM cannot compile it
      # (unsupported atoms / oversize).
      def compile_with_analysis(atom)
        vm_caches[:last_compile_prone] = nil
        program = begin
          compile(atom)
        rescue NotImplementedError
          nil
        end
        return [nil, false] unless program.is_a?(Array)

        [program, vm_caches[:last_compile_prone] ? true : false]
      end

      def compile_with_inline(atom, inline)
        root = atom.is_a?(Parsanol::Parser) ? atom.root : atom
        compiler = Compiler.new(inline: inline)
        validate_alternatives(root)
        return nil unless compiler.compile_atom(root, true)

        # HALT terminates the MAIN program; subroutines follow it so the
        # root CALL's return address can never collide with a subroutine.
        compiler.ops << [HALT, nil, nil, nil]
        return nil unless compiler.append_subroutines

        # Terminal failures jump to pc = FAIL without testing the pc
        # register on the hot path; the dispatch case instead lands on
        # this dedicated instruction (the last slot in the flat program),
        # whose opcode is FAIL itself.
        compiler.ops << [FAIL, nil, nil, nil]

        # Structure-seeded memoization: a grammar containing repeat/maybe
        # starts memoized on its very first parse (fresh parser instances
        # included — the seed is recomputed at every compile), so the
        # cold-start never pays the doomed unmemoized exploration.
        # rs#166: proneness rides the structure-hash share as a bool —
        # a later identical-structure grammar inherits the seed instead
        # of running its cold start unmemoized because compilation was
        # skipped entirely. Recorded on the VM singleton so the share
        # store can read it after this compile; program_for resets it
        # first, so a raised NotImplementedError cannot smear the
        # previous grammar's proneness onto this one.
        vm_caches[:last_compile_prone] = compiler.backtracking_prone
        if vm_caches[:last_compile_prone]
          vm_caches[:heavy][root] = true
          trim_cache(vm_caches[:heavy])
        end

        program = compiler.to_program
        return program unless program.is_a?(Array)

        # The compiled program is immutable, shareable data
        # (parsanol-ruby#783): the main Ractor publishes it for every
        # Ractor of the process and a worker runs the same object.
        # Ractor.make_shareable deep-freezes the instruction stream,
        # its operand arrays and the regex operands.
        Parsanol::RactorSupport.maybe_shareable(program)
      rescue Compiler::ProgramTooLarge
        # Emission aborted at the cap: discard and let the caller
        # decide (compile retries non-inlined).
        :oversize
      end

      # Returns violation descriptions for this atom's ordered-choice
      # branches (empty-matchable non-last branches shadow later ones).
      def validate_choice_branches(atom)
        atom.alternatives.each_with_index.filter_map do |branch, idx|
          walk_branch = branch
          next if idx == atom.alternatives.size - 1

          # Entities resolve lazily and may be recursive; resolve
          # through the wrapper for the nullability check only.
          while walk_branch.is_a?(Parsanol::Atoms::Entity) ||
              walk_branch.is_a?(Parsanol::Atoms::Named)
            walk_branch = begin
              walk_branch.parslet
            rescue StandardError
              nil
            end
            break if walk_branch.nil?
          end
          next if walk_branch.nil?
          # A bare zero-width assertion is a guard, not a content
          # matcher: `&X / rest` commits to its empty match exactly
          # where X succeeds, and `rest` is reachable exactly where X
          # fails — conditional control flow, not accidental shadowing
          # (#137). Both engines already stop repetitions on
          # zero-width iterations, so guard branches cannot loop.
          next if walk_branch.is_a?(Parsanol::Atoms::Lookahead)
          next unless Compiler.new.nullable?(walk_branch)

          "alternative branch #{idx} (#{branch.inspect}) can match " \
            "empty input and is not the last branch — ordered choice " \
            "commits to its empty match, so " \
            "#{atom.alternatives.size - idx - 1} later branch(es) can " \
            "never match at positions where it matches empty. Reorder " \
            "branches so empty-matchable ones come last, or make the " \
            "branch non-empty."
        end
      end

      # Grammar validation, run once per compile: an ordered-choice
      # branch that can match empty input while not being last commits
      # to its empty match and permanently shadows every later branch —
      # the grammar is wrong, and inputs it would mis-parse fail with a
      # baffling cause. Raise before any input is seen.
      def validate_alternatives(root)
        violations = []
        visited = {}.compare_by_identity
        walk = lambda do |atom, depth|
          next if atom.nil? || depth > 20
          next if visited[atom]

          visited[atom] = true
          case atom
          when Parsanol::Atoms::Alternative
            violations.concat(validate_choice_branches(atom))
            atom.alternatives.each { |c| walk.call(c, depth + 1) }
          when Parsanol::Atoms::Sequence
            atom.parslets.each { |c| walk.call(c, depth + 1) }
          when Parsanol::Atoms::Repetition, Parsanol::Atoms::Named
            walk.call(atom.parslet, depth + 1)
          when Parsanol::Atoms::Entity
            # Rule bodies hide behind the entity wrapper; without this
            # descent the lint passes DSL grammars that fail the same
            # grammar compiled from PARG (where bodies are inlined).
            # Entities that cannot resolve outside a parse are skipped.
            begin
              walk.call(atom.parslet, depth + 1)
            rescue StandardError
              nil
            end
          when Parsanol::Atoms::Lookahead
            walk.call(atom.bound_parslet, depth + 1)
          when Parsanol::Atoms::Ignored
            walk.call(atom.wrapped_atom, depth + 1)
          when Parsanol::Atoms::Scope
            begin
              walk.call(atom.block.call, depth + 1)
            rescue StandardError
              nil
            end
          end
        end
        walk.call(root, 0)
        return if violations.empty?

        raise Parsanol::GrammarError,
              "wrong grammar: #{violations.size} shadowed-alternative " \
              "violation(s):\n  - #{violations.join('\n  - ')}"
      end

      # Executes a compiled program. Returns [true, value] on success;
      # [false, nil] on failure or budget exhaustion — callers fall back
      # to the interpreter, which reproduces exact diagnostics.
      #
      # Heavy-backtracking grammars get a second chance: the naive pass
      # runs without memoization (zero overhead on the happy path), and
      # only if it blows the step budget does a memoized pass run. The
      # memo converts repeated rule+position work into single entries, so
      # grammars that the interpreter needed (slow) memoization for now
      # run at VM speed.
      def run(program, input, consume_all)
        executor = Executor.new(program, input, consume_all,
                                trace_destination: trace_destination)
        result = executor.execute
        if result.equal?(BUDGET)
          executor = Executor.new(program, input, consume_all,
                                  memoize: true,
                                  trace_destination: trace_destination)
          result = executor.execute
          result = BAIL if result.equal?(BUDGET)
        end
        result
      end

      # Grammar-aware entry used by Base#parse. Grammars that have shown
      # heavy-backtracking behavior (budget bust, or a success that
      # burned the step-density threshold) memoize from the first
      # instruction on subsequent parses, skipping the doomed naive
      # pass; a heavy success is retried memoized in the same call so
      # the VM keeps the grammar instead of surrendering it to the
      # interpreter.
      def run_for(atom, program, input, consume_all)
        root = atom.is_a?(Parsanol::Parser) ? atom.root : atom
        heavy = vm_caches[:heavy]
        if heavy[root]
          result = Executor.new(program, input, consume_all,
                                memoize: true,
                                trace_destination: trace_destination).execute
          return BAIL if result.equal?(BUDGET)

          return result
        end

        result = Executor.new(program, input, consume_all,
                              trace_destination: trace_destination).execute
        if result.equal?(BUDGET) ||
            (result.is_a?(Array) && result.first == :heavy)
          heavy[root] = true
          trim_cache(heavy)
          memo_result = Executor.new(program, input, consume_all,
                                     memoize: true).execute
          # A heavy naive success already answered; the memo pass only
          # proves the grammar stays VM-viable (BUDGET would bail to the
          # interpreter). When the naive pass never answered, the memo
          # pass's outcome is the result.
          return BAIL if memo_result.equal?(BUDGET)

          result = memo_result if result.equal?(BUDGET)
        end
        result
      end

      # Converts the VM value tree into the interpreter's value tree.
      def materialize(value, input)
        case value
        when Integer
          pos = value >> 20
          Slice.new(pos, input.byteslice(pos, value & MAX_PACK_LEN), input)
        when NamedValue
          { value.name => Mat.flatten(materialize(value.value, input), true) }
        when Array
          value.map { |v| materialize(v, input) }
        when Hash
          value.transform_values { |v| materialize(v, input) }
        else
          value
        end
      end

      # Runs an artifact-carried compiled program (parsanol-ruby#783)
      # with the same heavy-memo behavior as a compiled one: +program+
      # is its own identity key in the per-Context heavy table (the
      # bake-recorded +heavy+ seed restores memoize-from-the-first-parse).
      def run_stored(program, input, heavy: false)
        if heavy
          vm_caches[:heavy][program] = true
          trim_cache(vm_caches[:heavy])
        end
        run_for(program, program, input, true)
      end

      # Flattens a result value exactly as Atoms::Base#finalize_result
      # does — the stored-program lane's return shape (ruby#783).
      def finalize_result(value)
        Mat.flatten(value)
      end

      # JSON-safe serialization of a compiled program for a sealed
      # artifact (parsanol-ruby#783). The stride-4 instruction stream
      # encodes as a list of instructions with trailing nil operands
      # dropped; non-JSON operand kinds get a one-key tag object; a
      # 256-entry boolean lead-byte table compacts to 64 hex digits so
      # the sealed artifact does not carry 256 JSON booleans per table.
      def encode_program(program)
        program.each_slice(4).map { |instruction| encode_instruction(instruction) }
      end

      def encode_instruction(instruction)
        encoded = instruction.map { |value| encode_operand(value) }
        encoded.pop while encoded.size > 1 && encoded.last.nil?
        encoded
      end

      def encode_operand(value)
        case value
        when Integer, true, false, nil then value
        when Symbol then { "sym" => value.to_s }
        when String then { "str" => value }
        when Regexp then { "re" => [value.source, value.options] }
        when Array
          return { "bits" => encode_bits(value) } if bit_table?(value)

          value.map { |item| encode_operand(item) }
        else
          raise ArgumentError, "cannot encode VM program operand #{value.class}"
        end
      end

      def bit_table?(value)
        value.size == 256 && value.all? { |v| v.equal?(true) || v.equal?(false) }
      end

      def encode_bits(table)
        mask = 0
        table.each_with_index { |v, b| mask |= (1 << b) if v }
        mask.to_s(16).rjust(64, "0")
      end

      # Inverse of encode_program: the flat stride-4 program, deep-frozen
      # and shareable (see publish_programs!).
      def decode_program(data)
        raise ArgumentError, "VM program must be a JSON array" unless data.is_a?(Array)

        flat = []
        data.each do |instruction|
          unless instruction.is_a?(Array) && instruction.size.between?(1, 4) &&
              instruction[0].is_a?(Integer) &&
              instruction[0].between?(HALT, LAZY_EPOCH_END)
            raise ArgumentError, "malformed VM program instruction"
          end

          decoded = instruction.map { |value| decode_operand(value) }
          decoded << nil while decoded.size < 4
          flat.concat(decoded)
        end
        Parsanol::RactorSupport.shareable_value(flat)
      end

      def decode_operand(value)
        case value
        when Hash then decode_tagged(value)
        when Array then value.map { |item| decode_operand(item) }
        else value
        end
      end

      def decode_tagged(value)
        raise ArgumentError, "malformed VM program operand" unless value.size == 1

        key, inner = value.first
        return inner.to_sym if key == "sym" && inner.is_a?(String)
        return inner if key == "str" && inner.is_a?(String)
        return decode_regexp(inner) if key == "re"
        return decode_bits(inner) if key == "bits"

        raise ArgumentError, "malformed VM program operand"
      end

      def decode_regexp(data)
        unless data.is_a?(Array) && data.size == 2 && data[0].is_a?(String) &&
            data[1].is_a?(Integer)
          raise ArgumentError, "malformed VM program regexp"
        end

        Regexp.new(data[0], data[1])
      end

      def decode_bits(hex)
        unless hex.is_a?(String) && hex.size == 64 && hex.match?(/\A[0-9a-f]{64}\z/)
          raise ArgumentError, "malformed VM program byte table"
        end

        mask = hex.to_i(16)
        Array.new(256) { |b| mask[b] == 1 }
      end
    end

    module Mat
      extend Parsanol::Atoms::CanFlatten
    end
    private_constant :Mat

    # Compiles atoms into a flat stride-4 program. Entity bodies compile
    # as subroutines, keyed by [body object_id, consume_all] so spine
    # sites (consume_all=true) and inner sites stay semantically distinct.
    class Compiler
      def initialize(inline: true)
        @ops = []
        @inline = inline
        @subs = {}      # [obj_id, flag] => pc or :pending
        @pending = {}   # [obj_id, flag] => [[call_idx, body], ...]
        @backtracking_prone = false
        # Grammar rules form a shared graph. Re-analyzing every reference
        # repeats whole alternative trees during inlining. These caches
        # live only for this compiler and retain the depth limit's meaning.
        @first_byte_tables = {}.compare_by_identity
        @nullability = {}.compare_by_identity
        @byte_tables = {}.compare_by_identity
        # Bumped whenever an analysis consults the depth limit: a result
        # computed without that happening is budget-independent
        # ("absolute") and valid at every depth (ruby#783).
        @cap_epoch = 0
      end

      attr_reader :ops, :backtracking_prone

      def to_program
        return :oversize if @ops.size > MAX_PROGRAM

        @ops.flatten!(1)
      end

      # Conservative lead-byte table for a branch: table[b] true iff the
      # atom can start with byte b. nil = cannot prove a constraint (no
      # guard emitted). Conservative in the safe direction only: a guard
      # may allow a branch that then fails normally, never reject one
      # that could match.
      #
      # Internally a table is a 256-bit Integer mask (bit b => byte b):
      # the union across a sequence/alternative is one bitwise OR and the
      # disjointness test one AND per operand, instead of a 256-step walk
      # per operand (ruby#783: pairwise_disjoint? and the union loops
      # became the compile's hot interior once the analysis cache stopped
      # recomputing).
      def pairwise_disjoint?(masks)
        seen = 0
        masks.each do |mask|
          return false unless seen.nobits?(mask)

          seen |= mask
        end
        true
      end

      # The historical public shape: the 256-entry boolean table (nil =
      # unconstrained). Compilation itself works on the mask below.
      def first_byte_table(atom, depth = 0)
        mask = first_byte_mask(atom, depth)
        return nil if mask.nil?

        Array.new(256) { |b| mask[b] == 1 }.freeze
      end

      # The lead-byte mask of +atom+ (nil = unconstrained).
      def first_byte_mask(atom, depth = 0)
        if depth > 10
          @cap_epoch += 1
          return nil
        end

        # Lead-byte analysis is monotone in the depth budget (10 - depth):
        # a shallower query sees more levels and may prove a SUPERSET of
        # the bytes a deeper query proves, and a nil at a shallower query
        # forces nil at every deeper one. One entry per atom — the
        # smallest depth (largest budget) computed so far — therefore
        # answers every query at the same or a greater depth: the wider
        # table is conservative in the safe direction (a guard may allow
        # a branch that then fails normally, never reject one that could
        # match). Keying by (atom, depth) instead recomputed the same
        # atom at every depth a shared grammar graph reached it (ruby#783:
        # ~8x the distinct atoms on the asciimath artifact).
        #
        # A result computed without ever consulting the depth limit is
        # budget-independent (:absolute) and answers at every depth; any
        # other result carries the shallowest depth it is valid for.
        best = @first_byte_tables[atom]
        if best
          return best[1] if best[0] == :absolute

          if best[0] <= depth
            @cap_epoch += 1
            return best[1]
          end
        end

        epoch = @cap_epoch
        mask = compute_first_byte_mask(atom, depth)
        @first_byte_tables[atom] = [@cap_epoch == epoch ? :absolute : depth, mask]
        mask
      end

      def compute_first_byte_mask(atom, depth)
        case atom
        when Parsanol::Atoms::Str
          b = atom.str.getbyte(0)
          return nil unless b

          1 << b
        when Parsanol::Atoms::Re
          byte_mask(atom.re)
        when Parsanol::Atoms::Sequence
          t = 0
          nullable_all = true
          atom.parslets.each do |child|
            ct = first_byte_mask(child, depth + 1)
            return nil if ct.nil?

            t |= ct
            unless nullable?(child, depth + 1)
              nullable_all = false
              break
            end
          end
          nullable_all ? nil : t
        when Parsanol::Atoms::Alternative
          t = 0
          atom.alternatives.each do |branch|
            bt = first_byte_mask(branch, depth + 1)
            return nil if bt.nil?

            t |= bt
          end
          t
        when Parsanol::Atoms::Named
          first_byte_mask(atom.parslet, depth + 1)
        when Parsanol::Atoms::Ignored
          first_byte_mask(atom.wrapped_atom, depth + 1)
        when Parsanol::Atoms::Lookahead
          # Positive: body's lead bytes. Negative: body's lead bytes are
          # a safe superset (a failing !-check just fails the branch
          # normally).
          first_byte_mask(atom.bound_parslet, depth + 1)
        when Parsanol::Atoms::Repetition
          # min 0 can match empty — no byte constraint exists.
          return nil if atom.min.zero?

          first_byte_mask(atom.parslet, depth + 1)
        when Parsanol::Atoms::Entity
          inner = begin
            atom.parslet
          rescue StandardError
            nil
          end
          return nil if inner.nil?

          first_byte_mask(inner, depth + 1)
        when Parsanol::Atoms::Scope
          inner = begin
            atom.block.call
          rescue StandardError
            nil
          end
          return nil if inner.nil?

          first_byte_mask(inner, depth + 1)
        end
      end

      # rubocop:disable Lint/DuplicateBranch -- Wrapper branches (Entity/Scope) share body shapes by design
      def nullable?(atom, depth = 0)
        if depth > 10
          @cap_epoch += 1
          return false
        end

        # Nullability is monotone in the depth budget as well: +true+ at
        # a budget holds at every larger budget (a shallower query), and
        # +false+ at a budget holds at every smaller budget (a deeper
        # query). Each answer therefore keeps its own reuse range — the
        # deepest depth seen with +true+, the shallowest with +false+ —
        # instead of re-deriving the same atom at every depth a shared
        # grammar graph reaches it (ruby#783). As in first_byte_table, a
        # result that never consulted the depth limit is :absolute and
        # answers at every depth: entry = [absolute, d_true, d_false].
        entry = @nullability[atom]
        if entry
          return entry[0] unless entry[0].nil?

          if entry[1] && depth <= entry[1]
            @cap_epoch += 1
            return true
          end
          if entry[2] && depth >= entry[2]
            @cap_epoch += 1
            return false
          end
        end

        epoch = @cap_epoch
        value = compute_nullable(atom, depth)
        entry ||= (@nullability[atom] = [nil, nil, nil])
        if @cap_epoch == epoch
          entry[0] = value
        elsif value
          entry[1] = depth if entry[1].nil? || depth > entry[1]
        elsif entry[2].nil? || depth < entry[2]
          entry[2] = depth
        end
        value
      end

      def compute_nullable(atom, depth)
        case atom
        when Parsanol::Atoms::Str then atom.str.bytesize.zero?
        when Parsanol::Atoms::Re then false
        when Parsanol::Atoms::Sequence
          atom.parslets.all? { |c| nullable?(c, depth + 1) }
        when Parsanol::Atoms::Alternative
          atom.alternatives.any? { |c| nullable?(c, depth + 1) }
        when Parsanol::Atoms::Repetition then atom.min.zero?
        when Parsanol::Atoms::Named then nullable?(atom.parslet, depth + 1)
        when Parsanol::Atoms::Ignored then nullable?(atom.wrapped_atom, depth + 1)
        when Parsanol::Atoms::Lookahead then true
        when Parsanol::Atoms::WordBoundary then true
        when Parsanol::Atoms::Viable then true
        when Parsanol::Atoms::Entity, Parsanol::Atoms::Scope
          # rubocop:disable Lint/DuplicateBranch -- Entity/Scope differ only in accessor
          nullable_wrapped?(
            -> { atom.is_a?(Parsanol::Atoms::Entity) ? atom.parslet : atom.block.call }, depth
          )
        else false
        end
      end
      # rubocop:enable Lint/DuplicateBranch

      # Entity and Scope wrap lazily-resolvable inners through different
      # accessors; the nullability logic is shared.
      def nullable_wrapped?(resolver, depth)
        inner = begin
          resolver.call
        rescue StandardError
          nil
        end
        !inner.nil? && nullable?(inner, depth + 1)
      end

      def compile_atom(atom, consume_all)
        case atom
        when Parsanol::Atoms::Str
          bytes = atom.str.unpack("C*")
          emit(STR, bytes, bytes.size, atom.str.bytesize)
          self
        when Parsanol::Atoms::Re
          emit(RE, atom.re, byte_table(atom.re), nil)
          self
        when Parsanol::Atoms::Sequence
          parslets = atom.parslets
          n = parslets.size
          return nil if n.zero?

          # A sequence containing a lazy repetition (ruby#641) takes the
          # continuation-backtracking lowering.
          if parslets.any? { |child| Parsanol::Atoms::Repetition.lazy_spine(child) }
            return compile_lazy_sequence(parslets, consume_all)
          end

          simple = simple_children(parslets, consume_all)
          if simple
            emit(SEQ_SIMPLE, simple, nil, nil)
            return self
          end

          emit(SEQ_BEGIN)
          last = n - 1
          idx = 0
          while idx < n
            return nil unless compile_atom(parslets[idx], consume_all && idx == last)

            idx += 1
          end
          emit(SEQ_END)
          self
        when Parsanol::Atoms::Alternative
          alts = atom.alternatives
          count = alts.size
          return nil if count.zero?

          # First-set discrimination: when every branch has a provable
          # lead-byte table and the tables are pairwise disjoint, at most
          # one branch can match any input — dispatch directly to the
          # viable branch (or fail) in one lookup. Shared lead bytes
          # fall back to the plain CHOICE machinery untouched.
          masks = alts.map { |a| first_byte_mask(a) }
          if masks.all? && pairwise_disjoint?(masks)
            dispatch_idx = emit(BYTE_DISPATCH, nil, nil, nil)
            starts = []
            # A dispatched branch that matched must not fall through into
            # the next branch's code: the tables are lead-byte disjoint,
            # but the remaining input can still satisfy a later branch's
            # terminals (pubid: " - " — the '-' branch ran the ' ' branch's
            # STR on the byte after the dash). Jump every branch but the
            # last past the dispatch.
            jumps = []
            idx = 0
            while idx < count
              starts << flat(@ops.size)
              return nil unless compile_atom(alts[idx], consume_all)

              jumps << emit(JMP, nil, nil, nil) unless idx == count - 1
              idx += 1
            end
            table = Array.new(256, -1)
            masks.each_with_index do |mask, bi|
              pc_i = starts[bi]
              while mask != 0
                low = mask & -mask
                table[low.bit_length - 1] = pc_i
                mask ^= low
              end
            end
            patch(dispatch_idx, 1, table)
            jumps.each { |j| patch(j, 1, flat(@ops.size)) }
            return self
          end

          jumps = []
          idx = 0
          while idx < count
            last_alt = idx == count - 1
            choice = (emit(CHOICE, nil, nil, nil) unless last_alt)
            return nil unless compile_atom(alts[idx], consume_all)

            unless last_alt
              # The branch matched: drop this CHOICE's backtrack entry
              # (ordered choice commits) before skipping the rest.
              emit(POPBT)
              jumps << emit(JMP, nil, nil, nil)
            end
            patch(choice, 1, flat(@ops.size)) if choice
            idx += 1
          end
          jumps.each { |j| patch(j, 1, flat(@ops.size)) }
          self
        when Parsanol::Atoms::Repetition
          return compile_lazy_standalone(atom, consume_all) if atom.lazy

          compile_repetition(atom, consume_all)
        when Parsanol::Atoms::Named
          return nil unless compile_atom(atom.parslet, consume_all)

          emit(NAME_END, atom.name, nil, nil)
          self
        when Parsanol::Atoms::Entity
          compile_entity(atom, consume_all)
        when Parsanol::Atoms::Lookahead
          compile_lookahead(atom, consume_all)
        when Parsanol::Atoms::TriviaCapture, Parsanol::Atoms::Tokens,
             Parsanol::Atoms::Token
          # Context-channel state the bytecode program has no slot for:
          # captured trivia records into the context channel at match
          # time (parsanol-ruby#152), and the PARG lexer token layer
          # (rs#1105) lexes into the context's TokenTable — the
          # interpreter owns both grammars. Declining here routes
          # program_for to :fallback.
          nil
        when Parsanol::Atoms::Ignored
          inner = atom.wrapped_atom
          return nil if inner.nil?
          return nil unless compile_atom(inner, consume_all)

          emit(DROP)
          self
        when Parsanol::Atoms::Scope
          # Scope only affects capture state; the result tree is the
          # inner atom's tree unchanged. The block is pure DSL evaluated
          # once at compile time. Any Capture/Dynamic inside still fails
          # compilation on its own, so passthrough cannot diverge.
          inner = begin
            atom.block.call
          rescue StandardError
            nil
          end
          return nil if inner.nil?
          return nil unless compile_atom(inner, consume_all)

          self
          # Dynamic, Capture, Cut, Custom, Infix, unknown
        end
      end

      def append_subroutines # rubocop:disable Naming/PredicateMethod -- mutating; returns compile success, not a predicate
        until @pending.empty?
          key, list = @pending.shift
          body = list.first[1]
          flag = key[1]
          sub = @ops.size
          # Register before compiling so recursive references resolve.
          @subs[key] = sub
          return false unless compile_atom(body, flag)

          emit(RET)
          list.each { |entry| patch(entry[0], 1, flat(sub)) } # rubocop:disable Style/HashEachMethods -- Array of [call_idx, body] pairs, not a Hash
        end
        true
      end

      MAX_PROGRAM = 40_000 # instructions; larger grammars fall back

      private

      # Raised mid-emission once the program passes MAX_PROGRAM: abort
      # the build immediately instead of materializing millions of
      # instructions only to discover the overflow in to_program
      # (parsanol-ruby#147: an inline pass on a skip-injected grammar
      # reached 6.3M instructions / 16M with subroutines before the
      # post-hoc check discarded them — minutes of compile time and
      # gigabytes of transient allocations for a program that is
      # thrown away and rebuilt non-inlined anyway).
      class ProgramTooLarge < StandardError; end

      def emit(op, a = nil, b = nil, c = nil) # rubocop:disable Naming/MethodParameterName -- opcode operand slots
        raise ProgramTooLarge if @ops.size > MAX_PROGRAM

        @ops << [op, a, b, c]
        @ops.size - 1
      end

      def patch(idx, slot, value)
        @ops[idx][slot] = value
      end

      # Compiler works in instruction indexes; the executor's pc indexes
      # the flattened array (4 slots per instruction).
      def flat(instr_index)
        instr_index * 4
      end

      # Returns a flat [op, a, b, c, ...] descriptor array when every
      # child compiles to a single-value fused op, else nil.
      def simple_children(parslets, consume_all)
        kids = []
        last = parslets.size - 1
        parslets.each_with_index do |child, idx|
          spine = consume_all && idx == last
          op = simple_child(child, spine)
          return nil if op.nil?

          kids.concat(op)
        end
        kids
      end

      def simple_child(atom, spine)
        case atom
        when Parsanol::Atoms::Str
          bytes = atom.str.unpack("C*")
          [STR, bytes, bytes.size, atom.str.bytesize]
        when Parsanol::Atoms::Re
          [RE, atom.re, byte_table(atom.re), nil]
        when Parsanol::Atoms::Repetition
          min = atom.min
          max = atom.max
          return nil if atom.lazy || max&.zero? || spine

          body = atom.parslet
          if min.zero? && max == 1
            case body
            when Parsanol::Atoms::Re
              [MAYBE_RE, body.re, byte_table(body.re), nil]
            when Parsanol::Atoms::Str
              bytes = body.str.unpack("C*")
              [MAYBE_STR, bytes, bytes.size, body.str.bytesize]
            end
          elsif min >= 1 && max.nil?
            case body
            when Parsanol::Atoms::Re
              [RUN_RE, body.re, byte_table(body.re), min]
            when Parsanol::Atoms::Str
              bytes = body.str.unpack("C*")
              [RUN_STR, bytes, bytes.size, min]
            end
          end
        end
      end

      # Repetition compilation with terminal fusions:
      # * maybe(0,1) of a single terminal -> one MAYBE_* op (no backtrack
      #   entry, no unwind cycle on the empty path)
      # * unbounded-plus of a single terminal (non-spine sites) -> greedy
      #   RUN_* op
      def compile_repetition(atom, consume_all)
        # Any repetition (repeat, maybe, repeat(0)) can re-explore the
        # same rule+position pairs when a later sibling fails; grammars
        # containing one memoize from the first parse instead of waiting
        # for the naive pass to prove the need.
        @backtracking_prone = true
        min = atom.min
        max = atom.max
        return nil if max&.zero?

        body = atom.parslet
        if min.zero? && max == 1 && !consume_all
          case body
          when Parsanol::Atoms::Re
            emit(MAYBE_RE, body.re, byte_table(body.re), nil)
            return self
          when Parsanol::Atoms::Str
            bytes = body.str.unpack("C*")
            emit(MAYBE_STR, bytes, bytes.size, body.str.bytesize)
            return self
          end
        end
        if min >= 1 && max.nil? && !consume_all
          case body
          when Parsanol::Atoms::Re
            emit(RUN_RE, body.re, byte_table(body.re), min)
            return self
          when Parsanol::Atoms::Str
            bytes = body.str.unpack("C*")
            emit(RUN_STR, bytes, bytes.size, min)
            return self
          end
        end

        emit(REP_INIT, min, nil, nil)
        test = emit(REP_TEST, nil, max, nil)
        return nil unless compile_atom(body, false)

        step = emit(REP_STEP, nil, nil, max)
        exit_ = emit(REP_EXIT, atom.result_tag, consume_all ? 1 : 0, nil)
        patch(test, 1, flat(exit_))
        patch(step, 1, flat(test))
        patch(step, 2, flat(exit_))
        self
      end

      # Standalone lazy repetition (parsanol-ruby#641): the minimal match
      # is exactly `min` iterations (no continuation exists outside a
      # Sequence element position).
      def compile_lazy_standalone(atom, consume_all)
        @backtracking_prone = true
        emit(LAZY_EPOCH_BEGIN)
        emit(LAZY_INIT, atom.min, atom.min)
        atom.min.times do
          return nil unless compile_atom(atom.parslet, false)

          emit(LAZY_COUNT)
        end
        emit(LAZY_EXIT, atom.result_tag, consume_all ? 1 : 0, nil)
        emit(LAZY_EPOCH_END)
        self
      end

      # A sequence containing a lazy repetition (parsanol-ruby#641):
      # each lazy element compiles to a minimal-first loop whose CHOICE
      # keeps the continuation reachable for expansion. Body blocks are
      # emitted after the sequence tail and jumped over.
      def compile_lazy_sequence(parslets, consume_all)
        emit(SEQ_BEGIN)
        emit(LAZY_EPOCH_BEGIN)
        last = parslets.size - 1
        bodies = []
        idx = 0
        while idx < parslets.size
          child = parslets[idx]
          spine = Parsanol::Atoms::Repetition.lazy_spine(child)
          if spine
            rep, names = spine
            return nil unless compile_lazy_element(rep, names, consume_all && idx == last, bodies)
          else
            return nil unless compile_atom(child, consume_all && idx == last)
          end
          idx += 1
        end
        emit(SEQ_END)
        emit(LAZY_EPOCH_END)
        skip = emit(JMP, nil)
        bodies.each do |choice_idx, body|
          patch(choice_idx, 1, flat(@ops.size))
          return nil unless compile_atom(body, false)

          emit(LAZY_COUNT)
          emit(JMP, flat(choice_idx))
        end
        patch(skip, 1, flat(@ops.size))
        self
      end

      def compile_lazy_element(rep, names, must_consume, bodies)
        @backtracking_prone = true
        emit(LAZY_INIT, rep.max, rep.min)
        rep.min.times do
          return nil unless compile_atom(rep.parslet, false)

          emit(LAZY_COUNT)
        end
        choice_idx = emit(LAZY_CHOICE, nil)
        emit(LAZY_EXIT, rep.result_tag, must_consume ? 1 : 0, nil)
        names.reverse_each { |name| emit(NAME_END, name) }
        bodies << [choice_idx, rep.parslet]
        true
      end

      def compile_entity(atom, consume_all)
        body = begin
          atom.parslet
        rescue StandardError
          nil
        end
        return nil if body.nil?

        # Leaf entities are transparent: a rule whose body is a single
        # terminal compiles inline, skipping the CALL/RET round trip.
        case body
        when Parsanol::Atoms::Str
          bytes = body.str.unpack("C*")
          emit(STR, bytes, bytes.size, body.str.bytesize)
          return self
        when Parsanol::Atoms::Re
          emit(RE, body.re, byte_table(body.re), nil)
          return self
        end

        # Non-recursive rules inline: the body's ops replace the CALL/RET
        # round trip entirely. A body currently being compiled (directly
        # or indirectly) is recursive and must stay a subroutine.
        # rubocop:disable Lint/HashCompareByIdentity -- object_id keys; would otherwise pin every atom alive
        if @inline && !(@compiling ||= {})[body.object_id]
          @compiling[body.object_id] = true
          # rubocop:enable Lint/HashCompareByIdentity
          result = compile_atom(body, consume_all)
          @compiling.delete(body.object_id)
          return result if result

          return nil
        end

        key = [body.object_id, consume_all]
        sub = @subs[key]
        if sub.is_a?(Integer)
          emit(CALL, flat(sub), nil, nil)
        else
          call_idx = emit(CALL, nil, nil, nil)
          (@pending[key] ||= []) << [call_idx, body]
          @subs[key] = :pending if sub.nil?
        end
        self
      end

      def compile_lookahead(atom, consume_all)
        positive = atom.positive
        bound = atom.bound_parslet
        return nil if bound.nil?

        entry = emit(positive ? LOOK_POS : LOOK_NEG, nil, nil, nil)
        return nil unless compile_atom(bound, consume_all)

        emit(positive ? LOOK_POS_END : LOOK_NEG_END)
        patch(entry, 1, flat(@ops.size)) # continuation for K_NEG entries
        self
      end

      # 256-entry table: "regex matches a prefix consisting of exactly this
      # ASCII byte" — only when the regex is provably a single-char class.
      # Memoized per regex object: a Re atom shared across a grammar graph
      # was probed once per instruction site and per lead-byte analysis
      # (ruby#783). The table is frozen — it is embedded in instructions
      # and may be shared.
      def byte_table(re) # rubocop:disable Naming/MethodParameterName
        entry = byte_table_entry(re)
        entry && entry[0]
      end

      # The same table as the bit mask the lead-byte analysis works in.
      def byte_mask(re) # rubocop:disable Naming/MethodParameterName
        entry = byte_table_entry(re)
        entry && entry[1]
      end

      def byte_table_entry(re) # rubocop:disable Naming/MethodParameterName
        cached = @byte_tables[re]
        return cached if cached || @byte_tables.key?(re)

        table = compute_byte_table(re)
        entry = table.nil? ? nil : [table.freeze, mask_of(table)].freeze
        @byte_tables[re] = entry
        entry
      end

      # Bits set for each true slot of a 256-entry boolean table.
      def mask_of(table)
        mask = 0
        table.each_with_index { |v, b| mask |= (1 << b) if v }
        mask
      end

      def compute_byte_table(re) # rubocop:disable Naming/MethodParameterName
        return nil unless SINGLE_CLASS_RE.match?(re.source)
        return nil if re.match?("") # can match empty -> not byte-local

        table = Array.new(256, false)
        (1..127).each do |b|
          table[b] = true if re.match?(b.chr)
        end
        table
      end
    end

    # One execution of a compiled program over one input string.
    # When a parse succeeds but consumed a large fraction of the step
    # budget, the grammar backtracks heavily and the tree interpreter
    # (with its adaptive memoization) is the better engine; #run reports
    # this via :heavy so Base#parse can skip the VM for the grammar.
    class Executor
      def initialize(program, input, consume_all, memoize: false,
                     trace_destination: nil)
        @ops = program
        @input = input
        @consume_all = consume_all
        @memoize = memoize
        # C5 --trace: an explicit destination (an IO) collects one line
        # per dispatch step, flushed when the run ends. Unset keeps the
        # hot path allocation-free; VM_TRACE keeps its legacy raw
        # [pc, pos] tail behavior.
        @trace_destination = trace_destination
      end

      # The RE match's [span length, byte advance], both in BYTES: the
      # interpreter's packed value spans are byte-based (STR packs the
      # literal's byte length; ANY and the RUN ops pack the char's
      # UTF-8 byte width; materialize byteslices the span), so the RE
      # span must count bytes too. Single-class patterns match one
      # character (its byte width); multi-character patterns (%i
      # literals reach RE with no byte table) consume their full
      # length (ruby#357: advancing one character skipped the
      # pattern's remainder and let the parse re-match inside it).
      def re_match_width(scanner, input, pos, table, pattern)
        if table
          w = CHAR_WIDTH[input.byteslice(pos, 1).bytes[0]]
          w = char_width_slow(input, pos) if w.zero?
          [w, w]
        else
          len = scanner.skip(pattern)
          [len, len]
        end
      end

      # An RE instruction's match at pos: [matched?, span length, byte
      # advance], both lengths in BYTES (see #re_match_width: the
      # interpreter's spans are byte-based; a character count here
      # truncated every slice containing a multibyte character —
      # ruby#407: "Class[éin]" lost é's second continuation byte
      # because the span stored the run's char count and materialize
      # bytesliced it). Single-class patterns match one character;
      # multi-character patterns (%i literals reach RE with no byte
      # table) consume their FULL length (ruby#357: advancing one
      # character skipped the pattern's remainder and let the parse
      # re-match inside it).
      def re_scan(scanner, input, pos, table, pattern)
        b = table && input.getbyte(pos)
        matched =
          if b && b < 128
            table[b]
          elsif pos < input.length
            (scanner.pos = pos) && scanner.match?(pattern)
          else
            false
          end
        return [false, 0, 0] unless matched

        if b && b < 128
          w = CHAR_WIDTH[b]
          w = char_width_slow(input, pos) if w.zero?
          [true, w, w]
        else
          len = scanner.skip(pattern)
          [true, len, len]
        end
      end

      def execute # rubocop:disable Metrics/MethodLength, Metrics/BlockLength, Metrics/BlockNesting -- single dispatch loop; hot path
        ops = @ops
        input = @input
        # Dedicated FAIL landing instruction appended after HALT and the
        # subroutines: `pc = fail_pc` dispatches straight into when-FAIL
        # on the next cycle, no sentinel comparison per step.
        fail_pc = ops.size - 4
        bytes = input.unpack("C*")
        # Regexp#match?(str, pos) searches FORWARD from pos (unanchored);
        # StringScanner#match? is position-anchored, matching the
        # interpreter's Source#matches? semantics exactly.
        scanner = StringScanner.new(input)
        n = bytes.size
        # The memoized pass is polynomial (bounded by distinct rule ×
        # position pairs); give it room proportional to grammar + input so
        # packrat coverage of failing inputs isn't cut short.
        budget = if @memoize
                   (MEMO_BUDGET_CELLS_FACTOR * ops.size) +
                     (MEMO_BUDGET_FACTOR * n) + STEP_BUDGET_FIXED
                 else
                   (STEP_BUDGET_FACTOR * n) + STEP_BUDGET_FIXED
                 end
        steps = 0
        wall_deadline = if @memoize
                          Process.clock_gettime(Process::CLOCK_MONOTONIC) + MEMO_WALL_BUDGET_SECONDS
                        end

        pc = 0
        pos = 0
        rstack = []
        bt = []
        frames = []
        calls = []

        memo = @memoize ? {} : nil
        memo_stack = []
        trace = if @trace_destination
                  []
                else
                  (ENV["VM_TRACE"] ? [] : nil)
                end
        trace_destination = @trace_destination

        # rubocop:disable Metrics/BlockLength -- the dispatch loop IS execute
        loop do
          steps += 1
          # Checked every 1024 steps: a monotonic clock read per
          # millisecond of ordinary work costs nothing measurable.
          if wall_deadline && steps.nobits?(0x3FF) &&
              Process.clock_gettime(Process::CLOCK_MONOTONIC) > wall_deadline
            return BUDGET
          end

          if steps > budget
            if trace
              warn "BUDGET at steps=#{steps} pc=#{pc} pos=#{pos} rstack=#{rstack.size} bt=#{bt.size} calls=#{calls.size}"
              warn "trace tail: #{trace.last(30).inspect}"
            end
            return BUDGET
          end
          if trace
            if trace_destination
              op = OP_NAMES.fetch(ops[pc], "op#{ops[pc]}")
              trace_destination.puts format("pc=%-4d pos=%-6d %s", pc, pos, op)
            else
              trace << [pc, pos]
            end
          end

          case ops[pc]
          when FAIL
            pc, pos = unwind(bt, rstack, frames, calls, memo, memo_stack)
            return [false, nil] if pc == :fail
            return BAIL if pc == :bail

          when STR
            lit = ops[pc + 1]
            ln = ops[pc + 2]
            i = 0
            matched = true
            while i < ln
              if bytes[pos + i] != lit[i]
                matched = false
                break
              end
              i += 1
            end
            if matched
              rstack << ((pos << 20) | ln)
              pos += ops[pc + 3]
              pc += 4
            else
              pc = fail_pc
            end
          when RE
            table = ops[pc + 2]
            matched, w, advance = re_scan(scanner, input, pos, table, ops[pc + 1])
            if matched
              rstack << ((pos << 20) | w)
              pos += advance
              pc += 4
            else
              pc = fail_pc
            end
          when ANY
            if pos < n
              w = CHAR_WIDTH[bytes[pos]]
              w = char_width_slow(input, pos) if w.zero?
              rstack << ((pos << 20) | w)
              pos += w
              pc += 4
            else
              pc = fail_pc
            end
          when SEQ_BEGIN
            rstack << SEQ_MARK
            pc += 4
          when SEQ_END
            # Pop pushes in reverse; append and single reverse (O(n), no
            # per-element unshift).
            values = []
            guard = rstack.size
            ok_seq = false
            while guard.positive?
              v = rstack.pop
              guard -= 1
              if v == SEQ_MARK
                ok_seq = true
                break
              end
              values << v
            end
            return [false, nil] unless ok_seq

            values << :sequence
            values.reverse!
            rstack << values
            pc += 4
          when CHOICE
            bt << ops[pc + 1] << pos << rstack.size << frames.size << calls.size << K_ALT
            pc += 4
          when POPBT
            bt.pop(BT_STRIDE)
            pc += 4
          when JMP
            pc = ops[pc + 1]
          when NAME_END
            rstack << VM::NamedValue.new(ops[pc + 1], rstack.pop)
            pc += 4
          when CALL
            sub = ops[pc + 1]
            if memo
              table = (memo[sub] ||= {})
              hit = table[pos]
              if hit
                if hit.equal?(PENDING) || hit.equal?(:fail)
                  # :fail — the body already failed at this position;
                  # replay the failure without re-running it.
                  # PENDING — re-entry at the same rule+position (left
                  # recursion); the interpreter loops forever here, so
                  # failing this path keeps the VM bounded.
                  pc = fail_pc
                  next
                end
                # Memo hit: replay the subroutine's stack effect without
                # executing it. Values are immutable (packed spans,
                # NamedValue, frozen-shape Arrays), so sharing is safe.
                rstack.concat(hit[1])
                pos = hit[0]
                pc += 4
                next
              end

              table[pos] = PENDING
              # Lockstep with calls: unwind rolls both back by clen.
              memo_stack << sub << pos << rstack.size
            end
            calls << (pc + 4)
            pc = sub
          when RET
            pc = calls.pop
            return BAIL if pc.nil?

            if memo
              mlen = memo_stack.pop
              mpos = memo_stack.pop
              msub = memo_stack.pop
              memo[msub][mpos] = [pos, rstack[mlen..]]
            end
          when LOOK_POS
            bt << ops[pc + 1] << pos << rstack.size << frames.size << calls.size << K_LOOK_FAIL
            pc += 4
          when LOOK_POS_END
            # Body matched: restore entry's saved pos, drop entry and the
            # body's value, push nil like Lookahead#try.
            pos = bt[-BT_STRIDE + 1]
            bt.pop(BT_STRIDE)
            rstack.pop
            rstack << nil
            pc += 4
          when LOOK_NEG
            bt << ops[pc + 1] << pos << rstack.size << frames.size << calls.size << K_NEG
            pc += 4
          when LOOK_NEG_END
            # Body matched: negative lookahead fails. Drop entry + body
            # values, then propagate failure outward.
            rlen = bt[-BT_STRIDE + 2]
            rstack.slice!(rlen..) if rstack.size > rlen
            bt.pop(BT_STRIDE)
            pc = fail_pc
          when DROP
            rstack.pop
            rstack << nil
            pc += 4
          when REP_INIT
            frames << 0 << pos << rstack.size << ops[pc + 1] # count,end,rbase,min
            pc += 4
          when REP_TEST
            cbase = frames.size - FRAME_STRIDE
            count = frames[cbase]
            return BAIL if count.nil?

            max = ops[pc + 2]
            if max && count >= max
              pc = ops[pc + 1] # exit
            else
              bt << ops[pc + 1] << frames[cbase + 1] << rstack.size << cbase << calls.size << K_REP
              pc += 4 # body
            end
          when REP_STEP
            bt.pop(BT_STRIDE)
            cbase = frames.size - FRAME_STRIDE
            count = frames[cbase]
            return BAIL if count.nil?

            old_end = frames[cbase + 1]
            count += 1
            frames[cbase] = count
            frames[cbase + 1] = pos
            max = ops[pc + 3]
            pc = if max && count >= max
                   ops[pc + 2] # exit
                 elsif pos == old_end
                   # Zero-width body match: count it, stop iterating.
                   # Mirrors Repetition#try_general: success with the
                   # prefix when min is met, failure of the repetition
                   # otherwise.
                   if count >= frames[cbase + 3]
                     ops[pc + 2] # exit
                   else
                     frames.slice!(cbase..)
                     fail_pc
                   end
                 else
                   ops[pc + 1] # test
                 end
          when REP_EXIT
            cbase = frames.size - FRAME_STRIDE
            return BAIL if frames[cbase].nil?

            if ops[pc + 2] == 1 && pos != n
              frames.slice!(cbase..)
              pc = fail_pc
            else
              rbase = frames[cbase + 2]
              values = rstack.pop(rstack.size - rbase)
              values.unshift(ops[pc + 1])
              rstack << values
              frames.slice!(cbase..)
              pc += 4
            end
          when BYTE_DISPATCH
            table = ops[pc + 1]
            b = pos < n ? bytes[pos] : -1
            target = b == -1 ? -1 : table[b]
            pc = target >= 0 ? target : fail_pc
          when SEQ_SIMPLE
            kids = ops[pc + 1]
            kn = kids.size
            values = [:sequence]
            ki = 0
            failed = false
            while ki < kn
              kop = kids[ki]
              ka = kids[ki + 1]
              kb = kids[ki + 2]
              kc = kids[ki + 3]
              case kop
              when RE
                matched, w, advance = re_scan(scanner, input, pos, kb, ka)
                if matched
                  values << ((pos << 20) | w)
                  pos += advance
                else
                  failed = true
                end
              when STR
                i = 0
                ln = kb
                m = true
                while i < ln
                  if bytes[pos + i] != ka[i] # rubocop:disable Metrics/BlockNesting -- fused byte-compare loop
                    m = false
                    break
                  end
                  i += 1
                end
                if m
                  values << ((pos << 20) | ln)
                  pos += kc
                else
                  failed = true
                end
              when MAYBE_RE
                b = bytes[pos]
                m = if kb && b && b < 128
                      kb[b]
                    elsif pos < n
                      (scanner.pos = pos) && scanner.match?(ka)
                    else
                      false
                    end
                if m
                  w = CHAR_WIDTH[b]
                  w = char_width_slow(input, pos) if w.zero?
                  values << [:maybe, (pos << 20) | w]
                  pos += w
                else
                  values << [:maybe]
                end
              when MAYBE_STR
                i = 0
                ln = kb
                m = true
                while i < ln
                  if bytes[pos + i] != ka[i] # rubocop:disable Metrics/BlockNesting -- fused byte-compare loop
                    m = false
                    break
                  end
                  i += 1
                end
                if m
                  values << [:maybe, (pos << 20) | ln]
                  pos += kc
                else
                  values << [:maybe]
                end
              when RUN_RE
                elem_start = pos
                count = 0
                loop do
                  b = bytes[pos]
                  m = if kb && b && b < 128
                        kb[b]
                      elsif pos < n
                        (scanner.pos = pos) && scanner.match?(ka)
                      else
                        false
                      end
                  break unless m

                  count += 1
                  w = CHAR_WIDTH[b]
                  w = char_width_slow(input, pos) if w.zero?
                  values << ((pos << 20) | w)
                  pos += w
                end
                if count < kc
                  pos = elem_start
                  failed = true
                end
              when RUN_STR
                elem_start = pos
                count = 0
                loop do
                  i = 0
                  ln = kb
                  m = true
                  while i < ln
                    if bytes[pos + i] != ka[i] # rubocop:disable Metrics/BlockNesting -- fused byte-compare loop
                      m = false
                      break
                    end
                    i += 1
                  end
                  break unless m

                  count += 1
                  values << ((pos << 20) | ln)
                  pos += ln
                end
                if count < kc
                  pos = elem_start
                  failed = true
                end
              end
              break if failed

              ki += 4
            end
            if failed
              pc = fail_pc
            else
              rstack << values
              pc += 4
            end
          when MAYBE_RE
            b = bytes[pos]
            matched =
              if (table = ops[pc + 2]) && b && b < 128
                table[b]
              elsif pos < n
                (scanner.pos = pos) && scanner.match?(ops[pc + 1])
              else
                false
              end
            if matched
              w = CHAR_WIDTH[b]
              w = char_width_slow(input, pos) if w.zero?
              rstack << [:maybe, (pos << 20) | w]
              pos += w
            else
              rstack << [:maybe]
            end
            pc += 4
          when MAYBE_STR
            lit = ops[pc + 1]
            ln = ops[pc + 2]
            i = 0
            matched = true
            while i < ln
              if bytes[pos + i] != lit[i]
                matched = false
                break
              end
              i += 1
            end
            if matched
              rstack << [:maybe, (pos << 20) | ln]
              pos += ops[pc + 3]
            else
              rstack << [:maybe]
            end
            pc += 4
          when RUN_RE
            re = ops[pc + 1]
            table = ops[pc + 2]
            min = ops[pc + 3]
            values = [:repetition]
            loop do
              b = bytes[pos]
              m = if table && b && b < 128
                    table[b]
                  elsif pos < n
                    (scanner.pos = pos) && scanner.match?(re)
                  else
                    false
                  end
              break unless m

              w = CHAR_WIDTH[b]
              w = char_width_slow(input, pos) if w.zero?
              values << ((pos << 20) | w)
              pos += w
            end
            if min && values.size - 1 < min
              pc = fail_pc
            else
              rstack << values
              pc += 4
            end
          when RUN_STR
            lit = ops[pc + 1]
            ln = ops[pc + 2]
            min = ops[pc + 3]
            values = [:repetition]
            loop do
              i = 0
              matched = true
              while i < ln
                if bytes[pos + i] != lit[i]
                  matched = false
                  break
                end
                i += 1
              end
              break unless matched

              values << ((pos << 20) | ln)
              pos += ln
            end
            if min && values.size - 1 < min
              pc = fail_pc
            else
              rstack << values
              pc += 4
            end
          when LAZY_INIT
            frames << [] << pos << ops[pc + 1] << ops[pc + 2]
            pc += 4
          when LAZY_CHOICE
            cbase = frames.size - FRAME_STRIDE
            values = frames[cbase]
            cap = frames[cbase + 2]
            if cap != -1 && !(cap && values.size >= cap)
              bt << ops[pc + 1] << pos << rstack.size << frames.size << calls.size << K_ALT
            end
            pc += 4
          when LAZY_COUNT
            cbase = frames.size - FRAME_STRIDE
            values = frames[cbase]
            old_end = frames[cbase + 1]
            values << rstack.pop
            if pos == old_end
              frames[cbase + 2] = -1
              pc = values.size < frames[cbase + 3] ? fail_pc : pc + 4
            else
              frames[cbase + 1] = pos
              pc += 4
            end
          when LAZY_EXIT
            cbase = frames.size - FRAME_STRIDE
            if ops[pc + 2] == 1 && pos != n
              pc = fail_pc
            else
              values = frames[cbase]
              out = Array.new(values.size + 1)
              out[0] = ops[pc + 1]
              i = 1
              values.each do |v|
                out[i] = v
                i += 1
              end
              rstack << out
              pc += 4
            end
          when LAZY_EPOCH_BEGIN
            bt << 0 << 0 << rstack.size << frames.size << calls.size << K_EPOCH
            pc += 4
          when LAZY_EPOCH_END
            until bt.empty?
              kind = bt[-1]
              break unless [K_ALT, K_EPOCH].include?(kind)

              cbase_epoch = bt[-3]
              bt.pop(BT_STRIDE)
              if kind == K_EPOCH
                frames.slice!(cbase_epoch..) if frames.size > cbase_epoch
                break
              end
            end
            pc += 4
          when HALT
            if @consume_all && pos != n
              pc = fail_pc
              next
            end
            value = VM.materialize(rstack[0], input)
            # More than ~100 steps per input byte means heavy
            # backtracking; the memoizing interpreter wins there.
            if @memoize
              return [true, value]
            end

            return steps > (n << 9) + 1000 ? [:heavy, value] : [true, value]
          else
            return BAIL
          end
          # rubocop:enable Metrics/BlockLength
        end
      end

      private

      # Unwind one backtrack entry. Returns [pc, pos] or :fail. Repetition
      # entries with count >= min complete their tagged array and jump to
      # the exit continuation with the last iteration end position.
      def unwind(bt, rstack, frames, calls, memo, memo_stack) # rubocop:disable Naming/MethodParameterName -- stack register names
        return :fail if bt.empty?

        # Everything above this entry belongs to constructs being
        # abandoned by the jump (inner alternatives, repetitions, or
        # subroutine state); discard it along with the entry itself.
        blen = bt.size - BT_STRIDE
        if ENV["VM_TRACE"]
          warn "  UNWIND bt=#{bt.each_slice(6).map { |e| "[#{e[0]},#{e[1]},#{e[2]},#{e[3]},#{e[4]},#{e[5]}" }.join(' ')}"
        end
        kind = bt.pop
        clen = bt.pop
        cbase = bt.pop
        rlen = bt.pop
        epos = bt.pop
        epc = bt.pop
        bt.slice!(blen..) if bt.size > blen

        rstack.slice!(rlen..) if rstack.size > rlen
        calls.slice!(clen..) if calls.size > clen
        if memo
          # memo_stack carries three slots per live call, so the frames of
          # every call abandoned by this unwind are the tail above 3*clen.
          # Every abandoned frame is a call whose body failed — cache that
          # failure too (full packrat memoization), so later explorations
          # that reach the same rule+position fail immediately instead of
          # re-running the body. Grammar inputs that don't parse explore
          # every alternative; without failure entries those explorations
          # repeat exponentially and blow the step budget.
          floor = clen * 3
          while memo_stack.size > floor
            memo_stack.pop
            mpos = memo_stack.pop
            msub = memo_stack.pop
            table = memo[msub]
            table[mpos] = :fail if table
          end
        end

        case kind
        when K_ALT
          frames.slice!(cbase..) if frames.size > cbase
          [epc, epos]
        when K_REP
          count = frames[cbase]
          min = frames[cbase + 3]
          if count.nil? || min.nil?
            return :bail
          end

          if count >= min
            # Repetition succeeds with the completed prefix.
            rbase = frames[cbase + 2]
            end_pos = frames[cbase + 1]
            tag = @ops[epc + 1]
            check_full = @ops[epc + 2]
            if check_full == 1 && end_pos != @input.bytesize
              frames.slice!(cbase..)
              unwind(bt, rstack, frames, calls, memo, memo_stack)
            else
              values = rstack.pop(rstack.size - rbase)
              values.unshift(tag)
              rstack << values
              frames.slice!(cbase..)
              [epc + 4, end_pos]
            end
          else
            frames.slice!(cbase..)
            unwind(bt, rstack, frames, calls, memo, memo_stack)
          end
        when K_LOOK_FAIL, K_EPOCH
          # Lookahead body failed, or a lazy-sequence epoch marker
          # (parsanol-ruby#641): drop frames and keep unwinding.
          frames.slice!(cbase..) if frames.size > cbase
          unwind(bt, rstack, frames, calls, memo, memo_stack)
        when K_NEG
          # Negative lookahead body failed -> lookahead succeeds.
          frames.slice!(cbase..) if frames.size > cbase
          rstack << nil
          [epc, epos]
        end
      end

      def char_width_slow(input, pos)
        w = CHAR_WIDTH[input.getbyte(pos)]
        w.zero? ? 1 : w
      end
    end
  end
end
