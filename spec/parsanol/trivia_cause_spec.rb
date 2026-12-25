# frozen_string_literal: true

require "parsanol"

# The Ruby engine answers every failure inside injected skip trivia with
# ONE shared cause: Context::TRIVIA_ERROR, deep-frozen so a worker Ractor
# can return it too (ruby#719). Nothing may write to it.
#
# The unconsumed-input guard used to label the cause it got back as
# "end of input" (parsanol-ruby#646). At byte offset 0 that label
# matched the shared instance — the trivia cause's position is 0 and its
# expected list is empty — so the parse died with
# `FrozenError: can't modify frozen Parsanol::Cause::TriviaCause`
# instead of reporting a parse failure.
#
# This is the tier a Ruby without a native build runs (Ruby 4.1 today,
# where no 4.1 platform gem is published), so the failure is what every
# consumer on that Ruby sees.
RSpec.describe "unconsumed input reported inside injected trivia" do
  let(:trivia) do
    # Trivia wraps Ignored: the match contributes nothing, and every
    # failure inside it is reported through the shared trivia cause.
    Parsanol::Atoms::Trivia.new(Parsanol.str("x").maybe)
  end

  it "reports a parse failure instead of mutating the shared cause" do
    expect { trivia.parse("y") }.to raise_error(Parsanol::ParseFailed)
  end

  it "leaves the shared trivia cause frozen and unlabelled" do
    shared = Parsanol::Atoms::Context::TRIVIA_ERROR[1]

    expect { trivia.parse("y") }.to raise_error(Parsanol::ParseFailed)

    expect(shared).to be_frozen
    expect(shared).to be_a(Parsanol::Cause::TriviaCause)
    expect(shared.expected).to be_empty
  end
end
