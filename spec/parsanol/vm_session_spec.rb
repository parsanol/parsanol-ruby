# frozen_string_literal: true

require "spec_helper"

# parsanol-ruby#809: the edit-aware bytecode-VM parse session (engine
# rs#1155). The session carries the VM's rule-call memo and arena
# across edits; an edit returns the tree a fresh parse produces, and
# the reuse counters show the edit answered from the carried memo.
describe Parsanol::VmSession do
  let(:parser_class) do
    Class.new(Parsanol::Parser) do
      rule(:pair) { key >> str("=") >> value >> str("\n") }
      rule(:key) { match("[a-z][a-z0-9]*").repeat(1) }
      rule(:value) { match("[0-9]").repeat(1) }
      rule(:doc) { pair.repeat(0) }
      root(:doc)

      def self.name
        "VmSessionKvParser"
      end
    end
  end

  let(:doc) { (1..200).map { |i| "key#{i}=#{i * 3}\n" }.join }

  before do
    skip "native extension not loaded" unless Parsanol::Native::Parser.extension_loaded?
  end

  # Canonical text of a parslet tree: shapes, values, and slice spans in
  # order — a byte-exact comparison stronger than `==` for slices.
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

  # The byte-exact tree of a fresh parse of +text+.
  def fresh(text)
    canonical(parser_class.new.parse(text))
  end

  it "parses the full document identically to a one-shot native parse" do
    session = described_class.new(parser_class.new.root)
    expect(canonical(session.parse(doc))).to eq(fresh(doc))
    session.release
  end

  it "re-parses edits to the same tree as a full parse, from the carried memo" do
    session = described_class.new(parser_class.new.root)
    session.parse(doc)

    old = "key50=150\n"
    new = "zed=9\n"
    offset = doc.index(old)
    edited = doc.sub(old, new)

    result = session.parse_with_edit(
      edited, offset: offset, old_length: old.bytesize, new_length: new.bytesize
    )
    expect(canonical(result)).to eq(fresh(edited))

    stats = session.stats
    expect(stats[:cold]).to be(false)
    expect(stats[:reusable]).to be(true)
    expect(stats[:hits]).to be > 0
    expect(stats[:entries]).to be > 0
    expect(stats[:memo_len]).to eq(stats[:entries])
    expect(stats[:kept_prefix] + stats[:shifted_suffix]).to be > 0
    expect(stats[:input_len]).to eq(edited.bytesize)
    session.release
  end

  it "keeps byte-identical trees across an edit sequence" do
    session = described_class.new(parser_class.new.root)
    session.parse(doc)
    current = doc

    # [kind, find, replacement] — replace, insert, delete, append, prepend.
    edits = [
      ["replace", "key10=30\n", "hello=7\n"],
      ["insert", "key20=60\n", "new1=0001\nkey20=60\n"],
      ["delete", "key30=90\n", ""],
      ["append", nil, "tail=99\n"],
      ["prepend", nil, "head=1\n"],
      ["replace", "key199=597\n", "last=123456\n"],
    ]

    edits.each_with_index do |(kind, find, replacement), index|
      if kind == "append"
        offset = current.bytesize
        old_length = 0
        new_length = replacement.bytesize
        current = current + replacement
      elsif kind == "prepend"
        offset = 0
        old_length = 0
        new_length = replacement.bytesize
        current = replacement + current
      else
        offset = current.index(find)
        raise "edit #{index}: #{find.inspect} not found" unless offset

        old_length = find.bytesize
        new_length = replacement.bytesize
        current = current[0, offset] + replacement + current[(offset + old_length)..]
      end

      result = session.parse_with_edit(
        current, offset: offset, old_length: old_length, new_length: new_length
      )
      expect(canonical(result)).to eq(fresh(current)), "edit #{index} (#{kind}) diverged"

      stats = session.stats
      expect(stats[:cold]).to be(false), "edit #{index} (#{kind}) fell back to a cold parse"
    end
    session.release
  end

  it "refuses a grammar without a reusable static VM program" do
    dynamic_parser = Class.new(Parsanol::Parser) do
      rule(:x) { str("V:") >> dynamic { |ctx| ctx.remaining.start_with?("1") ? match("[0-9]").repeat(1) : str("none") } }
      root(:x)
    end.new

    expect { described_class.new(dynamic_parser.root) }
      .to raise_error(ArgumentError, /static VM program/)
  end

  it "closes the session lifecycle: idempotent release, closed door after" do
    session = described_class.new(parser_class.new.root)
    expect(session.released?).to be(false)
    expect(session.reusable?).to be(true)
    session.parse(doc)

    expect(session.release).to be(true)
    expect(session.released?).to be(true)
    expect(session.release).to be(false)

    expect { session.parse(doc) }.to raise_error(ArgumentError, /released/)
    expect { session.parse_with_edit(doc, offset: 0, old_length: 0, new_length: 0) }
      .to raise_error(ArgumentError, /released/)
    expect { session.stats }.to raise_error(ArgumentError, /released/)
  end

  it "makes the session handle unknown to the engine once released" do
    session = described_class.new(parser_class.new.root)
    handle = Parsanol::Context.ractor_local.session_handles.keys.last
    expect(session.release).to be(true)
    expect { Parsanol::Native._vm_session_stats(handle) }
      .to raise_error(ArgumentError, /unknown vm session/)
    expect(Parsanol::Native._vm_session_release(handle)).to be(false)
  end

  it "exposes the VM session binding with the unknown-handle and wire contracts" do
    expect { Parsanol::Native._vm_session_parse(999_999_999, "x", -1, 0, 0) }
      .to raise_error(ArgumentError, /unknown vm session/)
    expect { Parsanol::Native._vm_session_stats(999_999_999) }
      .to raise_error(ArgumentError, /unknown vm session/)
    expect(Parsanol::Native._vm_session_release(999_999_999)).to be(false)
    expect { Parsanol::Native._vm_session_new("{not json") }
      .to raise_error(ArgumentError)
  end

  describe Parsanol::IncrementalSession do
    let(:dynamic_parser_class) do
      Class.new(Parsanol::Parser) do
        rule(:pair) do
          match("[a-z][a-z0-9]*").repeat(1) >> str("=") >>
            dynamic { |ctx| ctx.remaining.start_with?("0") ? match("[0-9]").repeat(1) : match("[1-9][0-9]*") } >>
            str("\n")
        end
        rule(:doc) { pair.repeat(0) }
        root(:doc)

        def self.name
          "IncrementalDynamicKvParser"
        end
      end
    end

    it "routes a static VM grammar through the VM session" do
      session = described_class.new(parser_class.new.root)
      expect(session.vm?).to be(true)
      expect(session.parse(doc)).to eq(parser_class.new.parse(doc))

      edited = doc.sub("key50=150\n", "zed=9\n")
      offset = doc.index("key50=150\n")
      result = session.parse_with_edit(
        edited,
        offset: offset,
        old_length: "key50=150\n".bytesize,
        new_length: "zed=9\n".bytesize,
      )
      expect(result).to eq(parser_class.new.parse(edited))
      expect(session.stats).to be_an(Array)
      expect(session.vm_stats).to include(:hits, :cold)
      expect(session.vm_stats[:cold]).to be(false)
      expect(session.release).to be(true)
    end

    it "keeps the walker session and its edit reuse for a dynamic grammar" do
      parser = dynamic_parser_class.new
      session = described_class.new(parser.root)
      expect(session.vm?).to be(false)

      dynamic_doc = (1..50).map { |i| "key#{i}=#{i}\n" }.join
      expect(session.parse(dynamic_doc)).to eq(parser.parse(dynamic_doc))

      edited = dynamic_doc.sub("key5=5\n", "zed=9\n")
      offset = dynamic_doc.index("key5=5\n")
      result = session.parse_with_edit(
        edited,
        offset: offset,
        old_length: "key5=5\n".bytesize,
        new_length: "zed=9\n".bytesize,
      )
      expect(result).to eq(parser.parse(edited))
      expect(session.vm_stats).to be_nil
      expect(session.stats).to be_an(Array)
      expect(session.release).to be(true)
    end

    it "refuses use of a released session" do
      session = described_class.new(parser_class.new.root)
      session.parse(doc)
      expect(session.release).to be(true)
      expect(session.release).to be(false)
      expect(session.released?).to be(true)
      expect { session.parse(doc) }.to raise_error(ArgumentError, /released/)
    end
  end
end
