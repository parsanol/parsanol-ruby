# frozen_string_literal: true

require "parsanol"
require "json"
require "stringio"
require "tmpdir"

# parsanol-ruby#647: the portable extension boundary. A portable PARG
# artifact must never silently carry host-only custom atom references;
# portable compilation refuses `custom` with a diagnostic naming the atom
# and the portable replacements, while host-runtime compilation is an
# explicit escape hatch that marks the artifact host_only.
RSpec.describe "PARG portable extension boundary (#647)" do
  def parse_source(source)
    Parsanol::PARG::Parser.new(source).parse
  end

  def compile(source, **options)
    Parsanol::PARG::Compiler.compile(parse_source(source), **options)
  end

  let(:custom_grammar) do
    <<~PARG
      grammar T version "1" edition "v2" {
        entry t: t
        custom mark_a = "SpecMarkA"
        t = ((mark_a) 1*%x61-7A) as t
      }
    PARG
  end

  let(:clean_grammar) do
    <<~PARG
      grammar Clean version "1" edition "v2" {
        entry main: main
        main = ( 1*( %x61-7A ) ) as word
      }
    PARG
  end

  before do
    stub_const("SpecMarkA", Class.new(Parsanol::Atoms::Custom) do
      define_method(:try_match) do |source, _context, _consume_all|
        next [false, nil] if source.peek(1) != "A"

        source.bytepos += 1
        [true, "A"]
      end
    end)
  end

  describe "portable compilation" do
    it "rejects a custom atom naming the atom, host class, replacements and escape hatch" do
      expect { compile(custom_grammar, portable: true) }
        .to raise_error(Parsanol::PARG::CompileError) do |error|
          message = error.message
          expect(message).to include('custom atom "mark_a"')
          expect(message).to include('host class "SpecMarkA"')
          expect(message).to include("host-only")
          expect(message).to include("portable PARG artifact")
          expect(message).to include("state slots")
          expect(message).to include("from_table")
          expect(message).to include("portable: false")
          expect(message).to include("--host")
          expect(message).to include("host_only")
        end
    end

    it "reports the boundary before resolving the host class" do
      source = <<~PARG
        grammar T version "1" edition "v2" {
          entry t: t
          custom missing = "NoSuchHostAtomAnywhere"
          t = ( missing ) as t
        }
      PARG
      expect { compile(source, portable: true) }
        .to raise_error(Parsanol::PARG::CompileError) do |error|
          expect(error.message).to include('custom atom "missing"')
          expect(error.message).to include("host-only")
          expect(error.message).not_to include("cannot resolve")
        end
    end

    it "rejects an unreferenced custom declaration too (the envelope would still carry customs)" do
      source = <<~PARG
        grammar T version "1" edition "v2" {
          entry t: t
          custom mark_a = "SpecMarkA"
          t = ( "a" ) as t
        }
      PARG
      expect { compile(source, portable: true) }
        .to raise_error(Parsanol::PARG::CompileError, /custom atom "mark_a"/)
    end

    it "names every custom atom when the grammar declares several" do
      source = <<~PARG
        grammar T version "1" edition "v2" {
          entry t: t
          custom mark_a = "SpecMarkA"
          custom mark_b = "SpecMarkB"
          t = ( "a" ) as t
        }
      PARG
      expect { compile(source, portable: true) }
        .to raise_error(Parsanol::PARG::CompileError) do |error|
          expect(error.message).to include("custom atoms")
          expect(error.message).to include('"mark_a"')
          expect(error.message).to include('"mark_b"')
        end
    end

    it "compiles a portable grammar without custom atoms cleanly" do
      envelope = compile(clean_grammar, portable: true).envelope
      expect(envelope).not_to have_key("customs")
      expect(envelope).not_to have_key("host_only")
      expect(envelope["entries"]).to have_key("main")
    end

    it "allows runtime state atoms (they are portable)" do
      source = <<~PARG
        grammar Stateful version "1" edition "v2" {
          entry t: t
          state m: string
          t = ((set m = "x") (state m)) as t
        }
      PARG
      envelope = compile(source, portable: true).envelope
      expect(envelope["states"]).to eq("m" => "string")
      expect(envelope).not_to have_key("customs")
      expect(envelope).not_to have_key("host_only")
      expect(envelope["dynamic"]).to be(true)
    end

    it "leaves the envelope byte-identical to a host-compatible compile" do
      expect(compile(clean_grammar, portable: true).envelope)
        .to eq(compile(clean_grammar, portable: false).envelope)
    end
  end

  describe "host-runtime escape hatch" do
    it "compiles custom atoms and marks the artifact host_only" do
      envelope = compile(custom_grammar).envelope
      expect(envelope["customs"]).to eq("mark_a" => "SpecMarkA")
      expect(envelope["host_only"]).to be(true)
      expect(envelope["dynamic"]).to be(true)
      expect(JSON.generate(envelope["entries"]["t"]["grammar"])).to include("CustomRef")
    end

    it "explicit portable: false is the same host compile" do
      envelope = compile(custom_grammar, portable: false).envelope
      expect(envelope["host_only"]).to be(true)
      expect(envelope["customs"]).to eq("mark_a" => "SpecMarkA")
    end

    it "classifies artifacts through Artifact#portable?/#host_only?" do
      portable = Parsanol::PARG::Artifact.from_json(
        JSON.generate(compile(clean_grammar).envelope),
      )
      expect(portable.portable?).to be(true)
      expect(portable.host_only?).to be(false)

      host = Parsanol::PARG::Artifact.from_json(
        JSON.generate(compile(custom_grammar).envelope),
      )
      expect(host.portable?).to be(false)
      expect(host.host_only?).to be(true)
    end

    it "treats a legacy customs-carrying envelope without the marker as host-only" do
      envelope = JSON.parse(JSON.generate(compile(custom_grammar).envelope))
      envelope.delete("host_only")
      envelope["checksum"] = Parsanol::PARG::Compiler.checksum(envelope)
      artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
      expect(artifact.host_only?).to be(true)
    end

    it "parses a host-only artifact on the Ruby host (native pass aborts to the bound class)" do
      artifact = Parsanol::PARG::Artifact.from_json(
        JSON.generate(compile(custom_grammar).envelope),
      )
      expect(artifact.parse("t", "Abc", mode: :ruby)[:t].to_s).to eq("bc")
      expect(artifact.parse("t", "Abc")[:t].to_s).to eq("bc")
    end

    it "keeps the native stored-grammar lane off host-only artifacts" do
      artifact = Parsanol::PARG::Artifact.from_json(
        JSON.generate(compile(custom_grammar).envelope),
      )
      expect(artifact.stored_grammar_usable?).to be(false)
    end

    it "is rejected by the decoder-facing export naming the construct" do
      envelope = compile(custom_grammar).envelope
      expect { Parsanol::PARG::Export.call(JSON.generate(envelope), target: :xgrammar) }
        .to raise_error(Parsanol::PARG::Export::Error, /custom atom/)
    end
  end

  describe "the compile CLI" do
    def run_compile(source, *flags)
      Dir.mktmpdir do |dir|
        path = File.join(dir, "g.parg")
        out = File.join(dir, "g.artifact.json")
        File.write(path, source)
        old_out = $stdout
        old_err = $stderr
        $stdout = StringIO.new
        $stderr = StringIO.new
        begin
          status = Parsanol::PARG::CLI.new(["compile", path, "-o", out, *flags]).run
          stdout = $stdout.string
          stderr = $stderr.string
        ensure
          $stdout = old_out
          $stderr = old_err
        end
        envelope = File.exist?(out) ? JSON.parse(File.read(out)) : nil
        [status, stdout, stderr, envelope]
      end
    end

    it "rejects custom atoms by default with the portable diagnostic on stderr" do
      status, _stdout, stderr, envelope = run_compile(custom_grammar)
      expect(status).to eq(1)
      expect(envelope).to be_nil
      expect(stderr).to include('custom atom "mark_a"')
      expect(stderr).to include("host-only")
      expect(stderr).to include("portable")
    end

    it "accepts the explicit --portable flag for a clean grammar" do
      status, _stdout, stderr, envelope = run_compile(clean_grammar, "--portable")
      expect(status).to eq(0)
      expect(stderr).to be_empty
      expect(envelope).not_to have_key("host_only")
    end

    it "rejects custom atoms under --portable" do
      status, _stdout, stderr, envelope = run_compile(custom_grammar, "--portable")
      expect(status).to eq(1)
      expect(envelope).to be_nil
      expect(stderr).to include('custom atom "mark_a"')
    end

    it "lets --host emit the host_only artifact" do
      status, _stdout, stderr, envelope = run_compile(custom_grammar, "--host")
      expect(status).to eq(0)
      expect(stderr).to be_empty
      expect(envelope["host_only"]).to be(true)
      expect(envelope["customs"]).to eq("mark_a" => "SpecMarkA")
    end

    it "rejects --host together with --portable" do
      status, _stdout, stderr, envelope = run_compile(clean_grammar, "--host", "--portable")
      expect(status).to eq(1)
      expect(envelope).to be_nil
      expect(stderr).to include("mutually exclusive")
    end
  end
end
