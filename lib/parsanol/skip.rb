# frozen_string_literal: true

module Parsanol
  # Skip-rule trivia injection for Ruby-DSL grammars (the PARG surface
  # compiles the same semantics into artifacts; see
  # Parsanol::PARG::Compiler#inject_skip_trivia). A parser declares
  # `skip :trivia`; the resolved rule's atom becomes the injected
  # optional trivia wrapper before every terminal of every rule body,
  # with the declaration's transitive closure exempt (the skip atom
  # must not contain itself).
  module Skip
    # +skip_rule_name+ resolves against the parser instance's rule
    # methods. Returns [injected_root, skip_atom] with the wrapper
    # built and the lint applied, or raises GrammarError for a
    # nullable skip.
    #
    # +captures+ (parsanol-ruby#180) maps capturer rule names to kind
    # labels (`skip :trivia, capture: { line_comment: :line }`); the
    # injected wrapper becomes a TriviaCapture whose units matching a
    # capturer's leading literal attach to the next Named capture
    # under `comments:` — the PARG `skip = trivia capture: comments`
    # shape. Whitespace-shaped units never record.
    #
    # +exempt+ (parsanol-ruby#195) lists rule names whose bodies build
    # WITHOUT injection — the DSL mirror of the PARG compiler's
    # skip_exempt_names closure. Grammars that manage part of their
    # trivia explicitly (expressir's remark rules) must not have
    # wrappers inside those bodies: the wrapper would consume text the
    # rule itself captures (a remark's own spaces) and record it as
    # pending trivia, corrupting the value and double-representing it.
    def self.inject(parser_instance, root_atom, skip_rule_name, captures: nil,
                    whitespace: nil, exempt: nil)
      skip_atom = parser_instance.__send__(skip_rule_name)
      skip_atom = skip_atom.parslet while skip_atom.is_a?(Atoms::Entity)

      if VM::Compiler.new.nullable?(skip_atom)
        raise GrammarError,
              "skip rule must be non-nullable: a skip that can match " \
              "empty loops forever at injection points"
      end

      markers = capturer_markers(parser_instance, captures)
      whitespace_kind = whitespace&.to_sym
      exempt_names = Set.new(exempt.nil? ? [] : exempt.map(&:to_s))
      exempt_names.merge(closure_names(skip_atom))
      injector = Injector.new(skip_atom, markers, whitespace_kind, exempt_names)
      [injector.inject(root_atom, entry: true), skip_atom]
    end

    # The skip rule's transitive rule-reference closure (parsanol-ruby#195
    # follow-up): those rule bodies build without injection — the same
    # exemption the PARG compiler applies to its skip declaration's
    # closure. The docstring promised this; the code exempted only the
    # skip atom itself. Rules the grammar manages explicitly stay
    # declarable through +exempt:+ (their names merge with these).
    def self.closure_names(skip_atom)
      names = Set.new
      seen = {}.compare_by_identity
      queue = [skip_atom]
      until queue.empty?
        node = queue.shift
        next if node.nil? || seen.key?(node)

        seen[node] = true
        case node
        when Atoms::Entity
          names << node.rule_name.to_s
          begin
            queue << node.parslet
          rescue StandardError
            nil
          end
        else
          queue.concat(node.parslets) if node.respond_to?(:parslets)
          queue.concat(node.alternatives) if node.respond_to?(:alternatives)
          queue << node.parslet if node.respond_to?(:parslet)
          queue << node.bound_parslet if node.respond_to?(:bound_parslet)
          queue << node.wrapped_atom if node.respond_to?(:wrapped_atom)
        end
      end
      names
    end

    # Derives each capturer's leading literal (the leftmost Str the
    # rule can start with) and keys the marker table by it — the same
    # derivation the PARG compiler applies to its skip declaration. A
    # declared capturer without a derivable, non-blank literal is a
    # declaration error: its units could never be told apart from
    # whitespace-shaped trivia and it would silently record nothing.
    def self.capturer_markers(parser_instance, captures)
      return nil if captures.nil? || captures.empty?

      captures.each_with_object({}) do |(rule_name, kind), markers|
        atom = parser_instance.__send__(rule_name)
        atom = atom.parslet while atom.is_a?(Atoms::Entity)
        literal = leading_literal(atom)
        if literal.nil? || literal.strip.empty?
          raise GrammarError,
                "skip capturer #{rule_name.inspect} has no leading " \
                "literal: its units cannot be told apart from " \
                "whitespace-shaped trivia"
        end
        markers[literal] = kind || rule_name
      end
    end

    # The leftmost literal the atom can start with, or nil when the
    # shape is not literal-led (alternatives with disagreeing
    # branches, regexes, lookaheads).
    def self.leading_literal(atom)
      case atom
      when Atoms::Str then atom.str
      when Atoms::Sequence
        atom.parslets.each do |child|
          literal = leading_literal(child)
          return literal if literal
        end
        nil
      when Atoms::Alternative
        first = nil
        atom.alternatives.each do |branch|
          literal = leading_literal(branch)
          return nil if literal.nil? || (first && literal != first)

          first ||= literal
        end
        first
      when Atoms::Repetition
        atom.min&.positive? ? leading_literal(atom.parslet) : nil
      when Atoms::Named, Atoms::Capture, Atoms::Ignored, Atoms::Trivia
        leading_literal(atom.parslet)
      end
    end

    # The injection walk. Mirrors the PARG compiler's semantics:
    # sequences interleave the wrapper before every child, alternatives
    # and repetitions descend, named captures descend (spans stay
    # clean — the wrapper is Trivia: Ignored + diagnostics
    # transparency), bare terminals gain a leading wrapper, and the
    # entry root takes leading and trailing wrappers.
    # The walk is a pure function of the atom subtree, so results are
    # memoized: dense cross-referencing grammars (expressir's ~250
    # rules) revisit shared subtrees once per referencing path, which
    # made the path-scoped visited-set exponential — a 25-rule
    # Fibonacci-shaped grammar took 6.2s to build (parsanol-ruby#180
    # side observation). In-progress atoms mark a cycle re-entry and
    # return raw, exactly as the path-scoped set did.
    class Injector
      def initialize(skip_atom, markers = nil, whitespace_kind = nil, exempt_names = nil)
        @skip_atom = skip_atom
        @markers = markers
        @whitespace_kind = whitespace_kind
        @exempt_names = exempt_names
        @wrapper_ids = {}.compare_by_identity
        # Results keyed per injection context: the same shared atom
        # can be reached both inside and outside repetition interiors,
        # and the refinement injects differently there. The :exempt
        # context (lookahead interiors, ruby#192) suppresses injection
        # everywhere, rule references included.
        @memo = { true => {}.compare_by_identity, false => {}.compare_by_identity,
                  exempt: {}.compare_by_identity }
        @in_progress = { true => {}.compare_by_identity, false => {}.compare_by_identity,
                         exempt: {}.compare_by_identity }
      end

      def inject(atom, entry: false)
        injected = walk(atom, false)
        return injected unless entry

        Atoms::Sequence.new(maybe, injected, maybe)
      end

      private

      def maybe
        @maybe ||= begin
          inner = Atoms::Repetition.new(@skip_atom, 0, 1)
          wrapper =
            if @markers || @whitespace_kind
              Atoms::TriviaCapture.new(inner, @markers,
                                       whitespace_kind: @whitespace_kind)
            else
              Atoms::Trivia.new(inner)
            end
          @wrapper_ids[wrapper] = true
          wrapper
        end
      end

      def wrapper?(atom)
        @wrapper_ids.key?(atom)
      end

      # +rep_interior+: the d54a29e refinement (PARG's owner-set
      # semantics, now aligned for the DSL): no injection inside
      # repetition interiors except through rule references — their
      # bodies are fresh injection scopes. Wrapping char-level
      # terminals inside a repetition consumes trivia within the
      # ENCLOSING capture's scope and mis-attaches recorded units when
      # the iteration fails.
      def walk(atom, mode)
        cached = @memo[mode][atom]
        return cached if cached
        return atom if @in_progress[mode].key?(atom)
        return atom if atom.equal?(@skip_atom)

        @in_progress[mode][atom] = true
        injected =
          case atom
          when Atoms::Sequence
            out = []
            atom.parslets.each do |child|
              walked = walk(child, mode)
              # parsanol-ruby#192: no wrapper directly before a
              # lookahead — a lookahead's contract is the raw next
              # character, and an injected separator between a
              # keyword and its boundary check makes the check
              # examine the wrong character.
              unless mode || wrapper?(walked) || walked.is_a?(Atoms::Trivia) ||
                  walked.is_a?(Atoms::Lookahead)
                out << maybe
              end
              out << walked
            end
            out.length == 1 ? out.first : Atoms::Sequence.new(*out)
          when Atoms::Alternative
            Atoms::Alternative.new(*atom.alternatives.map { |a| walk(a, mode) })
          when Atoms::Repetition
            if wrapper?(atom)
              atom
            else
              Atoms::Repetition.new(walk(atom.parslet, true), atom.min, atom.max,
                                    atom.result_tag, lazy: atom.lazy)
            end
          when Atoms::Named
            Atoms::Named.new(walk(atom.parslet, mode), atom.name)
          when Atoms::Lookahead
            # parsanol-ruby#192: a lookahead's contract is the RAW
            # text ahead — no injection inside, rule references
            # included (an injected separator between a keyword and
            # its boundary check makes the check examine the wrong
            # character).
            Atoms::Lookahead.new(walk(atom.bound_parslet, :exempt), atom.positive)
          when Atoms::Ignored
            Atoms::Ignored.new(walk(atom.wrapped_atom, mode))
          when Atoms::Entity
            # parsanol-ruby#195: exempt rules build without injection —
            # the reference returns untouched, its body never walked.
            # A wrapper inside a rule that explicitly manages trivia
            # consumes text the rule itself captures.
            if @exempt_names&.include?(atom.rule_name.to_s)
              atom
            else
              inject_entity(atom, mode)
            end
          when Atoms::Str, Atoms::Re
            mode ? atom : Atoms::Sequence.new(maybe, atom)
          else
            atom
          end
        @in_progress[mode].delete(atom)
        @memo[mode][atom] = injected
        injected
      end

      # Rule bodies own their injection when the grammar declares
      # skip on every rule (PARG); in the DSL surface the root tree
      # is walked once, so the resolved body is injected as a fresh
      # injection scope (even inside a repetition interior — the
      # d54a29e exception is for rule-reference children). The
      # reference itself stays an Entity pointing at the injected
      # body: inlining the body into every referencing site makes
      # every rendered string (to_s, and failure messages built
      # from inspect) expand the grammar exponentially on
      # cross-referencing grammars — one failing Sequence rendered
      # a multi-gigabyte message (parsanol-ruby#190).
      def inject_entity(atom, mode)
        body = walk(atom.parslet, mode == :exempt ? :exempt : false)
        if body.is_a?(Atoms::Lookahead)
          # A whole-body lookahead keeps its #192 boundary visible
          # to enclosing sequences (no wrapper before it).
          body
        else
          ref = Atoms::Entity.new(atom.rule_name) { body }
          ref.label = atom.label if atom.label
          ref
        end
      rescue StandardError
        atom
      end
    end
  end
end
