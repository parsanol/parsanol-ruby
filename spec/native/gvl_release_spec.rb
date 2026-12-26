# frozen_string_literal: true

require "spec_helper"
require "parsanol"
require "parsanol/native"

# ruby#773: the native parse releases the Ruby GVL
# (rb_thread_call_without_gvl) around the Rust derivation, so another
# Thread can run Ruby while a parse is in flight — Thread and Ractor
# workers parse in parallel instead of serializing (the throughput
# numbers live in the engine's receipt, 2026-12-26-ruby-gvl-release.md;
# a ratio is too noisy to pin on shared CI runners, this spec pins the
# mechanism).
GVL_WINDOWS = /mingw|mswin|windows/.match?(Gem::Platform.local.os) || false

RSpec.describe "the native parse releases the GVL (ruby#773)",
               if: RUBY_ENGINE == "ruby" && !GVL_WINDOWS do
  before { Parsanol::Native.available? }

  it "lets another Thread run Ruby while a long native parse is in flight" do
    parser = Class.new(Parsanol::Parser) do
      rule(:num) { match("[0-9]").repeat(1) }
      root(:num)
    end.new
    handle = Parsanol::Native::Parser.grammar_handle(parser.root)
    # ~55-100 ms at the VM's ~4 ns/byte for this grammar.
    input = "7" * 16_000_000
    Parsanol::Native._parse_handle(handle, input) # warm: no first-call work in the window

    # A busy worker needs no timer thread: the moment the GVL is released
    # it runs and sets the flag; while the GVL is held it can never run.
    stop = false
    ran = false
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    worker = Thread.new do
      until stop
        ran = true
        Thread.pass
      end
    end
    Parsanol::Native._parse_handle(handle, input)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    during = ran
    stop = true
    worker.join
    if elapsed < 0.03
      skip "the parse finished in #{(elapsed * 1000).round(1)} ms — too fast to observe"
    end

    expect(during).to be(true)
  end
end
