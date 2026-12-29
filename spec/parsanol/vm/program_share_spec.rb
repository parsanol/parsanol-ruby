# frozen_string_literal: true

require "spec_helper"

# parsanol-ruby#783: a compiled VM program is immutable, shareable data
# and the main Ractor publishes its structure-hash table, so one
# compile serves every Ractor of the process.
RSpec.describe "VM compiled-program sharing" do
  def build_parser
    Class.new(Parsanol::Parser) do
      rule(:word) { match("[a-z]").repeat(1).as(:w) }
      rule(:sep) { str(",") }
      rule(:list) { (word >> (sep >> word).repeat).as(:l) }
      root :list
    end
  end

  before { Parsanol::VM.clear_program_cache }

  it "compiles programs as frozen, shareable data" do
    program = Parsanol::VM.program_for(build_parser.new.root)

    expect(program).to be_a(Array)
    expect(program).to be_frozen
    expect(Ractor.shareable?(program)).to be(true)
  end

  it "publishes the main Ractor's programs for workers" do
    program = Parsanol::VM.program_for(build_parser.new.root)
    published = Parsanol::VM.published_programs

    expect(published.values.map(&:first)).to include(program)
    expect(Ractor.shareable?(published)).to be(true)
  end

  it "drops the published snapshot on clear_program_cache" do
    Parsanol::VM.program_for(build_parser.new.root)
    expect(Parsanol::VM.published_programs).not_to be_empty

    Parsanol::VM.clear_program_cache
    expect(Parsanol::VM.published_programs).to be_empty
  end

  describe "across Ractors",
           if: RUBY_ENGINE == "ruby" && defined?(Ractor) && !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
    def ractor_value(ractor)
      ractor.respond_to?(:value) ? ractor.value : ractor.take
    end

    it "serves the main Ractor's program to a worker instead of recompiling" do
      parser = build_parser.new
      main_program = Parsanol::VM.program_for(parser.root)
      expected = parser.parse("a,b", mode: :ruby).inspect

      ractor = Ractor.new(main_program) do |main_prog|
        worker = Class.new(Parsanol::Parser) do
          rule(:word) { match("[a-z]").repeat(1).as(:w) }
          rule(:sep) { str(",") }
          rule(:list) { (word >> (sep >> word).repeat).as(:l) }
          root :list
        end.new
        worker_program = Parsanol::VM.program_for(worker.root)
        [worker_program.equal?(main_prog), Ractor.shareable?(worker_program),
         worker.parse("a,b", mode: :ruby).inspect]
      end

      expect(ractor_value(ractor)).to eq([true, true, expected])
    end
  end
end
