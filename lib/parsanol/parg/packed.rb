# frozen_string_literal: true

module Parsanol
  module PARG
    # The packed artifact (format v2, engine >= 1.7.0): the same artifact
    # as bytes. One sha256 over the file verifies it, and a load decodes
    # only the small envelope -- an entry's grammar decodes when a runtime
    # asks for it. Only an artifact that passed the engine's own JSON load
    # is ever packed, so a packed file's provenance is its JSON's.
    #
    # This module binds the cdylib's packed ABI through the +ffi+ gem on
    # the library +Native::Ffi+ locates, independent of the parser tiers:
    # Ruby holds the envelope as data, so what it needs from a packed file
    # is the envelope itself, verified.
    module Packed
      class Error < ArtifactError; end

      MAGIC = "PARGBIN1".b.freeze

      MISSING = "the parsanol engine library does not carry the packed " \
                "artifact ABI (parsanol >= 1.7.0), or was not found"

      class << self
        # Whether +data+ opens as a packed artifact.
        def packed?(data)
          data.byteslice(0, MAGIC.bytesize) == MAGIC
        end

        # Whether the engine library carries the packed ABI.
        def available?
          !binding.nil?
        end

        # The whole envelope of a packed artifact, as JSON text: the engine
        # verifies one digest over +data+ and decodes every entry's grammar
        # body for the answer. Raises Packed::Error when the engine refuses
        # the file or the library predates the ABI.
        def envelope_json(data)
          mod = binding
          raise Error, MISSING if mod.nil?

          data = data.b
          artifact = mod.artifact_load(data, data.bytesize)
          raise Error, mod.last_error.to_s if artifact.null?

          begin
            pointer = mod.artifact_envelope_json(artifact)
            raise Error, mod.last_error.to_s if pointer.null?

            begin
              pointer.read_string.force_encoding(Encoding::UTF_8)
            ensure
              mod.string_free(pointer)
            end
          ensure
            mod.artifact_free(artifact)
          end
        end

        # A JSON artifact as packed bytes: the engine verifies +text+ with
        # its own JSON load first, then packs it. Deterministic -- the same
        # artifact, the same bytes. Raises Packed::Error when the artifact
        # does not verify.
        def pack(text)
          mod = binding
          raise Error, MISSING if mod.nil?

          length = ::FFI::MemoryPointer.new(:size_t, 1)
          pointer = mod.artifact_pack(text, length)
          raise Error, mod.last_error.to_s if pointer.null?

          count = length.read_uint64
          begin
            pointer.read_bytes(count)
          ensure
            mod.pack_free(pointer, count)
          end
        end

        private

        # The packed ABI, bound once; nil when no library carries it (the
        # search order is Native::Ffi's: PARSANOL_FFI_LIB, the gem-vendored
        # cdylib, then the system linker path).
        def binding
          return @binding if defined?(@binding)

          @binding = begin
            require "ffi"
            path = Native::Ffi.library_path
            bind(path) unless path.nil?
          rescue StandardError, LoadError
            nil
          end
        end

        def bind(path)
          mod = Module.new do
            extend ::FFI::Library

            ffi_lib path
            attach_function :artifact_load, :parsanol_parg_artifact_load,
                            %i[buffer_in size_t], :pointer
            attach_function :artifact_free, :parsanol_parg_artifact_free,
                            %i[pointer], :void
            attach_function :artifact_envelope_json,
                            :parsanol_parg_artifact_envelope_json,
                            %i[pointer], :pointer
            attach_function :string_free, :parsanol_parg_free,
                            %i[pointer], :void
            attach_function :artifact_pack, :parsanol_parg_pack,
                            %i[string pointer], :pointer
            attach_function :pack_free, :parsanol_parg_pack_free,
                            %i[pointer size_t], :void
            attach_function :last_error, :parsanol_c_last_error,
                            [], :string
          end
          # A library without the ABI fails attach_function above; one that
          # binds answers its last error here.
          mod.last_error
          mod
        end
      end
    end
  end
end
