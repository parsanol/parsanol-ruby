# frozen_string_literal: true

module Parsanol
  # Grammar serializer for native parser
  # Serializes Parslet atoms to JSON format expected by Rust parser
  #
  class GrammarSerializer
    # Serialize a Parslet grammar (root atom) to JSON string
    #
    # @param root [Parsanol::Atoms::Base] The root atom of the grammar
    # @param preserve_identity [Boolean] emit exactly one wire atom per
    #   Ruby atom, even when an atom is reached again through a recursive
    #   rule while its own children are still being serialized. Parslet
    #   compatibility needs this: its memo is keyed by atom identity, so a
    #   duplicated wire atom splits one memo entry in two and the native
    #   engine can pick a different alternative than the Ruby engine. The
    #   default keeps the established wire layout of strict grammars.
    # @param include_rule_names [Boolean] emit the optional `rule_names`
    #   table (`atom id => rule name`) for atoms the PARG compiler
    #   tagged with a rule name; consumed by native rule_path
    #   diagnostics (parsanol-ruby#646). Disabled for artifact baking so
    #   the canonical envelope wire is unchanged.
    # @return [String] JSON representation of the grammar
    def self.serialize(root, preserve_identity: false, include_rule_names: true)
      # Create fresh instance for each serialization
      # (state is specific to each grammar)
      new(preserve_identity: preserve_identity,
          include_rule_names: include_rule_names).serialize(root)
    end

    def initialize(preserve_identity: false, include_rule_names: true)
      @preserve_identity = preserve_identity
      @include_rule_names = include_rule_names
      @rule_names = {}
      @atoms = []
      @atom_cache = {} # object_id => atom_id for deduplication
      # Strong retention: cache keys are object_ids; without holding the
      # atoms, the GC can free one and a later allocation reuses its id,
      # aliasing to a stale wire atom (the #138 recycled-id class).
      @retained_atoms = []
    end

    # Main serialization method
    def serialize(root)
      root_id = serialize_atom(root)

      # Build JSON output directly to avoid intermediate Hash
      # This is faster than creating a Hash and calling to_json
      suffix = if @include_rule_names && !@rule_names.empty?
                 %(,"rule_names":#{@rule_names.to_json})
               else
                 ""
               end
      %({"atoms":#{@atoms.to_json},"root":#{root_id}#{suffix}})
    end

    # Grammar JSON for dynamic-atom callbacks: {"atoms":[...],"root":N}.
    # The Rust bridge inlines the referenced atoms into a self-contained
    # atom tree before running it.
    def self.atom_json(atom)
      serialize(atom)
    end

    private

    # Serialize a single atom and return its atom_id
    def serialize_atom(atom)
      # Check cache for deduplication
      cache_key = atom.object_id
      return @atom_cache[cache_key] if @atom_cache.key?(cache_key)

      # Entity atoms are special - they're just lazy references to other atoms
      # Don't create a new atom, just resolve and return the referenced atom_id
      return serialize_entity(atom) if atom.is_a?(Parsanol::Atoms::Entity)

      # Reserve the id before the children, as serialize_entity does, so a
      # recursive path back to this atom reuses it instead of emitting a
      # second copy. StateSwitch also resolves its arm targets while
      # serializing its body (#1001), so it always reserves first.
      if @preserve_identity ||
          atom.is_a?(Parsanol::Atoms::StateSwitch) ||
          atom.is_a?(Parsanol::Atoms::StateSwitchCond)
        atom_id = @atoms.size
        @atom_cache[cache_key] = atom_id
        @retained_atoms << atom
        @atoms << nil
        @atoms[atom_id] = serialize_body(atom)
        record_rule_name(atom, atom_id)
        return atom_id
      end

      serialized = serialize_body(atom)

      # Now reserve an atom_id and cache
      atom_id = @atoms.size
      @atom_cache[cache_key] = atom_id
      @retained_atoms << atom
      @atoms << serialized
      record_rule_name(atom, atom_id)

      atom_id
    end

    # Record a PARG compiler rule-name tag (parsanol-ruby#646) against
    # the atom id it was assigned. Only `diagnostic_rule_name` counts
    # (an Entity's own `rule_name` is the reference name).
    def record_rule_name(atom, atom_id)
      return unless @include_rule_names
      return if atom.is_a?(Parsanol::Atoms::Entity)

      name = atom.respond_to?(:diagnostic_rule_name) ? atom.diagnostic_rule_name : nil
      return if name.nil? || name.to_s.empty?

      @rule_names[atom_id] = name.to_s
    end

    def serialize_body(atom)
      # Serialize based on atom type first (recursively)
      case atom
      when Parsanol::Atoms::Str
        serialize_str(atom)
      when Parsanol::Atoms::Re
        serialize_re(atom)
      when Parsanol::Atoms::Sequence
        serialize_sequence(atom)
      when Parsanol::Atoms::Alternative
        serialize_alternative(atom)
      when Parsanol::Atoms::Repetition
        serialize_repetition(atom)
      when Parsanol::Atoms::Named
        serialize_named(atom)
      when Parsanol::Atoms::Lookahead
        serialize_lookahead(atom)
      when Parsanol::Atoms::Capture
        serialize_capture(atom)
      when Parsanol::Atoms::Scope
        serialize_scope(atom)
      when Parsanol::Atoms::StateSet
        serialize_state_set(atom)
      when Parsanol::Atoms::StatePush
        serialize_state_push(atom)
      when Parsanol::Atoms::StatePop
        serialize_state_pop(atom)
      when Parsanol::Atoms::StatePeek
        serialize_state_peek(atom)
      when Parsanol::Atoms::StateShift
        serialize_state_shift(atom)
      when Parsanol::Atoms::StateInc
        serialize_state_inc(atom)
      when Parsanol::Atoms::StateDec
        serialize_state_dec(atom)
      when Parsanol::Atoms::StateCount
        serialize_state_count(atom)
      when Parsanol::Atoms::StateCopy
        serialize_state_copy(atom)
      when Parsanol::Atoms::StateEq
        serialize_state_eq(atom)
      when Parsanol::Atoms::StateMatch
        serialize_state_match(atom)
      when Parsanol::Atoms::StateSwitch
        serialize_state_switch(atom)
      when Parsanol::Atoms::StateSwitchCond
        serialize_state_switch_cond(atom)
      when Parsanol::Atoms::StateMapSet
        serialize_state_map_set(atom)
      when Parsanol::Atoms::StateMapMatch
        serialize_state_map_match(atom)
      when Parsanol::Atoms::StateMapEq
        serialize_state_map_eq(atom)
      when Parsanol::Atoms::StateSeed
        serialize_state_seed(atom)
      when Parsanol::Atoms::Token
        # rs#1105: the parser-side token reference.
        { "Token" => { "name" => atom.name } }
      when Parsanol::Atoms::Tokens
        # rs#1105: the lexer token layer wrapper (entry root).
        serialize_tokens(atom)
      when Parsanol::Atoms::CustomRef
        serialize_custom_ref(atom)
      when Parsanol::Atoms::Dynamic
        serialize_dynamic(atom)
      when Parsanol::Atoms::TriviaCapture
        # parsanol-ruby#152: the capture wrapper carries
        # its marker table so the native engine records
        # comment-shaped units into the pending channel
        # and attaches them to the next Named capture
        # under `comments:`. A distinct variant keeps the
        # declared gate: engines predating it reject
        # capture-carrying artifacts loudly.
        serialize_trivia_capture(atom)
      when Parsanol::Atoms::Trivia
        # Wire-distinct from Ignore (rs#172): the Rust
        # engine suppresses trivia-position diagnostics by
        # atom kind. Engines predating the Trivia tag
        # reject skip-carrying artifacts loudly (unknown
        # variant), which is the declared gate.
        serialize_trivia(atom)
      when Parsanol::Atoms::Constant
        # rs#137 follow-up: coradoc-markdown's Output
        # atoms — empty match yielding a wire constant.
        { "Constant" => { "value" => serialize_constant_value(atom.value) } }
      when Parsanol::Atoms::Lookbehind
        # rs#137/#163: the behind-window test — a fixed
        # literal window or an end-anchored regex (the
        # CommonMark flanking form).
        look = if atom.regex?
                 { "Regex" => { "source" => atom.regex_source } }
               else
                 { "Literal" => { "count" => atom.count,
                                  "pattern" => atom.pattern } }
               end
        { "Lookbehind" => { "look" => look,
                            "positive" => atom.positive } }
      when Parsanol::Atoms::WordBoundary
        # parsanol-ruby#642: the zero-width word-boundary predicate.
        { "WordBoundary" => { "positive" => atom.positive } }
      when Parsanol::Atoms::Viable
        # rs#1210: the continuation-viability predicate.
        { "Viable" => {} }
      when Parsanol::Atoms::Ignored
        serialize_ignored(atom)
      else
        # Fallback for unknown atom types
        serialize_unknown(atom)
      end
    end

    def serialize_str(atom)
      {
        "Str" => {
          "pattern" => atom.str,
        },
      }
    end

    def serialize_re(atom)
      # Ruby's Regexp#to_s produces "(?-mix:pattern)" format
      # The pattern must reach the Rust regex engine verbatim, including
      # inline flag groups: stripping (?i:...) silently turned every
      # case-insensitive regex into a case-sensitive one on the native
      # path (the Ruby atom still compiled it with the flag, so the two
      # engines disagreed). Rust regex understands the same inline groups.
      pattern = atom.match
      {
        "Re" => {
          "pattern" => pattern,
        },
      }
    end

    def serialize_sequence(atom)
      atom_ids = atom.parslets.map { |p| serialize_atom(p) }
      {
        "Sequence" => {
          "atoms" => atom_ids,
        },
      }
    end

    def serialize_alternative(atom)
      atom_ids = atom.alternatives.map { |p| serialize_atom(p) }
      {
        "Alternative" => {
          "atoms" => atom_ids,
        },
      }
    end

    def serialize_repetition(atom)
      payload = {
        "atom" => serialize_atom(atom.parslet),
        "min" => atom.min,
        "max" => atom.max,
        "tag" => atom.result_tag == :maybe ? "Maybe" : "Repetition",
      }
      # A lazy repetition is a distinct wire variant (parsanol-ruby#641):
      # engines predating it reject the unknown variant loudly instead of
      # silently executing greedy semantics.
      { atom.lazy ? "LazyRepetition" : "Repetition" => payload }
    end

    def serialize_named(atom)
      {
        "Named" => {
          "name" => atom.name.to_s,
          "atom" => serialize_atom(atom.parslet),
        },
      }
    end

    def serialize_entity(atom)
      # Entity is a lazy reference - resolve it to the actual parslet
      # Cache FIRST before resolving to handle circular references
      cache_key = atom.object_id

      # Reserve an atom_id and cache it before resolving
      # This prevents infinite recursion when a rule references itself
      atom_id = @atoms.size
      @atom_cache[cache_key] = atom_id
      @retained_atoms << atom

      # Add a placeholder that will be replaced
      @atoms << nil
      # An alias rule (`a = b`) has an Entity body atom tagged with the
      # alias name; record it against the Entity wrapper's atom id.
      if @include_rule_names && atom.respond_to?(:diagnostic_rule_name) &&
          atom.diagnostic_rule_name
        @rule_names[atom_id] = atom.diagnostic_rule_name.to_s
      end

      parslet = begin
        atom.parslet
      rescue StandardError
        nil
      end

      # Serialize the resolved parslet via the normal dispatch. A
      # uniform Entity reference keeps every atom type supported here
      # (a duplicated inline table once dropped Dynamic/Capture/Scope
      # and made every rule-wrapped Dynamic atom unserializable).
      @atoms[atom_id] = if parslet
                          { "Entity" => { "atom" => serialize_atom(parslet) } }
                        else
                          # If the entity's block returns nil, create a placeholder that will fail
                          {
                            "Str" => {
                              "pattern" => "\x00__UNIMPLEMENTED_ENTITY_#{atom.name}__",
                            },
                          }
                        end
      atom_id
    end

    def serialize_lookahead(atom)
      {
        "Lookahead" => {
          "atom" => serialize_atom(atom.bound_parslet),
          "positive" => atom.positive,
        },
      }
    end

    def serialize_capture(atom)
      # Capture stores matched text for later reference by Dynamic atoms.
      # Now properly serialized for native parser support (parsanol-rs 0.3.0+).
      {
        "Capture" => {
          "name" => atom.capture_key.to_s,
          "atom" => serialize_atom(atom.inner_atom),
        },
      }
    end

    def serialize_scope(atom)
      # Scope creates an isolated capture context.
      # Captures made within scope are discarded when scope exits.
      inner = begin
        atom.block.call
      rescue StandardError
        nil
      end
      return serialize_unknown(atom) unless inner

      {
        "Scope" => {
          "atom" => serialize_atom(inner),
        },
      }
    end

    # The state atoms emit every field of the wire shape with an
    # explicit null for the absent alternative, matching the Rust
    # enum's serde serialization byte-for-byte (the envelope parity
    # gate compares compiled JSON values).
    def serialize_state_set(atom)
      payload = { "slot" => atom.slot.to_s, "value" => nil, "expr" => nil }
      if atom.atom
        payload["expr"] = serialize_atom(atom.atom)
      else
        payload["value"] = atom.value
      end
      { "StateSet" => payload }
    end

    def serialize_state_push(atom)
      payload = { "slot" => atom.slot.to_s, "value" => nil, "expr" => nil }
      if atom.atom
        payload["expr"] = serialize_atom(atom.atom)
      else
        payload["value"] = atom.value
      end
      { "StatePush" => payload }
    end

    def serialize_state_pop(atom)
      { "StatePop" => { "slot" => atom.slot.to_s } }
    end

    def serialize_state_peek(atom)
      { "StatePeek" => { "slot" => atom.slot.to_s } }
    end

    def serialize_state_shift(atom)
      { "StateShift" => { "slot" => atom.slot.to_s } }
    end

    def serialize_state_inc(atom)
      { "StateInc" => { "slot" => atom.slot.to_s } }
    end

    def serialize_state_dec(atom)
      { "StateDec" => { "slot" => atom.slot.to_s } }
    end

    def serialize_state_count(atom)
      { "StateCount" => { "slot" => atom.slot.to_s, "value" => atom.value } }
    end

    def serialize_state_copy(atom)
      { "StateCopy" => { "src" => atom.src.to_s, "dst" => atom.dst.to_s } }
    end

    def serialize_state_eq(atom)
      { "StateEq" => { "slot" => atom.slot.to_s, "value" => atom.value } }
    end

    def serialize_state_match(atom)
      { "StateMatch" => { "slot" => atom.slot.to_s } }
    end

    def serialize_state_switch(atom)
      arms = atom.arms.transform_keys(&:to_s)
      # #1001: emit the resolved target atom ids beside the rule names
      # so arms reach capture-bearing rules (never Named-wrapped) in the
      # Rust artifact runtime; the names stay for older engines.
      arm_targets = {}
      arms.each_value do |rule|
        key = rule.to_s
        arm_targets[key] ||= serialize_atom(atom.resolve(key))
      end
      default = atom.default
      default_target = default && serialize_atom(atom.resolve(default.to_s))
      {
        "StateSwitch" => {
          "slot" => atom.slot.to_s,
          "arms" => arms,
          "default" => default,
          "arm_targets" => arm_targets,
          "default_target" => default_target,
        },
      }
    end

    def serialize_state_switch_cond(atom)
      arms = atom.arms.map do |arm|
        payload = {
          "op" => arm[:op].to_s,
          "text" => nil,
          "int" => nil,
          "slot" => nil,
          "rule" => arm[:rule].to_s,
          "target" => serialize_atom(atom.resolve(arm[:rule].to_s)),
        }
        case arm[:kind]
        when :text then payload["text"] = arm[:value]
        when :int then payload["int"] = arm[:value]
        when :slot then payload["slot"] = arm[:value].to_s
        end
        payload
      end
      default = atom.default
      default_target = default && serialize_atom(atom.resolve(default.to_s))
      {
        "StateSwitchCond" => {
          "slot" => atom.slot.to_s,
          "key" => atom.key,
          "arms" => arms,
          "default" => default,
          "default_target" => default_target,
        },
      }
    end

    def serialize_state_map_set(atom)
      payload = { "slot" => atom.slot.to_s, "key" => atom.key.to_s,
                  "value" => nil, "expr" => nil }
      if atom.atom
        payload["expr"] = serialize_atom(atom.atom)
      else
        payload["value"] = atom.value
      end
      { "StateMapSet" => payload }
    end

    def serialize_state_map_match(atom)
      { "StateMapMatch" => { "slot" => atom.slot.to_s, "key" => atom.key.to_s } }
    end

    def serialize_state_map_eq(atom)
      { "StateMapEq" => { "slot" => atom.slot.to_s, "key" => atom.key.to_s,
                          "value" => atom.value } }
    end

    def serialize_state_seed(atom)
      defaults = {}
      atom.defaults.each { |slot, value| defaults[slot.to_s] = value }
      {
        "StateSeed" => {
          "defaults" => defaults,
          "atom" => serialize_atom(atom.atom),
        },
      }
    end

    # The lexer token layer wrapper (rs#1105): the entry root's atom
    # first (the Rust frontend's walk order), then every token rule's
    # body in mode declaration order, then the wrapper itself. The modes
    # map is keyed in sorted order, mirroring the Rust BTreeMap.
    def serialize_tokens(atom)
      inner = serialize_atom(atom.atom)
      layer = atom.layer
      entries = layer.modes.map do |mode|
        rules = mode.rules.map do |rule|
          {
            "name" => rule.name,
            "atom" => serialize_atom(rule.atom),
            "commands" => rule.commands.map { |command| serialize_token_command(command) },
          }
        end
        [mode.name, rules]
      end
      modes = entries.sort_by { |name, _| name }.to_h
      {
        "Tokens" => {
          "layer" => { "default_mode" => layer.default_mode, "modes" => modes },
          "atom" => inner,
        },
      }
    end

    # ANTLR lexer commands serialize by shape: unit variants are bare
    # tags, tuple variants are externally-tagged objects (serde's
    # default enum representation).
    def serialize_token_command(command)
      case command.kind
      when :skip then "Skip"
      when :more then "More"
      when :pop_mode then "PopMode"
      when :type then { "Type" => command.arg }
      when :channel then { "Channel" => command.arg }
      when :mode then { "Mode" => command.arg }
      when :push_mode then { "PushMode" => command.arg }
      else
        raise Parsanol::Native::UnsupportedGrammar,
              "unknown lexer command #{command.kind.inspect}"
      end
    end

    def serialize_custom_ref(atom)
      { "CustomRef" => { "name" => atom.name } }
    end

    def serialize_dynamic(atom)
      # Dynamic evaluates a Ruby block at parse time.
      # Register the block and get a callback ID for FFI.
      callback_id = Parsanol::Native::Dynamic.register(atom.block)

      {
        "Dynamic" => {
          "callback_id" => callback_id,
        },
      }
    end

    def serialize_unknown(atom)
      # Fail fast at registration (TODO.perf/8 item 4): a never-matching
      # placeholder here used to turn into a parse-time failure that the
      # native tier silently recovered from with a full Ruby reparse.
      raise Parsanol::Native::UnsupportedGrammar,
            "the native backend cannot express #{atom.class} atoms; " \
            "parse this grammar with mode: :ruby"
    end

    def serialize_constant_value(value)
      case value
      when nil then "Nil" # unit variant serializes as the bare tag
      when true, false then { "Bool" => value }
      when Integer then { "Int" => value }
      when String then { "Str" => value }
      when Array then { "Array" => value.map { |v| serialize_constant_value(v) } }
      when Hash
        { "Hash" => value.map { |k, v| [k.to_s, serialize_constant_value(v)] } }
      else
        raise UnsupportedGrammar,
              "constant atoms carry nil/bool/int/string/array/hash values " \
              "(got #{value.class}); restructure the grammar for native parsing"
      end
    end

    def serialize_trivia_capture(atom)
      inner_id = serialize_atom(atom.wrapped_atom)
      payload = {
        "atom" => inner_id,
        # a whitespace-only trivia declaration (whitespace: :space with
        # no capture:) has no capturer map — the wire field is optional
        # (relaton with the expressir grammar, parsanol-ruby#180)
        "rules" => atom.capturers&.map { |marker, label| [marker, label.to_s] } || [],
      }
      # parsanol-ruby#180: the optional whitespace kind — units that
      # match no marker record under it (source-preserving grammars).
      # Optional on the wire: engines predating it deserialize and
      # simply don't record whitespace units (documented caveat).
      payload["whitespace"] = atom.whitespace_kind.to_s if atom.whitespace_kind
      { "TriviaCapture" => payload }
    end

    def serialize_trivia(atom)
      inner_id = serialize_atom(atom.wrapped_atom)
      {
        "Trivia" => {
          "atom" => inner_id,
        },
      }
    end

    def serialize_ignored(atom)
      inner_id = serialize_atom(atom.wrapped_atom)
      {
        "Ignore" => {
          "atom" => inner_id,
        },
      }
    end
  end
end
