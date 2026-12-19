# frozen_string_literal: true

require "parsanol"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"

# parsanol-ruby#648: machine-consumable CLI surfaces — `parg test --json`,
# `parg lint --json`, `parg coverage --json`, stable exit codes, and the
# formatter's --stdin/--check contract.
RSpec.describe "parg CLI structured output" do
  def run_cli(argv, stdin: nil)
    old_out = $stdout
    old_err = $stderr
    old_in = $stdin
    $stdout = StringIO.new
    $stderr = StringIO.new
    $stdin = StringIO.new(stdin) if stdin
    begin
      status = Parsanol::PARG::CLI.new(argv).run
      [status, $stdout.string, $stderr.string]
    ensure
      $stdout = old_out
      $stderr = old_err
      $stdin = old_in
    end
  end

  def with_grammar(source)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "g.parg")
      File.write(path, source)
      yield path, dir
    end
  end

  let(:passing_grammar) do
    <<~PARG
      grammar T version "1.0.0" {
        letter = %x41-5A
        main = 1*letter
        entry main: main

        test main {
          accept "AB"
          reject "ab"
        }
      }
    PARG
  end

  let(:failing_grammar) do
    <<~PARG
      grammar F version "1.0.0" {
        word = 1*%x61-7A
        entry main: word

        test main {
          accept "abc-"
          reject "abc" { offset: 1 }
        }
      }
    PARG
  end

  describe "parg test --json" do
    it "emits a stable passing report with counts and exit 0" do
      with_grammar(passing_grammar) do |path|
        status, out, = run_cli(["test", path, "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(0)
        expect(payload).to eq(
          "ok" => true, "total" => 2, "passed" => 2, "failed" => 0, "failures" => [],
        )
      end
    end

    it "includes suite tests in the totals" do
      with_grammar(passing_grammar) do |path, dir|
        suite_dir = File.join(dir, "suites")
        FileUtils.mkdir_p(suite_dir)
        File.write(File.join(suite_dir, "smoke.pgtest"), <<~PARG)
          suite smoke for entry main {
            accept "CD"
            reject "cd"
          }
        PARG
        status, out, = run_cli(["test", path, "--suite", suite_dir, "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(0)
        expect(payload["total"]).to eq(4)
        expect(payload["passed"]).to eq(4)
      end
    end

    it "reports structured failures from a failing source with exit 1" do
      with_grammar(failing_grammar) do |path|
        status, out, = run_cli(["test", path, "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(1)
        expect(payload["ok"]).to be(false)
        expect(payload["total"]).to eq(2)
        expect(payload["failed"]).to eq(2)
        codes = payload["failures"].map { |f| f["code"] }
        expect(codes).to contain_exactly("test.parse_failed", "test.reject_accepted")
        parse_failure = payload["failures"].find { |f| f["code"] == "test.parse_failed" }
        expect(parse_failure["kind"]).to eq("accept")
        expect(parse_failure["input"]).to eq("abc-")
        expect(parse_failure["offset"]).to eq(3)
        expect(parse_failure["rule"]).to eq("word")
        expect(parse_failure.keys).to contain_exactly(
          "code", "kind", "entry", "input", "message", "offset", "rule",
          "expected", "actual"
        )
      end
    end

    it "reports reject offset mismatches with expected/actual expectations" do
      source = <<~PARG
        grammar R version "1.0.0" {
          word = 1*%x61-7A
          entry main: word

          test main {
            reject "abc-" { offset: 4 }
          }
        }
      PARG
      with_grammar(source) do |path|
        status, out, = run_cli(["test", path, "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(1)
        failure = payload["failures"].first
        expect(failure["code"]).to eq("test.reject_offset_mismatch")
        expect(failure["offset"]).to eq(3)
        expect(failure["expected"]).to eq("offset" => 4)
        expect(failure["actual"]).to eq("offset" => 3)
      end
    end

    it "reports a batch directory as one stable JSON object" do
      with_grammar(passing_grammar) do |_path, dir|
        File.write(File.join(dir, "other.parg"), passing_grammar.sub("T version", "T2 version"))
        status, out, = run_cli(["test", dir, "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(0)
        expect(payload["ok"]).to be(true)
        expect(payload["total"]).to eq(4)
        expect(payload["failures"]).to eq([])
      end
    end

    it "exits 2 on a missing target" do
      status, _out, err = run_cli(["test"])
      expect(status).to eq(2)
      expect(err).to include("usage:")
    end
  end

  describe "parg lint --json" do
    it "emits structured warnings with code, severity, rule, and 1-based position" do
      source = <<~PARG
        grammar L version "1.0.0" {
          digit = %x30-39
          pair = 1*digit as n
          entry document: pair
        }
      PARG
      with_grammar(source) do |path|
        status, out, = run_cli(["lint", path, "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(0)
        expect(payload["ok"]).to be(true)
        expect(payload["errors"]).to eq(0)
        undocumented = payload["diagnostics"].find { |d| d["code"] == "lint.authoring.undocumented" }
        expect(undocumented).to include(
          "severity" => "warning",
          "rule" => "digit",
          "line" => 2,
          "column" => 3,
        )
        expect(undocumented["message"]).to include("digit")
        expect(payload["diagnostics"].map(&:keys))
          .to all(contain_exactly("code", "severity", "rule", "line", "column", "message"))
      end
    end

    it "emits a lint error with a stable code and exits 1" do
      source = <<~PARG
        grammar Bad version "1.0.0" {
          tag = "iso" / "iso/iec"
          entry document: tag
        }
      PARG
      with_grammar(source) do |path|
        status, out, = run_cli(["lint", path, "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(1)
        expect(payload["ok"]).to be(false)
        expect(payload["errors"]).to be >= 1
        error = payload["diagnostics"].find { |d| d["severity"] == "error" }
        expect(error["code"]).to eq("lint.alternatives.shadow")
        expect(error["rule"]).to eq("tag")
        expect(error["line"]).to eq(2)
        expect(error["column"]).to eq(3)
      end
    end

    it "maps a parse error into a structured diagnostic" do
      source = "grammar Broken version \"1.0.0\" {\n  main = (\n}\n"
      with_grammar(source) do |path|
        status, out, = run_cli(["lint", path, "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(1)
        expect(payload["ok"]).to be(false)
        diagnostic = payload["diagnostics"].first
        expect(diagnostic["code"]).to eq("parse_error")
        expect(diagnostic["severity"]).to eq("error")
        expect(diagnostic["line"]).to be >= 1
        expect(diagnostic["column"]).to be >= 1
        expect(diagnostic["message"]).not_to be_empty
      end
    end

    it "includes dead captures with --captures" do
      source = <<~PARG
        grammar Demo version "1.0.0" {
          digit = %x30-39
          num = 1*digit as num
          pair = num "-" num as left
          entry document: pair

          bindings pair {
            left -> left (string)
          }
        }
      PARG
      with_grammar(source) do |path|
        status, out, = run_cli(["lint", path, "--captures", "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(0)
        finding = payload["diagnostics"].find { |d| d["code"] == "lint.capture_unreferenced" }
        expect(finding).to include("severity" => "warning", "rule" => "num")
        expect(finding["message"]).to include('capture "num" is not referenced by any bindings path')
      end
    end

    it "includes upgrades with --suggest-upgrades" do
      source = <<~PARG
        grammar Demo version "1.0.0" {
          digit = %x30-39
          pair = 1*digit "-" 1*ALPHA
          entry document: pair
        }
      PARG
      with_grammar(source) do |path|
        status, out, = run_cli(["lint", path, "--suggest-upgrades", "--json"])
        payload = JSON.parse(out)
        expect(status).to eq(0)
        upgrade = payload["diagnostics"].find { |d| d["code"] == "lint.upgrade.core_rule_duplicate" }
        expect(upgrade).to include("severity" => "info", "rule" => "digit")
      end
    end

    it "exits 2 on a missing file argument" do
      status, _out, err = run_cli(["lint"])
      expect(status).to eq(2)
      expect(err).to include("usage:")
    end
  end

  describe "parg fmt --stdin --check" do
    let(:canonical) do
      <<~PARG
        grammar Demo version "1.0.0" {
          item = "x"
        }
      PARG
    end

    it "exits 0 on canonical stdin and prints nothing" do
      status, out, err = run_cli(["fmt", "--stdin", "--check"], stdin: canonical)
      expect(status).to eq(0)
      expect(out).to eq("")
      expect(err).to eq("")
    end

    it "exits 1 on non-canonical stdin without writing a reformat" do
      noncanonical = canonical.sub("item = \"x\"", "item=  \"x\"")
      status, out, err = run_cli(["fmt", "--stdin", "--check"], stdin: noncanonical)
      expect(status).to eq(1)
      expect(out).to eq("")
      expect(err).to include("not canonical")
    end
  end

  describe "parg coverage" do
    let(:source) do
      <<~PARG
        grammar Cov version "1.0.0" {
          digit = %x30-39
          word = 1*%x61-7A as w
          main = digit as d
          entry main: main

          test main {
            accept "5"
            capture "5" { d: "5" }
          }
        }
      PARG
    end

    it "reports rule and capture coverage as JSON" do
      with_grammar(source) do |path|
        status, out, = run_cli(["coverage", path, "--json"])
        report = JSON.parse(out)
        expect(status).to eq(0)
        expect(report["rules"]["total"]).to eq(3)
        expect(report["rules"]["covered"]).to eq(2)
        expect(report["rules"]["uncovered"]).to contain_exactly("word")
        expect(report["rules"]["details"]["digit"]).to include(
          "entry" => false, "attempted" => be >= 1, "matched" => be >= 1,
        )
        expect(report["captures"]["declared"]).to contain_exactly("d", "w")
        expect(report["captures"]["observed"]).to contain_exactly("d")
        expect(report["captures"]["asserted"]).to contain_exactly("d")
        expect(report["captures"]["unobserved"]).to contain_exactly("w")
        expect(report["captures"]["unasserted"]).to contain_exactly("w")
        expect(report["tests"]["total"]).to eq(2)
      end
    end

    it "prints a human summary" do
      with_grammar(source) do |path|
        status, out, = run_cli(["coverage", path])
        expect(status).to eq(0)
        expect(out).to include("rule coverage: 2/3")
        expect(out).to include("uncovered rules: word")
        expect(out).to include("capture coverage: 1/2 observed")
        expect(out).to include("unobserved captures: w")
      end
    end

    it "exits 2 on a missing file argument" do
      status, _out, err = run_cli(["coverage"])
      expect(status).to eq(2)
      expect(err).to include("usage:")
    end
  end
end
