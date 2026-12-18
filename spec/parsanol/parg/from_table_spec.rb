# frozen_string_literal: true

require "parsanol/parg"
require "json"
require "tmpdir"

# parsanol-ruby#643: `alt from_table` maturity — case-insensitive columns
# (`ignore_case`), inline tables (`tables { ... }`), deterministic
# longest-first expansion, and row-level table validation.
RSpec.describe "PARG alt from_table" do
  def parse_document(source)
    Parsanol::PARG::Parser.new(source).parse
  end

  def compile_source(source, tables_dir: nil)
    Parsanol::PARG::Compiler.compile(parse_document(source), tables_dir: tables_dir)
  end

  def grammar_with_table(table_body, ignore_case: true)
    modifier = ignore_case ? " ignore_case" : ""
    <<~PARG
      grammar K version "1" edition "v2" {
        kw = alt from_table "keywords" column "word"#{modifier}
        main = kw as word
        entry main: main

        tables {
          keywords {
        #{table_body}
          }
        }
      }
    PARG
  end

  def artifact_for(source, tables_dir: nil)
    result = compile_source(source, tables_dir: tables_dir)
    Parsanol::PARG::Artifact.from_json(JSON.generate(result.envelope), tables_dir: tables_dir)
  end

  describe "inline tables" do
    let(:source) do
      <<~PARG
        grammar Demo version "1.0.0" edition "v2" {
          ## A stage abbreviation resolved from an inline table.
          stage_abbr = alt from_table "stages" column "abbr"
          ## The identifier: stage then number.
          identifier = stage_abbr as stage (1*DIGIT as number)
          entry main: identifier

          bindings identifier {
            stage -> stage (string) preprocess: stage_code
            number -> number (integer)
          }

          preprocess stage_code {
            table_lookup stages abbr -> code
          }

          tables {
            stages {
              CD:  { abbr: "CD",  code: "draft20" }
              DIS: { abbr: "DIS", code: "draft40" }
              IS:  { abbr: "IS",  code: "published" }
            }
          }
        }
      PARG
    end

    it "parses named and anonymous rows into string-keyed row hashes" do
      source = <<~PARG
        tables {
          stages {
            CD: { abbr: "CD", code: draft20 }
            { abbr: "DIS", code: "draft40" }
          }
          keywords {
            { keyword: "ENTITY" }
            { keyword: "FUNCTION" }
          }
        }
      PARG
      document = parse_document(source)
      expect(document.tables["stages"]).to eq(
        [
          { "name" => "CD", "abbr" => "CD", "code" => "draft20" },
          { "abbr" => "DIS", "code" => "draft40" },
        ],
      )
      expect(document.tables["keywords"]).to eq(
        [
          { "keyword" => "ENTITY" },
          { "keyword" => "FUNCTION" },
        ],
      )
    end

    it "accepts a tables section inside the grammar block" do
      document = parse_document(grammar_with_table('      { word: "ABS" }'))
      expect(document.tables["keywords"]).to eq([{ "word" => "ABS" }])
    end

    it "compiles without any tables directory and embeds rows in the manifest" do
      result = compile_source(source, tables_dir: nil)
      manifest = result.envelope["tables"]["stages"]
      expect(manifest["rows"]).to eq(
        [
          { "name" => "CD", "abbr" => "CD", "code" => "draft20" },
          { "name" => "DIS", "abbr" => "DIS", "code" => "draft40" },
          { "name" => "IS", "abbr" => "IS", "code" => "published" },
        ],
      )
      artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(result.envelope))
      expect(artifact.parse_and_bind("main", "CD42"))
        .to eq({ stage: "draft20", number: 42 })
      expect(artifact.parse_and_bind("main", "IS7"))
        .to eq({ stage: "published", number: 7 })
    end

    it "accepts identifiers, numbers, and quoted strings as table values" do
      document = parse_document(grammar_with_table("      { word: Entity }\n      { word: 42 }"))
      expect(document.tables["keywords"]).to eq(
        [{ "word" => "Entity" }, { "word" => "42" }],
      )
    end

    it "rejects duplicate table declarations" do
      source = <<~PARG
        tables {
          stages { { abbr: "CD" } }
          stages { { abbr: "IS" } }
        }
      PARG
      expect { parse_document(source) }
        .to raise_error(Parsanol::PARG::ParseError, /duplicate table "stages"/)
    end

    it "embeds a table referenced only by a preprocess step" do
      source = <<~PARG
        grammar Demo version "1.0.0" edition "v2" {
          ## The payload token.
          code = "x" as code
          entry main: code

          bindings code {
            code -> value (any) preprocess: canon
          }

          preprocess canon {
            table_lookup stages abbr -> code
          }

          tables {
            stages {
              { abbr: "x", code: "resolved" }
            }
          }
        }
      PARG
      result = compile_source(source, tables_dir: nil)
      expect(result.envelope["tables"].keys).to include("stages")
      artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(result.envelope))
      expect(artifact.parse_and_bind("main", "x")).to eq({ value: "resolved" })
    end
  end

  describe "case-insensitive columns (ignore_case)" do
    it "matches mixed-case input and captures the raw spelling" do
      artifact = artifact_for(grammar_with_table(<<~ROWS))
        { word: "ENTITY" }
        { word: "SUB" }
        { word: "CONST" }
      ROWS
      expect(artifact.parse("main", "EnTiTy")[:word].to_s).to eq("EnTiTy")
      expect(artifact.parse("main", "const")[:word].to_s).to eq("const")
      expect(artifact.parse("main", "SuB")[:word].to_s).to eq("SuB")
    end

    it "stays case-sensitive without the flag" do
      artifact = artifact_for(grammar_with_table(<<~ROWS, ignore_case: false))
        { word: "ENTITY" }
      ROWS
      expect { artifact.parse("main", "entity") }.to raise_error(Parsanol::ParseFailed)
      expect(artifact.parse("main", "ENTITY")[:word].to_s).to eq("ENTITY")
    end

    it "accepts the %i column spelling and case_insensitive alias" do
      source = <<~PARG
        grammar K version "1" edition "v2" {
          ## A keyword.
          kw = alt from_table "keywords" column %i"word"
          main = kw as word
          entry main: main

          tables {
            keywords { { word: "ENTITY" } }
          }
        }
      PARG
      artifact = artifact_for(source)
      expect(artifact.parse("main", "entity")[:word].to_s).to eq("entity")

      alias_source = source.sub('column %i"word"', 'column "word" case_insensitive')
      alias_artifact = artifact_for(alias_source)
      expect(alias_artifact.parse("main", "EnTiTy")[:word].to_s).to eq("EnTiTy")
    end

    it "expands to folded literal regexes in the portable grammar JSON" do
      result = compile_source(grammar_with_table('      { word: "ENTITY" }'))
      grammar = result.envelope["entries"]["main"]["grammar"]
      atoms = grammar["atoms"]
      folded = atoms.filter_map do |atom|
        atom.dig("Re", "pattern") if atom["Re"] && atom.dig("Re", "pattern").include?("(?i:")
      end
      expect(folded).to include("(?i:ENTITY)")
    end

    it "orders overlapping values longest-first so the longer value wins" do
      source = <<~PARG
        grammar K version "1" edition "v2" {
          ## A keyword.
          kw = alt from_table "keywords" column "word" ignore_case
          main = (kw as word) "!"
          entry main: main

          tables {
            keywords {
              { word: "A" }
              { word: "Ab" }
              { word: "ABC" }
            }
          }
        }
      PARG
      artifact = artifact_for(source)
      expect(artifact.parse("main", "Ab!")[:word].to_s).to eq("Ab")
      expect(artifact.parse("main", "abc!")[:word].to_s).to eq("abc")
      expect(artifact.parse("main", "a!")[:word].to_s).to eq("a")
    end

    it "is deterministic across row order (sorted by length, then value)" do
      rows_a = <<~ROWS
        { word: "B" }
        { word: "AA" }
        { word: "AB" }
        { word: "A" }
      ROWS
      rows_b = <<~ROWS
        { word: "A" }
        { word: "AB" }
        { word: "B" }
        { word: "AA" }
      ROWS
      first = compile_source(grammar_with_table(rows_a), tables_dir: nil)
      second = compile_source(grammar_with_table(rows_b), tables_dir: nil)
      expect(first.envelope["entries"]["main"]["grammar"])
        .to eq(second.envelope["entries"]["main"]["grammar"])
    end

    it "produces zero order warnings for a keyword table" do
      result = compile_source(grammar_with_table(<<~ROWS), tables_dir: nil)
        { word: "ENTITY" }
        { word: "FUNCTION" }
        { word: "SUBTYPE" }
        { word: "SUB" }
      ROWS
      expect(result.envelope["lint"]["order_warnings"]).to eq([])
      expect(result.warnings.grep(/order-dependent/)).to be_empty
    end

    it "rejects case-insensitive duplicate values with row positions" do
      source = grammar_with_table(<<~ROWS)
        { word: "CD" }
        { word: "cd" }
      ROWS
      expect { compile_source(source, tables_dir: nil) }
        .to raise_error(
          Parsanol::PARG::CompileError,
          /table "keywords" row 2 duplicates row 1 in column "word": "cd" \(case-insensitive duplicate of "CD"\)/,
        )
    end
  end

  describe "validation" do
    it "fails clearly on an empty table" do
      source = <<~PARG
        grammar K version "1" edition "v2" {
          main = "x"
          entry main: main

          tables {
            keywords { }
          }
        }
      PARG
      expect { compile_source(source, tables_dir: nil) }
        .to raise_error(Parsanol::PARG::CompileError, /table "keywords" is empty/)
    end

    it "fails on a missing column naming the table and available columns" do
      source = <<~PARG
        grammar K version "1" edition "v2" {
          kw = alt from_table "keywords" column "word"
          entry main: kw

          tables {
            keywords { { other: "X" } }
          }
        }
      PARG
      expect { compile_source(source, tables_dir: nil) }
        .to raise_error(
          Parsanol::PARG::CompileError,
          /table "keywords" has no column "word" \(columns: \["other"\]\)/,
        )
    end

    it "fails row-level when one row is missing the column" do
      source = grammar_with_table(<<~ROWS, ignore_case: false)
        { word: "A" }
        { other: "B" }
      ROWS
      expect { compile_source(source, tables_dir: nil) }
        .to raise_error(
          Parsanol::PARG::CompileError,
          /table "keywords" row 2: missing column "word"/,
        )
    end

    it "fails row-level on an empty column value" do
      source = grammar_with_table(<<~ROWS, ignore_case: false)
        { word: "A" }
        { word: "" }
      ROWS
      expect { compile_source(source, tables_dir: nil) }
        .to raise_error(
          Parsanol::PARG::CompileError,
          /table "keywords" row 2: column "word" is empty/,
        )
    end

    it "fails on exact duplicate rows with both row positions" do
      source = grammar_with_table(<<~ROWS, ignore_case: false)
        { word: "A" }
        { word: "B" }
        { word: "A" }
      ROWS
      expect { compile_source(source, tables_dir: nil) }
        .to raise_error(
          Parsanol::PARG::CompileError,
          /table "keywords" row 3 duplicates row 1 — remove the duplicate row/,
        )
    end

    it "fails on duplicate values in the requested column" do
      source = grammar_with_table(<<~ROWS, ignore_case: false)
        { word: "A", tag: "1" }
        { word: "A", tag: "2" }
      ROWS
      expect { compile_source(source, tables_dir: nil) }
        .to raise_error(
          Parsanol::PARG::CompileError,
          /table "keywords" row 2 duplicates row 1 in column "word": "A"/,
        )
    end

    it "reports malformed inline rows with table and row position" do
      expect { parse_document('tables { keywords { { word "A" } } }') }
        .to raise_error(
          Parsanol::PARG::ParseError,
          /table "keywords" row 1: expected ":" after column "word"/,
        )
      expect { parse_document('tables { keywords { { word: "A", word: "B" } } }') }
        .to raise_error(
          Parsanol::PARG::ParseError,
          /table "keywords" row 1: duplicate column "word"/,
        )
      expect { parse_document("tables { keywords { { word: } } }") }
        .to raise_error(
          Parsanol::PARG::ParseError,
          /table "keywords" row 1: expected a value for column "word"/,
        )
      expect { parse_document('tables { keywords { CD: "A" } }') }
        .to raise_error(
          Parsanol::PARG::ParseError,
          /table "keywords" row 1: expected "\{" after "CD":/,
        )
    end

    it "reports malformed external tables with table and row positions" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "stages.yaml"), <<~YAML)
          - abbr: CD
          - just-a-string
        YAML
        source = <<~PARG
          grammar K version "1" edition "v2" {
            kw = alt from_table "stages" column "abbr"
            entry main: kw
          }
        PARG
        expect { compile_source(source, tables_dir: dir) }
          .to raise_error(
            Parsanol::PARG::CompileError,
            /table "stages" row 2: expected a mapping, got String/,
          )
      end
    end

    it "reports a malformed table file with the table name" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "broken.yaml"), "a: [unclosed\n")
        source = <<~PARG
          grammar K version "1" edition "v2" {
            kw = alt from_table "broken" column "a"
            entry main: kw
          }
        PARG
        expect { compile_source(source, tables_dir: dir) }
          .to raise_error(Parsanol::PARG::CompileError, /table "broken" is malformed/)
      end
    end

    it "reports an empty external table" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "empty.yaml"), "[]\n")
        source = <<~PARG
          grammar K version "1" edition "v2" {
            kw = alt from_table "empty" column "abbr"
            entry main: kw
          }
        PARG
        expect { compile_source(source, tables_dir: dir) }
          .to raise_error(Parsanol::PARG::CompileError, /table "empty" is empty/)
      end
    end
  end
end
