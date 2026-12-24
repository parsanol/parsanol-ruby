# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"

# `require "parsanol/native"` is an entry point of its own: it loads the
# Rust surface without the rest of the library. That only works when the
# file names its own dependencies — it used to reference
# `Parsanol::RactorSupport` in the load-time availability probe at its
# bottom without requiring it, so a consumer that required only
# "parsanol/native" died at load with `NameError: uninitialized constant
# Parsanol::RactorSupport` (#730). The probes run in a fresh process: the
# spec suite itself always has the whole library loaded, which is exactly
# what hid the missing requires.
RSpec.describe 'requiring "parsanol/native" on its own' do
  def standalone(script)
    Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)
  end

  it "loads without the rest of the library" do
    out, status = standalone('require "parsanol/native"; puts "loaded"')

    expect(status).to be_success
    expect(out).to include("loaded")
  end

  it "declares the Ractor support its load-time probe reads" do
    out, status = standalone(<<~RUBY)
      require "parsanol/native"
      puts Parsanol::RactorSupport.main_ractor?
      puts Parsanol::Context.current.class
    RUBY

    expect(status).to be_success
    expect(out).to include("true")
    expect(out).to include("Parsanol::Context")
  end

  it "resolves the availability probe that runs while the file loads" do
    out, status = standalone(<<~RUBY)
      require "parsanol/native"
      print Parsanol::Native.available?.class
    RUBY

    expect(status).to be_success
    expect([TrueClass, FalseClass].map(&:to_s)).to include(out)
  end

  it "exposes the native surface it defines" do
    out, status = standalone(<<~RUBY)
      require "parsanol/native"
      abort "no Native" unless defined?(Parsanol::Native)
      abort "no Parser" unless defined?(Parsanol::Native::Parser)
      abort "no parse" unless Parsanol::Native.respond_to?(:parse)
      abort "no error class" unless defined?(Parsanol::Native::UnsupportedGrammar)
      puts "surface ok"
    RUBY

    expect(status).to be_success
    expect(out).to include("surface ok")
  end

  it "still loads cleanly when the full library follows" do
    out, status = standalone(<<~RUBY)
      require "parsanol/native"
      require "parsanol"
      print Parsanol::Native.available? ? "native" : "pure"
    RUBY

    expect(status).to be_success
    expect(out).to match(/\A(native|pure)\z/)
  end
end
