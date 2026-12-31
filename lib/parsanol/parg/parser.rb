# frozen_string_literal: true

module Parsanol
  module PARG
    # Recursive-descent parser for PARG source text.
    #
    #   grammar PubidIso version "1.2.0" {
    #     digit = %x30-39
    #     year  = 4digit
    #     root  = %i"iso" [dash number as part]
    #   }
    #
    # Keywords: grammar version as alt from_table column bindings
    #           preprocess entry table_lookup ignore_case
    # Sections: tables { ... } declares inline tables (rows embedded in
    # the compiled artifact).
    class Parser
      PATH_CONTINUATION = [".", "["].freeze
      CARD_CONTINUATION = [".", "*"].freeze

      IN_BLOCK_SECTIONS = %w[entry bindings preprocess test].freeze

      # The header's edition spellings: the bare number is canonical
      # (Rust's Cargo.toml model); the quoted form stays accepted as an
      # alias. Edition 1 was removed — grammars declaring it fail with
      # the fix named.
      EDITIONS = {
        "2" => "v2", "v2" => "v2"
      }.freeze

      STATE_KEYWORDS = %w[custom state].freeze
      KEYWORDS = %w[grammar as alt from_table column ignore_case bindings render derive
                    preprocess entry table_lookup custom state set switch
                    push pop peek shift inc dec count
                    skip until atomic capture].freeze
      # The lexer command spellings of the `tokens` block (rs#1105).
      TOKEN_COMMANDS = {
        "skip" => :skip, "more" => :more, "popMode" => :pop_mode,
        "mode" => :mode, "pushMode" => :push_mode,
        "type" => :type, "channel" => :channel
      }.freeze
      ARGUMENTLESS_TOKEN_COMMANDS = %i[skip more pop_mode].freeze

      def initialize(text)
        @tokens = Lexer.new(text).tokens
        @pos = 0
        @source_text = text
        @brace_depth = 0
        @in_token_rule_body = false
      end

      def parse
        document = Document.new
        document.source = @source_text
        @document = document
        skip_newlines
        until eof?
          take_doc_comments
          break if eof?

          section = expect(:ident)
          case section.value
          when "use" then document.uses << ident.value
          when "grammar" then parse_grammar(document)
          when "entry" then parse_entry(document)
          when "bindings" then parse_bindings(document)
          when "preprocess" then parse_preprocess(document)
          when "render" then parse_render(document)
          when "derive" then parse_derive(document)
          when "test" then parse_test(document)
          when "tables" then parse_tables(document)
          else
            expected = %w[grammar entry bindings preprocess render derive test use tables]
            raise ParseError.new(
              "expected a section (#{expected.join('/')}), " \
              "got #{section.value.inspect} at offset #{section.offset}",
              section.offset,
              expected: expected,
            )
          end
          skip_newlines
        end
        document.validate!
        document.own_entries = document.entries.keys
        document
      end

      EXPRESSION_EXPECTED = %w[literal character-class group rule-reference].freeze

      private

      def skip_newlines
        advance while peek&.type == :newline
      end

      # Whitespace inside a brace body: newlines and comments (the `##`
      # doc token included — inside a body it is a comment, not a doc
      # attachment). No-op outside braces, so line-mode parsing is
      # unchanged.
      def skip_body_ws
        return unless @brace_depth.positive?

        skip_newlines
        while peek&.type == :doc
          advance
          skip_newlines
        end
      end

      # Doc comments (##) accumulate and attach to the next rule.
      def take_doc_comments
        docs = []
        while peek&.type == :doc
          docs << advance.value[2..].strip
          skip_newlines
        end
        docs
      end

      def parse_test(document, default_entry: nil)
        entry = peek&.type == :ident && peek.value != "{" ? advance.value : default_entry
        punct("{")
        skip_newlines
        until peek&.type == :punct && peek.value == "}"
          kind = ident.value
          input = unquote(expect(:str).value)
          expect_pairs = {}
          if kind == "shape"
            # Whole-tree assertion: the expectation is an arbitrary value
            # (text, array, object), not a capture-name map.
            expect_pairs = parse_test_value
          elsif (Document::PAIR_KINDS.include?(kind) || kind == "reject") &&
              peek&.type == :punct && peek.value == "{"
            expect_pairs = parse_test_pairs(kind)
          end
          document.tests << Document::Test.new(entry, kind.to_sym, input, expect_pairs)
          skip_newlines
        end
        punct("}")
        skip_newlines
      end

      # `{ key: value, ... }` expectations. Keys may be capture paths
      # (`items[].n`, `pair.number`) — stored as strings; plain keys keep
      # their symbol spelling. `reject` accepts only `offset` / `rule`
      # (parsanol-ruby#648).
      def parse_test_pairs(kind)
        punct("{")
        skip_newlines
        pairs = {}
        until peek&.type == :punct && peek.value == "}"
          key_token = peek
          key = parse_path
          punct(":")
          value = parse_test_value
          validate_reject_pair!(key, value, key_token) if kind == "reject"
          pairs[test_key(key)] = value
          skip_newlines
          advance if peek&.type == :punct && peek.value == ","
          skip_newlines
        end
        punct("}")
        pairs
      end

      def test_key(path)
        path.include?(".") || path.include?("[") ? path : path.to_sym
      end

      def validate_reject_pair!(key, value, key_token)
        offset = key_token&.offset
        unless %w[offset rule].include?(key)
          raise ParseError.new(
            "reject expectation key #{key.inspect} is not supported " \
            "(use offset or rule)", offset
          )
        end
        if key == "offset" && !(value.is_a?(Integer) && value >= 0)
          raise ParseError.new(
            "reject offset must be a non-negative integer, got #{value.inspect}",
            offset,
          )
        end
        return unless key == "rule" && !(value.is_a?(String) && !value.empty?)

        raise ParseError.new(
          "reject rule must be a rule name string, got #{value.inspect}", offset
        )
      end

      # Expectation values: strings, numbers, true/false/null, arrays, and
      # nested objects. Nested structure is what pins array bindings,
      # absent-optional nil, and flatten/merge results in the corpus;
      # before this the test grammar only accepted scalars.
      def parse_test_value
        token = peek
        case token&.type
        when :str then unquote(advance.value)
        when :num then parse_test_number
        when :punct
          case token.value
          when "[" then parse_test_array
          when "{" then parse_test_object
          when "-"
            advance
            unless peek&.type == :num
              raise ParseError.new("expected a number after '-' in a test value", peek&.offset)
            end

            -parse_test_number
          else
            raise ParseError,
                  "expected a test value (string, number, true, false, null, array, object)"
          end
        when :ident
          advance
          case token.value
          when "true" then true
          when "false" then false
          when "null" then nil
          else
            raise ParseError,
                  "expected true, false, or null, got #{token.value.inspect}"
          end
        else
          raise ParseError,
                "expected a test value (string, number, true, false, null, array, object)"
        end
      end

      # The lexer emits integers only; a decimal is num "." num.
      def parse_test_number
        text = advance.value
        if peek&.type == :punct && peek.value == "." && @tokens[@pos + 1]&.type == :num
          advance
          text = "#{text}.#{advance.value}"
        end
        text.include?(".") ? Float(text) : Integer(text, 10)
      end

      def parse_test_array
        punct("[")
        values = []
        skip_newlines
        until peek&.type == :punct && peek.value == "]"
          values << parse_test_value
          skip_newlines
          advance if peek&.type == :punct && peek.value == ","
          skip_newlines
        end
        punct("]")
        values
      end

      def parse_test_object
        punct("{")
        value = {}
        skip_newlines
        until peek&.type == :punct && peek.value == "}"
          key = ident.value
          punct(":")
          value[key.to_sym] = parse_test_value
          skip_newlines
          advance if peek&.type == :punct && peek.value == ","
          skip_newlines
        end
        punct("}")
        value
      end

      def eof? = @pos >= @tokens.length

      def peek = @tokens[@pos]

      def advance
        token = @tokens[@pos]
        @pos += 1
        token
      end

      def expect(type, value = nil)
        token = advance
        if token.nil? || token.type != type || (value && token.value != value)
          found = token ? "#{token.type}:#{token.value.inspect}" : "EOF"
          hint = (value ? value.inspect : type).to_s
          raise ParseError.new(
            "expected #{value ? value.inspect : type}, got #{found}",
            token&.offset || @tokens.last&.offset,
            expected: [hint],
          )
        end
        token
      end

      def ident(value = nil) = expect(:ident, value)

      def punct(char) = expect(:punct, char)

      def edition_value
        token = advance
        raw = case token&.type
              when :num then token.value
              when :str then unquote(token.value)
              else
                raise ParseError,
                      "edition must be the number 2 or the quoted alias \"v2\""
              end
        EDITIONS.fetch(raw) do
          raise ParseError,
                "edition #{raw.inspect} is not supported -- edition 1 was " \
                "removed; write edition \"v2\" (named trees + spans)"
        end
      end

      def parse_grammar(document)
        document.grammar_name = ident.value
        ident("version")
        document.version = unquote(expect(:str).value)
        # `edition` — the language edition (ruby#304, ruby#357's
        # consolidation; Rust's Cargo.toml `edition` is the model):
        # edition 2 = fully named trees + explicit spans, and the ONLY
        # edition (edition 1 was removed). The edition is canonicalized
        # here — everything downstream only ever sees "v2". The
        # pre-1.3.113 `mode` alias was removed (the owner's
        # 2026-10-31 ruling): the header fails with the fix named.
        if peek&.type == :ident && peek.value == "edition"
          advance
          document.edition = edition_value
        elsif peek&.type == :ident && peek.value == "mode"
          raise ParseError,
                'the grammar header keyword is edition; mode (the pre-1.3.113 alias) was removed — write edition "v2"'
        end
        punct("{")
        skip_newlines
        until peek&.type == :punct && peek.value == "}"
          docs = take_doc_comments
          break if peek.nil? || (peek&.type == :punct && peek.value == "}")

          # Sections may be authored inside the grammar block: the
          # natural placement for entry/bindings/preprocess/test.
          if peek&.type == :ident && IN_BLOCK_SECTIONS.include?(peek.value)
            section = advance
            case section.value
            when "entry" then parse_entry(document)
            when "bindings" then parse_bindings(document)
            when "preprocess" then parse_preprocess(document)
            when "test" then parse_test(document)
            end
            skip_newlines
            next
          end
          # Inline tables (`tables { ... }`) may sit inside the grammar
          # block too. Contextual: a rule named `tables` still parses
          # (`tables = ...`), only `tables {` opens the section.
          if peek&.type == :ident && peek.value == "tables" &&
              @tokens[@pos + 1]&.type == :punct && @tokens[@pos + 1]&.value == "{"
            advance
            parse_tables(document)
            skip_newlines
            next
          end
          # The lexer token layer (`tokens { ... }`, rs#1105) sits inside
          # the grammar block. Contextual like `tables {`: a rule named
          # `tokens` still parses (`tokens = ...`), only `tokens {` opens
          # the block.
          if peek&.type == :ident && peek.value == "tokens" &&
              @tokens[@pos + 1]&.type == :punct && @tokens[@pos + 1]&.value == "{"
            advance
            parse_tokens_block(document)
            skip_newlines
            next
          end
          if peek&.type == :ident && peek.value == "skip"
            advance
            punct("=")
            if document.skip_declaration
              raise ParseError.new("duplicate skip declaration", peek&.offset)
            end

            node = parse_choice
            # parsanol-ruby#152 phase 2: `skip = trivia capture:
            # comments` attaches comment-shaped trivia (the rules the
            # declaration references, identified by leading literal)
            # to the next successful capture under `comments:`.
            if peek&.type == :ident && peek.value == "capture"
              advance
              punct(":")
              document.skip_capture_key = ident.value.to_sym
            end
            document.skip_declaration = validate_skip_node(node)
            document.skip_source = skip_source_string(node)
            skip_newlines
            next
          end
          if peek&.type == :ident && peek.value == "resync"
            advance
            target = rule_name
            punct("=")
            node = parse_choice
            if document.resyncs.key?(target.to_sym)
              raise ParseError.new("duplicate resync declaration for #{target.inspect}", peek&.offset)
            end

            # The target rule may be declared later in the block
            # (forward reference, like entry roots); the compiler
            # rejects unknown targets at compile time.
            document.resyncs[target.to_sym] = validate_resync_node(node)
            skip_newlines
            next
          end
          if peek&.type == :ident && STATE_KEYWORDS.include?(peek.value)
            keyword = advance.value
            if keyword == "custom"
              slot = ident.value
              punct("=")
              document.customs[slot] = unquote(expect(:str).value)
            else
              parse_state_declaration(document)
            end
            skip_newlines
            next
          end
          # `glue <rule> [<rule>...]` (parsanol-ruby#364): names rules
          # whose references edition 2 never wraps — glue the tree must
          # not see. Same-line names accumulate; the declaration may
          # appear any number of times.
          if peek&.type == :ident && peek.value == "glue"
            advance
            names = []
            while peek&.type == :ident
              names << ident.value
            end
            if names.empty?
              raise ParseError, "glue must name at least one rule"
            end

            document.glue_rules.concat(names)
            skip_newlines
            next
          end
          # `atomic <rule> = ...` suppresses skip-trivia injection inside
          # the rule body: token-shaped rules match their input
          # contiguously instead of spanning trivia between iterations.
          atomic = peek&.type == :ident && peek.value == "atomic"
          advance if atomic
          name = rule_name
          document.docs[name] = docs.join("\n") unless docs.empty?
          punct("=")
          # Brace bodies (TODO.sota/9 T2, ruby#302): `name = { ... }`
          # is self-delimiting — newlines and comments are whitespace
          # inside, the body extends to the matching `}`. Additive: `{`
          # never appeared at the rule head before.
          brace = peek&.type == :punct && peek.value == "{"
          if !brace
            # The brace may also sit on the next line: `name =` NL `{`.
            # Peek past the newline; restore when it is not a brace so
            # line-mode error behavior is untouched.
            saved = @pos
            skip_newlines
            if peek&.type == :punct && peek.value == "{"
              brace = true
            else
              @pos = saved
            end
          end
          if brace
            advance
            @brace_depth += 1
            skip_body_ws
          end
          node = parse_choice
          if brace
            skip_body_ws
            punct("}")
            @brace_depth -= 1
          end
          if document.rules.key?(name)
            raise ParseError.new("duplicate rule #{name.inspect}", peek&.offset)
          end

          document.rules[name] = node
          document.declaration_order << [:rule, name]
          document.brace_rules << name if brace
          document.atomic_rules << name if atomic
          skip_newlines
        end
        punct("}")
      end

      # The skip declaration may only name rules (a rule reference or an
      # alternation of rule references) — arbitrary expressions would
      # make the injected trivia unanalyzable.
      def skip_source_string(node)
        case node.kind
        when :ref then node.a
        when :alt then node.a.map { |b| skip_source_string(b) }.join(" / ")
        end
      end

      # A resync pattern may be any expression EXCEPT captures and
      # state operations: the span it matches is reported as skipped
      # error text, so bindings and slots have no meaning inside it,
      # and a capture would silently drop its data.
      def validate_resync_node(node)
        case node.kind
        when :cap
          raise ParseError,
                "resync pattern may not contain captures (the matched " \
                "span is annotated error text), got :cap"
        when :seq, :alt
          node.a.each { |child| validate_resync_node(child) }
          node
        when :rep, :opt, :lazy_rep, :lazy_opt
          validate_resync_node(node.a)
          node
        when :pred
          validate_resync_node(node.b)
          node
        else
          node
        end
      end

      def validate_skip_node(node)
        case node.kind
        when :ref
          node
        when :alt
          node.a.each { |branch| validate_skip_node(branch) }
          node
        else
          raise ParseError,
                "skip must be a rule reference or an alternation of rule " \
                "references, got #{node.kind.inspect}"
        end
      end

      def rule_name
        token = ident
        if KEYWORDS.include?(token.value)
          raise ParseError,
                "#{token.value.inspect} is a keyword and cannot name a rule"
        end
        token.value
      end

      def parse_choice
        branches = [parse_seq]
        loop do
          skip_body_ws
          break unless peek&.type == :punct && peek.value == "/"

          advance
          branches << parse_seq
        end
        branches.length == 1 ? branches.first : Node.new(:alt, branches)
      end

      def parse_seq
        skip_body_ws
        items = [parse_element]
        until stop_element?
          skip_body_ws
          # After skipped body whitespace the terminator (`}`, `)`, `/`)
          # may only now be visible: re-check before parsing an element.
          break if stop_element?
          break if @brace_depth.positive? && peek&.type == :punct && peek.value == "/"

          items << parse_element
        end
        items.length == 1 ? items.first : Node.new(:seq, items)
      end

      def stop_element?
        peek.nil? || (peek.type == :newline && @brace_depth.zero?) ||
          (peek.type == :punct && ["/", ")", "]", "}"].include?(peek.value)) ||
          # A token rule body ends where its `->` lexer commands begin
          # (rs#1105); nowhere else may an arrow stand in an expression.
          (peek.type == :arrow && @in_token_rule_body) ||
          # `capture:` suffix terminates the skip declaration's RHS
          # (parsanol-ruby#152); everywhere else parse_element's guard
          # rejects it.
          (peek&.type == :ident && peek.value == "capture" &&
           @tokens[@pos + 1]&.type == :punct && @tokens[@pos + 1]&.value == ":")
      end

      def parse_element
        token = peek
        if token.nil?
          raise ParseError.new("unexpected end of input inside sequence", @tokens.last&.offset)
        end

        # `capture:` is a skip-declaration suffix, never an expression
        # element (reserved keyword; parsanol-ruby#152).
        if token.type == :ident && token.value == "capture" &&
            @tokens[@pos + 1]&.type == :punct && @tokens[@pos + 1]&.value == ":"
          raise ParseError, "capture: only modifies the skip declaration"
        end

        if token.type == :num
          advance
          min = token.value.to_i
          if peek&.type == :punct && peek.value == "*"
            advance
            max = peek&.type == :num ? advance.value.to_i : nil
            # `*?` / `n*?` / `n*m?`: the `?` after the repetition prefix
            # marks a lazy (minimal) repetition (parsanol-ruby#641).
            lazy = accept_punct?("?")
            node = Node.new(lazy ? :lazy_rep : :rep, parse_rep_body, min, max)
          else
            lazy = accept_punct?("?")
            node = Node.new(lazy ? :lazy_rep : :rep, parse_rep_body, min, min)
          end
          return capture_postfix(node)
        elsif token.type == :punct && token.value == "*"
          advance
          max = peek&.type == :num ? advance.value.to_i : nil
          lazy = accept_punct?("?")
          return capture_postfix(Node.new(lazy ? :lazy_rep : :rep, parse_rep_body, 0, max))
        end
        parse_postfixed
      end

      # A repetition's body must not claim the `as` that follows the
      # repetition's own closing paren (parsanol-ruby#197): the body
      # parser is postfix-blind, and the postfix wraps the REPETITION —
      # `*( X ) as name` captures the whole repeated run, matching the
      # Ruby DSL's `.repeat.as(:name)`. An `as` inside the body's own
      # parens still binds the body — write `*( ( X ) as name )` for
      # that (naming each iteration's X).
      def parse_rep_body
        sign, behind = parse_guard_sign
        node = parse_primary
        if sign.nil?
          node
        else
          Node.new(:pred, sign, node, behind ? :behind : nil)
        end
      end

      # `!X` / `&X` are lookaheads; `!<X` / `&<X` (coradoc#281,
      # parsanol-ruby#197) inspect the text BEHIND the position and
      # consume nothing.
      def parse_guard_sign
        return [nil, false] unless peek&.type == :punct && %w[! &].include?(peek.value)

        positive = advance.value == "&"
        behind = peek&.type == :punct && peek.value == "<"
        advance if behind
        [positive, behind]
      end

      def capture_postfix(node)
        skip_body_ws
        if peek&.type == :ident && peek.value == "as"
          advance
          name_token = ident
          # The name token's character offset rides the :cap node (slot
          # c) so compile-time diagnostics can report line/column.
          node = Node.new(:cap, name_token.value, node, name_token.offset)
        end
        node
      end

      def parse_postfixed
        sign, behind = parse_guard_sign
        node = parse_primary
        if sign.nil?
          capture_postfix(node)
        else
          # The capture binds the GUARD, not the guarded primary
          # (parsanol-ruby#380): `!digit as year` is `( !digit ) as
          # year` — a capture inside the lookahead would never bind
          # (a negated guard consumes nothing), so `as` must wrap the
          # pred, matching the rep path's postfix order (ruby#197).
          capture_postfix(Node.new(:pred, sign, node, behind ? :behind : nil))
        end
      end

      def parse_primary
        token = advance
        if token.nil?
          raise ParseError.new("unexpected end of input", @tokens.last&.offset,
                               expected: EXPRESSION_EXPECTED)
        end

        case token.type
        when :str, :sstr then Node.new(:lit, unquote(token.value), false)
        when :istr then Node.new(:lit, unquote(token.value), true)
        when :hex then parse_hex(token.value)
        when :category then Node.new(:category, token.value[3..-2])
        when :named_class then Node.new(:named_class, token.value[3..-2])
        when :shorthand then Node.new(:shorthand, token.value[1])
        when :boundary then Node.new(:boundary, token.value[1] == "b")
        when :fold, :unfold
          fold_node(parse_primary, token.type == :fold, token.offset)
        when :punct then parse_punctuated(token)
        when :ident then parse_ident(token)
        else
          raise ParseError.new("unexpected token #{token.type}:#{token.value}", token&.offset,
                               expected: EXPRESSION_EXPECTED)
        end
      end

      # `%i` / `%s` prefix a literal or class-like primary and set (or
      # clear) its case-fold flag — the explicit fold control
      # (parsanol-ruby#642). The dedicated `%i"..."` istring stays the
      # literal spelling; this path covers classes, general categories,
      # named classes and shorthand classes (nesting composes: the
      # innermost prefix wins).
      def fold_node(node, fold, offset)
        case node.kind
        when :lit
          Node.new(:lit, node.a, fold)
        when :class, :category, :named_class, :shorthand
          Node.new(node.kind, node.a, fold ? true : nil)
        else
          raise ParseError.new(
            "case-fold prefix applies to a literal or character class, " \
            "got #{node.kind.inspect}", offset
          )
        end
      end

      def parse_punctuated(token)
        case token.value
        when "("
          node = parse_choice
          punct(")")
          node
        when "["
          # `[? x ]` is the lazy optional (parsanol-ruby#641): absent first,
          # present only when the continuation fails.
          lazy = accept_punct?("?")
          node = parse_choice
          punct("]")
          Node.new(lazy ? :lazy_opt : :opt, node)
        when "~"
          # The continuation-viability predicate (rs#1210): zero-width,
          # succeeds iff the enclosing continuation can complete the parse.
          Node.new(:viable)
        else
          raise ParseError.new("unexpected #{token.value.inspect} in expression", token&.offset)
        end
      end

      def parse_ident(token)
        case token.value
        when "state"
          # `state { expr }` is a scoped state block (#644): the inner
          # writes are kept inside a frame and discarded at scope exit
          # (success or failure). `state slot[.key]` is the verbatim
          # match of the slot's current value.
          if peek&.type == :punct && peek.value == "{"
            advance
            inner = parse_choice
            punct("}")
            record_node_offset(Node.new(:state_scope, inner), token.offset)
          else
            slot, key = parse_slot_ref
            record_node_offset(Node.new(:state_match, slot, key), token.offset)
          end
        when "set"
          slot, key = parse_slot_ref
          punct("=")
          # A string writes the literal; a bare name copies the matched
          # text of a capture (the block-delimiter pattern: set the slot
          # from what the opening delimiter matched).
          value = parse_state_value
          record_node_offset(Node.new(:set, slot, value, key), token.offset)
        when "push"
          slot = ident.value
          punct("=")
          # Same two forms as set, appending onto the slot's stack/queue.
          value = parse_state_value
          record_node_offset(Node.new(:state_push, slot, value), token.offset)
        when "pop"
          record_node_offset(Node.new(:state_pop, ident.value), token.offset)
        when "peek"
          record_node_offset(Node.new(:state_peek, ident.value), token.offset)
        when "shift"
          record_node_offset(Node.new(:state_shift, ident.value), token.offset)
        when "inc"
          record_node_offset(Node.new(:state_inc, ident.value), token.offset)
        when "dec"
          record_node_offset(Node.new(:state_dec, ident.value), token.offset)
        when "count"
          slot = ident.value
          punct("=")
          negative = peek&.type == :punct && peek.value == "-"
          advance if negative
          number = expect(:num).value.to_i
          record_node_offset(
            Node.new(:state_count, slot, negative ? -number : number),
            token.offset,
          )
        when "copy"
          if state_op_shape?(:copy)
            src = ident.value
            arrow = advance
            raise ParseError, "expected \"->\", got #{arrow&.type}:#{arrow&.value}" unless arrow&.value == "->"

            dst = ident.value
            record_node_offset(Node.new(:state_copy, src, dst), token.offset)
          else
            identifier_ref(token)
          end
        when "eq"
          if state_op_shape?(:eq)
            slot, key = parse_slot_ref
            punct("=")
            value = unquote(expect(:str).value)
            record_node_offset(Node.new(:state_eq, slot, value, key), token.offset)
          else
            identifier_ref(token)
          end
        when "switch"
          parse_switch(token)
        when "until"
          # QoL: any-until terminal — (*( !terminal any_char )), the
          # idiomatic "consume everything up to the delimiter" run.
          Node.new(:until, unquote(expect(:str).value))
        when "alt"
          ident("from_table")
          table = unquote(expect(:str).value)
          ident("column")
          column_token = peek
          if %i[istr sstr].include?(column_token&.type)
            advance
          elsif column_token&.type == :str
            column_token = advance
          else
            column_token = expect(:str)
          end
          column = unquote(column_token.value)
          ignore_case = column_token.type == :istr
          if peek&.type == :ident && %w[ignore_case case_insensitive].include?(peek.value)
            advance
            ignore_case = true
          end
          Node.new(:table, table, column, ignore_case)
        when *KEYWORDS
          raise ParseError,
                "#{token.value.inspect} is a keyword and cannot be referenced"
        else
          identifier_ref(token)
        end
      end

      def record_node_offset(node, offset)
        @document.node_offsets[node] = offset if @document && offset
        node
      end

      # `<slot>` or `<slot>.<key>` — a map slot's entry path (#644).
      def parse_slot_ref
        slot = ident.value
        key = nil
        if peek&.type == :punct && peek.value == "."
          advance
          key = ident.value
        end
        [slot, key]
      end

      def parse_switch(token)
        slot, key = parse_slot_ref
        punct("{")
        skip_newlines
        arms = []
        arm_offsets = []
        until peek&.type == :punct && peek.value == "}"
          arm_offset = peek&.offset
          matcher = parse_switch_matcher
          arrow = advance
          unless arrow&.value == "->"
            raise ParseError,
                  "expected \"->\", got #{arrow ? "#{arrow.type}:#{arrow.value}" : 'EOF'}"
          end

          rule_token = ident
          arms << [matcher, rule_token.value]
          arm_offsets << arm_offset
          skip_newlines
        end
        punct("}")
        node = record_node_offset(Node.new(:switch, slot, arms, key), token.offset)
        @document.switch_arm_offsets[node] = arm_offsets if @document
        node
      end

      def parse_switch_matcher
        token = peek
        if token&.type == :ident && token.value == "_"
          advance
          return :default
        end
        if token&.type == :str
          advance
          return unquote(token.value)
        end
        op = switch_operator
        if op
          kind, value = parse_switch_operand
          return [:cond, op, kind, value]
        end
        raise ParseError.new(
          "expected a switch arm (\"value\", a comparison condition, or _), " \
          "got #{token ? "#{token.type}:#{token.value.inspect}" : 'EOF'}",
          token&.offset,
        )
      end

      # Comparison operators: == (or =), !=, <, <=, >, >=. The lexer
      # emits single characters; two-character operators are assembled
      # here.
      def switch_operator
        token = peek
        return nil unless token&.type == :punct

        nxt = @tokens[@pos + 1]
        case token.value
        when "="
          advance
          advance if nxt&.type == :punct && nxt.value == "="
          "eq"
        when "!"
          return nil unless nxt&.type == :punct && nxt.value == "="

          advance
          advance
          "ne"
        when "<"
          advance
          if nxt&.type == :punct && nxt.value == "="
            advance
            "le"
          else
            "lt"
          end
        when ">"
          advance
          if nxt&.type == :punct && nxt.value == "="
            advance
            "ge"
          else
            "gt"
          end
        end
      end

      def parse_switch_operand
        token = peek
        case token&.type
        when :str
          advance
          [:text, unquote(token.value)]
        when :num
          advance
          [:int, token.value.to_i]
        when :punct
          if token.value == "-"
            advance
            [:int, -expect(:num).value.to_i]
          else
            raise ParseError.new(
              "expected a switch condition operand (string, integer, or slot name), " \
              "got #{token.type}:#{token.value.inspect}",
              token.offset,
            )
          end
        when :ident
          advance
          [:slot, token.value]
        else
          raise ParseError.new(
            "expected a switch condition operand (string, integer, or slot name)",
            token&.offset,
          )
        end
      end

      # A state-op keyword used as a plain rule name (`eq = "="`, `eq / colon`)
      # stays a rule reference: only the full operator shape is the keyword.
      def state_op_shape?(kind)
        nxt = peek
        return false unless nxt&.type == :ident

        after = @tokens[@pos + 1]
        if kind == :eq && after&.type == :punct && after.value == "."
          after = @tokens[@pos + 3]
        end
        kind == :eq ? after&.type == :punct && after&.value == "=" : after&.value == "->"
      end

      def identifier_ref(token)
        name = token.value
        # Dotted cross-grammar references: `use cen_cenelec` makes
        # cen_cenelec.identifier addressable.
        while peek&.type == :punct && peek.value == "." &&
            @tokens[@pos + 1]&.type == :ident
          advance
          name = "#{name}.#{advance.value}"
        end
        Node.new(:ref, name)
      end

      def parse_state_value
        if peek&.type == :str
          unquote(expect(:str).value)
        else
          punct("(")
          inner = parse_choice
          punct(")")
          inner
        end
      end

      def parse_hex(spec)
        if spec.include?("-")
          lo, hi = spec.split("-")
          Node.new(:class, [[lo.to_i(16), hi.to_i(16)]])
        elsif spec.include?(".")
          parts = spec.split(".").map { |h| Node.new(:class, [[h.to_i(16), h.to_i(16)]]) }
          parts.length == 1 ? parts.first : Node.new(:seq, parts)
        else
          byte = spec.to_i(16)
          Node.new(:class, [[byte, byte]])
        end
      end

      # Inline tables: `tables { NAME { row ... } }`. Rows are either
      # anonymous maps (`{ col: value, ... }`, the array-table shape) or
      # named maps (`NAME: { col: value, ... }`, the hash-table shape
      # where the map key becomes the row's `name` column). Values are
      # scalar literals (string/identifier/number) — the same data the
      # external YAML/JSON tables carry. Row and table positions are in
      # every malformed-table diagnostic.
      def parse_tables(document)
        skip_newlines
        punct("{")
        skip_newlines
        until peek&.type == :punct && peek.value == "}"
          if peek.nil?
            raise ParseError.new("unterminated tables section", @tokens.last&.offset)
          end

          name_token = peek
          name = parse_table_key("table")
          if document.tables.key?(name)
            raise ParseError.new("duplicate table #{name.inspect}", name_token&.offset)
          end

          skip_newlines
          unless peek&.type == :punct && peek.value == "{"
            raise ParseError.new(
              "table #{name.inspect}: expected \"{\" after the table name, " \
              "got #{describe_token(peek)}",
              peek&.offset,
            )
          end

          advance
          rows = []
          skip_newlines
          until peek&.type == :punct && peek.value == "}"
            if peek.nil?
              raise ParseError.new(
                "table #{name.inspect}: unterminated table body " \
                "(row #{rows.length + 1})",
                @tokens.last&.offset,
              )
            end

            rows << parse_table_row(name, rows.length + 1)
            skip_newlines
            accept_punct?(",")
            skip_newlines
          end
          punct("}")
          document.tables[name] = rows
          skip_newlines
        end
        punct("}")
      end

      def parse_table_row(table, row_number)
        return parse_table_row_map(table, row_number) if peek&.type == :punct && peek.value == "{"

        name_token = peek
        row_name = parse_table_key("row", table: table, row: row_number)
        skip_newlines
        unless peek&.type == :punct && peek.value == ":"
          raise ParseError.new(
            "table #{table.inspect} row #{row_number}: expected \":\" after " \
            "the row name #{row_name.inspect}, got #{describe_token(peek)}",
            peek&.offset || name_token&.offset,
          )
        end
        advance
        skip_newlines
        unless peek&.type == :punct && peek.value == "{"
          raise ParseError.new(
            "table #{table.inspect} row #{row_number}: expected \"{\" after " \
            "#{row_name.inspect}:, got #{describe_token(peek)}",
            peek&.offset,
          )
        end
        parse_table_row_map(table, row_number, name: row_name)
      end

      def parse_table_row_map(table, row_number, name: nil)
        open_token = peek
        advance
        row = {}
        seen = {}
        skip_newlines
        until peek&.type == :punct && peek.value == "}"
          if peek.nil?
            raise ParseError.new(
              "table #{table.inspect} row #{row_number}: unterminated row mapping",
              open_token&.offset,
            )
          end

          column_token = peek
          column = parse_table_key("column", table: table, row: row_number)
          if seen.key?(column)
            raise ParseError.new(
              "table #{table.inspect} row #{row_number}: duplicate column #{column.inspect}",
              column_token&.offset,
            )
          end
          seen[column] = true
          skip_newlines
          unless peek&.type == :punct && peek.value == ":"
            raise ParseError.new(
              "table #{table.inspect} row #{row_number}: expected \":\" after " \
              "column #{column.inspect}, got #{describe_token(peek)}",
              peek&.offset || column_token&.offset,
            )
          end
          advance
          skip_newlines
          row[column] = parse_table_value(table, row_number, column)
          skip_newlines
          accept_punct?(",")
          skip_newlines
        end
        punct("}")
        name ? { "name" => name }.merge(row) : row
      end

      def parse_table_key(kind, table: nil, row: nil)
        prefix = table ? "table #{table.inspect} row #{row}: " : ""
        token = peek
        case token&.type
        when :ident
          advance.value
        when :str, :istr, :sstr
          advance
          unquote(token.value)
        else
          raise ParseError.new(
            "#{prefix}expected #{kind} name, got #{describe_token(token)}",
            token&.offset,
          )
        end
      end

      def parse_table_value(table, row_number, column)
        token = peek
        case token&.type
        when :str, :istr, :sstr
          advance
          unquote(token.value)
        when :ident, :num
          advance.value
        else
          raise ParseError.new(
            "table #{table.inspect} row #{row_number}: expected a value for " \
            "column #{column.inspect}, got #{describe_token(token)}",
            token&.offset,
          )
        end
      end

      def describe_token(token)
        token ? "#{token.type}:#{token.value.inspect}" : "EOF"
      end

      # `tokens { NAME = expr [-> cmd, …]  mode M { … } }` (#1105): the
      # lexer token layer. Rules before any `mode` block belong to the
      # default mode (`DEFAULT_MODE`); a `mode M { … }` block's rules are
      # active only after a mode switch to `M`.
      def parse_tokens_block(document)
        punct("{")
        document.token_default_mode ||= Document::DEFAULT_TOKEN_MODE
        parse_token_rules(document, document.token_default_mode)
      end

      # One `{ … }` level of the tokens block: token rules until the
      # closing brace, with nested `mode NAME { … }` blocks.
      def parse_token_rules(document, mode_name)
        loop do
          skip_newlines
          if peek.nil?
            raise ParseError.new("unterminated tokens block", @tokens.last&.offset)
          end

          if peek.type == :punct && peek.value == "}"
            advance
            return
          end
          if peek.type == :ident && peek.value == "mode" &&
              @tokens[@pos + 1]&.type == :ident &&
              @tokens[@pos + 2]&.type == :punct && @tokens[@pos + 2]&.value == "{"
            advance
            name = ident.value
            punct("{")
            token_mode_entry(document, name)
            parse_token_rules(document, name)
            next
          end
          name, node, commands, offset = parse_token_rule
          mode = token_mode_entry(document, mode_name)
          if mode.rules.any? { |existing| existing.name == name }
            raise ParseError.new(
              "duplicate token rule #{name.inspect} in mode #{mode_name.inspect}",
              offset,
            )
          end
          mode.rules << Document::TokenRule.new(name, node, commands)
        end
      end

      # The mode entry with this name, created on first mention (mode
      # blocks merge into existing modes, in declaration order).
      def token_mode_entry(document, name)
        existing = document.token_modes.find { |mode| mode.name == name }
        return existing if existing

        mode = Document::TokenMode.new(name, [])
        document.token_modes << mode
        mode
      end

      # `NAME = <line expression> [-> cmd, cmd …]` (#1105).
      def parse_token_rule
        name_token = ident
        name = name_token.value
        punct("=")
        if peek.nil? || peek.type == :newline || peek.type == :arrow ||
            (peek.type == :punct && peek.value == "}")
          raise ParseError.new(
            "token rule #{name.inspect} has an empty body",
            peek&.offset || name_token.offset,
          )
        end
        node = parse_token_body
        commands = []
        if peek&.type == :arrow
          advance
          loop do
            commands << parse_token_command
            break unless peek&.type == :punct && peek.value == ","

            advance
          end
        end
        [name, node, commands, name_token.offset]
      end

      # A token rule body is a line expression: newlines terminate it,
      # and the `->` lexer commands terminate its final sequence.
      def parse_token_body
        @in_token_rule_body = true
        parse_choice
      ensure
        @in_token_rule_body = false
      end

      # One `->` lexer command (#1105): `skip`, `more`, `popMode`, or
      # `type(NAME)` / `channel(NAME)` / `mode(NAME)` / `pushMode(NAME)`.
      def parse_token_command
        token = ident
        name = token.value
        kind = TOKEN_COMMANDS[name]
        unless kind
          raise ParseError.new(
            "unknown lexer command #{name.inspect} (use skip, more, type(NAME), " \
            "channel(NAME), mode(NAME), pushMode(NAME), or popMode)",
            token.offset,
          )
        end
        return Document::TokenCommand.new(kind) if ARGUMENTLESS_TOKEN_COMMANDS.include?(kind)

        punct("(")
        target = peek
        unless target && %i[ident num].include?(target.type)
          raise ParseError.new(
            "#{name}(…) expects a name or a number",
            target&.offset || token.offset,
          )
        end
        advance
        punct(")")
        Document::TokenCommand.new(kind, target.value)
      end

      # `state <slot>: <type> [= <default>]` (#644): a typed state-slot
      # declaration with an optional initial value. The raw type
      # spelling stays in Document#states (the envelope's historical
      # shape); the canonical kind drives compile-time validation.
      def parse_state_declaration(document)
        slot_token = ident
        slot = slot_token.value
        if document.states.key?(slot)
          raise ParseError.new(
            "duplicate state declaration for #{slot.inspect} (#{position_note(slot_token.offset)})",
            slot_token.offset,
          )
        end
        punct(":")
        type_token = ident
        type = type_token.value
        kind = Document::STATE_KINDS[type]
        unless kind
          raise ParseError.new(
            "unknown state slot type #{type.inspect} for #{slot.inspect} " \
            "(use string, stack, counter, or map; #{position_note(type_token.offset)})",
            type_token.offset,
          )
        end
        document.states[slot] = type
        return unless peek&.type == :punct && peek.value == "="

        advance
        document.state_defaults[slot] = parse_state_default(kind, slot)
      end

      def parse_state_default(kind, slot)
        case kind
        when :string
          token = peek
          unless token&.type == :str
            raise ParseError.new(
              "state #{slot.inspect}: string default must be a quoted string " \
              "(#{position_note(token&.offset)})",
              token&.offset,
            )
          end

          unquote(advance.value)
        when :counter
          parse_state_int(slot)
        when :stack
          parse_state_stack_default(slot)
        when :map
          parse_state_map_default(slot)
        end
      end

      def parse_state_int(slot)
        negative = false
        if peek&.type == :punct && peek.value == "-"
          advance
          negative = true
        end
        token = peek
        unless token&.type == :num
          raise ParseError.new(
            "state #{slot.inspect}: counter default must be an integer " \
            "(#{position_note(token&.offset)})",
            token&.offset,
          )
        end
        advance
        value = token.value.to_i
        negative ? -value : value
      end

      def parse_state_stack_default(slot)
        punct("[")
        skip_newlines
        values = []
        until peek&.type == :punct && peek.value == "]"
          token = peek
          unless token&.type == :str
            raise ParseError.new(
              "state #{slot.inspect}: stack default entries must be quoted strings " \
              "(#{position_note(token&.offset)})",
              token&.offset,
            )
          end
          values << unquote(advance.value)
          skip_newlines
          advance if peek&.type == :punct && peek.value == ","
          skip_newlines
        end
        punct("]")
        values
      end

      def parse_state_map_default(slot)
        punct("{")
        skip_newlines
        entries = {}
        until peek&.type == :punct && peek.value == "}"
          key_token = peek
          unless key_token&.type == :str
            raise ParseError.new(
              "state #{slot.inspect}: map default keys must be quoted strings " \
              "(#{position_note(key_token&.offset)})",
              key_token&.offset,
            )
          end
          key = unquote(advance.value)
          punct(":")
          value_token = peek
          unless value_token&.type == :str
            raise ParseError.new(
              "state #{slot.inspect}: map default values must be quoted strings " \
              "(#{position_note(value_token&.offset)})",
              value_token&.offset,
            )
          end
          entries[key] = unquote(advance.value)
          skip_newlines
          advance if peek&.type == :punct && peek.value == ","
          skip_newlines
        end
        punct("}")
        entries
      end

      def position_note(offset)
        return "offset unknown" if offset.nil?

        text = @source_text.to_s
        before = text[0, offset]
        line = before.count("\n") + 1
        last = before.rindex("\n")
        column = last ? offset - last : offset + 1
        "line #{line}, column #{column}"
      end

      def parse_entry(document)
        name = ident.value
        punct(":")
        document.entries[name] = rule_name
        document.declaration_order << [:entry, name]
      end

      def parse_bindings(document)
        rule = ident.value
        punct("{")
        list = document.bindings[rule] ||= []
        skip_newlines
        until peek&.type == :punct && peek.value == "}"
          capture = ident.value
          expect(:arrow)
          path = parse_path
          type = "string"
          card = nil
          preprocess = nil
          if peek&.type == :punct && peek.value == "("
            advance
            type = ident.value
            if peek&.type == :punct && peek.value == ","
              advance
              card = parse_card
            end
            punct(")")
          end
          if peek&.type == :ident && peek.value == "preprocess"
            advance
            punct(":")
            preprocess = ident.value
          end
          list << Document::Binding.new(capture, path, type, card, preprocess)
          skip_newlines
        end
        punct("}")
      end

      def parse_path
        parts = [ident.value]
        loop do
          token = peek
          break unless token&.type == :punct && PATH_CONTINUATION.include?(token.value)

          advance
          if token.value == "."
            parts << ".#{ident.value}"
          else
            punct("]")
            parts << "[]"
          end
        end
        parts.join
      end

      def parse_card
        pieces = []
        loop do
          token = peek
          break unless token&.type == :num ||
            (token&.type == :punct && CARD_CONTINUATION.include?(token.value))

          pieces << advance.value
        end
        pieces.join
      end

      # F6 v1: render specs as data - named variants of ordered segments.
      # Segments: field <path>, literal "<text>", cond <path> { segs }.
      # Conditions are field-presence only; expressions disallowed, so the
      # graduation to an output grammar stays mechanical.
      # F6 v1: derive specs - named field-composition templates
      # ("urn:{publisher}:{number}"); {field} interpolates from the bound
      # map. Tier-1 data, language-neutral by construction.
      def parse_derive(document)
        name = ident.value
        template = unquote(expect(:str).value)
        document.derive[name] = template
      end

      def parse_render(document)
        variant = ident.value
        punct("{")
        segments = document.render[variant] ||= []
        skip_newlines
        until peek&.type == :punct && peek.value == "}"
          segments << parse_render_segment(document)
          skip_newlines
        end
        punct("}")
      end

      def parse_render_segment(document)
        case (word = ident.value)
        when "field"
          { "type" => "field", "field" => ident.value }
        when "literal"
          { "type" => "literal", "text" => unquote(expect(:str).value) }
        when "cond"
          field = ident.value
          punct("{")
          then_segments = []
          skip_newlines
          until peek&.type == :punct && peek.value == "}"
            then_segments << parse_render_segment(document)
            skip_newlines
          end
          punct("}")
          { "type" => "cond", "field" => field, "then" => then_segments }
        else
          raise ParseError,
                "expected a render segment (field/literal/cond), got #{word.inspect}"
        end
      end

      def parse_preprocess(document)
        name = ident.value
        punct("{")
        steps = document.preprocess[name] ||= []
        skip_newlines
        until peek&.type == :punct && peek.value == "}"
          op = ident.value
          case op
          when "table_lookup"
            table = ident.value
            from = ident.value
            expect(:arrow)
            to = ident.value
            steps << { "op" => op, "table" => table, "from" => from, "to" => to }
          when "const_map"
            # One mapping entry per step; a multi-entry line emits
            # sequential steps preserving the declared order.
            loop do
              key = literal
              expect(:arrow)
              value = literal
              steps << { "op" => op, "table" => "", "from" => key, "to" => value }
              break unless accept_punct?(",")
            end
          when "default_when_absent"
            steps << { "op" => op, "table" => "", "from" => "", "to" => literal }
          when "rename"
            from = ident.value
            expect(:arrow)
            to = ident.value
            steps << { "op" => op, "table" => "", "from" => from, "to" => to }
          else
            raise ParseError.new("unknown preprocess op #{op.inspect}", peek&.offset)
          end
          skip_newlines
        end
        punct("}")
      end

      # A preprocess literal: a quoted string (unquoted), a bare
      # identifier, or a number (kept as its string form — the
      # vocabulary is string-valued).
      def literal
        token = peek
        case token&.type
        when :str, :istr, :sstr
          advance
          unquote(token.value)
        when :ident, :num
          advance
          token.value
        else
          raise ParseError.new("expected a preprocess literal, got #{token.inspect}", token&.offset)
        end
      end

      def accept_punct?(char)
        if peek&.type == :punct && peek.value == char
          advance
          true
        else
          false
        end
      end

      def unquote(raw)
        body = raw.start_with?("%") ? raw[2..] : raw
        body = body[1..-2]
        body.gsub(/\\(.)/) do
          case Regexp.last_match(1)
          when "n" then "\n"
          when "t" then "\t"
          when "r" then "\r"
          else Regexp.last_match(1)
          end
        end
      end
    end
  end
end
