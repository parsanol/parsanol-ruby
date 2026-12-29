# frozen_string_literal: true

require "spec_helper"

RSpec.describe Parsanol::VM::Compiler do
  def literal(text)
    Parsanol::Atoms::Str.new(text)
  end

  it "bounds lead-byte analysis of a shared grammar graph" do
    leaf = literal("a")
    graph = leaf
    8.times { graph = Parsanol::Atoms::Alternative.new(graph, graph) }
    expect(leaf).to receive(:str).at_most(4).times.and_call_original

    table = described_class.new.first_byte_table(graph)

    expect(table.each_index.select { |i| table[i] }).to eq(["a".ord])
  end

  it "keeps a child's lead bytes separate from its alternative's union" do
    a = literal("a")
    compiler = described_class.new
    combined = compiler.first_byte_table(Parsanol::Atoms::Alternative.new(a, literal("b")))

    expect(combined["b".ord]).to be(true)
    expect(compiler.first_byte_table(a)["b".ord]).to be(false)
  end

  it "keeps depth-limited unknown lead bytes separate from shallower analysis" do
    wrapped = literal("a").as(:a)
    compiler = described_class.new

    expect(compiler.first_byte_table(wrapped, 10)).to be_nil
    expect(compiler.first_byte_table(wrapped)["a".ord]).to be(true)
  end

  it "bounds nullability analysis of shared nonnullable alternatives" do
    leaf = literal("a")
    graph = leaf
    8.times { graph = Parsanol::Atoms::Alternative.new(graph, graph) }
    expect(leaf).to receive(:str).at_most(4).times.and_call_original

    expect(described_class.new.nullable?(graph)).to be(false)
  end

  it "keeps depth-limited nullability separate from shallower analysis" do
    wrapped = literal("").as(:empty)
    compiler = described_class.new

    expect(compiler.nullable?(wrapped, 10)).to be(false)
    expect(compiler.nullable?(wrapped)).to be(true)
  end

  it "does not reuse a scoped analysis across compiler instances" do
    text = "a"
    scoped = Parsanol.scope { literal(text) }
    first = described_class.new.first_byte_table(scoped)
    text = "b"
    second = described_class.new.first_byte_table(scoped)

    expect(first["a".ord]).to be(true)
    expect(first["b".ord]).to be(false)
    expect(second["a".ord]).to be(false)
    expect(second["b".ord]).to be(true)
  end

  # parsanol-ruby#783: the analysis is monotone in the depth budget, so
  # one cached entry per atom answers every deeper query — a shared
  # grammar graph no longer recomputes the same atom at each depth it
  # reaches it.
  it "answers deeper lead-byte queries from one analysis" do
    leaf = literal("a")
    compiler = described_class.new
    expect(compiler).to receive(:compute_first_byte_mask).once.and_call_original

    expect(compiler.first_byte_table(leaf, 0)["a".ord]).to be(true)
    expect(compiler.first_byte_table(leaf, 5)["a".ord]).to be(true)
    expect(compiler.first_byte_table(leaf, 10)["a".ord]).to be(true)
  end

  it "answers deeper nullability queries from one analysis" do
    leaf = literal("a")
    compiler = described_class.new
    expect(compiler).to receive(:compute_nullable).once.and_call_original

    expect(compiler.nullable?(leaf, 0)).to be(false)
    expect(compiler.nullable?(leaf, 5)).to be(false)
    expect(compiler.nullable?(leaf, 10)).to be(false)
  end

  it "probes a shared regex once for its frozen byte table" do
    atom = Parsanol::Atoms::Re.new("[a-z]")
    compiler = described_class.new
    expect(compiler).to receive(:compute_byte_table).once.and_call_original

    expect(compiler.first_byte_table(atom)["a".ord]).to be(true)
    compiler.compile_atom(atom, true)
    compiler.compile_atom(atom, true)

    tables = compiler.ops.select { |op| op[0] == Parsanol::VM::RE }.map { |op| op[2] }
    expect(tables.size).to eq(2)
    expect(tables).to all(be_frozen)
    expect(tables[0]).to be(tables[1])
    expect(tables[0]["a".ord]).to be(true)
  end

  it "compiles a lead-byte table from a bit mask" do
    a = literal("a")
    compiler = described_class.new
    compiler.first_byte_table(Parsanol::Atoms::Alternative.new(a, literal("b")))
    mask = compiler.first_byte_mask(a)

    expect(mask["a".ord]).to eq(1)
    expect(mask["b".ord]).to eq(0)
  end
end
