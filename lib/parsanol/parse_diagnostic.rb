# frozen_string_literal: true

require "json"

module Parsanol
  # Machine-readable parse failure (parsanol-ruby#646 / parsanol-rs#1010).
  #
  # This is the Ruby mirror of the Rust engine's `ParseDiagnostic`: the
  # same fields, the same code catalog, the same deterministic ordering
  # (`expected` deduplicated and sorted in byte order), so a failure
  # reported through the native engine, the C ABI/wasm doors, or the
  # pure-Ruby interpreter renders as byte-identical JSON.
  #
  # Fields:
  # - `code`      stable machine-readable code (see {CODES})
  # - `offset`    UTF-8 byte offset into the input
  # - `line`      1-based line
  # - `column`    1-based character column
  # - `expected`  expected terminal labels at the failure (sorted, unique)
  # - `rule_path` grammar rule names outermost-first (may be empty)
  # - `message`   canonical human-readable message
  # - `severity`  always "error" for parse diagnostics
  #
  # Code catalog (severity is always "error"):
  #
  # | code | meaning |
  # |---|---|
  # | `unexpected_token` | a terminal failed before the end of input |
  # | `unexpected_eof` | a terminal failed at the end of input |
  # | `trailing_input` | the root matched but input remained |
  # | `invalid_grammar` | the grammar itself was rejected |
  # | `internal_error` | an engine invariant failed |
  # | `input_too_large` | input exceeded the configured size limit |
  # | `recursion_limit` | rule recursion exceeded its budget |
  # | `call_depth_limit` | engine call depth exceeded its budget |
  # | `timeout` | the parse exceeded its time budget |
  # | `memory_limit` | the parse exceeded its memory budget |
  # | `builder_error` | a streaming builder rejected a node |
  #
  # @example
  #   begin
  #     artifact.parse("main", input)
  #   rescue Parsanol::ParseFailed => e
  #     e.diagnostic.to_h # => {"code"=>"unexpected_token", "offset"=>12, ...}
  #   end
  class ParseDiagnostic
    # Every shipped diagnostic code, in catalog order (the Rust
    # engine's `portable::diagnostic::codes::ALL` is the same list).
    CODES = %w[
      unexpected_token
      unexpected_eof
      trailing_input
      invalid_grammar
      internal_error
      input_too_large
      recursion_limit
      call_depth_limit
      timeout
      memory_limit
      builder_error
    ].freeze

    # The severity every parse diagnostic carries. Lint diagnostics
    # (a separate surface) are the warning tier.
    SEVERITY_ERROR = "error"

    # The `to_h` field order — identical to the Rust struct's JSON.
    KEYS = %w[code offset line column expected rule_path message severity].freeze

    attr_reader :code, :offset, :line, :column, :expected, :rule_path, :message, :severity

    def initialize(code:, offset:, line:, column:, expected: [], rule_path: [], # rubocop:disable Metrics/ParameterLists -- diagnostic fields
                   message: nil, severity: SEVERITY_ERROR)
      @code = code.to_s
      @offset = offset.to_i
      @line = line.to_i
      @column = column.to_i
      @expected = Array(expected).map(&:to_s).uniq.sort.freeze
      @rule_path = Array(rule_path).map(&:to_s).freeze
      @message = message || self.class.syntax_message(@offset, @line, @column, @expected)
      @severity = severity.to_s
    end

    # Byte offset -> [line, column]; column counts characters since the
    # last newline (the wire's Slice contract).
    def self.line_column(input, offset)
      input = input.to_s
      offset = offset.to_i
      offset = 0 if offset.negative?
      offset = input.bytesize if offset > input.bytesize
      before = input.byteslice(0, offset).to_s
      line = before.count("\n") + 1
      newline = before.rindex("\n")
      tail = newline ? before[(newline + 1)..].to_s : before
      [line, tail.length + 1]
    end

    # The canonical message for a syntax diagnostic (identical to the
    # Rust `diagnostic::syntax_message`).
    def self.syntax_message(offset, line, column, expected)
      if expected.nil? || expected.empty?
        "Parse failed at offset #{offset} (line #{line}, column #{column})"
      else
        "Parse failed at offset #{offset} (line #{line}, column #{column}): " \
          "expected #{expected.join(', ')}"
      end
    end

    # Build a syntax diagnostic from an offset, input and expected set.
    def self.syntax(offset, input, expected: [], rule_path: [])
      offset = offset.to_i
      line, column = line_column(input, offset)
      labels = Array(expected).map(&:to_s).uniq.sort
      code = offset >= input.to_s.bytesize ? "unexpected_eof" : "unexpected_token"
      new(code: code, offset: offset, line: line, column: column,
          expected: labels, rule_path: rule_path,
          message: syntax_message(offset, line, column, labels))
    end

    # Build from the engine's JSON diagnostic object (string or symbol
    # keys).
    def self.from_engine(hash)
      hash = hash.to_h { |key, value| [key.to_s, value] }
      new(code: hash["code"], offset: hash["offset"], line: hash["line"],
          column: hash["column"], expected: hash["expected"] || [],
          rule_path: hash["rule_path"] || [], message: hash["message"],
          severity: hash["severity"] || SEVERITY_ERROR)
    end
    class << self
      alias from_hash from_engine
      alias from_h from_engine
    end

    # Best-effort diagnostic derived from a Ruby interpreter cause tree.
    # The deepest position is the furthest cause; `expected` collects
    # the labels recorded on causes at that position, `rule_path` the
    # longest rule stack recorded there.
    def self.from_cause(cause, message: nil)
      if cause.nil?
        return new(code: "unexpected_token", offset: 0, line: 1, column: 1,
                   expected: [], rule_path: [], message: message)
      end

      offset = deepest_position(cause)
      source = cause.respond_to?(:source) ? cause.source : nil
      input = source.respond_to?(:input) ? source.input : nil
      line, column =
        if input
          line_column(input, offset)
        elsif source.respond_to?(:line_and_column)
          source.line_and_column(offset)
        else
          [1, 1]
        end
      labels, rule_path = collect_at_position(cause, offset)
      code =
        if input && offset >= input.bytesize
          "unexpected_eof"
        else
          "unexpected_token"
        end
      new(code: code, offset: offset, line: line, column: column,
          expected: labels, rule_path: rule_path, message: message)
    end

    # Furthest cause position in the tree (iterative: deep cause trees
    # must not exhaust the Ruby stack).
    def self.deepest_position(cause)
      max = cause.position.to_i
      stack = [cause]
      until stack.empty?
        node = stack.pop
        next if node.nil?

        position = node.position.to_i
        max = position if position > max
        kids = node.respond_to?(:children) ? node.children : nil
        kids&.each { |kid| stack.push(kid) unless kid.nil? }
      end
      max
    end

    # Collect [expected_labels, longest_rule_path] from every cause node
    # at `offset`.
    def self.collect_at_position(cause, offset)
      labels = []
      rule_path = []
      stack = [cause]
      until stack.empty?
        node = stack.pop
        next if node.nil?

        if node.position.to_i == offset
          labels.concat(Array(node.expected)) if node.respond_to?(:expected)
          path = node.respond_to?(:rule_path) ? node.rule_path : nil
          rule_path = path if path && path.length > rule_path.length
        end
        kids = node.respond_to?(:children) ? node.children : nil
        kids&.each { |kid| stack.push(kid) unless kid.nil? }
      end
      [labels.map(&:to_s).uniq.sort, rule_path]
    end

    # String-keyed hash (ready for `JSON.generate`), field order
    # identical to the Rust wire struct.
    def to_h
      {
        "code" => @code,
        "offset" => @offset,
        "line" => @line,
        "column" => @column,
        "expected" => @expected.dup,
        "rule_path" => @rule_path.dup,
        "message" => @message,
        "severity" => @severity,
      }
    end

    def to_json(*)
      JSON.generate(to_h, *)
    end

    def [](key)
      to_h[key.to_s]
    end

    def ==(other)
      other.is_a?(ParseDiagnostic) && to_h == other.to_h
    end
    alias eql? ==

    def hash
      to_h.hash
    end

    def to_s
      @message
    end
  end
end
