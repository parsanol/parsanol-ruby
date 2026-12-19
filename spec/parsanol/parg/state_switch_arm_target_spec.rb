# frozen_string_literal: true

require "spec_helper"

# parsanol-rs#1001: a StateSwitch arm naming a capture-bearing rule resolves
# in every runtime. The serializer emits the resolved target atom ids on the
# wire (arm_targets / default_target) beside the rule names, so the Rust
# artifact runtime no longer depends on the target being Named under its
# rule name (capture-bearing rules are never Named-wrapped).
RSpec.describe "PARG StateSwitch arm targets (#1001)" do
  def compile(src)
    document = Parsanol::PARG::Parser.new(src).parse
    envelope = Parsanol::PARG::Compiler.compile(document).envelope
    [Parsanol::PARG::Artifact.new(envelope, nil, nil), envelope]
  end

  let(:grammar) do
    <<~G
      grammar Sw version "1.0.0" edition "v2" {
        state mode: string
        a = ( "a" ) as tok_a
        picker = switch mode { "x" -> a }
        document = ( set mode = "x" ) picker
        entry main: document
        test main {
          accept "a"
        }
      }
    G
  end

  it "compiles and parses in both modes (the baked-envelope self-test passes)" do
    art, = compile(grammar)
    ruby_shape = art.parse("main", "a", mode: :ruby)
    expect(ruby_shape.dig(:picker, :tok_a).to_s).to eq("a")
    skip "native engine unavailable" unless Parsanol::Native.available?

    native_shape = art.parse("main", "a", mode: :native)
    expect(native_shape.inspect).to eq(ruby_shape.inspect)
  end

  it "emits the resolved target atom ids on the wire" do
    _, envelope = compile(grammar)
    atoms = envelope["entries"]["main"]["grammar"]["atoms"]
    switch = atoms.find { |atom| atom.key?("StateSwitch") }
    expect(switch).not_to be_nil
    payload = switch["StateSwitch"]
    expect(payload["arms"]).to eq("x" => "a")
    expect(payload["arm_targets"]).to be_a(Hash)
    target_id = payload["arm_targets"].fetch("a")
    expect(atoms[target_id]).to have_key("Named")
    expect(atoms[target_id]["Named"]["name"]).to eq("tok_a")
  end

  it "routes a capture-bearing default arm through default_target" do
    art, envelope = compile(<<~G)
      grammar SwD version "1.0.0" edition "v2" {
        state mode: string
        a = ( "b" ) as tok_b
        other = ( "z" ) as tok_z
        picker = switch mode { "x" -> other _ -> a }
        document = ( set mode = "y" ) picker
        entry main: document
      }
    G
    expect(art.parse("main", "b", mode: :ruby).dig(:picker, :tok_b).to_s).to eq("b")
    atoms = envelope["entries"]["main"]["grammar"]["atoms"]
    payload = atoms.find { |atom| atom.key?("StateSwitch") }["StateSwitch"]
    expect(payload["default"]).to eq("a")
    expect(atoms[payload["default_target"]]).to have_key("Named")
  end
end
