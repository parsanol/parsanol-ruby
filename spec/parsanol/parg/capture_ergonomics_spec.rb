# frozen_string_literal: true

require "parsanol"
require "parsanol/parg"
require "json"
require "tmpdir"

# parsanol-ruby#645: capture ergonomics — duplicate explicit capture names
# are a compile-time diagnostic with rule/line/column, the zero-width
# marker's emission is pinned across the Ruby path and native artifact
# replay, and capture paths are introspectable from the compiled artifact.
RSpec.describe "PARG capture ergonomics (ruby#645)" do
  def compile_envelope(source)
    document = Parsanol::PARG::Parser.new(source).parse
    Parsanol::PARG::Compiler.compile(document).envelope
  end

  def artifact_for(source)
    Parsanol::PARG::Artifact.from_json(JSON.generate(compile_envelope(source)))
  end

  def parse_both(artifact, entry, input)
    results = { ruby: artifact.parse(entry, input, mode: :ruby) }
    results[:native] = artifact.parse(entry, input, mode: :native) if Parsanol::Native.available?
    results
  end

  describe "duplicate explicit capture names in one sequence" do
    it "opts a legacy grammar out with a file-level allow comment (parsanol-ruby#670)" do
      source = <<~PARG
        # parg-lint: allow duplicate-captures
        grammar DupOptOut version "1.0.0" edition 2 {
          root = "a" as x "b" as x
          entry main: root
        }
      PARG
      expect { compile_envelope(source) }.not_to raise_error
    end

    it "reports the opted-out duplicates as advisory warnings (parsanol-rs#1048)" do
      source = <<~PARG
        # parg-lint: allow duplicate-captures
        grammar DupOptOutWarn version "1.0.0" edition 2 {
          root = "a" as x "b" as x
          entry main: root
        }
      PARG
      document = Parsanol::PARG::Parser.new(source).parse
      result = Parsanol::PARG::Compiler.compile(document)
      expect(result.warnings.map(&:to_s))
        .to include(a_string_matching(/rule root: duplicate capture name "x"/))
    end

    it "fails compilation naming the rule and the line/column of both occurrences" do
      source = <<~PARG
        grammar Dup version "1.0.0" edition 2 {
          root = "a" as x "b" as x
          entry main: root
        }
      PARG
      expect { compile_envelope(source) }
        .to raise_error(Parsanol::PARG::CompileError) { |error|
          expect(error.message).to include('rule root: duplicate capture name "x"')
          expect(error.message)
            .to include("line 2, column 26 (first occurrence at line 2, column 17)")
        }
    end

    it "fails compilation when the collision crosses rule references" do
      source = <<~PARG
        grammar DupCross version "1.0.0" edition 2 {
          root = first second
          first = "a" as x
          second = "b" as x
          entry main: root
        }
      PARG
      expect { compile_envelope(source) }
        .to raise_error(Parsanol::PARG::CompileError) { |error|
          expect(error.message).to include('rule root: duplicate capture name "x"')
          expect(error.message)
            .to include("line 4, column 19 (first occurrence at line 3, column 18)")
        }
    end

    it "fails compilation for a collision through an optional sibling" do
      source = <<~PARG
        grammar DupOpt version "1.0.0" edition 2 {
          root = ( "a" as x ) [ "b" as x ]
          entry main: root
        }
      PARG
      expect { compile_envelope(source) }
        .to raise_error(Parsanol::PARG::CompileError, /duplicate capture name "x"/)
    end

    it "fails compilation for a collision inside a repeated iteration" do
      source = <<~PARG
        grammar DupRep version "1.0.0" edition 2 {
          root = *( "a" as x "b" as x )
          entry main: root
        }
      PARG
      expect { compile_envelope(source) }
        .to raise_error(Parsanol::PARG::CompileError, /duplicate capture name "x"/)
    end

    it "reports the error through parg lint with a non-zero exit" do
      source = <<~PARG
        grammar DupLint version "1.0.0" edition 2 {
          root = "a" as x "b" as x
          entry main: root
        }
      PARG
      Dir.mktmpdir do |dir|
        path = File.join(dir, "g.parg")
        File.write(path, source)
        status = nil
        expect do
          status = Parsanol::PARG::CLI.new(["lint", path]).run
        end.to output(
          /error: rule root: duplicate capture name "x" in one sequence .*line 2, column 26/,
        ).to_stdout
        expect(status).to eq(1)
      end
    end

    it "allows the same name in different alternatives (only one map is produced)" do
      source = <<~PARG
        grammar AltDup version "1.0.0" edition 2 {
          root = ( "a" as x ) / ( "b" as x )
          entry main: root
        }
      PARG
      artifact = artifact_for(source)
      parse_both(artifact, "main", "a").each_value do |tree|
        expect(tree[:x].to_s).to eq("a")
      end
    end

    it "allows a nested capture with the same name (it is a different map level)" do
      source = <<~PARG
        grammar NestedDup version "1.0.0" edition 2 {
          root = ( ( "a" as x ) as x )
          entry main: root
        }
      PARG
      artifact = artifact_for(source)
      parse_both(artifact, "main", "a").each_value do |tree|
        expect(tree[:x][:x].to_s).to eq("a")
      end
    end

    it "allows repeated iterations that each capture the same name" do
      source = <<~PARG
        grammar IterDup version "1.0.0" edition 2 {
          root = *( ( "a" as x ) ( "b" as y ) )
          entry main: root
        }
      PARG
      artifact = artifact_for(source)
      parse_both(artifact, "main", "abab").each_value do |tree|
        expect(tree.map { |item| [item[:x].to_s, item[:y].to_s] })
          .to eq([%w[a b], %w[a b]])
      end
    end

    it "leaves edition-2 implicit rule-name duplicates legal (right-biased merge)" do
      source = <<~PARG
        grammar Implicit version "1.0.0" edition 2 {
          root = sep ":" sep
          sep = ","
          entry main: root
        }
      PARG
      artifact = artifact_for(source)
      parse_both(artifact, "main", ",:,").each_value do |tree|
        expect(tree[:sep].to_s).to eq(",")
      end
    end
  end

  describe "zero-length capture emission" do
    # Semantics: `"" as name` is an always-succeeding zero-width marker
    # (T6) that emits an empty TOKEN — `{name: ""}` at the current
    # position with zero length — never skipped and never an error.
    it "emits an empty zero-width token at the current position" do
      source = <<~PARG
        grammar Zero version "1.0.0" edition 2 {
          root = "a" "" as mark "b"
          entry main: root
        }
      PARG
      artifact = artifact_for(source)
      parse_both(artifact, "main", "ab").each_value do |tree|
        expect(tree).to have_key(:mark)
        expect(tree[:mark].to_s).to eq("")
        expect(tree[:mark].offset).to eq(1)
        expect(tree[:mark].length).to eq(0)
      end
    end

    it "emits the marker at offset 0 when it leads the input" do
      source = <<~PARG
        grammar ZeroStart version "1.0.0" edition 2 {
          root = "" as mark "a"
          entry main: root
        }
      PARG
      artifact = artifact_for(source)
      parse_both(artifact, "main", "a").each_value do |tree|
        expect(tree[:mark].to_s).to eq("")
        expect(tree[:mark].offset).to eq(0)
      end
    end

    it "emits one marker per repeated iteration" do
      source = <<~PARG
        grammar ZeroRep version "1.0.0" edition 2 {
          root = *( "a" "" as m )
          entry main: root
        }
      PARG
      artifact = artifact_for(source)
      parse_both(artifact, "main", "aa").each_value do |tree|
        expect(tree.map { |item| item[:m].to_s }).to eq(["", ""])
        expect(tree.map { |item| item[:m].offset }).to eq([1, 2])
      end
    end

    it "distinguishes an absent optional capture (nil) from the zero-width marker" do
      source = <<~PARG
        grammar ZeroOpt version "1.0.0" edition 2 {
          root = "a" ( [ "b" as opt ] as wrap )
          entry main: root
        }
      PARG
      artifact = artifact_for(source)
      parse_both(artifact, "main", "a").each_value do |tree|
        expect(tree).to have_key(:wrap)
        expect(tree[:wrap]).to be_nil
      end
    end

    it "binds the empty token as the empty string and replays inline tests" do
      source = <<~PARG
        grammar ZeroBind version "1.0.0" edition 2 {
          root = "a" "" as mark "b"
          entry main: root
          bindings root {
            mark -> mark (string)
          }
          test {
            example "ab" { mark: "" }
          }
        }
      PARG
      artifact = artifact_for(source)
      expect(artifact.parse_and_bind("main", "ab")).to eq(mark: "")
      ruby_tree = artifact.parse("main", "ab", mode: :ruby)
      expect(artifact.apply_bindings("main", ruby_tree)).to eq(mark: "")
    end
  end

  describe "capture-path introspection" do
    let(:source) do
      <<~PARG
        grammar Introspect version "1.0.0" edition 2 {
          root = ( "a" as leaf_a ) ( ( "b" as leaf_b ) [ "c" as opt_c ] ) as comp ( 1*(( 1*DIGIT as number ) as pair) ) "" as marker
          other = ( inner ) as outer
          inner = "x" as inner_cap
          entry main: root
          entry secondary: other
        }
      PARG
    end

    it "returns the deterministic capture schema for an entry" do
      artifact = artifact_for(source)
      schema = artifact.capture_paths("main")
      expect(schema).to eq(
        "entry" => "main",
        "root" => "root",
        "captures" => [
          { "path" => "comp", "name" => "comp", "kind" => "composite", "repeated" => false },
          { "path" => "comp.leaf_b", "name" => "leaf_b", "kind" => "leaf", "repeated" => false },
          { "path" => "comp.opt_c", "name" => "opt_c", "kind" => "leaf", "repeated" => false },
          { "path" => "leaf_a", "name" => "leaf_a", "kind" => "leaf", "repeated" => false },
          { "path" => "marker", "name" => "marker", "kind" => "leaf", "repeated" => false },
          { "path" => "pair", "name" => "pair", "kind" => "composite", "repeated" => true },
          { "path" => "pair.number", "name" => "number", "kind" => "leaf", "repeated" => true },
        ],
        "labels" => %w[comp leaf_a leaf_b marker number opt_c pair],
      )
    end

    it "follows rule references for nested paths and composite classification" do
      artifact = artifact_for(source)
      schema = artifact.capture_paths("secondary")
      expect(schema["captures"]).to eq(
        [
          { "path" => "outer", "name" => "outer", "kind" => "composite", "repeated" => false },
          { "path" => "outer.inner_cap", "name" => "inner_cap", "kind" => "leaf", "repeated" => false },
        ],
      )
      expect(schema["labels"]).to eq(["inner_cap", "outer"])
    end

    it "returns every entry keyed by name when no entry is given" do
      artifact = artifact_for(source)
      all = artifact.capture_paths
      expect(all.keys).to contain_exactly("main", "secondary")
      expect(all["main"]).to eq(artifact.capture_paths("main"))
      expect(all["secondary"]).to eq(artifact.capture_paths("secondary"))
    end

    it "is deterministic across calls and recompilations" do
      first = artifact_for(source).capture_paths("main")
      second = artifact_for(source).capture_paths("main")
      expect(second).to eq(first)
      expect(JSON.parse(JSON.generate(first))).to eq(first)
    end

    it "raises for an unknown entry" do
      artifact = artifact_for(source)
      expect { artifact.capture_paths("nope") }
        .to raise_error(Parsanol::PARG::ArtifactError, /unknown entry/)
    end

    it "adds no envelope field (computed from the embedded grammar)" do
      artifact = artifact_for(source)
      artifact.capture_paths("main")
      expect(artifact.envelope).not_to have_key("capture_paths")
    end
  end
end
