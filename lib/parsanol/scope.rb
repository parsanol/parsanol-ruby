# frozen_string_literal: true

# Scoped variable bindings for parser context management. Provides a
# stack-like interface for creating nested scopes that inherit from
# parent scopes.
#
# @example Basic usage
#   scope = Parsanol::Scope.new
#   scope[:x] = 1
#   scope.push      # Create nested scope
#   scope[:x]       # => 1 (inherited from parent)
#   scope[:y] = 2
#   scope.pop       # Return to parent scope
#   scope[:y]       # raises NotFound
#
# Inspired by lexical scoping patterns in programming languages.
#
module Parsanol
  class Scope
    # Error raised when attempting to access an undefined binding.
    class UndefinedVariable < StandardError
    end
    # Legacy alias for backward compatibility
    NotFound = UndefinedVariable

    # Internal class representing a single scope level. Each frame can
    # look up values in its parent frame if not found locally.
    class Frame
      # @return [Frame, nil] parent frame in the scope chain
      attr_reader :parent_frame

      # Creates a new frame optionally linked to a parent.
      #
      # @param parent [Frame, nil] the parent frame to inherit from
      def initialize(parent = nil)
        @parent_frame = parent
        @bindings = {}
      end

      # Retrieves a value by key, searching parent frames if necessary.
      #
      # @param key [Symbol] the variable name to look up
      # @return [Object] the bound value
      # @raise [UndefinedVariable] if key not found in any frame
      def fetch(key)
        if @bindings.key?(key)
          @bindings[key]
        elsif @parent_frame
          @parent_frame.fetch(key)
        else
          raise UndefinedVariable, "No binding for #{key.inspect}"
        end
      end

      # Chain-aware membership test without raising.
      def key?(key)
        @bindings.key?(key) || (@parent_frame&.key?(key) || false)
      end

      # Whether this frame itself binds the key (no parent walk).
      def local_key?(key)
        @bindings.key?(key)
      end

      # The value bound in this frame only (no parent walk).
      def fetch_local(key)
        @bindings[key]
      end

      # Removes a binding from this frame.
      def delete(key)
        @bindings.delete(key)
      end

      # Stores a value in the current frame.
      #
      # @param key [Symbol] the variable name
      # @param value [Object] the value to bind
      # @return [Object] the stored value
      def store(key, value)
        @bindings[key] = value
      end

      alias [] fetch
      alias []= store
    end

    # Creates a new scope with an empty root frame.
    def initialize
      @active_frame = Frame.new
      # Undo log for backtracking rollback (#644): entries are
      # [frame, key, had_local_previous, previous_value], recorded only
      # while a checkpoint is open. The log grows only inside
      # speculative branches (alternative/sequence/repetition
      # checkpoints) and clears when the outermost checkpoint settles,
      # so a committed parse path stores nothing.
      @log = []
      @frame_marks = []
      @checkpoints = 0
    end

    # Retrieves a value from the current scope chain.
    #
    # @param key [Symbol] the variable name
    # @return [Object] the bound value
    # @raise [UndefinedVariable] if not found
    def [](key)
      @active_frame.fetch(key)
    end

    # Chain-aware read: the active frame, then its parents ([] is
    # deliberately active-frame-only for capture-scope discipline; state
    # atoms read across frames — a slot may have been written inside an
    # earlier sibling element's frame).
    def fetch(key)
      @active_frame.fetch(key)
    end

    # Chain-aware membership test, mirroring Parslet's captures.key?.
    # Checks the current frame and all parents without raising.
    #
    # @param key [Symbol] the variable name to look up
    # @return [Boolean] whether any frame binds the key
    def key?(key)
      @active_frame.key?(key)
    end

    # Stores a value in the current frame.
    #
    # @param key [Symbol] the variable name
    # @param value [Object] the value to bind
    def []=(key, value)
      if @checkpoints.positive?
        frame = @active_frame
        had = frame.local_key?(key)
        previous = had ? frame.fetch_local(key) : nil
        @log << [frame, key, had, previous]
      end
      @active_frame.store(key, value)
    end

    # Creates a new nested scope frame. Call #pop to restore.
    #
    # @return [void]
    def push
      @frame_marks << @log.length
      @active_frame = Frame.new(@active_frame)
    end

    # Returns to the parent scope frame, discarding everything written
    # inside it (including its undo-log entries).
    #
    # @return [void]
    def pop
      mark = @frame_marks.pop
      @log.slice!(mark..) if mark && @log.length > mark
      @active_frame = @active_frame.parent_frame
    end

    # Opens a rollback checkpoint; returns its opaque mark.
    def checkpoint
      @checkpoints += 1
      @log.length
    end

    # Discards every write made since the checkpoint was opened and
    # reverts shadowed values. Closes the checkpoint.
    def rollback(mark)
      while @log.length > mark
        frame, key, had, previous = @log.pop
        if had
          frame.store(key, previous)
        else
          frame.delete(key)
        end
      end
      settle_checkpoint
    end

    # Keeps every write made since the checkpoint was opened (they stay
    # in the enclosing checkpoint's undo log, if any). Closes the
    # checkpoint.
    def commit(_mark = nil)
      settle_checkpoint
    end

    private

    def settle_checkpoint
      @checkpoints -= 1 if @checkpoints.positive?
      @log.clear if @checkpoints.zero?
    end
  end
end
