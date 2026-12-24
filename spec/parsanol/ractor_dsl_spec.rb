# frozen_string_literal: true

require "spec_helper"
require "parsanol"

module RactorDslSpecProbe
  class Grammar < Parsanol::Parser
    rule(:letter) { str("a") | str("b") }
    root(:letter)
  end
end

# Ruby's Windows Ractor support is experimental and the value path can
# hang there (the same gate as spec/native/ractor_spec.rb); unix passes.
RSpec.describe "Parsanol parser DSL in Ractors",
               if: !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
  def ractor_value(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
  end

  it "parses with rule/root methods defined on the main Ractor" do
    result = ractor_value(Ractor.new do
      parser = RactorDslSpecProbe::Grammar.new
      ["a", "b", "z"].map do |input|
        [:ok, parser.parse(input).to_s]
      rescue Parsanol::ParseFailed
        [:rejected, input.to_s]
      end
    end)

    expect(result).to eq([[:ok, "a"], [:ok, "b"], [:rejected, "z"]])
  end

  # ruby#718: a class-level declaration made inside a non-main Ractor
  # may not write a class instance variable — it lands in the Ractor's
  # own Context.
  it "declares skip inside the Ractor" do
    result = ractor_value(Ractor.new do
      parser = Class.new(Parsanol::Parser) do
        rule(:spaces) { match("[ \t]").repeat(1) }
        rule(:word) { match("[a-z]").repeat(1) }
        rule(:doc) { word >> str(",") >> word }
        skip :spaces
        root :doc
      end
      parser.new.parse("alpha , beta").to_s
    end)

    expect(result).to eq("alpha,beta")
  end

  it "opts into rule optimization inside the Ractor" do
    result = ractor_value(Ractor.new do
      parser = Class.new(Parsanol::Parser) do
        rule(:letter) { str("a") }
        root(:letter)
      end
      parser.optimize_rules!(true)
      [parser.optimize_rules?, parser.new.parse("a").to_s]
    end)

    expect(result).to eq([true, "a"])
  end
end
