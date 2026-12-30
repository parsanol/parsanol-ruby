# frozen_string_literal: true

require "spec_helper"

# parsanol-ruby#809: the VM session parity suite. Every grammar below is
# a static VM program whose session edits must return the exact tree
# (shapes, values, slice byte offsets and lengths) a fresh full parse of
# the edited text returns, through replace / insert / delete / append /
# prepend edits, on small (walker-baseline) and large (VM-baseline)
# documents, including multibyte content before the edit point.
describe "VM session parity (parsanol-ruby#809)" do
  before do
    skip "native extension not loaded" unless Parsanol::Native::Parser.extension_loaded?
  end

  def canonical(node)
    case node
    when Hash
      "{#{node.map { |k, v| "#{k.inspect}=>#{canonical(v)}" }.join(',')}}"
    when Array
      "[#{node.map { |v| canonical(v) }.join(',')}]"
    when Parsanol::Slice
      "#{node.offset}:#{node.content.bytesize}:#{node.content.inspect}"
    else
      node.inspect
    end
  end

  def apply_edit(current, offset, old_length, replacement)
    current.byteslice(0, offset).to_s + replacement +
      current.byteslice(offset + old_length, current.bytesize).to_s
  end

  # An edit is a lambda `->(current_text) { [offset, old_length, replacement] }`
  # so each step resolves its offset against the text the previous step
  # produced. `reusable`: whether the grammar's VM program supports
  # cross-edit memo reuse; a non-reusable program (Named rules lower to
  # LrRun) still routes to the VM session and cold-parses each edit.
  def assert_parity(parser, doc, edits, reusable: true)
    session = Parsanol::IncrementalSession.new(parser.root)
    expect(session.vm?).to be(true)
    expect(session.vm_stats[:reusable]).to be(reusable)
    session.parse(doc)
    current = doc
    hits = []
    edits.each_with_index do |edit, index|
      offset, old_length, replacement = edit.call(current)
      current = apply_edit(current, offset, old_length, replacement)
      session_result = session.parse_with_edit(
        current,
        offset: offset,
        old_length: old_length,
        new_length: replacement.bytesize,
      )
      fresh_result = parser.parse(current)
      session_canonical = canonical(session_result)
      fresh_canonical = canonical(fresh_result)
      expect(session_canonical).to eq(fresh_canonical), "edit #{index} diverged"
      expect(session.vm_stats[:cold]).to be(!reusable), "edit #{index} cold flag"
      hits << session.vm_stats[:hits]
    end
    expect(hits).to include(be > 0) if reusable
    session.release
    current
  end

  def replace(find, with)
    lambda do |text|
      offset = text.byteindex(find)
      raise "#{find.inspect} not found" unless offset

      [offset, find.bytesize, with]
    end
  end

  def insert_at(find_or_offset, with)
    lambda do |text|
      offset = if find_or_offset == :end
                 text.bytesize
               elsif find_or_offset.is_a?(Integer)
                 find_or_offset
               else
                 text.byteindex(find_or_offset)
               end
      raise "insert point not found" unless offset

      [offset, 0, with]
    end
  end

  def delete(find)
    replace(find, "")
  end

  it "matches fresh parses for a named-capture KV grammar across edit kinds" do
    parser = Class.new(Parsanol::Parser) do
      rule(:pair) do
        match("[a-z][a-z0-9]*").repeat(1).as(:key) >> str("=") >>
          match("[0-9]").repeat(1).as(:value) >> str("\n")
      end
      rule(:doc) { pair.repeat(1).as(:pairs) }
      root(:doc)
    end.new
    doc = (1..30).map { |i| "key#{i}=#{i}\n" }.join

    assert_parity(parser, doc, [
                    replace("key10=10\n", "zed=99\n"),
                    insert_at(0, "head=1\n"),
                    delete("key5=5\n"),
                    insert_at(:end, "tail=7\n"),
                    replace("head=1\n", "top=2\n"),
                  ], reusable: false)
  end

  it "matches fresh parses across a recursive expression grammar" do
    parser = Class.new(Parsanol::Parser) do
      rule(:num) { match("[0-9]").repeat(1).as(:num) }
      rule(:add_op) { (str("+") | str("-")).as(:add_op) }
      rule(:mul_op) { (str("*") | str("/")).as(:mul_op) }
      rule(:factor) do
        num | (str("(") >> expr >> str(")")).as(:group)
      end
      rule(:term) { (factor >> (mul_op >> factor).repeat(0)).as(:term) }
      rule(:expr) { (term >> (add_op >> term).repeat(0)).as(:expr) }
      root(:expr)
    end.new
    doc = "1+2*3-(4+5*6)+7"

    assert_parity(parser, doc, [
                    replace("4", "40"),
                    insert_at(:end, "+8*9"),
                    replace("+8", "-8"),
                    replace("(40+5*6)", "4"),
                  ], reusable: false)
  end

  it "matches fresh parses across multibyte content before the edit point" do
    parser = Class.new(Parsanol::Parser) do
      rule(:pair) do
        match(/\p{L}+/).repeat(1).as(:word) >> str("=") >>
          match("[0-9]").repeat(1).as(:value) >> str("\n")
      end
      rule(:doc) { pair.repeat(1).as(:pairs) }
      root(:doc)
    end.new
    doc = "café=1\nnaïve=22\nrésumé=333\n"

    # Replace the first line (before the multibyte lines): every later
    # slice offset shifts and must land on the same bytes as a fresh parse.
    assert_parity(parser, doc, [
                    replace("café=1\n", "crème=99\n"),
                    insert_at("naïve", "über=0\n"),
                  ], reusable: false)
  end

  it "matches fresh parses on a large document (VM baseline) across an edit sequence" do
    parser = Class.new(Parsanol::Parser) do
      rule(:pair) do
        match("[a-z][a-z0-9]*").repeat(1) >> str("=") >>
          match("[0-9]").repeat(1) >> str("\n")
      end
      rule(:doc) { pair.repeat(1) }
      root(:doc)
    end.new
    doc = (1..1500).map { |i| "key#{i}=#{i * 7}\n" }.join
    expect(doc.bytesize).to be > 8 * 1024

    assert_parity(parser, doc, [
                    insert_at(0, "head=1\n"),
                    insert_at("key750=5250\n", "inserted=42\n"),
                    replace("key750=5250\n", "mid=1\n"),
                    replace("key1500=10500\n", "tail=99\n"),
                    delete("head=1\n"),
                  ])
  end
end
