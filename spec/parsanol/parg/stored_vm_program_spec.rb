# frozen_string_literal: true

require "parsanol/parg"
require "json"
require "tmpdir"

# parsanol-ruby#783: a sealed artifact baked with vm_program: true
# carries the compiled Ruby-VM program; the :ruby lane runs it when it
# proves to be this release's compilation of the stored grammar.
RSpec.describe "PARG artifact-carried Ruby-VM program (ruby#783)" do
  let(:source) do
    <<~PARG
      grammar StoredVm version "1.0" {
        word = 1*( ALPHA )
        doc = *( word / " " ) as doc
        entry document: doc
      }
    PARG
  end

  def compile(vm_program:)
    document = Parsanol::PARG::Parser.new(source).parse
    Parsanol::PARG::Compiler.compile(document, vm_program: vm_program).envelope
  end

  def artifact(envelope)
    Parsanol::PARG::Artifact.from_json(JSON.generate(envelope))
  end

  def signed(envelope)
    envelope.merge("checksum" => Parsanol::PARG::Compiler.checksum(envelope))
  end

  it "bakes the vm section only on request" do
    expect(compile(vm_program: false)).not_to have_key("vm")

    section = compile(vm_program: true)["vm"]
    expect(section["version"]).to eq(Parsanol::VM::PROGRAM_SECTION_VERSION)
    expect(section["entries"].keys).to eq(["document"])
    expect(section["entries"]["document"].keys)
      .to contain_exactly("grammar_digest", "heavy", "program")
  end

  it "leaves the semantics hash unchanged" do
    expect(compile(vm_program: true)["semantics_hash"])
      .to eq(compile(vm_program: false)["semantics_hash"])
  end

  it "parses identically to the compiled lane on the :ruby mode" do
    plain = artifact(compile(vm_program: false))
    stored = artifact(compile(vm_program: true))

    ["ab cd", "x", "a b c", ""].each do |input|
      expect(stored.parse("document", input, mode: :ruby).inspect)
        .to eq(plain.parse("document", input, mode: :ruby).inspect)
    end
  end

  it "runs the stored program without compiling the grammar" do
    stored = artifact(compile(vm_program: true))
    plain = artifact(compile(vm_program: false))
    allow(stored).to receive(:compiler).and_raise("compiled on the stored path")

    expect(stored.parse("document", "ab cd", mode: :ruby).inspect)
      .to eq(plain.parse("document", "ab cd", mode: :ruby).inspect)
  end

  it "falls back to the atom lane with the same failure on a non-match" do
    stored = artifact(compile(vm_program: true))
    plain = artifact(compile(vm_program: false))

    stored_error = begin
      stored.parse("document", "$$$", mode: :ruby)
      nil
    rescue Parsanol::ParseFailed => e
      e.message
    end
    plain_error = begin
      plain.parse("document", "$$$", mode: :ruby)
      nil
    rescue Parsanol::ParseFailed => e
      e.message
    end

    expect(stored_error).not_to be_nil
    expect(stored_error).to eq(plain_error)
  end

  it "ignores a program another compiler release baked" do
    envelope = compile(vm_program: true)
    envelope["compiler_version"] = "0.0.0-stale"
    stored = artifact(signed(envelope))
    expect(stored).to receive(:compiler).and_call_original

    expect(stored.parse("document", "ab cd", mode: :ruby)[:doc].to_s).to eq("ab cd")
  end

  it "ignores a program whose grammar digest does not match the stored grammar" do
    envelope = compile(vm_program: true)
    envelope["vm"]["entries"]["document"]["grammar_digest"] = "sha256:#{'0' * 64}"
    stored = artifact(signed(envelope))
    expect(stored).to receive(:compiler).and_call_original

    expect(stored.parse("document", "ab cd", mode: :ruby)[:doc].to_s).to eq("ab cd")
  end

  it "ignores a malformed program record" do
    envelope = compile(vm_program: true)
    envelope["vm"]["entries"]["document"]["program"] = [["not-an-op"]]
    stored = artifact(signed(envelope))
    expect(stored).to receive(:compiler).and_call_original

    expect(stored.parse("document", "ab cd", mode: :ruby)[:doc].to_s).to eq("ab cd")
  end

  it "ignores a stored program on a dynamic artifact" do
    envelope = compile(vm_program: true)
    envelope["dynamic"] = true
    stored = artifact(signed(envelope))
    expect(stored).to receive(:compiler).and_call_original

    expect(stored.parse("document", "ab cd", mode: :ruby)[:doc].to_s).to eq("ab cd")
  end

  it "writes the vm section through the --vm-program CLI flag" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "g.parg")
      out = File.join(dir, "g.artifact.json")
      File.write(path, source)
      status = nil
      expect do
        status = Parsanol::PARG::CLI.new(["compile", path, "-o", out, "--vm-program"]).run
      end.to output.to_stdout

      expect(status).to eq(0)
      expect(JSON.parse(File.read(out))).to have_key("vm")
    end
  end
end
