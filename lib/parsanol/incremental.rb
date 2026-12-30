# frozen_string_literal: true

module Parsanol
  # The incremental session doors exist only in the MRI extension and the
  # ffi cdylib tier (the pure-Ruby engine has no session): raised when
  # neither is loaded.
  class NativeUnavailable < LoadError; end

  # Incremental parsing over a persistent Rust-side session
  # (TODO.perf/4): the memo window that an edit provably did not
  # touch is retained across parses, so a keystroke re-parse costs
  # the edit's neighborhood instead of the whole document.
  #
  # A grammar with a static VM program that makes no host callbacks
  # routes through the edit-aware bytecode-VM session ({VmSession},
  # rs#1155, parsanol-ruby#809); a non-reusable program (lookbehind,
  # LR-table runs) gets a VM session that cold-parses each edit.
  # Dynamic/custom-callback grammars and grammars without a VM program
  # keep the walker session.
  #
  # @example
  #   session = Parsanol::IncrementalSession.new(parser.root_atom)
  #   session.parse(doc)                                    # full parse
  #   session.parse_with_edit(doc, offset: 42, old_length: 1, new_length: 3)
  #   session.release
  #
  class IncrementalSession
    # @param grammar [Object, String] a grammar root atom (the same
    #   object a Parsanol::Parser rule produces) or its serialized
    #   grammar JSON
    def initialize(grammar)
      json = grammar.is_a?(String) ? grammar : Native::Parser.serialize_grammar(grammar)
      open_session(json)
    end

    # Whether this session routes edits through the VM session
    # ({VmSession}) rather than the walker incremental parser.
    #
    # @return [Boolean]
    def vm?
      @mode == :vm
    end

    # Full parse (also the session's first call).
    #
    # @param input [String]
    # @return [Object] the parslet-shaped tree
    def parse(input)
      raw = if @mode == :vm
              Native._vm_session_parse(open_handle!, input, -1, 0, 0)
            else
              Native._incremental_parse(open_handle!, input, -1, 0, 0)
            end
      Native::Parser.shape_session_tree(raw, input)
    end

    # Re-parse after a single edit described by its span.
    #
    # @param input [String] the document AFTER the edit
    # @param offset [Integer] byte offset of the edit
    # @param old_length [Integer] bytes removed
    # @param new_length [Integer] bytes inserted
    # @return [Object] the parslet-shaped tree
    def parse_with_edit(input, offset:, old_length:, new_length:)
      raw = if @mode == :vm
              Native._vm_session_parse(open_handle!, input, offset, old_length, new_length)
            else
              Native._incremental_parse(open_handle!, input, offset, old_length, new_length)
            end
      Native::Parser.shape_session_tree(raw, input)
    end

    # Session cache counters: [hits, misses].
    #
    # @return [Array(Integer, Integer)]
    def stats
      if @mode == :vm
        s = Native._vm_session_stats(open_handle!)
        [s[:hits], s[:misses]]
      else
        Native._incremental_stats(open_handle!)
      end
    end

    # The VM session's full counters hash ({VmSession#stats}), or nil
    # on the walker route.
    #
    # @return [Hash, nil]
    def vm_stats
      @mode == :vm ? Native._vm_session_stats(open_handle!) : nil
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
      return false if @released || @session.nil?

      released = if @mode == :vm
                   Native._vm_session_release(@session)
                 else
                   Native._incremental_release(@session)
                 end
      Parsanol::Context.ractor_local.session_handles.delete(@session)
      @session = nil
      @released = true
      released
    end

    private

    def open_handle!
      raise ArgumentError, "session already released" if @released || @session.nil?

      @session
    end

    # Pick the session door: the VM session when the grammar has a
    # static VM program without host callbacks; the walker session
    # otherwise. On the ffi tier only the VM session exists (there is
    # no walker session).
    def open_session(json)
      if Native::Parser.extension_loaded?
        handle = vm_session_new(json)
        if handle
          @session = handle
          @mode = :vm
        else
          @session = Native._incremental_session(json)
          @mode = :walker
        end
      elsif Native::Ffi.available?
        unless Native::Ffi.vm_session_supported?
          raise NativeUnavailable,
                "parsanol native extension not loaded (the ffi cdylib " \
                "carries no VM session symbols)"
        end
        handle = Native._vm_session_new(json)
        if handle.nil?
          raise NativeUnavailable,
                "the ffi tier has only VM sessions; this grammar has no " \
                "static VM program (not compilable to the bytecode VM or " \
                "invokes host callbacks)"
        end
        @session = handle
        @mode = :vm
      else
        raise NativeUnavailable, "parsanol native extension not loaded"
      end
      @released = false
      Parsanol::Context.ractor_local.session_handles[@session] = @mode
    end

    # Open a VM session on the MRI extension, or nil when the grammar has
    # no static VM program (not compilable to the bytecode VM or invokes
    # host callbacks). A pre-809 extension lacks the door (the Ruby
    # fallback's ffi call raises): the walker session serves.
    def vm_session_new(json)
      Native._vm_session_new(json)
    rescue StandardError
      nil
    end
  end
end
