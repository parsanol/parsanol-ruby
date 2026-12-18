# frozen_string_literal: true

require "parsanol"
require "json"
require "tmpdir"
require "fileutils"

RSpec.describe "package-aware PARG imports (parsanol-ruby#649)" do
  let(:base_source) do
    <<~PARG
      grammar Base version "1.2.0" {
        b = "x" as b
        entry b: b
      }
    PARG
  end

  let(:main_source) do
    <<~PARG
      use base
      grammar Main version "1.0.0" {
        c = base.b "y" as c
        entry c: c
        test {
          accept "xy"
        }
      }
    PARG
  end

  let(:dir) { File.expand_path(Dir.mktmpdir) }
  let(:base_path) { write("base/base.parg", base_source) }
  let(:main_path) { write("main/main.parg", main_source) }

  after { FileUtils.rm_rf(dir) }

  def write(path, content)
    full = File.join(dir, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
    full
  end

  def read(path)
    File.read(File.join(dir, path))
  end

  def checksum_of(full_path)
    Parsanol::PARG::ImportMap.source_checksum(File.read(full_path))
  end

  def write_packages
    base_path
    main_path
  end

  # Write main/parg-imports.json pinning `base` to +base_path+ (relative
  # to the manifest directory).
  def pin_manifest(rel_path: "../base/base.parg", version: ">=1.0.0 <2.0.0",
                   checksum: nil, extra: {})
    entry = { "path" => rel_path, "checksum" => checksum || checksum_of(base_path) }
    entry["version"] = version unless version.nil?
    entry.merge!(extra)
    path = write("main/parg-imports.json", JSON.generate({
                                                           "version" => 1,
                                                           "imports" => { "base" => entry },
                                                         }))
    Parsanol::PARG::ImportMap.load(path)
  end

  def merge_main(map)
    document = Parsanol::PARG::Parser.new(read("main/main.parg")).parse
    Parsanol::PARG::Imports.merge!(document, [File.join(dir, "main")], map: map)
    document
  end

  def import_error
    yield
    raise "expected a CompileError"
  rescue Parsanol::PARG::CompileError => e
    e
  end

  it "composes two packages via pinned imports and records provenance" do
    write_packages
    map = pin_manifest
    document = merge_main(map)
    envelope = Parsanol::PARG::Compiler.compile(
      document, tables_dir: File.join(dir, "main")
    ).envelope

    expect(envelope["imports"]).to eq([{
                                        "name" => "base",
                                        "qualified" => "base",
                                        "path" => "../base/base.parg",
                                        "version" => "1.2.0",
                                        "checksum" => checksum_of(base_path),
                                        "resolved_from" => "map",
                                        "constraint" => ">=1.0.0 <2.0.0",
                                      }])

    artifact = Parsanol::PARG::Artifact.from_json(
      JSON.generate(envelope), imports_dir: File.join(dir, "main")
    )
    bound = artifact.parse("c", "xy", mode: :ruby)
    expect(bound.keys).to contain_exactly(:b, :c)
    expect(bound[:c].to_s).to eq("y")
  end

  it "composes a transitive dependency chain via pinned map entries" do
    write("common/common.parg", <<~PARG)
      grammar Common version "2.0.0" {
        d = "z" as d
      }
    PARG
    write("base/base.parg", <<~PARG)
      use common
      grammar Base version "1.2.0" {
        b = common.d "x" as b
        entry b: b
      }
    PARG
    write("main/main.parg", <<~PARG)
      use base
      grammar Main version "1.0.0" {
        c = base.b "y" as c
        entry c: c
      }
    PARG
    common_path = File.join(dir, "common/common.parg")
    base_path = File.join(dir, "base/base.parg")
    map_path = write("main/parg-imports.json", JSON.generate({
                                                               "imports" => {
                                                                 "base" => {
                                                                   "path" => "../base/base.parg",
                                                                   "version" => "1.2.0",
                                                                   "checksum" => checksum_of(base_path),
                                                                 },
                                                                 "common" => {
                                                                   "path" => "../common/common.parg",
                                                                   "version" => "2.0.0",
                                                                   "checksum" => checksum_of(common_path),
                                                                 },
                                                               },
                                                             }))
    map = Parsanol::PARG::ImportMap.load(map_path)
    document = merge_main(map)
    envelope = Parsanol::PARG::Compiler.compile(
      document, tables_dir: File.join(dir, "main")
    ).envelope

    expect(envelope["imports"].map { |entry| entry["qualified"] }).to eq(%w[base base.common])
    common_record = envelope["imports"].find { |entry| entry["qualified"] == "base.common" }
    expect(common_record["checksum"]).to eq(checksum_of(common_path))
    expect(common_record["constraint"]).to eq("2.0.0")

    artifact = Parsanol::PARG::Artifact.from_json(
      JSON.generate(envelope), imports_dir: File.join(dir, "main")
    )
    bound = artifact.parse("c", "zxy", mode: :ruby)
    expect(bound[:c].to_s).to eq("y")
  end

  it "rejects a checksum mismatch with an actionable message" do
    write_packages
    map = pin_manifest
    File.write(base_path, base_source.sub('version "1.2.0"', 'version "1.2.1"'))

    error = import_error do
      Parsanol::PARG::Imports.merge!(Parsanol::PARG::Parser.new(read("main/main.parg")).parse,
                                     [File.join(dir, "main")], map: map)
    end
    expect(error.message).to include("import `use base` checksum mismatch for ../base/base.parg")
    expect(error.message).to match(/expected sha256:[0-9a-f]{64}, computed sha256:[0-9a-f]{64}/)
  end

  it "rejects a version constraint violation" do
    write_packages
    map = pin_manifest(version: ">=2.0.0")

    error = import_error do
      Parsanol::PARG::Imports.merge!(Parsanol::PARG::Parser.new(read("main/main.parg")).parse,
                                     [File.join(dir, "main")], map: map)
    end
    expect(error.message).to include('import `use base` version "1.2.0" does not satisfy')
    expect(error.message).to include('constraint ">=2.0.0"')
    expect(error.message).to include("../base/base.parg")
  end

  it "reports a missing import with the searched candidates" do
    write_packages
    write("main/main.parg", <<~PARG)
      use absent
      grammar Main version "1.0.0" {
        c = "x"
        entry c: c
      }
    PARG

    error = import_error do
      Parsanol::PARG::Imports.merge!(Parsanol::PARG::Parser.new(read("main/main.parg")).parse,
                                     [File.join(dir, "main")])
    end
    expect(error.message).to include("import `use absent` not found in")
    expect(error.message).to include(File.join(dir, "main"))
  end

  it "reports a mapped import whose path is missing" do
    write_packages
    map = Parsanol::PARG::ImportMap.new(
      {
        "imports" => {
          "base" => { "path" => "../base/missing.parg", "checksum" => "0" * 64 },
        },
      },
      base_dir: File.join(dir, "main"),
    )

    error = import_error do
      Parsanol::PARG::Imports.merge!(Parsanol::PARG::Parser.new(read("main/main.parg")).parse,
                                     [File.join(dir, "main")], map: map)
    end
    expect(error.message).to include("import `use base`")
    expect(error.message).to include("../base/missing.parg")
    expect(error.message).to include("does not exist")
  end

  it "reports an ambiguous import naming every candidate" do
    dir_a = File.join(dir, "a")
    dir_b = File.join(dir, "b")
    write("a/dup.parg", "grammar A version \"1.0\" {\n  x = \"a\"\n}\n")
    write("b/dup.parg", "grammar B version \"1.0\" {\n  x = \"b\"\n}\n")
    document = Parsanol::PARG::Parser.new(<<~PARG).parse
      use dup
      grammar Main version "1.0" {
        root = dup.x
      }
    PARG

    error = import_error { Parsanol::PARG::Imports.merge!(document, [dir_a, dir_b]) }
    expect(error.message).to include("ambiguous import `use dup`")
    expect(error.message).to include(File.join(dir_a, "dup.parg"))
    expect(error.message).to include(File.join(dir_b, "dup.parg"))
    expect(error.message).to include("pin one in an import map entry")
  end

  it "reports a cycle with the full cycle path" do
    write("main/a.parg", "use b\ngrammar A version \"1.0\" {\n  a = b.b\n}\n")
    write("main/b.parg", "use a\ngrammar B version \"1.0\" {\n  b = a.a\n}\n")
    document = Parsanol::PARG::Parser.new(<<~PARG).parse
      use a
      grammar Main version "1.0" {
        root = a.a
      }
    PARG

    error = import_error do
      Parsanol::PARG::Imports.merge!(document, [File.join(dir, "main")])
    end
    expect(error.message).to include("import cycle: a -> b -> a")
  end

  it "reports a duplicate import declaration" do
    write_packages
    map = pin_manifest
    document = Parsanol::PARG::Parser.new(<<~PARG).parse
      use base
      use base
      grammar Main version "1.0" {
        c = base.b
      }
    PARG

    error = import_error do
      Parsanol::PARG::Imports.merge!(document, [File.join(dir, "main")], map: map)
    end
    expect(error.message).to include("duplicate import `use base`")
    expect(error.message).to include("grammar Main")
  end

  it "resolves deterministically: manifest entry wins over a same-named decoy" do
    write_packages
    # A decoy base.parg beside the grammar with different content/version.
    write("main/base.parg", <<~PARG)
      grammar Base version "9.9.9" {
        b = "decoy" as b
        entry b: b
      }
    PARG
    map = pin_manifest

    document = merge_main(map)
    expect(document.rules.key?("base.b")).to be(true)
    expect(document.version).to eq("1.0.0")

    envelope = Parsanol::PARG::Compiler.compile(
      document, tables_dir: File.join(dir, "main")
    ).envelope
    expect(envelope["imports"].first["checksum"]).to eq(checksum_of(base_path))
    expect(envelope["imports"].first["version"]).to eq("1.2.0")
  end

  it "produces deterministic envelopes independent of manifest key order" do
    write_packages
    write("extra/extra.parg", <<~PARG)
      grammar Extra version "0.5.0" {
        e = "z" as e
      }
    PARG
    write("main/main.parg", <<~PARG)
      use base
      use extra
      grammar Main version "1.0.0" {
        c = base.b extra.e "y" as c
        entry c: c
      }
    PARG
    base_entry = {
      "path" => "../base/base.parg",
      "version" => "1.2.0",
      "checksum" => checksum_of(base_path),
    }
    extra_entry = {
      "path" => "../extra/extra.parg",
      "version" => "^0.5.0",
      "checksum" => checksum_of(File.join(dir, "extra/extra.parg")),
    }

    envelopes = [
      { "base" => base_entry, "extra" => extra_entry },
      { "extra" => extra_entry, "base" => base_entry },
    ].map do |imports|
      path = write("main/parg-imports.json", JSON.generate({ "imports" => imports }))
      map = Parsanol::PARG::ImportMap.load(path)
      document = merge_main(map)
      Parsanol::PARG::Compiler.compile(
        document, tables_dir: File.join(dir, "main")
      ).envelope
    end

    expect(envelopes[0]["imports"].map { |entry| entry["name"] }).to eq(%w[base extra])
    expect(envelopes[0]["checksum"]).to eq(envelopes[1]["checksum"])
  end

  it "rebuilds a pinned artifact on the pure-Ruby path via the manifest beside it" do
    write_packages
    map = pin_manifest
    document = merge_main(map)
    envelope = Parsanol::PARG::Compiler.compile(
      document, tables_dir: File.join(dir, "main")
    ).envelope
    artifact_json = write("main/main.artifact.json", JSON.generate(envelope))

    artifact = Parsanol::PARG::Artifact.load(artifact_json)
    bound = artifact.parse("c", "xy", mode: :ruby)
    expect(bound[:c].to_s).to eq("y")
  end

  it "compiles through the CLI with default discovery and --map" do
    write_packages
    pin_manifest
    out = File.join(dir, "main", "out.json")
    status = nil
    expect do
      status = Parsanol::PARG::CLI.new(["compile", main_path, "-o", out]).run
    end.to output.to_stdout
    expect(status).to eq(0)
    expect(JSON.parse(File.read(out))["imports"].map { |entry| entry["name"] }).to eq(["base"])

    manual_map = write("maps/import-map.json", JSON.generate({
                                                               "imports" => {
                                                                 "base" => {
                                                                   "path" => "../base/base.parg",
                                                                   "checksum" => checksum_of(base_path),
                                                                 },
                                                               },
                                                             }))
    FileUtils.rm(File.join(dir, "main", "parg-imports.json"))
    out2 = File.join(dir, "main", "out2.json")
    status = nil
    expect do
      status = Parsanol::PARG::CLI.new(
        ["compile", main_path, "-o", out2, "--map", manual_map],
      ).run
    end.to output.to_stdout
    expect(status).to eq(0)
    expect(JSON.parse(File.read(out2))["imports"].map { |entry| entry["name"] }).to eq(["base"])
  end

  it "validates manifest entries and checksum syntax" do
    write_packages
    expect do
      Parsanol::PARG::ImportMap.new({ "imports" => { "base" => { "path" => "../base/base.parg",
                                                                 "checksum" => "nope" } } },
                                    base_dir: File.join(dir, "main"))
    end.to raise_error(Parsanol::PARG::CompileError, /invalid checksum/)
    expect do
      Parsanol::PARG::ImportMap.new({ "imports" => {}, "bogus" => true },
                                    base_dir: File.join(dir, "main"))
    end.to raise_error(Parsanol::PARG::CompileError, /unknown key/)
    expect do
      Parsanol::PARG::ImportMap.new({ "version" => 2, "imports" => {} },
                                    base_dir: File.join(dir, "main"))
    end.to raise_error(Parsanol::PARG::CompileError, /unsupported version/)
  end

  it "loads a YAML manifest discovered beside the grammar" do
    write_packages
    write("main/parg-imports.yaml", <<~YAML)
      imports:
        base:
          path: ../base/base.parg
          version: "1.2.0"
          checksum: "#{checksum_of(base_path)}"
    YAML
    map = Parsanol::PARG::ImportMap.discover(File.join(dir, "main"))
    expect(map).not_to be_nil
    expect(map["base"].path).to eq("../base/base.parg")
    document = merge_main(map)
    envelope = Parsanol::PARG::Compiler.compile(
      document, tables_dir: File.join(dir, "main")
    ).envelope
    expect(envelope["imports"].map { |entry| entry["name"] }).to eq(["base"])
  end

  describe Parsanol::PARG::ImportMap::VersionConstraint do
    it "evaluates exact, comparative, pessimistic, and caret constraints" do
      klass = described_class
      expect(klass.parse("1.2.0").satisfied_by?("1.2.0")).to be(true)
      expect(klass.parse("1.2.0").satisfied_by?("1.2")).to be(true)
      expect(klass.parse(">=1.0.0 <2.0.0").satisfied_by?("1.9.9")).to be(true)
      expect(klass.parse(">=1.0.0 <2.0.0").satisfied_by?("2.0.0")).to be(false)
      expect(klass.parse("~>1.2").satisfied_by?("1.9.0")).to be(true)
      expect(klass.parse("~>1.2").satisfied_by?("2.0.0")).to be(false)
      expect(klass.parse("~>1.2.3").satisfied_by?("1.2.9")).to be(true)
      expect(klass.parse("~>1.2.3").satisfied_by?("1.3.0")).to be(false)
      expect(klass.parse("^1.2.3").satisfied_by?("1.9.0")).to be(true)
      expect(klass.parse("^1.2.3").satisfied_by?("2.0.0")).to be(false)
      expect(klass.parse("^0.2.3").satisfied_by?("0.2.9")).to be(true)
      expect(klass.parse("^0.2.3").satisfied_by?("0.3.0")).to be(false)
      expect(klass.parse(">=1.0.0").satisfied_by?("1.0.0-rc1")).to be(false)
    end
  end
end
