# frozen_string_literal: true

require "spec_helper"
require "parsanol"
require "parsanol/native"

# parsanol-ruby#809: the bytecode-VM session derivation runs with the
# Ruby GVL released (the ruby#773 mechanism, `without_gvl`), so another
# Thread runs Ruby while a session parse is in flight. A ratio is too
# noisy on shared CI runners, so this pins the mechanism: a busy worker
# Thread sets a flag the moment the GVL is released; while the GVL is
# held it can never run.
VM_SESSION_GVL_WINDOWS =
  /mingw|mswin|windows/.match?(Gem::Platform.local.os) || false

RSpec.describe "the VM session parse releases the GVL (parsanol-ruby#809)",
               if: RUBY_ENGINE == "ruby" && !VM_SESSION_GVL_WINDOWS do
  before do
    Parsanol::Native.available?
    skip "native extension not loaded" unless Parsanol::Native::Parser.extension_loaded?
  end

  # Runs +block+ while a busy worker Thread spins; returns
  # [elapsed_seconds, worker_ran_during_block].
  def gvl_released_during
    stop = false
    ran = false
    worker = Thread.new do
      until stop
        ran = true
        Thread.pass
      end
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    during = ran
    stop = true
    worker.join
    [elapsed, during]
  end

  def session_handle
    parser = Class.new(Parsanol::Parser) do
      rule(:num) { match("[0-9]").repeat(1) }
      root(:num)
    end.new
    json = Parsanol::Native::Parser.serialize_grammar(parser.root)
    handle = Parsanol::Native._vm_session_new(json)
    expect(handle).not_to be_nil
    handle
  end

  it "lets another Thread run Ruby while a cold session parse is in flight" do
    handle = session_handle
    # ~55-100 ms at the VM's ~4 ns/byte for this grammar (gvl_release_spec).
    input = "7" * 16_000_000
    Parsanol::Native._vm_session_parse(handle, input, -1, 0, 0) # warm

    elapsed, during = gvl_released_during do
      Parsanol::Native._vm_session_parse(handle, input, -1, 0, 0)
    end
    if elapsed < 0.03
      skip "the session parse finished in #{(elapsed * 1000).round(1)} ms — too fast to observe"
    end

    expect(during).to be(true)
  ensure
    Parsanol::Native._vm_session_release(handle) if handle
  end

  it "lets another Thread run Ruby while a session edit parse is in flight" do
    handle = session_handle
    input = "7" * 16_000_000
    Parsanol::Native._vm_session_parse(handle, input, -1, 0, 0) # warm: cold parse
    edited = "8#{input[1..]}"

    elapsed, during = gvl_released_during do
      Parsanol::Native._vm_session_parse(handle, edited, 0, 1, 1)
    end
    if elapsed < 0.03
      skip "the session edit finished in #{(elapsed * 1000).round(1)} ms — too fast to observe"
    end

    expect(during).to be(true)
  ensure
    Parsanol::Native._vm_session_release(handle) if handle
  end
end
