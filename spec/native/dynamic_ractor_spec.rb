# frozen_string_literal: true

require "spec_helper"
require "parsanol"
require "parsanol/native"

# The dynamic-callback registry is MAIN-RACTOR STATE: the Ruby-side table
# and the Mutex that guards it are not shareable, so a non-main Ractor can
# neither register a callback nor read, change or clear the registry.
# `register` has always refused with `UnsupportedGrammar`; the other four
# APIs reached for `@mutex` first and died with a raw
# `Ractor::IsolationError` ("@mutex from Parsanol::Native::Dynamic") after
# possibly already having mutated the Rust-side registry (#731). They all
# answer with the same explicit error now, before any FFI call.
RSpec.describe "Parsanol::Native::Dynamic across Ractors",
               if: RUBY_ENGINE == "ruby" && defined?(Ractor) &&
                 !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
  def ractor_result(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  # Runs one Dynamic API inside a worker and reports how it answered:
  # [:ok, returned_value] or [error_class_name, message]. A raw
  # Ractor::IsolationError comes back as its own class name, so the
  # assertions below distinguish the clear error from the raw one.
  def worker_outcome(api)
    ractor_result(Ractor.new(api) do |name|
      value =
        case name
        when :register then Parsanol::Native::Dynamic.register(->(_ctx) {})
        when :registered? then Parsanol::Native::Dynamic.registered?(1_000_000)
        when :unregister then Parsanol::Native::Dynamic.unregister(1_000_000)
        when :description then Parsanol::Native::Dynamic.description(1_000_000)
        when :clear then Parsanol::Native::Dynamic.clear
        else raise "unknown probe #{name}"
        end

      [:ok, value]
    rescue StandardError => e
      [e.class.name, e.message]
    end)
  end

  # Resolve the autoloads and the extension on the main Ractor first: a
  # cold Ractor cannot load on Ruby < 3.4 (spec/native/ractor_spec.rb).
  before do
    Parsanol::Native.available?
    Parsanol::Native::Dynamic
  end

  %i[register registered? unregister description clear].each do |api|
    it "refuses #{api} with UnsupportedGrammar, not a raw Ractor error" do
      error_class, message = worker_outcome(api)

      expect(error_class).to eq("Parsanol::Native::UnsupportedGrammar")
      expect(message).to include("non-main Ractors")
    end
  end

  it "leaves the registry untouched when a worker is refused" do
    skip "native extension not loaded" unless Parsanol::Native::Parser.extension_loaded?

    id = Parsanol::Native::Dynamic.register(->(_ctx) {}, description: "worker guard spec")
    error_class, = worker_outcome(:unregister)

    expect(error_class).to eq("Parsanol::Native::UnsupportedGrammar")
    expect(Parsanol::Native::Dynamic.registered?(id)).to be(true)
  ensure
    Parsanol::Native::Dynamic.unregister(id) if id
  end

  it "keeps the whole registry API working on the main Ractor" do
    skip "native extension not loaded" unless Parsanol::Native::Parser.extension_loaded?

    id = Parsanol::Native::Dynamic.register(->(_ctx) {}, description: "main ractor spec")

    expect(Parsanol::Native::Dynamic.registered?(id)).to be(true)
    expect(Parsanol::Native::Dynamic.description(id)).to eq("main ractor spec")

    Parsanol::Native::Dynamic.unregister(id)
    expect(Parsanol::Native::Dynamic.registered?(id)).to be(false)
    expect(Parsanol::Native::Dynamic.description(id)).to be_nil
  end
end
