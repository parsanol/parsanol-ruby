# frozen_string_literal: true

require "parsanol"
require "json"

# parsanol-ruby#648: reject tests with expected failure offset / rule,
# plus optional capture-path assertions in capture/example tests.
RSpec.describe "PARG reject expectations and capture paths" do
  def parse_source(source)
    Parsanol::PARG::Parser.new(source).parse
  end

  def compile_envelope(source)
    Parsanol::PARG::Compiler.compile(parse_source(source)).envelope
  end

  def unchecked_envelope(source)
    Parsanol::PARG::Compiler.compile(parse_source(source), enforce_tests: false).envelope
  end

  def artifact_for(source)
    Parsanol::PARG::Artifact.from_json(JSON.generate(compile_envelope(source)))
  end

  let(:base_source) do
    <<~PARG
      grammar Demo version "1.0.0" {
        word = 1*%x61-7A as w
        pair = left "-" right
        left = word
        right = word
        entry main: pair

        test main {
          accept "abc-d"
          reject "abc-" { offset: 4, rule: "word" }
        }
      }
    PARG
  end

  describe "the reject expectation block" do
    it "parses offset and rule expectations into the test" do
      test = parse_source(base_source).tests.find { |t| t.kind == :reject }
      expect(test.input).to eq("abc-")
      expect(test.expect).to eq(offset: 4, rule: "word")
    end

    it "keeps a bare reject test expectation-free" do
      source = base_source.sub('reject "abc-" { offset: 4, rule: "word" }', 'reject "abc-"')
      test = parse_source(source).tests.find { |t| t.kind == :reject }
      expect(test.expect).to eq({})
    end

    it "rejects unknown reject expectation keys" do
      source = base_source.sub('{ offset: 4, rule: "word" }', "{ position: 4 }")
      expect { parse_source(source) }
        .to raise_error(Parsanol::PARG::ParseError, /reject expectation key/)
    end

    it "rejects a non-integer or negative offset" do
      source = base_source.sub("offset: 4", 'offset: "4"')
      expect { parse_source(source) }.to raise_error(Parsanol::PARG::ParseError, /non-negative integer/)
      negative = base_source.sub("offset: 4", "offset: -1")
      expect { parse_source(negative) }.to raise_error(Parsanol::PARG::ParseError, /non-negative integer/)
    end

    it "rejects a non-string rule expectation" do
      source = base_source.sub('rule: "word"', "rule: 4")
      expect { parse_source(source) }.to raise_error(Parsanol::PARG::ParseError, /rule name string/)
    end
  end

  describe "compile and artifact replay" do
    it "passes a matching offset and rule on compile" do
      expect { compile_envelope(base_source) }.not_to raise_error
    end

    it "fails the build on an offset mismatch, naming expected and actual" do
      source = base_source.sub("offset: 4", "offset: 5")
      expect { compile_envelope(source) }
        .to raise_error(Parsanol::PARG::CompileError,
                        /expected failure offset 5, got 4/)
    end

    it "fails the build on a rule mismatch, naming expected and actual" do
      source = base_source.sub('rule: "word"', 'rule: "pair"')
      expect { compile_envelope(source) }
        .to raise_error(Parsanol::PARG::CompileError,
                        /expected failure in rule "pair", got "word"/)
    end

    it "replays the reject expectations on the artifact in both modes" do
      artifact = artifact_for(base_source)
      expect(artifact.run_tests(mode: :ruby)).to be_empty
      expect(artifact.run_tests(mode: :native)).to be_empty
    end

    it "reports a structured failure for an offset mismatch" do
      envelope = compile_envelope(base_source)
      reject = envelope["tests"].find { |t| t["kind"] == "reject" }
      reject["expect"] = { "offset" => 5, "rule" => "word" }
      envelope["checksum"] = Parsanol::PARG::Compiler.checksum(envelope)
      artifact = Parsanol::PARG::Artifact.new(envelope, nil, nil)
      failure = artifact.run_test_list(envelope["tests"], mode: :native).first
      expect(failure).to be_a(Parsanol::PARG::TestFailure)
      expect(failure.code).to eq("test.reject_offset_mismatch")
      expect(failure.offset).to eq(4)
      expect(failure.rule).to eq("word")
      expect(failure.expected).to eq("offset" => 5, "rule" => "word")
      expect(failure.actual).to eq("offset" => 4, "rule" => "word")
      expect(failure.to_s).to include("expected failure offset 5, got 4")
    end

    it "reports a structured failure for a rule mismatch through native attribution" do
      envelope = compile_envelope(base_source)
      reject = envelope["tests"].find { |t| t["kind"] == "reject" }
      reject["expect"] = { "offset" => 4, "rule" => "pair" }
      envelope["checksum"] = Parsanol::PARG::Compiler.checksum(envelope)
      artifact = Parsanol::PARG::Artifact.new(envelope, nil, nil)
      failure = artifact.run_test_list(envelope["tests"], mode: :native).first
      expect(failure.code).to eq("test.reject_rule_mismatch")
      expect(failure.rule).to eq("word")
      expect(failure.to_s).to include('expected failure in rule "pair", got "word"')
    end

    it "reports reject.accepted with the stable code when a reject test parses" do
      source = base_source.sub('reject "abc-" { offset: 4, rule: "word" }', 'reject "abc-d"')
      envelope = unchecked_envelope(source)
      artifact = Parsanol::PARG::Artifact.new(envelope, nil, nil)
      failure = artifact.run_test_list(envelope["tests"], mode: :ruby).first
      expect(failure.code).to eq("test.reject_accepted")
      expect(failure.to_s).to include("expected the input to be rejected")
    end

    it "records the failure offset on a parse_failed failure" do
      source = base_source.sub('accept "abc-d"', 'accept "abc-"')
      envelope = unchecked_envelope(source)
      artifact = Parsanol::PARG::Artifact.new(envelope, nil, nil)
      failure = artifact.run_test_list(envelope["tests"], mode: :ruby).first
      expect(failure.code).to eq("test.parse_failed")
      expect(failure.offset).to eq(4)
      expect(failure.rule).to eq("word")
    end
  end

  describe "capture-path assertions" do
    let(:nested_capture) do
      <<~PARG
        grammar PathTree version "1.0.0" {
          pairs = 1*((1*DIGIT as number) as pair)
          entry top: pairs

          test {
            accept "123"
            capture "123" { pair.number: "123" }
          }
        }
      PARG
    end

    let(:bound_path) do
      <<~PARG
        grammar PathBound version "1.0.0" {
          word = 1*%x41-5A
          item = word as publisher
          identifier = 1*item
          entry identifier: identifier
          bindings identifier {
            publisher -> items[].publisher (string)
          }

          test {
            accept "AB"
            example "AB" { items[].publisher: "AB" }
          }
        }
      PARG
    end

    it "resolves a dotted path into the raw capture tree" do
      document = parse_source(nested_capture)
      expect(document.tests.last.expect).to eq("pair.number" => "123")
      expect { Parsanol::PARG::Compiler.compile(document) }.not_to raise_error
    end

    it "fails when a raw capture path resolves to a different value" do
      source = nested_capture.sub('pair.number: "123"', 'pair.number: "999"')
      expect { compile_envelope(source) }
        .to raise_error(Parsanol::PARG::CompileError, /expected captures/)
    end

    it "resolves an array path into the bound map for example tests" do
      document = parse_source(bound_path)
      expect(document.tests.last.expect).to eq("items[].publisher" => "AB")
      expect { Parsanol::PARG::Compiler.compile(document) }.not_to raise_error
    end

    it "fails when a bound path resolves to a different value" do
      source = bound_path.sub('items[].publisher: "AB"', 'items[].publisher: "XY"')
      expect { compile_envelope(source) }
        .to raise_error(Parsanol::PARG::CompileError, /expected captures/)
    end

    it "replays path assertions on the artifact in both modes" do
      artifact = artifact_for(nested_capture)
      expect(artifact.run_tests(mode: :ruby)).to be_empty
      expect(artifact.run_tests(mode: :native)).to be_empty
      bound = artifact_for(bound_path)
      expect(bound.run_tests(mode: :ruby)).to be_empty
      expect(bound.run_tests(mode: :native)).to be_empty
    end
  end

  describe "formatter stability with the new expectation syntax" do
    it "is idempotent and preserves reject and path expectations" do
      formatted = Parsanol::PARG::Formatter.format(base_source)
      expect(Parsanol::PARG::Formatter.format(formatted)).to eq(formatted)
      reparsed = parse_source(formatted)
      reject = reparsed.tests.find { |t| t.kind == :reject }
      expect(reject.expect).to eq(offset: 4, rule: "word")

      bound = Parsanol::PARG::Formatter.format(bound_path_for_format)
      expect(Parsanol::PARG::Formatter.format(bound)).to eq(bound)
      example = parse_source(bound).tests.find { |t| t.kind == :example }
      expect(example.expect).to eq("items[].publisher" => "AB")
    end

    def bound_path_for_format
      <<~PARG
        grammar PathBound version "1.0.0" {
          word = 1*%x41-5A
          item = word as publisher
          identifier = 1*item
          entry identifier: identifier
          bindings identifier {
            publisher -> items[].publisher (string)
          }
          test {
            accept "AB"
            example "AB" { items[].publisher: "AB" }
          }
        }
      PARG
    end
  end
end
