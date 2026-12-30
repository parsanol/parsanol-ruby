# frozen_string_literal: true

# Parsanol - A high-performance PEG parser construction library for Ruby.
#
# Typical usage:
#
#   require 'parsanol'
#
#   class MyParser < Parsanol::Parser
#     rule(:a) { str('a').repeat }
#     root(:a)
#   end
#
#   result = MyParser.new.parse('aaaa')   # => 'aaaa'@0
#
# Parsanol provides a declarative DSL for constructing parsers using PEG
# (Parsing Expression Grammar) semantics. The library is designed as a
# high-performance, feature-rich alternative to Parslet.
#
# == Two-Stage Parsing
#
# Parsing is typically done in two stages:
#
# 1. Parse the input string to produce an intermediate tree
# 2. Transform the tree into an application-specific AST
#
# This separation allows grammar changes without affecting downstream code.
#
# == Error Handling
#
# Failed parses raise {Parsanol::ParseFailed} with detailed error information:
#
#   begin
#     parser.parse(invalid_input)
#   rescue Parsanol::ParseFailed => e
#     puts e.parse_failure_cause.ascii_tree
#   end
#
# Inspired by Parslet (MIT License).

module Parsanol
  # The PARG grammar language (text source -> checksummed artifact).
  autoload :PARG, "parsanol/parg"

  # Machine-readable parse diagnostics (parsanol-ruby#646).
  autoload :ParseDiagnostic, "parsanol/parse_diagnostic"

  # Hook to extend including classes with ClassMethods.
  def self.included(base)
    base.extend(ClassMethods)
  end

  # Raised when the GRAMMAR itself is malformed — detected before any
  # input is parsed. The canonical case: an ordered-choice branch that
  # can match empty input while not being last, which commits to its
  # empty match and permanently shadows every later branch.
  class GrammarError < StandardError; end

  # Exception raised when parsing fails. Contains detailed error information
  # in the #parse_failure_cause attribute and a machine-readable
  # #diagnostic (parsanol-ruby#646).
  class ParseFailed < StandardError
    def initialize(message, cause = nil, diagnostic: nil)
      super(message)
      @parse_failure_cause = cause
      @diagnostic = diagnostic
    end

    # Detailed cause of the parse failure.
    # @return [Parsanol::Cause]
    attr_reader :parse_failure_cause

    # Attach a structured diagnostic after construction (the PARG
    # artifact layer enriches failures the engine described only by
    # cause).
    # @return [self]
    def attach_diagnostic(diagnostic)
      @diagnostic = diagnostic
      self
    end

    # The structured diagnostic for this failure
    # (@return [Parsanol::ParseDiagnostic, nil]). Built lazily from the
    # cause tree when the engine did not hand one over directly.
    def diagnostic
      return @diagnostic if @diagnostic
      return nil unless @parse_failure_cause

      @diagnostic = Parsanol::ParseDiagnostic.from_cause(@parse_failure_cause)
    end
  end

  # Raised when the native engine stops because the input nests deeper
  # than its recursion limit. A subclass of ParseFailed with the same
  # message and cause, so existing rescues behave as before; callers that
  # want to retry on another engine can rescue this class instead of
  # matching the message.
  class RecursionLimitExceeded < ParseFailed; end

  # Class methods added to classes that include Parsanol.
  module ClassMethods
    # Enable automatic rule optimization for all rules in this parser.
    # Optimizations include quantifier simplification, sequence flattening,
    # choice reordering, and lookahead simplification.
    #
    # NOTE: Optimizations are DISABLED BY DEFAULT as of v3.1.0.
    # Use this method to opt-in for complex grammars.
    def optimize_rules!(enable = true)
      if Parsanol::RactorSupport.main_ractor?
        @optimize_rules = enable
      else
        Parsanol::Context.current.class_optimize_rules[self] = enable
      end
      enable
    end

    # Disable automatic rule optimization.
    def disable_optimization!
      optimize_rules!(false)
    end

    # Check if rule optimization is enabled.
    # @return [Boolean]
    def optimize_rules?
      # The unset default is false; read without writing so a non-main
      # Ractor (which may not set a class instance variable) and a
      # shareable class both read it. A declaration made inside the
      # running Ractor lives in its Context (Context#class_optimize_rules).
      local = Parsanol::Context.current.class_optimize_rules[self]
      return local unless local.nil?

      @optimize_rules.nil? ? false : @optimize_rules
    end

    # Define a named grammar rule. Creates a method that returns an Entity atom.
    # Rules are memoized for efficiency.
    #
    # @param name [Symbol] the rule name
    # @param opts [Hash] options (:label for custom labeling)
    # @yield block that returns the rule's parser atom
    def rule(name, opts = {}, &definition)
      label = opts[:label]
      shared_definition = Parsanol::RactorSupport.shareable_proc(definition)
      undef_method name if method_defined? name
      Parsanol::RactorSupport.define_shareable_method(self, name) do
        # The memo lives in the running Ractor's Context, keyed by this
        # parser instance — never in an instance variable: a shareable
        # parser (`Ractor.make_shareable(parser)`) is frozen, and the old
        # `@rule_cache ||=` write raised FrozenError on the first parse
        # (ruby#728).
        cache = Parsanol::Context.current.rule_cache[self] ||= {}
        return cache[name] if cache.key?(name)

        wrapper = proc {
          atom = instance_eval(&shared_definition)

          if self.class.optimize_rules?
            atom = Parsanol::Optimizer.simplify_quantifiers(atom)
            atom = Parsanol::Optimizer.simplify_sequences(atom)
            atom = Parsanol::Optimizer.simplify_choices(atom)
            atom = Parsanol::Optimizer.simplify_lookaheads(atom)
          end

          atom
        }

        cache[name] = Atoms::Entity.new(name, label, &wrapper)
      end
    end
  end

  # Helper class for bracket notation character class matching.
  # @api private
  class CharacterClassBuilder
    def [](chars)
      Atoms::Re.new("[#{chars}]")
    end
  end

  # Creates a character class matcher. Supports both method and bracket forms.
  #
  # @overload match(pattern)
  #   @param pattern [String] regex character class
  # @overload match[]
  #   @return [CharacterClassBuilder] builder for bracket notation
  # @return [Parsanol::Atoms::Re] regex atom
  def match(pattern = nil)
    return CharacterClassBuilder.new unless pattern

    Atoms::Re.new(pattern)
  end
  module_function :match

  # True when the pattern carries a top-level quantifier (+, *, ?, or
  # {n,m}) outside a character class.
  def quantified_pattern?(pattern)
    in_class = false
    escaped = false
    previous = nil

    pattern.each_char.with_index do |ch, idx|
      if escaped
        escaped = false
      elsif ch == "\\"
        escaped = true
      elsif in_class
        in_class = false if ch == "]"
      elsif ch == "["
        in_class = true
      elsif %w[+ * ?].include?(ch) || (ch == "{" && idx + 1 < pattern.length && pattern[idx + 1] =~ /\d/)
        # A leading quantifier applies to nothing and cannot truncate a
        # character match; any other quantifier does.
        return true if idx.positive? && !previous.nil? && previous != "("
      end

      previous = ch
    end

    false
  end
  module_function :quantified_pattern?

  # Creates a literal string matcher.
  #
  # @param literal [String] the string to match
  # @return [Parsanol::Atoms::Str] string atom
  def str(literal)
    Atoms::Str.new(literal)
  end
  module_function :str

  # Creates a matcher for any single character.
  #
  # @return [Parsanol::Atoms::Re] regex atom matching '.'
  def any
    Atoms::Re.new(".")
  end
  module_function :any

  # Creates a new variable scope for captures. Inner captures shadow outer
  # ones with the same name during the block's execution.
  #
  # @yield block containing scoped parsing
  # @return [Parsanol::Atoms::Scope] scope atom
  def scope(&block)
    Atoms::Scope.new(block)
  end
  module_function :scope

  # Creates a dynamic parser that is evaluated at parse time.
  # Useful for context-dependent parsing. Use sparingly due to performance.
  #
  # @yield block returning a parser atom or parse result
  # @return [Parsanol::Atoms::Dynamic] dynamic atom
  def dynamic(&block)
    Atoms::Dynamic.new(block)
  end
  module_function :dynamic

  # Creates an infix expression parser with operator precedence.
  # Operators are specified as [atom, precedence, associativity] tuples.
  #
  # @param operand [Parsanol::Atoms::Base] parser for operands
  # @param operators [Array<Array>] operator definitions
  # @yield optional block to customize result tree structure
  # @return [Parsanol::Atoms::Infix] infix parser
  def infix_expression(operand, *operators, &)
    Atoms::Infix.new(operand, operators, &)
  end
  module_function :infix_expression

  # Creates a pattern binding for sequence matching in transforms.
  # Only matches array values, not single elements.
  #
  # @param name [Symbol] binding variable name
  # @return [Parsanol::Pattern::SequenceBind] sequence pattern
  def sequence(name)
    Pattern::SequenceBind.new(name)
  end
  module_function :sequence

  # Creates a pattern binding for simple (leaf) value matching.
  # Matches anything that is not a Hash or Array.
  #
  # @param name [Symbol] binding variable name
  # @return [Parsanol::Pattern::SimpleBind] simple pattern
  def simple(name)
    Pattern::SimpleBind.new(name)
  end
  module_function :simple

  # Creates a pattern binding that matches any subtree.
  # This is the most permissive pattern type.
  #
  # @param name [Symbol] binding variable name
  # @return [Parsanol::Pattern::SubtreeBind] subtree pattern
  def subtree(name)
    Pattern::SubtreeBind.new(name)
  end
  module_function :subtree

  # Parses a treetop-style expression string and returns the corresponding atom.
  #
  # This is a convenience method for defining parsers using treetop syntax.
  # The expression parser is pure Ruby (not Rust-accelerated) since it runs only
  # at grammar definition time. The resulting atoms can be used with native parsing.
  #
  # @note Whitespace is required before operators: 'a' ? not 'a'?
  #
  # @example Basic usage
  #   exp("'a' 'b' ?")  # => str('a') >> str('b').maybe
  #
  # @example With Rust-accelerated parsing
  #   atom = exp("'a' +")
  #   Native.parse_with_grammar(atom, 'aaa')  # Uses Rust extension
  #
  # @param str [String] a treetop expression string
  # @return [Parsanol::Atoms::Base] the corresponding parser atom
  # @see Parsanol::Expression for full syntax documentation
  def exp(str)
    Expression.new(str).to_parslet
  end
  module_function :exp

  autoload :Recovery, "parsanol/recovery"
  autoload :Resettable, "parsanol/resettable"
  autoload :Result, "parsanol/result"
  autoload :Slice, "parsanol/slice"
  autoload :StringView, "parsanol/string_view"
  autoload :Rope, "parsanol/rope"
  autoload :ObjectPool, "parsanol/pool"
  autoload :Buffer, "parsanol/buffer"
  autoload :Pools, "parsanol/pools"
  autoload :LazyResult, "parsanol/lazy_result"
  autoload :ResultBuilder, "parsanol/result_builder"
  autoload :FirstSet, "parsanol/first_set"
  autoload :Cause, "parsanol/cause"
  autoload :Source, "parsanol/source"
  autoload :Atoms, "parsanol/atoms"
  autoload :Pattern, "parsanol/pattern"
  autoload :Transform, "parsanol/transform"
  autoload :VM, "parsanol/vm"
  # The PARG lexer token layer's pure-Ruby lexer pass (rs#1105).
  autoload :TokenTable, "parsanol/token_table"
  autoload :Skip, "parsanol/skip"
  autoload :Parser, "parsanol/parser"
  autoload :ErrorReporter, "parsanol/error_reporter"
  autoload :Scope, "parsanol/scope"
  autoload :Optimizer, "parsanol/optimizer"
  autoload :Native, "parsanol/native"
  autoload :SourcePosition, "parsanol/source_location"
  autoload :GrammarBuilder, "parsanol/grammar_builder"
  autoload :GrammarBuilderDSL, "parsanol/grammar_builder"
  autoload :StreamingParser, "parsanol/streaming_parser"
  autoload :Edit, "parsanol/incremental_parser"
  autoload :IncrementalParser, "parsanol/incremental_parser"
  autoload :BuilderCallbacks, "parsanol/builder_callbacks"
  autoload :Parallel, "parsanol/parallel"
  autoload :Expression, "parsanol/expression"
  autoload :IncrementalSession, "parsanol/incremental"
  autoload :VmSession, "parsanol/vm_session"
  autoload :TreeDiff, "parsanol/tree_diff"

  # Prepare the library for work in non-main Ractors, ON THE MAIN
  # RACTOR, before the workers start (ruby#727, ruby#729).
  #
  # A worker cannot load code: on Ruby < 3.4 an autoload or +require+
  # raises Ractor::UnsafeError there, and on every Ruby a +require+
  # through RubyGems raises IsolationError / LoadError in a worker — the
  # activation monitor is not shareable and the worker's load path is
  # not the gem's. This resolves, once and on the main Ractor, the
  # library's autoloads, the default gems its parse path reaches
  # (digest/md5, strscan, json, set) and the native extension, so a cold
  # worker only ever references constants that already exist. It also
  # switches on the compiled-VM fast path for those workers, which the
  # parse path skips while the VM is unloaded (it must not load it
  # itself — see Atoms::Base#parse).
  #
  # Opt-in and idempotent: it costs the eager load (`require "parsanol"`
  # stays lazy for everyone else), so it is not run at require time.
  #
  #   Parsanol.prepare_ractors!
  #   Ractor.new(input) { |i| MyParser.new.parse(i) }
  #
  # @return [Boolean] true when the preparation ran; false when called
  #   from a non-main Ractor, where it cannot work
  def prepare_ractors!
    RactorSupport.prepare_ractors!
  end
  module_function :prepare_ractors!
end

require "parsanol/version"

# Set is used by FirstSet and the skip injector. On Ruby 3.2/3.3 it is an
# autoload, and a non-main Ractor cannot autoload (Ractor::UnsafeError), so
# resolve it at load time (ruby#720).
require "set" # rubocop:disable Lint/RedundantRequireStatement

# Ractor-isolation helpers for the library's lazy caches. Loaded eagerly:
# referencing an autoload from a non-main Ractor raises Ractor::UnsafeError
# on Ruby < 3.4, and the Ractor-side cache accessors call this from inside
# Ractors. The file is tiny.
require "parsanol/ractor_support"

# The runtime Context (the Ractor law's mutable half — global read-only
# content is shared, Context information is not): eager for the same
# reason — every Ractor reaches its own Context on first use.
require "parsanol/context"

# Load lazily via autoload (entries live in the file that owns each
# constant's namespace): `require "parsanol"` is on every consumer's hot
# path, and the eager require chain cost ~0.9s before the first line of
# user code. pattern/binding only REOPENS Pattern, so it stays eager.
require "parsanol/pattern/binding"
require "parsanol/grammar_builder"

# Add GrammarBuilder DSL to Parsanol module
Parsanol.extend(Parsanol::GrammarBuilderDSL)
