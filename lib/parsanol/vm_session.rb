# frozen_string_literal: true

module Parsanol
  # Edit-aware bytecode-VM parse session (parsanol-ruby#809, engine
  # rs#1155): the engine carries the VM's rule-call memo and arena
  # across edits, so an edit re-parses only the changed region and
  # returns the tree a fresh parse produces.
  #
  # A grammar that compiles to the bytecode VM opens a session unless
  # its program invokes host callbacks (Dynamic/Custom atoms). A program
  # outside the reusable class (lookbehind, LR-table runs) still opens a
  # session; the engine cold-parses each edit for those. Grammar JSON is
  # accepted directly as well as a root atom (artifacts carry their
  # stored grammar JSON). {IncrementalSession} routes grammars here and
  # keeps the walker session for host-callback/unsupported grammars;
  # construct `VmSession` directly only when you specifically want the
  # VM door.
  #
  # @example
  #   session = Parsanol::VmSession.new(parser.root_atom)
  #   session.parse(doc)                                    # cold parse
  #   session.parse_with_edit(doc, offset: 42, old_length: 1, new_length: 3)
  #   session.stats                                         # => {hits: ..., ...}
  #   session.release
  #
  class VmSession
    # Whether the session door is available in this process: the MRI
    # extension (an extension built before parsanol-ruby#809 lacks the
    # C door, leaving only the Ruby fallback that native.rb defines), or
    # an ffi cdylib carrying the VM session symbols.
    #
    # @return [Boolean]
    def self.available?
      if Native::Parser.extension_loaded?
        Native.method(:_vm_session_new).source_location.nil?
      else
        Native::Ffi.vm_session_supported?
      end
    end

    # @param grammar [Object, String] a grammar root atom (the same
    #   object a Parsanol::Parser rule produces) or its serialized
    #   grammar JSON
    def initialize(grammar)
      json = grammar.is_a?(String) ? grammar : Native::Parser.serialize_grammar(grammar)
      @handle = Native._vm_session_new(json)
      if @handle.nil?
        raise ArgumentError,
              "grammar has no static VM program (it does not compile to the " \
              "bytecode VM or invokes host callbacks); use " \
              "Parsanol::IncrementalSession"
      end

      @released = false
      Parsanol::Context.ractor_local.session_handles[@handle] = :vm
    end

    # Full parse (also the session's first call).
    #
    # @param input [String]
    # @return [Object] the parslet-shaped tree
    def parse(input)
      Native::Parser.shape_session_tree(
        Native._vm_session_parse(open_handle!, input, -1, 0, 0), input
      )
    end

    # Re-parse after a single edit described by its span.
    #
    # @param input [String] the document AFTER the edit
    # @param offset [Integer] byte offset of the edit
    # @param old_length [Integer] bytes removed
    # @param new_length [Integer] bytes inserted
    # @return [Object] the parslet-shaped tree
    def parse_with_edit(input, offset:, old_length:, new_length:)
      Native::Parser.shape_session_tree(
        Native._vm_session_parse(open_handle!, input, offset, old_length, new_length),
        input,
      )
    end

    # The engine's session counters for the most recent parse: hits,
    # misses, stores, entries, kept_prefix, shifted_suffix, dropped,
    # cold, compacted, reusable, memo_len, input_len, compactions and
    # last_derive_us (wall-clock microseconds of the derivation inside
    # the last call, GVL released).
    #
    # @return [Hash]
    def stats
      Native._vm_session_stats(open_handle!)
    end

    # Whether the session's program is in the reusable class: edits
    # re-parse only the changed region. A non-reusable program
    # (lookbehind, LR-table runs) cold-parses each edit.
    #
    # @return [Boolean]
    def reusable?
      stats[:reusable]
    end

    # Whether the session has been released.
    #
    # @return [Boolean]
    def released?
      @released
    end

    # Free the Rust-side session. The session becomes unusable;
    # idempotent (a second call returns false).
    #
    # @return [Boolean] true when a session was freed
    def release
      return false if @released

      released = Native._vm_session_release(@handle)
      Parsanol::Context.ractor_local.session_handles.delete(@handle)
      @handle = nil
      @released = true
      released
    end

    private

    def open_handle!
      raise ArgumentError, "session already released" if @released || @handle.nil?

      @handle
    end
  end
end
