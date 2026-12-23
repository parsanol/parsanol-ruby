# frozen_string_literal: true

require "spec_helper"

# parsanol-ruby#705 — the lazy memos the Ractor audit flagged must not
# write state when reached from a non-main Ractor or from a shareable
# (frozen) object:
#
# - Parsanol::ZeroCopy::ClassMethods#@output_types — stored shareable so a
#   Ractor can read it; a mapping declared inside a non-main Ractor (which
#   may not write class instance variables) lands in that Ractor's own store
# - Parsanol::Atoms::Lookbehind#@compiled — the regex compiles at
#   construction, so a shareable atom's `try` never writes an instance
#   variable
# - Parsanol::Slice#@line_and_column — a frozen slice recomputes instead of
#   memoizing into the instance variable
RSpec.describe "Ractor-safe lazy memos",
               if: RUBY_ENGINE == "ruby" && defined?(Ractor) &&
                 !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
  def ractor_result(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  before { Parsanol::ZeroCopy }

  it "reads ZeroCopy output types from a non-main Ractor" do
    klass = Class.new(Parsanol::Parser) do
      include Parsanol::ZeroCopy

      output_types(num: Object)
    end

    ractor = Ractor.new(klass) { |k| k.output_types_for_ffi["num"] }
    expect(ractor_result(ractor)).to eq("Object")
  end

  it "declares ZeroCopy output types inside a non-main Ractor" do
    ractor = Ractor.new do
      klass = Class.new(Parsanol::Parser) do
        include Parsanol::ZeroCopy

        output_types(num: Object)
      end
      klass.output_types_for_ffi["num"]
    end
    expect(ractor_result(ractor)).to eq("Object")
  end

  it "applies a shareable Lookbehind atom in a non-main Ractor" do
    atom = Parsanol::Atoms::Lookbehind.regex("[[:space:]]")
    Ractor.make_shareable(atom)

    ractor = Ractor.new(atom) do |shared|
      source = Parsanol::Source.new("x rest")
      context = Parsanol::Atoms::Context.new
      source.bytepos = 2
      ok, = shared.apply(source, context, false)
      ok
    end
    expect(ractor_result(ractor)).to be(true)
  end

  it "reads line and column from a shareable Slice in a non-main Ractor" do
    slice = Parsanol::Slice.new(3, "ab", "ab cd")
    Ractor.make_shareable(slice)

    ractor = Ractor.new(slice, &:line_and_column)
    expect(ractor_result(ractor)).to eq([1, 4])
  end
end
