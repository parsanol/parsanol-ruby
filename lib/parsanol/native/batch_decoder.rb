# frozen_string_literal: true

require "parsanol/native/transformer"

module Parsanol
  module Native
    # Decodes flat u64 arrays from Rust batch parser into Ruby AST
    #
    # The batch format uses tagged u64 values:
    # - 0x00 = nil
    # - 0x01 + value = bool (0 or 1)
    # - 0x02 + value = int
    # - 0x03 + bits = float (IEEE 754 bits)
    # - 0x04 + offset + length = input string reference
    # - 0x05 ... 0x06 = array (start ... end)
    # - 0x07 ... 0x08 = hash (start ... end)
    # - 0x09 + len + data... = hash key
    # - 0x0A + len + data... = inline string
    module BatchDecoder
      TAG_NIL = 0x00
      TAG_BOOL = 0x01
      TAG_INT = 0x02
      TAG_FLOAT = 0x03
      TAG_STRING = 0x04
      TAG_ARRAY_START = 0x05
      TAG_ARRAY_END = 0x06
      TAG_HASH_START = 0x07
      TAG_HASH_END = 0x08
      TAG_HASH_KEY = 0x09
      TAG_INLINE_STRING = 0x0A
      TAG_SYMBOL = 0x0B
      TAG_REPETITION = 0x0C
      TAG_SEQUENCE = 0x0D

      class << self
        # Decode state is Context information: this Ractor's Context.
        def state
          Parsanol::Context.current.batch_decoder_state
        end

        # Decode a flat u64 array into Ruby AST with Slice objects
        #
        # @param data [Array<Integer>] Flat u64 array from batch parser
        # @param input [String] Original input string (for Slice references)
        # @param slice_class [Class] The Slice class to use
        # @return [Object] Ruby AST (Hash, Array, Slice, etc.)
        def decode(data, input, slice_class)
          state[:input] = input
          state[:input_bytes] = input.b
          state[:slice_class] = slice_class
          state[:pos] = 0
          state[:data] = data
          decode_value
        end

        # Decode batch format to Ruby AST and apply transformation.
        #
        # The Rust parser produces raw AST that needs transformation to match
        # Ruby parser behavior (merging duplicate keys, etc.)
        #
        # @param data [Array<Integer>|Object] Either flat u64 array from batch parser OR
        #   pre-decoded Ruby value from _parse_raw
        # @param input [String] Original input string (for Slice references)
        # @param slice_class [Class] The Slice class to use
        # @return [Object] Transformed Ruby AST
        def decode_and_flatten(data, input, slice_class)
          # Check if data is batch data (flat u64 array) or already a Ruby value
          if data.is_a?(Integer) || (data.is_a?(Array) && data.first.is_a?(Integer))
            # Batch data (flat u64 array) - decode first, then transform
            raw_ast = decode(data, input, slice_class)
            AstTransformer.transform(raw_ast)
          else
            # Already decoded Ruby value from _parse_raw - apply transformer directly
            AstTransformer.transform(data)
          end
        end

        # Join consecutive Slice objects in arrays into single Slices
        # This matches what transform_ast does in Rust (join_slices_from_array)
        #
        # @param value [Object] AST value
        # @param slice_class [Class] The Slice class to check for
        # @param input [String] Original input string
        # @return [Object] AST with joined slices
        def join_consecutive_slices(value, slice_class, input)
          input_bytes = input.b

          case value
          when Array
            # Recursively process array elements
            processed = value.map do |v|
              join_consecutive_slices(v, slice_class, input)
            end

            # Check if all non-nil elements are Slices
            non_nil = processed.compact
            if non_nil.all?(slice_class)
              # Check if slices are consecutive
              if slices_consecutive?(non_nil)
                # Join into single slice
                join_slices(non_nil, slice_class, input_bytes, input)
              else
                processed
              end
            else
              processed
            end
          when Hash
            # Process hash values recursively
            result = {}
            value.each do |k, v|
              result[k] = join_consecutive_slices(v, slice_class, input)
            end
            result
          else
            value
          end
        end

        private

        def slices_consecutive?(slices)
          return true if slices.empty?

          slices.each_cons(2).all? do |a, b|
            a.offset + a.content.bytesize == b.offset
          end
        end

        def join_slices(slices, slice_class, input_bytes, input)
          return nil if slices.empty?
          return slices.first if slices.length == 1

          first = slices.first
          last = slices.last
          total_length = last.offset + last.content.bytesize - first.offset
          content = input_bytes[first.offset, total_length]
          content = content.force_encoding("UTF-8") if content
          slice_class.new(first.offset, content, input)
        end

        def decode_value
          tag = state[:data][state[:pos]]
          state[:pos] += 1

          case tag
          when TAG_NIL
            nil
          when TAG_BOOL
            val = state[:data][state[:pos]]
            state[:pos] += 1
            val != 0
          when TAG_INT
            val = state[:data][state[:pos]]
            state[:pos] += 1
            # Handle negative numbers (signed i64 stored as u64)
            if val >= 0x8000_0000_0000_0000
              val = val - 0x1_0000_0000_0000_0000
            end
            val
          when TAG_FLOAT
            bits = state[:data][state[:pos]]
            state[:pos] += 1
            # Convert IEEE 754 bits to float
            [bits].pack("Q").unpack1("D")
          when TAG_STRING
            offset = state[:data][state[:pos]]
            length = state[:data][state[:pos] + 1]
            state[:pos] += 2
            create_slice(offset, length)
          when TAG_SYMBOL
            # Symbol is encoded like inline string: len, then u64 chunks
            len = state[:data][state[:pos]]
            state[:pos] += 1
            str = decode_inline_string_bytes(len)
            str.to_sym
          when TAG_INLINE_STRING
            # Inline string: len, then u64 chunks (same wire form as
            # TAG_SYMBOL without the to_sym). Emitted by the rs 0.8.x
            # engine; previously unhandled here (parsanol-ruby#83).
            len = state[:data][state[:pos]]
            state[:pos] += 1
            decode_inline_string_bytes(len)
          when TAG_REPETITION
            inner = decode_value
            [:repetition, inner].compact
          when TAG_SEQUENCE
            inner = decode_value
            [:sequence, inner].compact
          when TAG_ARRAY_START
            decode_array
          when TAG_HASH_START
            decode_hash
          else
            raise "Unknown tag: #{tag} at position #{state[:pos] - 1}"
          end
        end

        def decode_array
          result = []
          loop do
            tag = state[:data][state[:pos]]
            break if tag == TAG_ARRAY_END

            result << decode_value
          end
          state[:pos] += 1 # consume TAG_ARRAY_END
          result
        end

        def decode_hash
          result = {}
          loop do
            tag = state[:data][state[:pos]]
            break if tag == TAG_HASH_END

            # Read key
            raise "Expected TAG_HASH_KEY, got #{tag}" unless tag == TAG_HASH_KEY

            state[:pos] += 1
            key = decode_inline_string

            # Read value
            value = decode_value

            # Keep original key format (camelCase) for Ruby parser compatibility
            result[key.to_sym] = value
          end
          state[:pos] += 1 # consume TAG_HASH_END
          result
        end

        def decode_inline_string
          len = state[:data][state[:pos]]
          state[:pos] += 1
          decode_inline_string_bytes(len)
        end

        # Decode inline string bytes given the length
        # @param len [Integer] Length of the string in bytes
        # @return [String] Decoded string
        def decode_inline_string_bytes(len)
          # Read u64 chunks
          chunks = (len + 7) / 8
          bytes = String.new(encoding: "ASCII-8BIT", capacity: len)
          chunks.times do
            chunk = state[:data][state[:pos]]
            state[:pos] += 1
            8.times do |byte_idx|
              break if bytes.bytesize >= len

              bytes << ((chunk >> (byte_idx * 8)) & 0xFF)
            end
          end

          bytes.force_encoding("UTF-8")
        end

        def create_slice(offset, length)
          content = state[:input_bytes][offset, length]
          content = content.force_encoding("UTF-8") if content
          state[:slice_class].new(offset, content, state[:input])
        end
      end
    end
  end
end
