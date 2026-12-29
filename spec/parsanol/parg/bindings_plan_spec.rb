# frozen_string_literal: true

require "parsanol"
require "json"

# The compiled binding plan (parsanol-rs#1145): an entry's binding records
# compile ONCE per (artifact, bindings) into symbol-keyed ops — the
# per-parse apply collects captures, runs the compiled scalars and array
# groups, and runs the loud-loss check with no String#to_sym and no path
# splitting per parse. The plan is Context information (the Ractor law):
# it must stay usable from threads and from a shareable (frozen) artifact
# in another Ractor, and the output must be identical to the
# uncompiled semantics.
RSpec.describe "Bindings compiled plan" do
  def artifact_for(source)
    envelope = Parsanol::PARG::Compiler.compile(Parsanol::PARG::Parser.new(source).parse).envelope
    Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
  end

  def plan_artifact
    artifact_for(<<~PARG)
      grammar PlanDemo version "1.0.0" edition 2 {
        word = 1*( %x41-5A / %x61-7A )
        digit = %x30-39
        dash = "-"
        space = " "
        part = ( word ) as part_code
        rev = ( dash ( digit ) as rev_code )
        item = ( part [ rev ] )
        identifier = ( ( 1*( item space ) ) as items )
        entry identifier: identifier
        bindings identifier {
          part_code -> items[].part_code (string)
          rev_code -> items[].rev_code (string)
        }
      }
    PARG
  end

  def binding(capture, path, type = "string", preprocess = nil)
    { "capture" => capture, "path" => path, "type" => type,
      "card" => nil, "preprocess" => preprocess }
  end

  describe "plan compilation" do
    it "compiles one plan per (artifact, bindings) and reuses it" do
      artifact = plan_artifact
      entry = artifact.entry("identifier")
      bindings = entry["bindings"]

      plan = Parsanol::PARG::Bindings.binding_plan(artifact, bindings)
      expect(Parsanol::PARG::Bindings.binding_plan(artifact, bindings)).to equal(plan)
      expect(plan).to be_frozen
      expect(plan.groups.first.ops).to all(be_frozen)
    end

    it "pre-symbolizes captures, leaves, prefixes and checks in binding order" do
      artifact = plan_artifact
      bindings = [
        binding("doc_year", "year"),
        binding("part_code", "items[].part_code"),
        binding("rev_code", "items[].rev_code"),
      ]

      plan = Parsanol::PARG::Bindings.binding_plan(artifact, bindings)
      expect(plan.scalars.map { |op| [op.capture, op.leaf] }).to eq([%i[doc_year year]])
      group = plan.groups.first
      expect([group.prefix, group.prefix_sym]).to eq(["items", :items])
      expect(group.ops.map { |op| [op.capture, op.leaf, op.prefix] })
        .to eq([%i[part_code part_code items], %i[rev_code rev_code items]])
      expect(plan.checks.map(&:capture)).to eq(%i[doc_year part_code rev_code])
      expect(plan.checks.map(&:capture_name)).to eq(%w[doc_year part_code rev_code])
    end

    it "keeps a fresh crafted bindings array on its own plan (identity key)" do
      artifact = plan_artifact
      first = [binding("part_code", "items[].part_code")]
      second = [binding("part_code", "items[].part_code")]

      a = Parsanol::PARG::Bindings.binding_plan(artifact, first)
      b = Parsanol::PARG::Bindings.binding_plan(artifact, second)
      expect(a).not_to equal(b)
      # The cached plan for the same array object is the one compiled above.
      expect(Parsanol::PARG::Bindings.binding_plan(artifact, first)).to equal(a)
    end
  end

  describe "apply" do
    it "binds the same map the uncompiled semantics define" do
      artifact = plan_artifact
      entry = artifact.entry("identifier")

      expect(Parsanol::PARG::Bindings.apply(artifact, entry, artifact.parse("identifier", "AB CD ")))
        .to eq(items: [{ part_code: "AB" }, { part_code: "CD" }])
      expect(Parsanol::PARG::Bindings.apply(artifact, entry, artifact.parse("identifier", "AB-1 CD ")))
        .to eq(items: [{ part_code: "AB", rev_code: "1" }, { part_code: "CD" }])
    end

    it "returns an empty map for an entry with no bindings" do
      artifact = plan_artifact
      expect(Parsanol::PARG::Bindings.apply(artifact, { "name" => "identifier", "bindings" => [] },
                                            { code: "AB" })).to eq({})
      expect(Parsanol::PARG::Bindings.apply(artifact, { "name" => "identifier" },
                                            { code: "AB" })).to eq({})
    end

    it "reads missing captures as nil without inserting them" do
      artifact = plan_artifact
      captures = Parsanol::PARG::Bindings.collect_captures({ visible: "v" })
      expect(captures[:visible]).to eq(["v"])
      expect(captures[:absent]).to be_nil

      parsed = Parsanol::PARG::Bindings.collect_captures(artifact.parse("identifier", "AB "))
      expect(parsed[:part_code].map(&:to_s)).to eq(["AB"])
      expect(parsed[:absent]).to be_nil
      expect(parsed.keys).to include(:part_code)
      expect(parsed.size).to eq(parsed.keys.size)
    end

    it "raises the undeclared-preprocess error only when a value reaches the binding" do
      artifact = plan_artifact
      entry = {
        "name" => "identifier",
        "bindings" => [binding("part_code", "code", "string", "missing_step")],
      }

      expect(Parsanol::PARG::Bindings.apply(artifact, entry, { other: "x" })).to eq({})
      expect { Parsanol::PARG::Bindings.apply(artifact, entry, { part_code: "AB" }) }
        .to raise_error(Parsanol::PARG::ArtifactError,
                        /preprocess step "missing_step" not declared/)
    end

    it "lists every lost capture in binding order in the BindError" do
      artifact = plan_artifact
      entry = {
        "name" => "identifier",
        "bindings" => [
          binding("beta", "supplied[].beta"),
          binding("alpha", "supplied[].alpha"),
        ],
      }

      # The keyed instance array exists but carries neither capture, so
      # both bindings miss their own delivery.
      shape = { supplied: [{ x: "1" }], beta: "B", alpha: "A" }
      expect { Parsanol::PARG::Bindings.apply(artifact, entry, shape) }
        .to raise_error(Parsanol::PARG::BindError,
                        /entry "identifier": capture "beta", "alpha" is present in the parse tree but bound nowhere/)
    end

    it "applies against a frozen (shareable) artifact without an ivar write" do
      skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:make_shareable)

      artifact = plan_artifact
      Ractor.make_shareable(artifact)
      expect(artifact).to be_frozen

      entry = artifact.entry("identifier")
      expect(Parsanol::PARG::Bindings.apply(artifact, entry, artifact.parse("identifier", "AB-1 ")))
        .to eq(items: [{ part_code: "AB", rev_code: "1" }])
    end

    it "is usable from multiple threads against one artifact" do
      artifact = plan_artifact
      entry = artifact.entry("identifier")
      shape = artifact.parse("identifier", "AB-1 CD ")
      expected = Parsanol::PARG::Bindings.apply(artifact, entry, shape)

      results = Array.new(4) do
        Thread.new do
          Array.new(25) { Parsanol::PARG::Bindings.apply(artifact, entry, shape) }
        end
      end.map(&:value)
      expect(results.flatten(1)).to all(eq(expected))
    end
  end

  describe "applying bindings from a shareable artifact in a non-main Ractor",
           if: RUBY_ENGINE == "ruby" && defined?(Ractor) &&
             !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
    def ractor_value(ractor)
      ractor.respond_to?(:value) ? ractor.value : ractor.take
    end

    it "compiles the plan in the worker's own Context" do
      artifact = plan_artifact
      entry = artifact.entry("identifier")
      expected = Parsanol::PARG::Bindings.apply(artifact, entry, artifact.parse("identifier", "AB-1 CD "))
      Ractor.make_shareable(artifact)

      result = ractor_value(Ractor.new(artifact) do |shared|
        shape = shared.parse("identifier", "AB-1 CD ", mode: :ruby)
        Parsanol::PARG::Bindings.apply(shared, shared.entry("identifier"), shape)
      end)

      expect(result).to eq(expected)
    end
  end
end
