# frozen_string_literal: true

# Base class for constructing PEG parsers. Provides a declarative DSL for
# defining grammar rules and designating the root (entry point) rule.
#
# @example Define a simple parser
#   class NumberParser < Parsanol::Parser
#     rule(:digit) { match('[0-9]') }
#     rule(:number) { digit.repeat(1) }
#     root(:number)
#   end
#
#   NumberParser.new.parse("123")  # => "123"
#
# Parser classes can be embedded within other parsers, enabling grammar
# composition and reuse.
#
# @example Composing parsers
#   class InnerParser < Parsanol::Parser
#     root :inner
#     rule(:inner) { str('x').repeat(3) }
#   end
#
#   class OuterParser < Parsanol::Parser
#     root :outer
#     rule(:outer) { str('a') >> InnerParser.new >> str('a') }
#   end
#
#   OuterParser.new.parse("axxxa")  # => "axxxa"
#
# Inspired by parser combinator and parsing expression grammar patterns.
#
module Parsanol
  class Parser < Parsanol::Atoms::Base
    include Parsanol

    # The unset skip declaration (frozen shareable): the readers return
    # its nil fields.
    EMPTY_SKIP_SETTINGS = {
      rule_name: nil, captures: nil, whitespace: nil, exempt: nil
    }.freeze

    class << self
      # Declares the root (entry point) rule for this parser.
      # The root is where parsing begins when #parse is called.
      #
      # @param rule_name [Symbol] name of the rule to use as root
      #
      # @example
      #   class MyParser < Parsanol::Parser
      #     rule(:document) { ... }
      #     root(:document)  # parsing starts here
      #   end
      #
      def root(rule_name)
        # Remove any existing root method before redefining
        undef_method :root if method_defined?(:root)
        Parsanol::RactorSupport.define_shareable_method(self, :root) do
          atom = __send__(rule_name)
          skip_name = self.class.skip_rule_name
          if skip_name
            Parsanol::Skip.inject(self, atom, skip_name,
                                  captures: self.class.skip_captures,
                                  whitespace: self.class.skip_whitespace,
                                  exempt: self.class.skip_exempt)[0]
          else
            atom
          end
        end
      end

      # Declares the grammar's skip rule (parsanol-ruby#134 DSL
      # surface): an optional match of the named rule is injected
      # before every terminal of the root's rule tree, and the entry
      # takes leading and trailing skips. The referenced rule (and
      # everything it references) builds without injection; it must be
      # non-nullable. Order-independent with +root+.
      #
      # +capture:+ (parsanol-ruby#180) declares trivia capturers — a
      # map of rule name to kind label. Units of the skip rule
      # matching a capturer's leading literal attach to the next
      # Named capture under +comments:+ (the PARG
      # `skip = trivia capture: comments` shape) instead of being
      # discarded; whitespace-shaped units never record.
      #
      # +exempt:+ (parsanol-ruby#195) lists rule names whose bodies
      # build WITHOUT injection — the DSL mirror of the PARG
      # compiler's automatic skip-rule-closure exemption. Declare it
      # for rules that manage their own trivia explicitly (expressir's
      # remark rules): a wrapper inside them consumes text the rule
      # itself captures, corrupting the value and double-recording it.
      #
      # @example
      #   class MyParser < Parsanol::Parser
      #     rule(:spaces) { match(/[ \t]/).repeat(1) }
      #     rule(:word) { match(/[a-z]/).repeat(1).as(:w) }
      #     rule(:doc) { word >> str(",") >> word }
      #     skip :spaces
      #     root :doc
      #   end
      #
      # @example capturing comments
      #   rule(:trivia) { spaces | line_comment }
      #   rule(:line_comment) { str("//") >> match(/[^\n]/).repeat }
      #   skip :trivia, capture: { line_comment: :line_comment }
      #
      def skip(rule_name, capture: nil, whitespace: nil, exempt: nil)
        settings = Parsanol::RactorSupport.shareable_value(
          { rule_name: rule_name, captures: capture,
            whitespace: whitespace, exempt: exempt },
        )
        if Parsanol::RactorSupport.main_ractor?
          @skip_settings = settings
        else
          Parsanol::Context.current.parser_skip_settings[self] = settings
        end
        nil
      end

      # The declared skip settings (a shareable Hash). The main Ractor's
      # declaration is the class instance variable; a declaration made
      # inside a non-main Ractor (which may not write a class instance
      # variable) lives in that Ractor's Context (ruby#718).
      def skip_settings
        local = Parsanol::Context.current.parser_skip_settings[self]
        return local if local

        @skip_settings || EMPTY_SKIP_SETTINGS
      end

      # The declared skip rule name, or nil (class-level; subclasses
      # inherit unless they declare their own).
      def skip_rule_name
        skip_settings[:rule_name]
      end

      # The declared capturer map ({rule => kind label}), or nil —
      # see {.skip}.
      def skip_captures
        skip_settings[:captures]
      end

      # The declared whitespace kind (units matching no capturer
      # record under it), or nil — see {.skip}.
      def skip_whitespace
        skip_settings[:whitespace]
      end

      # The declared exemption list (rule names whose bodies build
      # without injection), or nil — see {.skip}.
      def skip_exempt
        skip_settings[:exempt]
      end
    end

    # Delegates matching to the root rule.
    #
    # @param src [Parsanol::Source] input source
    # @param ctx [Parsanol::Atoms::Context] parsing context
    # @param should_consume_all [Boolean] require complete consumption
    # @return [Array(Boolean, Object)] parse result
    #
    def try(src, ctx, should_consume_all)
      root.try(src, ctx, should_consume_all)
    end

    # Formats this parser for display (delegates to root rule).
    #
    # @param prec [Integer] precedence level
    # @return [String] formatted representation
    #
    def to_s_inner(prec)
      root.to_s(prec)
    end

    # Entry point for visitor traversal from parser root.
    #
    # @param visitor [Object] visitor object
    def accept(visitor)
      visitor.visit_parser(root)
    end

    # Unified parsing interface with mode selection support.
    #
    # All parse modes return results with Slice objects that contain
    # position information (offset, length, line, column). This enables
    # source code extraction, error reporting, and remark attachment.
    #
    # @param input [String] the string to parse
    # @param mode_or_opts [Symbol, Hash] parsing mode or options hash
    # @param kwargs [Hash] additional keyword options
    #
    # Modes:
    # - :ruby - Pure Ruby parsing (always available, returns Slices with position)
    # - :native - Use Rust extension if available, fallback to Ruby
    # - :json - Return JSON string with position info for each value
    #
    # Options:
    # - :reporter - Custom error reporter instance
    # - :prefix - Allow partial matching (default: false)
    # - :compatibility - :strict (default), or :parslet for legacy memo
    #   decisions. Auto mode selects native when available; an older native
    #   extension without the compatibility entrypoint raises unsupported.
    #
    # @return [Hash, Array, Parsanol::Slice] parsed result with position info
    # @raise [Parsanol::ParseFailed] when parsing fails
    #
    # @example Parse and access position info
    #   result = parser.parse("hello")
    #   result[:name].offset         # => 0
    #   result[:name].line_and_column # => [1, 1]
    #   result[:name].to_s           # => "hello"
    #
    def parse(input, mode_or_opts = {}, **kwargs)
      opts =
        if mode_or_opts.is_a?(Hash)
          mode_or_opts.merge(kwargs)
        elsif mode_or_opts.nil?
          kwargs
        else
          # New API: parse(input, :mode, **options)
          kwargs[:mode] = mode_or_opts
          kwargs
        end
      # parse(input, {mode: :ruby, ...}) is the same call shape a subclass
      # forwarding options via super produces; :mode must be honored
      # wherever it appears, or those callers silently get the native path.
      compatibility = opts.fetch(:compatibility, :strict)
      unless %i[strict parslet].include?(compatibility)
        raise ArgumentError, "Unknown compatibility policy: #{compatibility}"
      end

      requested_mode = opts.delete(:mode)
      mode = requested_mode ||
        if compatibility == :parslet
          native_available_for_parse? ? :native : :ruby
        else
          native_available_for_parse? && native_expressible? ? :native : :ruby
        end
      if compatibility == :parslet && mode == :json
        raise NotImplementedError, "Parslet compatibility does not yet support JSON mode"
      end

      case mode
      when :ruby
        super(input, opts)
      when :native
        parse_native(input, opts)
      when :json
        parse_json(input, opts)
      else
        raise ArgumentError,
              "Unknown mode: #{mode}. Valid modes: :ruby, :native, :json"
      end
    end

    # Parses multiple inputs in batch mode.
    #
    # @param inputs [Array<String>] strings to parse
    # @param mode [Symbol] parsing mode (:ruby, :native, or :json)
    # @param opts [Hash] additional options
    # @return [Array] array of parse results
    #
    def parse_batch(inputs, mode: :ruby, **opts)
      inputs.map { |str| parse(str, mode: mode, **opts) }
    end

    # Clear the Rust grammar cache to free memory.
    #
    # @return [nil]
    # @raise [LoadError] if native parser is not available
    def clear_grammar_cache
      Parsanol::Native.clear_grammar_cache
    end

    # Get the current number of cached grammars in Rust.
    #
    # @return [Integer] number of cached grammars
    # @raise [LoadError] if native parser is not available
    def grammar_cache_size
      Parsanol::Native.grammar_cache_size
    end

    # Get the grammar cache capacity.
    #
    # @return [Integer] maximum cache capacity
    # @raise [LoadError] if native parser is not available
    def grammar_cache_capacity
      Parsanol::Native.grammar_cache_capacity
    end

    # Get cache statistics for both Ruby and Rust caches.
    #
    # @return [Hash] cache statistics including Ruby GRAMMAR_CACHE and Rust grammar cache
    # @raise [LoadError] if native parser is not available for Rust stats
    def cache_stats
      Parsanol::Native.cache_stats
    end

    private

    # Dispatches to the appropriate parsing backend based on mode.
    #
    # @param mode [Symbol] the parsing mode
    # @param input [String] input to parse
    # @param opts [Hash] parsing options
    # @return [Object] parse result
    #
    def dispatch_parse(mode, input, opts)
      case mode
      when :ruby
        # Call base class parse directly (send needed since parse is defined in parent)
        Parsanol::Atoms::Base.instance_method(:parse).bind_call(self, input,
                                                                opts)
      when :native
        parse_native(input, opts)
      when :json
        parse_json(input, opts)
      else
        raise ArgumentError,
              "Unknown mode: #{mode}. Valid modes: :ruby, :native, :json"
      end
    end

    # Native extension parsing with Ruby fallback.
    # Returns results with Slice objects containing position info.
    #
    # @param input [String] input to parse
    # @param opts [Hash] parsing options
    # @return [Object] parse result with Slice objects for position info
    #
    def parse_native(input, opts)
      if opts[:compatibility] == :parslet
        if opts[:prefix]
          raise NotImplementedError, "Native Parslet compatibility does not yet support prefix mode"
        end

        return Parsanol::Native.parse(root, input, compatibility: :parslet)
      end

      unless Parsanol::Native.available?
        Parsanol::Atoms::Base.instance_method(:parse).bind_call(self, input,
                                                                opts)
        return
      end

      if opts.key?(:prefix) && opts[:prefix]
        value, _end_pos = Parsanol::Native.parse_prefix(root, input)
        return value
      end

      Parsanol::Native.parse(root, input)
    rescue Parsanol::ParseFailed => e
      feed_native_reporter(opts[:reporter], input, e)
      raise
    end

    # On Rubies before 3.4 a non-main Ractor cannot autoload constants;
    # fall back to the Ruby engine instead of raising while resolving
    # Parsanol::Native from a worker.
    def native_available_for_parse?
      Parsanol::Native.available?
    rescue StandardError => e
      raise unless defined?(Ractor::UnsafeError) &&
        e.is_a?(Ractor::UnsafeError)

      false
    end
    private :native_available_for_parse?

    # Public expressibility check (GH-71): true when the Rust native
    # backend can run this grammar, false when it must run on the Ruby
    # engine (Dynamic/custom atoms). Use it to pick an engine
    # explicitly via parse(input, mode: :native | :ruby).
    #
    # The degradation warning prints once per reason per process — not
    # per parser instance and not per parse.
    def native_expressible?
      # The ext attaches its methods lazily (available? triggers the load);
      # without this guard a first-touch call NoMethodErrors inside the
      # serializer (Dynamic.register -> Native.register_callback).
      return false unless native_available_for_parse?

      # The ffi tier (JRuby/TruffleRuby, or an MRI whose platform gem
      # carries no binary for this Ruby — e.g. Ruby 4.1 before a 4.1
      # build exists) has no MRI grammar handles: serialize_grammar is
      # the expressibility check and Native.parse routes to Ffi.parse.
      if Parsanol::Native::Parser.extension_loaded?
        Parsanol::Native::Parser.grammar_handle(root)
      else
        Parsanol::Native::Parser.serialize_grammar(root)
      end
      true
    rescue Parsanol::Native::UnsupportedGrammar => e
      # One-shot warnings are Context information: this Ractor's Context.
      warned = Parsanol::Context.current.unsupported_warnings
      unless warned.key?(e.message)
        warned[e.message] = true
        warn "parsanol: parsing with the Ruby engine (#{e.message})"
      end
      false
    end
    public :native_expressible?

    # Feed the native deepest-failure diagnostics to a user-supplied
    # reporter: one err_at event carrying the cause the native engine
    # already produced. The full per-atom event stream of the Ruby
    # engine remains available via an explicit `mode: :ruby`.
    def feed_native_reporter(reporter, input, error)
      return unless reporter.is_a?(Parsanol::ErrorReporter::Base)

      source = Parsanol::Source.new(input)
      cause = error.parse_failure_cause
      reporter.err_at(nil, source, error.message, cause ? cause.position : 0)
    end

    # JSON output mode - returns JSON with position info.
    # All Slice values are serialized with their position information.
    #
    # @param input [String] input to parse
    # @param opts [Hash] parsing options
    # @return [String] JSON representation with position info
    #
    def parse_json(input, opts)
      if Parsanol::Native.available?
        grammar_def = Parsanol::Native.serialize_grammar(root)
        outcome = Parsanol::Native.parse(grammar_def, input)
        outcome.to_json
      else
        parse_ruby(input, opts).to_json
      end
    end
  end
end
