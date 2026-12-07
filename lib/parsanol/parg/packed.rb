# frozen_string_literal: true

module Parsanol
  module PARG
    # The packed artifact (format v2, engine >= 1.7.1): the same artifact
    # as bytes. The extension loads it in-engine -- one sha256 over the
    # file, the small envelope decoded at load, an entry's grammar the
    # first time that entry is asked for -- so nothing the engine already
    # verified is re-checked or rebuilt in Ruby. Only an artifact that
    # passed the engine's own JSON load is ever packed, so a packed file's
    # provenance is its JSON's.
    #
    # The doors are +Native+'s (the Magnus extension): the extension is
    # the runtime's engine tier, present in a gem built from source
    # exactly as in a platform gem.
    module Packed
      class Error < ArtifactError; end

      MAGIC = "PARGBIN1".b.freeze

      MISSING = "the parsanol extension does not carry the packed " \
                "artifact doors (parsanol >= 1.7.1), or is not loaded"

      class << self
        # Whether +data+ opens as a packed artifact.
        def packed?(data)
          data.byteslice(0, MAGIC.bytesize) == MAGIC
        end

        # Whether the loaded extension carries the packed artifact doors.
        def available?
          Native.available? && Native.respond_to?(:_parg_artifact_load)
        end

        # Load packed +data+ once: the digest over the bytes and the
        # envelope checks, engine-side. Returns the engine handle, which
        # +release+ frees.
        def load(data)
          door { Native._parg_artifact_load(data.b) }
        end

        # The envelope a load decodes, as JSON text: no grammar bodies.
        def small_envelope_json(handle)
          door { Native._parg_artifact_small_envelope_json(handle) }
        end

        # The whole envelope as JSON text: every grammar body decodes
        # here, once.
        def whole_envelope_json(handle)
          door { Native._parg_artifact_envelope_json(handle) }
        end

        # One entry's body members (grammar, resync) as JSON text: the
        # engine decodes that entry's block on this call.
        def entry_body_json(handle, entry)
          door { Native._parg_artifact_entry_body_json(handle, entry.to_s) }
        end

        # One entry's portable grammar wire as JSON text -- the engine's
        # own serialization, nil when the entry declares no grammar.
        def entry_grammar_json(handle, entry)
          door { Native._parg_artifact_entry_grammar_json(handle, entry.to_s) }
        end

        # The whole envelope of packed +data+ as JSON text, in one call
        # (a load that keeps the artifact takes +Artifact.from_bytes+).
        def envelope_json(data)
          handle = load(data)
          begin
            whole_envelope_json(handle)
          ensure
            release(handle)
          end
        end

        # Release an engine handle. True when the engine dropped one;
        # false when it no longer knows the handle, or the extension is
        # gone (interpreter shutdown).
        def release(handle)
          Native._parg_artifact_release(handle)
        rescue StandardError
          false
        end

        # A JSON artifact as packed bytes: the engine verifies +text+ with
        # its own JSON load first, then packs it. Deterministic -- the
        # same artifact, the same bytes.
        def pack(text)
          door { Native._parg_pack(text).b }
        end

        # The finalizer body of an artifact's handle: it captures the
        # handle alone, never the artifact.
        def finalizer(handle)
          proc { release(handle) }
        end

        private

        # A block against the extension's doors: a missing door and an
        # engine refusal both surface as Packed::Error.
        def door
          raise Error, MISSING unless available?

          begin
            yield
          rescue ArgumentError, RuntimeError => e
            raise Error, e.message
          end
        end
      end
    end
  end
end
