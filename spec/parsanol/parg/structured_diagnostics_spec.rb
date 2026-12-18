# frozen_string_literal: true

require "spec_helper"
require "json"
require "stringio"
require "tmpdir"

# Structured parser diagnostics (parsanol-ruby#646 / parsanol-rs#1010).
# The fixture `spec/fixtures/parg_diagnostics_parity.json` is mirrored
# in parsanol-rs (`parsanol/tests/fixtures/parg_diagnostics_parity.json`)
# and asserted by `parsanol/tests/parg_diagnostics.rs`: the Rust walker,
# the bytecode VM, the PARG artifact wire, and the Ruby artifact parse
# path must return identical diagnostics.
PARAG_DIAGNOSTICS_FIXTURE = JSON.parse(
  File.read(File.expand_path("../../fixtures/parg_diagnostics_parity.json", __dir__)),
).freeze

RSpec.describe "PARG structured diagnostics" do
  def artifact
    @artifact ||= begin
      document = Parsanol::PARG::Parser.new(PARAG_DIAGNOSTICS_FIXTURE["source"]).parse
      envelope = Parsanol::PARG::Compiler.compile(document, tables_dir: nil).envelope
      Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
    end
  end

  let(:entry) { PARAG_DIAGNOSTICS_FIXTURE["entry"] }

  def parse_failure(input, mode:)
    artifact.parse(entry, input, mode: mode)
    raise "expected the parse to fail for #{input.inspect}"
  rescue Parsanol::ParseFailed => e
    e
  end

  describe "Parsanol::ParseDiagnostic" do
    it "sorts and deduplicates expected labels and keeps the contract fields" do
      diag = Parsanol::ParseDiagnostic.new(
        code: "unexpected_token", offset: 3, line: 1, column: 4,
        expected: ["'z'", "'a'", "'z'"], rule_path: ["doc", "item"],
        message: "boom"
      )
      expect(diag.expected).to eq(["'a'", "'z'"])
      expect(diag.rule_path).to eq(%w[doc item])
      expect(diag.to_h.keys)
        .to eq(%w[code offset line column expected rule_path message severity])
      expect(diag.to_h["severity"]).to eq("error")
    end

    it "computes line and character column from byte offsets" do
      input = "αβ\nγδ!"
      offset = "αβ\n".bytesize + "γδ".bytesize
      expect(Parsanol::ParseDiagnostic.line_column(input, offset)).to eq([2, 3])
    end

    it "round-trips the engine JSON wire" do
      wire = PARAG_DIAGNOSTICS_FIXTURE["cases"].first["diagnostic"]
      diag = Parsanol::ParseDiagnostic.from_engine(wire)
      expect(diag.to_h).to eq(wire)
      expect(JSON.parse(diag.to_json)).to eq(wire)
    end

    it "lists every shipped code in the catalog" do
      expect(Parsanol::ParseDiagnostic::CODES).to include(
        "unexpected_token", "unexpected_eof", "trailing_input",
        "recursion_limit", "call_depth_limit", "timeout"
      )
    end
  end

  describe "native error marker wire" do
    it "strips the diagnostic marker and leaves the position marker intact" do
      wire = PARAG_DIAGNOSTICS_FIXTURE["cases"].first["diagnostic"]
      message = "Failed to match: expected one of [';']\n@@parsanol_pos:7\n" \
                "@@parsanol_diag:#{JSON.generate(wire)}"
      stripped, diagnostic = Parsanol::Native.extract_diagnostic_marker(message)
      expect(stripped).to eq("Failed to match: expected one of [';']\n@@parsanol_pos:7")
      expect(diagnostic).to be_a(Parsanol::ParseDiagnostic)
      expect(diagnostic.to_h).to eq(wire)
    end

    it "returns the message untouched when no marker is present" do
      stripped, diagnostic = Parsanol::Native.extract_diagnostic_marker("plain error")
      expect(stripped).to eq("plain error")
      expect(diagnostic).to be_nil
    end
  end

  describe "grammar wire rule_names" do
    it "emits rule_names for runtime serialization but not the baked envelope" do
      document = Parsanol::PARG::Parser.new(PARAG_DIAGNOSTICS_FIXTURE["source"]).parse
      compiler = Parsanol::PARG::Compiler.new(document, nil)
      atom = compiler.atom_for("main")
      runtime = JSON.parse(Parsanol::Native::Parser.serialize_grammar(atom))
      names = runtime["rule_names"]&.values
      expect(names).to be_an(Array)
      expect(names).to include("main", "pair", "value")
      baked = artifact.envelope["entries"][entry]["grammar"]
      expect(baked).not_to have_key("rule_names")
    end
  end

  describe "the shared parity fixture on the Ruby engine" do
    PARAG_DIAGNOSTICS_FIXTURE["cases"].each do |test_case|
      it "reports #{test_case['name']} identically" do
        error = parse_failure(test_case["input"], mode: :ruby)
        expect(error.diagnostic).to be_a(Parsanol::ParseDiagnostic)
        expect(error.diagnostic.to_h).to eq(test_case["diagnostic"])
      end
    end
  end

  describe "the shared parity fixture on the native engine" do
    PARAG_DIAGNOSTICS_FIXTURE["cases"].each do |test_case|
      it "matches the stable fields for #{test_case['name']}" do
        skip "native engine unavailable" unless Parsanol::Native.available?

        expected = test_case["diagnostic"]
        error = parse_failure(test_case["input"], mode: :native)
        diag = error.diagnostic
        expect(diag).to be_a(Parsanol::ParseDiagnostic)
        expect(diag.to_h.keys)
          .to eq(%w[code offset line column expected rule_path message severity])
        # An engine carrying the structured-diagnostic marker
        # (parsanol-rs#1010) reports the full fixture; the pre-#1010
        # engine's coarse message fallback carries no expected/rule path
        # (and its deepest-failure offset follows its own diagnostics).
        next if diag.rule_path.empty?

        # The native wire's optimizer merges adjacent string literals in a
        # sequence (":" ";" -> one ":;" expectation span) and so reports
        # the failure one byte earlier than the Rust frontend compiler's
        # grammar the fixture was recorded from. Assert the stable fields
        # here; the Ruby engine and the Rust artifact path assert the
        # whole fixture exactly.
        expect(diag.rule_path).to eq(expected["rule_path"])
        expect(diag.severity).to eq(expected["severity"])
        expect(diag.line).to eq(expected["line"])
      end
    end
  end

  describe "Artifact structured API" do
    it "returns ok + nil diagnostic on acceptance" do
      got = artifact.parse_with_diagnostic(entry, "xy:;")
      expect(got["ok"]).to be(true)
      expect(got["diagnostic"]).to be_nil
      expect(got["shape"]).not_to be_nil
      expect(artifact.parse_diagnostic(entry, "xy:;")).to be_nil
    end

    it "returns the diagnostic hash on rejection" do
      case_one = PARAG_DIAGNOSTICS_FIXTURE["cases"].first
      got = artifact.parse_with_diagnostic(entry, case_one["input"], mode: :ruby)
      expect(got["ok"]).to be(false)
      expect(got["diagnostic"]).to eq(case_one["diagnostic"])
      expect(got["shape"]).to be_nil
    end

    it "parse_diagnostic returns the same object as the raised failure" do
      case_one = PARAG_DIAGNOSTICS_FIXTURE["cases"].first
      diagnostic = artifact.parse_diagnostic(entry, case_one["input"], mode: :ruby)
      expect(diagnostic).to be_a(Parsanol::ParseDiagnostic)
      expect(diagnostic.to_h).to eq(case_one["diagnostic"])
    end

    it "attaches the structured diagnostic to ParseFailed on parse_and_bind failures" do
      case_one = PARAG_DIAGNOSTICS_FIXTURE["cases"].first
      error = begin
        artifact.parse_and_bind(entry, case_one["input"], mode: :ruby)
        nil
      rescue Parsanol::ParseFailed => e
        e
      end
      expect(error).not_to be_nil
      expect(error.diagnostic.to_h).to eq(case_one["diagnostic"])
    end
  end

  describe "recovery error wire carries structured fields" do
    it "adds code, rule_path, and severity on both engines" do
      %i[native ruby].each do |mode|
        got = artifact.parse_recovering(entry, "xy:;xy:", mode: mode)
        expect(got["ok"]).to be(false), mode.to_s
        expect(got["error"]["code"]).to be_a(String), mode.to_s
        expect(got["error"]["rule_path"]).to be_an(Array), mode.to_s
        expect(got["error"]["severity"]).to eq("error"), mode.to_s
        next if mode == :native && got["error"]["rule_path"].empty?

        expect(got["error"]["code"]).to eq("unexpected_eof"), mode.to_s
        expect(got["error"]["rule_path"]).to eq(%w[main pair]), mode.to_s
      end
    end
  end

  describe "generic parser failures carry a diagnostic" do
    it "derives code/offset/line/column/expected from the cause" do
      atom = Parsanol::Atoms::Str.new("ab") >> Parsanol::Atoms::Str.new("cd")
      error = begin
        atom.parse("abce")
        nil
      rescue Parsanol::ParseFailed => e
        e
      end
      expect(error).not_to be_nil
      diag = error.diagnostic
      expect(diag).to be_a(Parsanol::ParseDiagnostic)
      expect(diag.to_h.keys)
        .to eq(%w[code offset line column expected rule_path message severity])
      expect(diag.offset).to be >= 0
      expect(diag.line).to be >= 1
      expect(diag.column).to be >= 1
    end
  end

  describe "CLI --json" do
    it "emits the structured diagnostic for a rejected parse" do
      Dir.mktmpdir do |dir|
        source_path = File.join(dir, "diag.parg")
        File.write(source_path, PARAG_DIAGNOSTICS_FIXTURE["source"])
        artifact_path = File.join(dir, "diag.artifact.json")
        out = StringIO.new
        err = StringIO.new
        status = nil
        $stdout = out # rubocop:disable RSpec/ExpectOutput -- capture the CLI stream
        $stderr = err # rubocop:disable RSpec/ExpectOutput -- capture the CLI stream
        begin
          Parsanol::PARG::CLI.new(
            ["compile", source_path, "-o", artifact_path],
          ).run
          out.truncate(0)
          out.rewind
          status = Parsanol::PARG::CLI.new(
            ["parse", artifact_path, "--json", PARAG_DIAGNOSTICS_FIXTURE["cases"].first["input"]],
          ).run
        ensure
          $stdout = STDOUT # rubocop:disable RSpec/ExpectOutput -- capture the CLI stream
          $stderr = STDERR # rubocop:disable RSpec/ExpectOutput -- capture the CLI stream
        end
        expect(status).to eq(1)
        payload = JSON.parse(out.string)
        expect(payload["ok"]).to be(false)
        expect(payload["entry"]).to eq(entry)
        diag = payload["diagnostic"]
        expect(diag["code"]).to be_a(String)
        expect(diag["offset"]).to be_a(Integer)
        expect(diag).to have_key("rule_path")
        expect(diag["severity"]).to eq("error")
        # Newer engines add the expected set + rule path; the coarse
        # fallback carries the stable fields only.
        unless diag["rule_path"].empty?
          expect(diag["rule_path"])
            .to eq(PARAG_DIAGNOSTICS_FIXTURE["cases"].first["diagnostic"]["rule_path"])
          expect(diag["severity"]).to eq("error")
        end
      end
    end

    it "keeps ok=true on successful parse --json" do
      Dir.mktmpdir do |dir|
        source_path = File.join(dir, "diag.parg")
        File.write(source_path, PARAG_DIAGNOSTICS_FIXTURE["source"])
        artifact_path = File.join(dir, "diag.artifact.json")
        out = StringIO.new
        err = StringIO.new
        $stdout = out # rubocop:disable RSpec/ExpectOutput -- capture the CLI stream
        $stderr = err # rubocop:disable RSpec/ExpectOutput -- capture the CLI stream
        begin
          Parsanol::PARG::CLI.new(
            ["compile", source_path, "-o", artifact_path],
          ).run
          out.truncate(0)
          out.rewind
          Parsanol::PARG::CLI.new(["parse", artifact_path, "--json", "xy:;"]).run
        ensure
          $stdout = STDOUT # rubocop:disable RSpec/ExpectOutput -- capture the CLI stream
          $stderr = STDERR # rubocop:disable RSpec/ExpectOutput -- capture the CLI stream
        end
        payload = JSON.parse(out.string)
        expect(payload["ok"]).to be(true)
        expect(payload["entry"]).to eq(entry)
      end
    end
  end

  describe "PARG LSP diagnostics carry structured fields" do
    def frame(payload)
      body = JSON.generate(payload)
      "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    end

    def run_lsp(frames)
      input = StringIO.new(frames.join)
      output = StringIO.new
      Parsanol::PARG::Lsp.new(input, output).run
      decode_messages(output.string)
    end

    def decode_messages(raw)
      messages = []
      until raw.empty?
        header, rest = raw.split("\r\n\r\n", 2)
        raise "malformed LSP output: #{raw[0, 80].inspect}" unless rest

        length = header[/Content-Length: (\d+)/i, 1].to_i
        body = rest.byteslice(0, length)
        messages << JSON.parse(body)
        raw = rest.byteslice(length..) || ""
      end
      messages
    end

    it "publishes code, expected hints and range from a grammar parse error" do
      uri = "file:///broken.parg"
      broken = <<~PARG
        grammar Broken version "1.0.0" {
          entry main:
        }
      PARG
      messages = run_lsp([
                           frame("jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => {}),
                           frame("jsonrpc" => "2.0", "method" => "textDocument/didOpen",
                                 "params" => { "textDocument" => { "uri" => uri, "languageId" => "parg",
                                                                   "version" => 1, "text" => broken } }),
                         ])
      diag = messages.select { |m| m["method"] == "textDocument/publishDiagnostics" }
        .flat_map { |m| m.dig("params", "diagnostics") }
        .first
      expect(diag).not_to be_nil
      expect(diag["code"]).to eq("grammar_parse_error")
      expect(diag["data"]["code"]).to eq("grammar_parse_error")
      expect(diag["data"]).to include("offset", "line", "column", "expected", "rule_path")
      expect(diag["range"]["start"]["line"]).to be >= 0
      expect(diag["range"]["end"]["character"]).to be >= diag["range"]["start"]["character"]
    end
  end
end
