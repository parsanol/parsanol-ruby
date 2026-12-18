# frozen_string_literal: true

require "parsanol/parg"
require "json"
require "stringio"
require "tmpdir"

# parsanol-rs#1007: the envelope carries an explicit schema_version and
# loaders validate it (absent/null = legacy, unknown major rejected).
# semalume/grammars#35: compile-time lint metadata can move out of the
# runtime artifact into a sealed <id>.parg.meta.json sidecar.
RSpec.describe "PARG schema_version and the lint sidecar" do
  let(:source) do
    <<~PARG
      grammar SchemaDemo version "1.0.0" {
        pair = "ab" / "ac"
        entry p: pair
      }
    PARG
  end

  def compile(source_text = source, **options)
    document = Parsanol::PARG::Parser.new(source_text).parse
    Parsanol::PARG::Compiler.compile(document, **options)
  end

  def resealed(envelope)
    envelope.merge("checksum" => Parsanol::PARG::Compiler.checksum(envelope))
  end

  describe "schema_version" do
    it "is emitted as 1.0.0 on every compiled envelope" do
      expect(compile.envelope["schema_version"]).to eq("1.0.0")
    end

    it "is excluded from the semantics hash" do
      envelope = compile.envelope
      without = envelope.except("schema_version")
      expect(Parsanol::PARG::Compiler.semantics_hash(without))
        .to eq(envelope["semantics_hash"])
      expect(Parsanol::PARG::Compiler.semantics_hash(
               envelope.merge("schema_version" => "1.9.9"),
             )).to eq(envelope["semantics_hash"])
    end

    it "accepts a legacy artifact without schema_version" do
      envelope = resealed(compile.envelope.except("schema_version"))
      expect { Parsanol::PARG::Artifact.from_json(JSON.generate(envelope)) }
        .not_to raise_error
    end

    it "accepts a null schema_version as legacy" do
      envelope = resealed(compile.envelope.merge("schema_version" => nil))
      expect { Parsanol::PARG::Artifact.from_json(JSON.generate(envelope)) }
        .not_to raise_error
    end

    it "accepts a 1.x.y schema_version" do
      envelope = resealed(compile.envelope.merge("schema_version" => "1.7.3"))
      expect { Parsanol::PARG::Artifact.from_json(JSON.generate(envelope)) }
        .not_to raise_error
    end

    it "rejects an unsupported major, naming the version" do
      envelope = resealed(compile.envelope.merge("schema_version" => "2.0.0"))
      expect { Parsanol::PARG::Artifact.from_json(JSON.generate(envelope)) }
        .to raise_error(
          Parsanol::PARG::ArtifactError,
          /artifact schema_version "2\.0\.0" is not supported by this runtime \(supports 1\.x\.y\)/,
        )
    end

    it "rejects a malformed schema_version" do
      ["1.0", "v1.0.0", "", 1, 1.0].each do |bad|
        envelope = resealed(compile.envelope.merge("schema_version" => bad))
        expect { Parsanol::PARG::Artifact.from_json(JSON.generate(envelope)) }
          .to raise_error(Parsanol::PARG::ArtifactError, /schema_version .*malformed/)
      end
    end
  end

  describe "lint: :inline and :omit" do
    it "keeps the lint payload inline by default" do
      result = compile
      expect(result.envelope["lint"])
        .to eq("order_warnings" => result.lint_meta["order_warnings"])
      expect(result.lint_meta["order_warnings"]).not_to be_empty
    end

    it "omits the lint key with lint: :omit while keeping the receipt and checksum consistent" do
      inline = compile
      omitted = compile(lint: :omit)
      expect(omitted.envelope).not_to have_key("lint")
      expect(omitted.envelope["validated"]["lint_warnings"])
        .to eq(inline.envelope["validated"]["lint_warnings"])
      expect(omitted.envelope["checksum"])
        .to eq(Parsanol::PARG::Compiler.checksum(omitted.envelope))

      loaded = Parsanol::PARG::Artifact.from_json(JSON.generate(omitted.envelope))
      expect(loaded.envelope["schema_version"]).to eq("1.0.0")
      expect(loaded.entries).to eq(["p"])
    end

    it "keeps the lint payload on Result#lint_meta equal to the inline payload" do
      inline = compile
      omitted = compile(lint: :omit)
      expect(inline.lint_meta).to eq(omitted.lint_meta)
      expect(omitted.lint_meta["order_warnings"])
        .to eq(inline.envelope.dig("lint", "order_warnings"))
      expect(omitted.lint_meta["order_warnings"]).not_to be_empty
    end

    it "rejects an unknown lint mode" do
      expect { compile(lint: :bogus) }
        .to raise_error(ArgumentError, /lint/)
    end
  end

  describe "Compiler.lint_meta_json" do
    it "seals a deterministic sorted-key sidecar bound to the envelope checksum" do
      result = compile(lint: :omit)
      envelope = result.envelope
      text = Parsanol::PARG::Compiler.lint_meta_json(envelope, result.lint_meta)
      expect(text).to end_with("\n")
      expect(text)
        .to eq(Parsanol::PARG::Compiler.lint_meta_json(envelope, result.lint_meta))

      parsed = JSON.parse(text)
      expect(parsed["kind"]).to eq("parg.lint-meta")
      expect(parsed["schema_version"]).to eq("1.0.0")
      expect(parsed["artifact_checksum"]).to eq(envelope["checksum"])
      expect(parsed["lint"]).to eq(result.lint_meta)
      expect(parsed.keys).to eq(parsed.keys.sort)
    end
  end

  describe "parg compile --lint-sidecar" do
    def cli(*args, dir)
      out = StringIO.new
      $stdout = out
      status = Dir.chdir(dir) { Parsanol::PARG::CLI.new(args).run }
      [status, out.string]
    ensure
      $stdout = STDOUT
    end

    def write_grammar(dir)
      File.write(File.join(dir, "g.parg"), source)
    end

    it "writes OUT.meta.json and omits lint from the artifact" do
      Dir.mktmpdir do |dir|
        write_grammar(dir)
        status, _out = cli("compile", "g.parg", "-o", "g.parg.json", "--lint-sidecar", dir)
        expect(status).to eq(0)

        artifact = JSON.parse(File.read(File.join(dir, "g.parg.json")))
        meta = JSON.parse(File.read(File.join(dir, "g.parg.meta.json")))
        expect(artifact).not_to have_key("lint")
        expect(meta["kind"]).to eq("parg.lint-meta")
        expect(meta["schema_version"]).to eq("1.0.0")
        expect(meta["artifact_checksum"]).to eq(artifact["checksum"])
        expect(meta.dig("lint", "order_warnings")).not_to be_empty
        expect(meta["lint"]).to eq(compile.lint_meta)
        expect { Parsanol::PARG::Artifact.load(File.join(dir, "g.parg.json")) }
          .not_to raise_error
      end
    end

    it "leaves the default compile inline with no sidecar" do
      Dir.mktmpdir do |dir|
        write_grammar(dir)
        status, _out = cli("compile", "g.parg", "-o", "g.parg.json", dir)
        expect(status).to eq(0)
        artifact = JSON.parse(File.read(File.join(dir, "g.parg.json")))
        expect(artifact["lint"]["order_warnings"]).not_to be_empty
        expect(File.exist?(File.join(dir, "g.parg.meta.json"))).to be(false)
      end
    end
  end
end
