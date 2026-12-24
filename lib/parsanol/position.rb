# frozen_string_literal: true

# Encapsules the concept of a position inside a string.
#
module Parsanol
  class Position
    include Parsanol::Resettable

    # Changed to accessor to support pooling
    attr_accessor :bytepos
    attr_accessor :string, :charpos

    include Comparable

    def initialize(string, bytepos, charpos = nil)
      @string = string
      @bytepos = bytepos
      @charpos = charpos
    end

    # Reset the position for reuse in object pooling.
    # This allows the position to be reinitialized with new values for efficient reuse.
    #
    # @param string [String] Source string for position tracking
    # @param bytepos [Integer] New byte position
    # @param charpos [Integer, nil] Optional character position
    # @return [self] Returns self for method chaining
    #
    def reset!(string, bytepos, charpos = nil)
      @string = string
      @bytepos = bytepos
      @charpos = charpos
      self
    end

    def charpos
      # If charpos was provided during initialization, use it
      return @charpos if @charpos

      # Cache the calculated charpos to avoid repeated calculations
      @charpos ||= calculate_charpos
    end

    private

    def calculate_charpos
      # Use standard byteslice which handles Unicode correctly
      @string.byteslice(0, @bytepos).size
    end

    public

    def <=>(other)
      bytepos <=> other.bytepos
    end
  end
end
