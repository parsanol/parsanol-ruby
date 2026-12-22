# frozen_string_literal: true

require "spec_helper"
require "parsanol"

module RactorDslSpecProbe
  class Grammar < Parsanol::Parser
    rule(:letter) { str("a") | str("b") }
    root(:letter)
  end
end

RSpec.describe "Parsanol parser DSL in Ractors" do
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
        begin
          [:ok, parser.parse(input).to_s]
        rescue Parsanol::ParseFailed
          [:rejected, input.to_s]
        end
      end
    end)

    expect(result).to eq([[:ok, "a"], [:ok, "b"], [:rejected, "z"]])
  end
end
