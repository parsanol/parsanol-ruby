# frozen_string_literal: true

module Parsanol
  module PARG
    # Registry of preprocessing operations (OCP): deterministic, data-only
    # transformations applied between capture collection and type cast.
    # New ops register here — neither Bindings nor the compiler changes.
    # Non-deterministic rules are NOT registrable: they belong to the
    # language-specific data-model ingestion end (PN 5).
    #
    # Ractor boundary: the built-in vocabulary are METHODS dispatched by
    # name (BUILTIN maps the step's "op" to the method). A Proc created
    # on the main Ractor is not shareable — it cannot be called from a
    # non-main Ractor — and a class-level instance variable holding a
    # Hash cannot be read there (Ractor::IsolationError). Custom ops
    # registered at runtime via {register} stay per-Ractor (the same
    # RactorSupport storage the library's other lazy memos use).
    module Preprocess
      # step "op" name -> the module method implementing it; shareable so
      # every Ractor can dispatch through it.
      BUILTIN = Parsanol::RactorSupport.shareable_value(
        {
          table_lookup: :table_lookup,
          const_map: :const_map,
          default_when_absent: :default_when_absent,
          rename: :rename,
        },
      )

      class << self
        def register(name, &operation)
          operations[name.to_sym] = operation
        end

        def apply(step, value, source)
          name = step["op"].to_sym
          builtin = BUILTIN[name]
          return public_send(builtin, step, value, source) if builtin

          operation = operations.fetch(name) do
            raise ArtifactError, "unknown preprocess op #{step['op'].inspect}"
          end
          operation.call(step, value, source)
        end

        # The custom operations registered through {register}: Context
        # information (this Ractor's Context), because a Proc cannot
        # cross the Ractor boundary — each Ractor sees only what it
        # registered itself (the built-in vocabulary above is global
        # read-only and shared).
        def operations
          Parsanol::Context.current.preprocess_operations
        end

        def table_lookup(step, value, source)
          map = source.table_rows(step["table"]).to_h do |row|
            [row[step["from"]].to_s, row[step["to"]]]
          end
          map[value.to_s] || value
        end

        # A single closed mapping entry (a multi-entry source line emits
        # sequential steps); unmapped values pass through, mirroring
        # table_lookup.
        def const_map(step, value, _source)
          mapped = step["to"] if step["from"] == value.to_s
          mapped || value
        end

        # Fill absent data. Scalar nils never reach the pipeline (the
        # null-capture contract skips the binding upstream), so the
        # meaningful path is a hash-shaped capture value with nil
        # members: fill those in place (order kept).
        def default_when_absent(step, value, _source)
          if value.is_a?(Hash)
            if value.value?(nil)
              value.transform_values { |member| member.nil? ? step["to"] : member }
            else
              value
            end
          elsif value.nil?
            step["to"]
          else
            value
          end
        end

        # Capture-name alignment on a hash-shaped value; non-hash values
        # pass through unchanged. The renamed key keeps its position and
        # its convention (Symbol keys stay Symbol, String stay String —
        # the live tier builds Symbol-keyed capture hashes, the wire
        # String), matching the rs executor's in-place rebuild.
        def rename(step, value, _source)
          if value.is_a?(Hash)
            from = step["from"]
            matched = value.key?(from) || value.key?(from.to_sym)
            if matched
              value.transform_keys do |key|
                next key unless key.to_s == from

                key.is_a?(Symbol) ? step["to"].to_sym : step["to"]
              end
            else
              value
            end
          else
            value
          end
        end
      end
    end
  end
end
