# frozen_string_literal: true

require "spec_helper"
require "parsanol"

module RactorPreprocessSpecProbe
  # Minimal source object for the table_lookup op.
  class Source
    def initialize(rows)
      @rows = rows
    end

    def table_rows(_name)
      @rows
    end
  end

  def self.run
    source = Source.new([{ "abbr" => "DIS", "code" => "draft" }])
    [
      Parsanol::PARG::Preprocess.apply(
        { "op" => "table_lookup", "table" => "stages", "from" => "abbr", "to" => "code" },
        "DIS", source
      ),
      Parsanol::PARG::Preprocess.apply(
        { "op" => "const_map", "from" => "draft", "to" => "Draft" }, "draft", nil
      ),
      Parsanol::PARG::Preprocess.apply(
        { "op" => "default_when_absent", "to" => "-" }, { "sub" => nil, "code" => "DIS" }, nil
      ),
      Parsanol::PARG::Preprocess.apply(
        { "op" => "rename", "from" => "sub", "to" => "supplement" }, { "sub" => "A" }, nil
      ),
    ]
  end
end

# Ruby's Windows Ractor support is experimental and the value path can
# hang there (the same gate as every other Ractor spec); unix passes.
RSpec.describe "PARG preprocess operations in Ractors",
               if: !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
  def ractor_value(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)

    # Ruby < 3.4 cannot autoload a constant inside a non-main Ractor:
    # resolve Preprocess here on the main Ractor first.
    Parsanol::PARG::Preprocess
  end

  it "applies the built-in operations in a worker Ractor" do
    result = ractor_value(Ractor.new do
      RactorPreprocessSpecProbe.run
    end)

    expect(result).to eq(["draft", "Draft", { "sub" => "-", "code" => "DIS" }, { "supplement" => "A" }])
  end

  it "keeps and applies a custom operation registered on the main Ractor" do
    Parsanol::PARG::Preprocess.register(:ractorspec_custom) do |step, value, _source|
      "#{step['to']}:#{value}"
    end

    expect(Parsanol::PARG::Preprocess.apply({ "op" => "ractorspec_custom", "to" => "x" }, "v", nil))
      .to eq("x:v")
  end
end
