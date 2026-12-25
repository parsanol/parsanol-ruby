# frozen_string_literal: true

require "spec_helper"

# parsanol-ruby#722: the engine's streaming doors are not exported to
# Ruby yet; the constructor says so instead of NoMethodError-ing.
RSpec.describe Parsanol::StreamingParser do
  let(:parser) do
    Class.new(Parsanol::Parser) do
      rule(:letter) { str("a") }
      root(:letter)
    end.new
  end

  it "names the missing engine door" do
    expect { described_class.new(parser) }
      .to raise_error(NotImplementedError, /streaming_parser_new/)
  end
end
