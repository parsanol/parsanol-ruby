# frozen_string_literal: true

require "parsanol"
require "json"
require "stringio"
require "tmpdir"

# ruby#639: O(n²) order-dependence warnings grouped per rule,
# word-boundary guarded keywords suppressed, structured diagnostics for
# `parg lint --json`, and reviewed baseline / inline suppressions.
RSpec.describe "PARG order-dependence lint grouping and diagnostics" do
  def compile_source(source)
    document = Parsanol::PARG::Parser.new(source).parse
    compiler = Parsanol::PARG::Compiler.new(document, Dir.pwd)
    document.rules.each_key { |rule| compiler.atom_for(rule) }
    [document, compiler]
  end

  def cli_lint(source, *flags)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "g.parg")
      File.write(path, source)
      stdout = $stdout
      $stdout = StringIO.new
      begin
        status = Parsanol::PARG::CLI.new(["lint", path, *flags]).run
        [status, $stdout.string, path, dir]
      ensure
        $stdout = stdout
      end
    end
  end

  def run_cli_captured(args)
    stdout = $stdout
    $stdout = StringIO.new
    begin
      status = Parsanol::PARG::CLI.new(args).run
      [status, $stdout.string]
    ensure
      $stdout = stdout
    end
  end

  def order_warnings(document, compiler)
    Parsanol::PARG::Lints.warnings(document, compiler).map(&:to_s)
      .grep(/order-dependent/)
  end

  describe "grouping" do
    it "groups an N-branch literal alternation into one finding per rule" do
      branches = (0...100).map { |i| format('"key%03d"', i) }.join(" / ")
      source = <<~PARG
        grammar Grouped version "1.0.0" {
          p = #{branches}
          entry e: p
        }
      PARG
      document, compiler = compile_source(source)
      warnings = order_warnings(document, compiler)
      expect(warnings.length).to eq(1)
      expect(warnings.first).to include("4950 branch pairs are order-dependent")
      expect(warnings.first).to include("among 100 branches")
      expect(warnings.first).to include("e.g. branches 1 and 2, branches 1 and 3, branches 1 and 4")
      diagnostics = Parsanol::PARG::Lints.diagnostics(document, compiler)
      grouped = diagnostics.find { |d| d.code == "lint.alternatives.order_dependent" }
      expect(grouped.count).to eq(4950)
      expect(grouped.branches).to eq([1, 2, 3, 4])
      expect(grouped.reason).to eq("shared first bytes; ordered choice is decisive")
    end

    it "keeps the single-pair message unchanged" do
      source = <<~PARG
        grammar Single version "1.0.0" {
          p = "iso" / "ism"
          entry e: p
        }
      PARG
      document, compiler = compile_source(source)
      expect(order_warnings(document, compiler)).to eq(
        ["rule p: branches 1 and 2 are order-dependent (shared first bytes; ordered choice is decisive)"],
      )
    end

    it "is deterministic across runs" do
      branches = (0...30).map { |i| format('"word%02d"', i) }.join(" / ")
      source = <<~PARG
        grammar Deterministic version "1.0.0" {
          p = #{branches}
          entry e: p
        }
      PARG
      first = Parsanol::PARG::Compiler.compile(Parsanol::PARG::Parser.new(source).parse)
      second = Parsanol::PARG::Compiler.compile(Parsanol::PARG::Parser.new(source).parse)
      expect(first.lint_meta).to eq(second.lint_meta)
    end
  end

  describe "disjointness and word-boundary guards" do
    it "suppresses pairs whose first-byte sets are disjoint" do
      source = <<~PARG
        grammar Disjoint version "1.0.0" {
          p = "alpha" / "beta" / "gamma"
          entry e: p
        }
      PARG
      document, compiler = compile_source(source)
      expect(order_warnings(document, compiler)).to be_empty
    end

    it "suppresses word-boundary guarded keyword alternations (EXPRESS shape)" do
      source = <<~PARG
        grammar Keywords version "1.0.0" {
          ws = 1*(%x20 / %x09)
          pq = *ws
          atomic tAB = (pq ((%x41 / %x61) (%x42 / %x62) !((%x61-7A / %x41-5A / %x30-39 / %x5F))) as str) as tAB
          atomic tABS = (pq ((%x41 / %x61) (%x42 / %x62) (%x53 / %x73) !((%x61-7A / %x41-5A / %x30-39 / %x5F))) as str) as tABS
          atomic tAC = (pq ((%x41 / %x61) (%x43 / %x63) !((%x61-7A / %x41-5A / %x30-39 / %x5F))) as str) as tAC
          atomic tAD = (pq ((%x41 / %x61) (%x44 / %x64) !((%x61-7A / %x41-5A / %x30-39 / %x5F))) as str) as tAD
          k = tAB / tABS / tAC / tAD
          entry e: k
        }
      PARG
      document, compiler = compile_source(source)
      expect(order_warnings(document, compiler)).to be_empty
    end

    it "still warns for unguarded literals sharing a first byte" do
      source = <<~PARG
        grammar Unguarded version "1.0.0" {
          p = "iso" / "ism"
          entry e: p
        }
      PARG
      document, compiler = compile_source(source)
      expect(order_warnings(document, compiler)).not_to be_empty
    end

    it "still rejects genuine shadowing (prefix without a boundary guard)" do
      source = <<~PARG
        grammar Shadow version "1.0.0" {
          p = "iso" / "iso/iec"
          entry e: p
        }
      PARG
      expect { Parsanol::PARG::Compiler.compile(Parsanol::PARG::Parser.new(source).parse) }
        .to raise_error(Parsanol::PARG::CompileError, /shadows branch 2/)
    end

    it "still rejects duplicate literals" do
      source = <<~PARG
        grammar Dup version "1.0.0" {
          p = "ab" / "ab"
          entry e: p
        }
      PARG
      expect { Parsanol::PARG::Compiler.compile(Parsanol::PARG::Parser.new(source).parse) }
        .to raise_error(Parsanol::PARG::CompileError, /are identical/)
    end

    it "still rejects case-insensitive shadowing" do
      source = <<~PARG
        grammar CaseShadow version "1.0.0" {
          p = %i"iso" / "ISO"
          entry e: p
        }
      PARG
      expect { Parsanol::PARG::Compiler.compile(Parsanol::PARG::Parser.new(source).parse) }
        .to raise_error(Parsanol::PARG::CompileError, /case-insensitive/)
    end
  end

  describe "parg lint --json" do
    let(:source) do
      <<~PARG
        grammar Demo version "1.0.0" {
          p = "ab" / "ac"
          entry e: p
        }
      PARG
    end

    it "emits structured diagnostics with codes, spans, branches, and reasons" do
      status, out, = cli_lint(source, "--json")
      expect(status).to eq(0)
      payload = JSON.parse(out)
      expect(payload).to include("ok", "errors", "warnings", "diagnostics")
      diagnostic = payload["diagnostics"].find { |d| d["code"] == "lint.alternatives.order_dependent" }
      expect(diagnostic).not_to be_nil
      expect(diagnostic["severity"]).to eq("warning")
      expect(diagnostic["rule"]).to eq("p")
      expect(diagnostic["branch"]).to eq(1)
      expect(diagnostic["branches"]).to eq([1, 2])
      expect(diagnostic["line"]).to eq(2)
      expect(diagnostic["column"]).to be_a(Integer)
      expect(diagnostic["column"]).to be_positive
      expect(diagnostic["message"]).to include("order-dependent")
      expect(diagnostic["reason"]).to eq("shared first bytes; ordered choice is decisive")
      expect(diagnostic["fingerprint"])
        .to eq("lint.alternatives.order_dependent|p|shared first bytes; ordered choice is decisive")
    end

    it "exposes codes and spans on hard errors and exits 1" do
      status, out, = cli_lint(<<~PARG, "--json")
        grammar Demo version "1.0.0" {
          p = "iso" / "iso/iec"
          entry e: p
        }
      PARG
      expect(status).to eq(1)
      payload = JSON.parse(out)
      expect(payload["ok"]).to be(false)
      expect(payload["errors"]).to eq(1)
      diagnostic = payload["diagnostics"].first
      expect(diagnostic["severity"]).to eq("error")
      expect(diagnostic["code"]).to eq("lint.alternatives.shadow")
      expect(diagnostic["line"]).to eq(2)
      expect(diagnostic["message"]).to include("shadows branch 2")
    end
  end

  describe "baselines and inline suppressions" do
    let(:source) do
      <<~PARG
        grammar Demo version "1.0.0" {
          p = "ab" / "ac"
          entry e: p
        }
      PARG
    end

    it "suppresses a reviewed fingerprint from an explicit baseline file" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "g.parg")
        File.write(path, source)
        baseline = File.join(dir, "baseline.json")
        File.write(baseline, JSON.generate({
                                             "version" => 1,
                                             "fingerprints" => [
                                               "lint.alternatives.order_dependent|p|shared first bytes; ordered choice is decisive",
                                             ],
                                           }))
        status, out = run_cli_captured(["lint", path, "--json", "--baseline", baseline])
        payload = JSON.parse(out)
        expect(status).to eq(0)
        expect(payload["diagnostics"].map { |d| d["code"] })
          .not_to include("lint.alternatives.order_dependent")
      end
    end

    it "auto-discovers <grammar>.lint-baseline.json beside the source" do
      _, out, path = cli_lint(source, "--json")
      payload = JSON.parse(out)
      expect(payload["diagnostics"].map { |d| d["code"] })
        .to include("lint.alternatives.order_dependent")
      Dir.mktmpdir do |dir|
        g = File.join(dir, "g.parg")
        File.write(g, source)
        File.write("#{g}.lint-baseline.json", JSON.generate({
                                                              "fingerprints" => [
                                                                "lint.alternatives.order_dependent|p|shared first bytes; ordered choice is decisive",
                                                              ],
                                                            }))
        status2, out2 = run_cli_captured(["lint", g, "--json"])
        expect(status2).to eq(0)
        expect(JSON.parse(out2)["diagnostics"].map { |d| d["code"] })
          .not_to include("lint.alternatives.order_dependent")
      end
      expect(path).not_to be_nil
    end

    it "suppresses a rule's order warnings with an inline annotation" do
      annotated = <<~PARG
        grammar Demo version "1.0.0" {
          # parg-lint: allow order-dependence
          p = "ab" / "ac"
          entry e: p
        }
      PARG
      status, out, = cli_lint(annotated, "--json")
      expect(status).to eq(0)
      payload = JSON.parse(out)
      expect(payload["diagnostics"].map { |d| d["code"] })
        .not_to include("lint.alternatives.order_dependent")
    end

    it "keeps the plain-text lint output readable" do
      status, out, = cli_lint(source)
      expect(status).to eq(0)
      expect(out).to include("warning: rule p: branches 1 and 2 are order-dependent")
    end
  end
end
