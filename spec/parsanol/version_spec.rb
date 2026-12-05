# frozen_string_literal: true

require_relative "../spec_helper"

# A runtime version IS the engine version plus a one-character runtime
# revision (engine 1.6.0 -> 1.6.0.0; a runtime-only fix -> 1.6.0.1). The
# engine is the parsanol crate the extension pins in Cargo.lock, and every
# runtime -- this gem, the python package, the npm packages -- versions
# this way. The Release workflow refuses any other shape, and this spec
# makes an engine ride fail CI until the version follows the pin.
RSpec.describe "Parsanol::VERSION" do
  let(:lock) { File.read(File.expand_path("../../Cargo.lock", __dir__)) }
  let(:engine) { lock[/^name = "parsanol"\nversion = "([^"]+)"/, 1] }

  it "is the pinned engine version plus one runtime revision character" do
    expect(engine).not_to be_nil, "Cargo.lock pins no parsanol crate"
    expect(Parsanol::VERSION).to match(/\A\d+\.\d+\.\d+\.[0-9]\z/)
    revision = Parsanol::VERSION.split(".").last
    expect(Parsanol::VERSION.delete_suffix(".#{revision}")).to eq(engine)
  end
end
