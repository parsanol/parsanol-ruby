# frozen_string_literal: true

require "spec_helper"
require "parsanol"

# ruby#723: the Visitor walk and rewrite over the PARG IR.
RSpec.describe Parsanol::PARG::Visitor do
  let(:tree) do
    Parsanol::PARG::Node.new(:seq, [
                               Parsanol::PARG::Node.new(:lit, "a"),
                               Parsanol::PARG::Node.new(:rep, Parsanol::PARG::Node.new(:cap, :b, Parsanol::PARG::Node.new(:lit, "b"), 1), 0, nil),
                             ])
  end

  it "yields self first, then the children depth-first" do
    kinds = described_class.new(tree).each.map(&:kind)

    expect(kinds).to eq(%i[seq lit rep cap lit])
  end

  it "rewrites bottom-up and keeps the nodes the block does not replace" do
    rewritten = described_class.new(tree).map do |node|
      Parsanol::PARG::Node.new(:lit, node.a.upcase) if node.kind == :lit
    end

    expect(rewritten.kind).to eq(:seq)
    expect(rewritten.a.map(&:kind)).to eq(%i[lit rep])
    expect(rewritten.a[0].a).to eq("A")
    # rep -> cap (payload :b kept) -> the rewritten literal.
    expect(rewritten.a[1].a.kind).to eq(:cap)
    expect(rewritten.a[1].a.a).to eq(:b)
    expect(rewritten.a[1].a.b.a).to eq("B")
  end
end
