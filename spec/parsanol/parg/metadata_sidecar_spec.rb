# frozen_string_literal: true

require "parsanol/parg"
require "digest"
require "json"
require "stringio"
require "tmpdir"

# parsanol-ruby#640: full compile-time metadata split. A metadata: :strip
# compile removes lint/source/docs/tests from the runtime artifact (the
# same four fields as parsanol-rs#1009 METADATA_FIELDS); the sidecar
# <out>.meta.json carries them bound by artifact_checksum. The canonical
# checksum is re-derived over the stripped payload, byte_checksum re-seals
# the emitted text, and semantics_hash/source_hash are preserved verbatim
# (stripping is a representation change, not a grammar change).
RSpec.describe "PARG compile-time metadata sidecar" do
  let(:source) do
    <<~PARG
      grammar MetaDemo version "1.0.0" {
        ## A documented pair rule.
        pair = "ab" / "ac"
        entry p: pair
        test {
          accept "ab"
        }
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

  describe "metadata: :strip" do
    it "omits all four compile-time metadata fields from the runtime artifact" do
      stripped = compile(metadata: :strip).envelope
      Parsanol::PARG::Compiler::METADATA_FIELDS.each do |field|
        expect(stripped).not_to have_key(field)
      end
      %w[entries tables bindings source_hash semantics_hash validated checksum
         schema_version].each do |field|
        expect(stripped).to have_key(field)
      end
    end

    it "accepts :omit and the strip_metadata: true keyword as aliases" do
      strip = compile(metadata: :strip).envelope
      expect(compile(metadata: :omit).envelope).to eq(strip)
      expect(compile(strip_metadata: true).envelope).to eq(strip)
    end

    it "rejects an unknown metadata mode" do
      expect { compile(metadata: :bogus) }
        .to raise_error(ArgumentError, /metadata/)
    end

    it "re-derives the canonical checksum over the stripped payload" do
      stripped = compile(metadata: :strip).envelope
      expect(stripped["checksum"])
        .to eq(Parsanol::PARG::Compiler.checksum(stripped))
      expect(stripped["checksum"])
        .not_to eq(compile.envelope["checksum"])
    end

    it "preserves semantics_hash and source_hash from the unstripped bake" do
      inline = compile.envelope
      stripped = compile(metadata: :strip).envelope
      expect(stripped["semantics_hash"]).to eq(inline["semantics_hash"])
      expect(stripped["source_hash"]).to eq(inline["source_hash"])
      expect(stripped["source_hash"]).to eq(Digest::SHA256.hexdigest(source))
    end

    it "keeps the validated receipt and lint_warnings count" do
      inline = compile.envelope
      stripped = compile(metadata: :strip).envelope
      expect(stripped["validated"]).to eq(inline["validated"])
      expect(stripped["validated"]["lint_warnings"]).to be > 0
    end

    it "re-seals the emitted text and verifies through Artifact" do
      sealed = Parsanol::PARG::Compiler.seal_json(compile(metadata: :strip).envelope)
      artifact = Parsanol::PARG::Artifact.from_json(sealed)
      expect(artifact.entries).to eq(["p"])
      expect(artifact.parse("p", "ab")).not_to be_nil
      expect(artifact.semantics_hash).to eq(compile.envelope["semantics_hash"])
      expect(artifact.fresh_against?(source)).to be(true)
    end

    it "carries all four metadata fields on Result#metadata" do
      result = compile(metadata: :strip)
      expect(result.metadata.keys.sort)
        .to eq(Parsanol::PARG::Compiler::METADATA_FIELDS.sort)
      expect(result.metadata["lint"]).to eq(result.lint_meta)
      expect(result.metadata["source"]).to eq(source)
      expect(result.metadata["docs"]).to include("pair")
      expect(result.metadata["tests"].size).to eq(1)
    end
  end

  describe "Compiler.strip_metadata" do
    it "strips the four fields, drops byte_checksum, and re-signs the payload" do
      envelope = compile.envelope
      envelope["byte_checksum"] = "sha256:#{'0' * 64}"
      stripped = Parsanol::PARG::Compiler.strip_metadata(envelope)
      Parsanol::PARG::Compiler::METADATA_FIELDS.each do |field|
        expect(stripped).not_to have_key(field)
      end
      expect(stripped).not_to have_key("byte_checksum")
      expect(stripped["semantics_hash"]).to eq(envelope["semantics_hash"])
      expect(stripped["source_hash"]).to eq(envelope["source_hash"])
      expect(stripped["checksum"])
        .to eq(Parsanol::PARG::Compiler.checksum(stripped))
      expect(envelope).to have_key("source") # input not mutated
    end

    it "is idempotent" do
      stripped = Parsanol::PARG::Compiler.strip_metadata(compile.envelope)
      expect(Parsanol::PARG::Compiler.strip_metadata(stripped)).to eq(stripped)
    end
  end

  describe "Compiler.metadata_sidecar_json" do
    it "seals a deterministic sorted-key sidecar carrying all four fields" do
      result = compile(metadata: :strip)
      envelope = result.envelope
      text = Parsanol::PARG::Compiler.metadata_sidecar_json(envelope, result.metadata)
      expect(text).to end_with("\n")
      expect(text)
        .to eq(Parsanol::PARG::Compiler.metadata_sidecar_json(envelope, result.metadata))

      parsed = JSON.parse(text)
      expect(parsed["kind"]).to eq("parg.lint-meta")
      expect(parsed["schema_version"]).to eq("1.0.0")
      expect(parsed["artifact_checksum"]).to eq(envelope["checksum"])
      expect(parsed["lint"]).to eq(result.lint_meta)
      expect(parsed["source"]).to eq(source)
      expect(parsed["docs"]).to eq(result.metadata["docs"])
      expect(parsed["tests"]).to eq(result.metadata["tests"])
      expect(parsed.keys).to eq(parsed.keys.sort)
    end

    it "keeps the #650 lint-only sidecar shape for lint_meta_json" do
      result = compile(lint: :omit)
      text = Parsanol::PARG::Compiler.lint_meta_json(result.envelope, result.lint_meta)
      expect(JSON.parse(text).keys)
        .to eq(%w[artifact_checksum kind lint schema_version])
      expect(Parsanol::PARG::Compiler.lint_meta_json(result.envelope, result.lint_meta))
        .to eq(Parsanol::PARG::Compiler.metadata_sidecar_json(
                 result.envelope, { "lint" => result.lint_meta }
               ))
    end
  end

  describe "loading a stripped artifact" do
    let(:sealed) do
      Parsanol::PARG::Compiler.seal_json(compile(metadata: :strip).envelope)
    end
    let(:artifact) { Parsanol::PARG::Artifact.from_json(sealed) }

    it "parses identically to the unstripped artifact" do
      inline = Parsanol::PARG::Artifact.from_json(JSON.generate(compile.envelope))
      expect(artifact.parse("p", "ab")).to eq(inline.parse("p", "ab"))
    end

    it "reports empty rule docs rather than raising" do
      expect(artifact.rule_docs).to eq({})
    end

    it "rejects run_tests with a clear error instead of silently passing" do
      expect { artifact.run_tests }
        .to raise_error(Parsanol::PARG::ArtifactError, /metadata was stripped/)
    end

    it "names the missing source on the pure-Ruby atom lane" do
      expect { artifact.parse("p", "ab", mode: :ruby) }
        .to raise_error(Parsanol::PARG::ArtifactError, /no embedded PARG source/)
    end

    it "still loads legacy full-metadata artifacts" do
      legacy = Parsanol::PARG::Compiler.seal_json(compile.envelope)
      loaded = Parsanol::PARG::Artifact.from_json(legacy)
      expect(loaded.envelope["source"]).to eq(source)
      expect(loaded.run_tests).to be_empty
    end
  end

  describe "parg compile --strip-metadata" do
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

    it "writes the stripped artifact and the rich sidecar" do
      Dir.mktmpdir do |dir|
        write_grammar(dir)
        status, _out = cli("compile", "g.parg", "-o", "g.parg.json", "--strip-metadata", dir)
        expect(status).to eq(0)

        artifact = JSON.parse(File.read(File.join(dir, "g.parg.json")))
        meta = JSON.parse(File.read(File.join(dir, "g.parg.meta.json")))
        Parsanol::PARG::Compiler::METADATA_FIELDS.each do |field|
          expect(artifact).not_to have_key(field)
        end
        expect(meta["kind"]).to eq("parg.lint-meta")
        expect(meta["schema_version"]).to eq("1.0.0")
        expect(meta["artifact_checksum"]).to eq(artifact["checksum"])
        expect(meta["lint"]).to eq(compile.lint_meta)
        expect(meta["source"]).to eq(source)
        expect(meta["docs"]).to eq(compile.metadata["docs"])
        expect(meta["tests"]).to eq(compile.metadata["tests"])
        expect { Parsanol::PARG::Artifact.load(File.join(dir, "g.parg.json")) }
          .not_to raise_error
      end
    end

    it "keeps --lint-sidecar as the lint-only sidecar" do
      Dir.mktmpdir do |dir|
        write_grammar(dir)
        status, _out = cli("compile", "g.parg", "-o", "g.parg.json", "--lint-sidecar", dir)
        expect(status).to eq(0)
        artifact = JSON.parse(File.read(File.join(dir, "g.parg.json")))
        meta = JSON.parse(File.read(File.join(dir, "g.parg.meta.json")))
        expect(artifact).not_to have_key("lint")
        expect(artifact).to have_key("source")
        expect(meta.keys).to eq(%w[artifact_checksum kind lint schema_version])
      end
    end

    it "leaves the default compile inline with no sidecar" do
      Dir.mktmpdir do |dir|
        write_grammar(dir)
        status, _out = cli("compile", "g.parg", "-o", "g.parg.json", dir)
        expect(status).to eq(0)
        artifact = JSON.parse(File.read(File.join(dir, "g.parg.json")))
        Parsanol::PARG::Compiler::METADATA_FIELDS.each do |field|
          expect(artifact).to have_key(field)
        end
        expect(File.exist?(File.join(dir, "g.parg.meta.json"))).to be(false)
      end
    end

    it "is documented in the usage text" do
      expect(Parsanol::PARG::CLI::USAGE).to include("--strip-metadata")
    end
  end

  describe "a large synthetic artifact" do
    let(:big_source) do
      branches = 10
      rules = (0...48).map do |i|
        alts = (0...branches).map { |j| %("kw#{format('%03d', i)}_#{format('%02d', j)}_x") }.join(" / ")
        "  r#{i} = #{alts}"
      end
      <<~PARG
        grammar Big version "1.0.0" {
        #{rules.join("\n")}
          entry main: r0
          test {
            accept "kw000_00_x"
          }
        }
      PARG
    end

    it "shrinks the runtime artifact and moves the metadata to the sidecar" do
      result = compile(big_source)
      inline_bytes = Parsanol::PARG::Compiler.seal_json(result.envelope).bytesize
      stripped_result = compile(big_source, metadata: :strip)
      stripped_bytes = Parsanol::PARG::Compiler.seal_json(stripped_result.envelope).bytesize
      sidecar = Parsanol::PARG::Compiler.metadata_sidecar_json(
        stripped_result.envelope, stripped_result.metadata
      ).bytesize
      # #639 groups order warnings per rule (one finding per rule/reason),
      # so the 48-rule synthetic yields 48 grouped warnings, not 2160 pairs.
      expect(result.lint_meta["order_warnings"].size).to eq(48)
      expect(result.lint_meta["order_warnings"].first)
        .to include("branch pairs are order-dependent")
      expect(stripped_bytes).to be < (inline_bytes / 10)
      expect(sidecar).to be > stripped_bytes
      artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(stripped_result.envelope))
      expect(artifact.parse("main", "kw000_00_x")).not_to be_nil
    end
  end
end
