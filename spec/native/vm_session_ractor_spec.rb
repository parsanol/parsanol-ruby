# frozen_string_literal: true

require "spec_helper"
require "parsanol"
require "parsanol/native"

# parsanol-ruby#809: the Ractor borrow rules (ruby#764) for parse
# sessions. A session is OWNED by the Ractor that opened it: sessions
# are never published or borrowed across Ractors, and a worker's
# release_handles! frees only the worker's own sessions — never main's
# session or grammar handles.
SESSION_RACTOR_WINDOWS =
  /mingw|mswin|windows/.match?(Gem::Platform.local.os) || false

RSpec.describe "VM session Ractor borrow rules",
               if: RUBY_ENGINE == "ruby" && defined?(Ractor) &&
                 !SESSION_RACTOR_WINDOWS do
  before do
    Parsanol.prepare_ractors!
    Parsanol::Native.available?
    skip "native extension not loaded" unless Parsanol::Native::Parser.extension_loaded?
  end

  def ractor_result(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  # A parser class for the KV grammar. Ruby binds a rule's block to the
  # Ractor that defined it, so each Ractor builds its own.
  def kv_parser_class
    Class.new(Parsanol::Parser) do
      rule(:pair) { match("[a-z][a-z0-9]*").repeat(1) >> str("=") >> match("[0-9]+").repeat(1) >> str("\n") }
      rule(:doc) { pair.repeat(1) }
      root(:doc)
    end
  end

  def kv_doc(count = 50)
    (1..count).map { |i| "k#{i}=#{i}\n" }.join
  end

  it "opens, edits and releases an owned VM session inside a worker Ractor" do
    result = ractor_result(Ractor.new(50) do |count|
      parser = Class.new(Parsanol::Parser) do
        rule(:pair) { match("[a-z][a-z0-9]*").repeat(1) >> str("=") >> match("[0-9]+").repeat(1) >> str("\n") }
        rule(:doc) { pair.repeat(1) }
        root(:doc)
      end.new
      doc = (1..count).map { |i| "k#{i}=#{i}\n" }.join
      old = "k10=10\n"
      new = "zz=9\n"
      session = Parsanol::VmSession.new(parser.root)
      cold_ok = session.parse(doc) == parser.parse(doc)
      edited = doc.sub(old, new)
      edit_ok = session.parse_with_edit(
        edited, offset: doc.index(old), old_length: old.bytesize,
                new_length: new.bytesize
      ) == parser.parse(edited)
      stats = session.stats
      [cold_ok, edit_ok, stats[:cold], stats[:reusable], session.release]
    end)

    expect(result).to eq([true, true, false, true, true])
  end

  it "routes a worker Ractor's IncrementalSession through the VM session" do
    result = ractor_result(Ractor.new(30) do |count|
      parser = Class.new(Parsanol::Parser) do
        rule(:pair) { match("[a-z][a-z0-9]*").repeat(1) >> str("=") >> match("[0-9]+").repeat(1) >> str("\n") }
        rule(:doc) { pair.repeat(1) }
        root(:doc)
      end.new
      doc = (1..count).map { |i| "k#{i}=#{i}\n" }.join
      session = Parsanol::IncrementalSession.new(parser.root)
      vm = session.vm?
      ok = session.parse(doc) == parser.parse(doc)
      [vm, ok, session.release]
    end)

    expect(result).to eq([true, true, true])
  end

  it "leaves main's session and grammar handle alive when a worker releases its handles" do
    main_parser = kv_parser_class.new
    doc = kv_doc
    main_session = Parsanol::IncrementalSession.new(main_parser.root)
    expect(main_session.vm?).to be(true)
    main_handle = Parsanol::Native::Parser.grammar_handle(main_parser.root)
    expect(main_session.parse(doc)).to eq(main_parser.parse(doc))

    worker_result = ractor_result(Ractor.new(doc) do |text|
      parser = Class.new(Parsanol::Parser) do
        rule(:pair) { match("[a-z][a-z0-9]*").repeat(1) >> str("=") >> match("[0-9]+").repeat(1) >> str("\n") }
        rule(:doc) { pair.repeat(1) }
        root(:doc)
      end.new
      session = Parsanol::IncrementalSession.new(parser.root)
      vm = session.vm?
      # Borrows main's published grammar handle; opens its own session.
      parsed_ok = session.parse(text) == parser.parse(text)
      Parsanol::Native.release_handles!
      # The worker's own session was released by release_handles!.
      [vm, parsed_ok, session.release]
    end)

    expect(worker_result).to eq([true, true, false])

    # Main's session and borrowed grammar handle survive the worker's
    # cleanup untouched (ruby#764: no release of main's handles).
    expect(main_session.parse(doc)).to eq(main_parser.parse(doc))
    expect { Parsanol::Native._parse_handle(main_handle, doc) }.not_to raise_error
    expect(main_session.release).to be(true)
  end

  it "keeps each Ractor's session owned: a worker's session is its own handle" do
    main_parser = kv_parser_class.new
    doc = kv_doc
    main_session = Parsanol::VmSession.new(main_parser.root)
    main_session.parse(doc)
    main_handle = Parsanol::Context.ractor_local.session_handles.keys.last

    worker_result = ractor_result(Ractor.new(doc) do |text|
      parser = Class.new(Parsanol::Parser) do
        rule(:pair) { match("[a-z][a-z0-9]*").repeat(1) >> str("=") >> match("[0-9]+").repeat(1) >> str("\n") }
        rule(:doc) { pair.repeat(1) }
        root(:doc)
      end.new
      session = Parsanol::VmSession.new(parser.root)
      handle = Parsanol::Context.ractor_local.session_handles.keys.last
      [session.parse(text) == parser.parse(text), handle, session.release]
    end)

    expect(worker_result[0]).to be(true)
    expect(worker_result[2]).to be(true)
    # The worker's session handle is its own: never published or
    # borrowed into main's table.
    expect(worker_result[1]).not_to eq(main_handle)
    expect(Parsanol::Context.ractor_local.session_handles.keys).to eq([main_handle])
    # Main's session is unaffected by the worker's session release.
    expect(main_session.parse(doc)).to eq(main_parser.parse(doc))
    expect(main_session.release).to be(true)
  end

  it "releases this Ractor's own session handles on release_handles!" do
    parser = kv_parser_class.new
    session = Parsanol::VmSession.new(parser.root)
    session.parse(kv_doc)
    handle = Parsanol::Context.ractor_local.session_handles.keys.last

    Parsanol::Native.release_handles!

    expect { Parsanol::Native._vm_session_stats(handle) }
      .to raise_error(ArgumentError, /unknown vm session/)
    expect(session.release).to be(false)
  end
end
