# frozen_string_literal: true

require "spec_helper"
require "parsanol"
require "open3"
require "rbconfig"
require "tmpdir"

# parsanol-ruby#727 / #729: a COLD worker.
#
# Ruby < 3.4 cannot autoload or require inside a non-main Ractor
# (Ractor::UnsafeError), and on every Ruby `require` through RubyGems
# raises there (IsolationError: the activation monitor is not shareable)
# — so a worker that has to load anything dies, or silently skips the
# compiled-VM fast path (`Atoms::Base#parse` takes the VM only when it is
# already loaded). `Parsanol.prepare_ractors!` resolves the autoloads, the
# default gems the parse path reaches and the native extension on the
# MAIN Ractor, before any worker starts.
#
# Every example runs in a fresh process: the suite's own warm-up (and any
# earlier example) would hide the cold state.
RSpec.describe "Parsanol.prepare_ractors!",
               if: RUBY_ENGINE == "ruby" && defined?(Ractor) &&
                 !/mingw|mswin|windows/.match?(Gem::Platform.local.os) do
  let(:lib) { File.expand_path("../../lib", __dir__) }

  # Runs inside the worker: define the parser there (the rule DSL binds
  # its Procs to the creating Ractor), parse once through the Ruby
  # engine (the compiled-VM path) and once through the default engine,
  # and report both lengths.
  let(:worker_probe) do
    <<~'RUBY'
      ractor = Ractor.new do
        parser = Class.new(Parsanol::Parser) do
          rule(:line) { str("x") >> match("[0-9]").repeat(1) >> str("\n") }
          rule(:doc) { line.repeat(1) }
          root(:doc)
        end
        input = "x1\n" * 20
        [parser.new.parse(input, mode: :ruby).to_s.length,
         parser.new.parse(input).to_s.length]
      end
      ruby_len, native_len = ractor.respond_to?(:value) ? ractor.value : ractor.take
      puts "LENGTHS=#{ruby_len},#{native_len}"
    RUBY
  end

  def run_script(script, env = {})
    Open3.capture2e({ "PARSANOL_SPEC_LIB" => lib }.merge(env), RbConfig.ruby, "-e", script)
  end

  it "lets a cold worker parse and take the VM fast path" do
    probe_path = File.join(Dir.mktmpdir, "vm-probe")
    script = <<~'RUBY'
      $LOAD_PATH.unshift(ENV.fetch("PARSANOL_SPEC_LIB"))
      require "parsanol"

      vm_was_pending = !Parsanol.autoload?(:VM).nil?
      prepared = Parsanol.prepare_ractors!
      vm_now_pending = !Parsanol.autoload?(:VM).nil?
      puts "PREPARED=#{prepared}"
      puts "VM_PENDING=#{vm_was_pending},#{vm_now_pending}"

      VM_PROBE_FILE = ENV.fetch("PARSANOL_VM_PROBE").freeze
      module VMProbe
        def run_for(atom, program, source, consume_all)
          File.open(VM_PROBE_FILE, "a") { |f| f.puts "vm" }
          super
        end
      end
      Parsanol::VM.singleton_class.prepend(VMProbe)
    RUBY
    script += worker_probe
    script += <<~'RUBY'
      puts "VM_PROBE=#{File.file?(VM_PROBE_FILE) ? File.read(VM_PROBE_FILE).strip : 'none'}"
    RUBY

    out, status = run_script(script, "PARSANOL_VM_PROBE" => probe_path)

    expect(status).to be_success
    expect(out).to include("PREPARED=true")
    # The VM was not loaded before the prewarm and is loaded after it.
    expect(out).to include("VM_PENDING=true,false")
    # Both engines parsed in the cold worker.
    expect(out).to include("LENGTHS=60,60")
    # The worker took the compiled-VM fast path — it could not load the
    # VM itself.
    expect(out).to include("VM_PROBE=vm")
  end

  it "leaves the VM skipped in a cold worker without the prewarm",
     if: Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.4") do
    script = <<~'RUBY'
      $LOAD_PATH.unshift(ENV.fetch("PARSANOL_SPEC_LIB"))
      require "parsanol"
      puts "VM_PENDING=#{!Parsanol.autoload?(:VM).nil?}"
    RUBY
    script += worker_probe
    script += <<~'RUBY'
      puts "VM_PENDING_AFTER=#{!Parsanol.autoload?(:VM).nil?}"
    RUBY

    out, status = run_script(script)

    expect(status).to be_success
    expect(out).to include("LENGTHS=60,60")
    # No prewarm: the worker parsed through the interpreter and never
    # loaded the VM — the #729 symptom. On Ruby < 3.4 the worker raises
    # there instead, which is #727.
    expect(out).to include("VM_PENDING_AFTER=true")
  end

  it "returns false when called from a non-main Ractor" do
    script = <<~'RUBY'
      $LOAD_PATH.unshift(ENV.fetch("PARSANOL_SPEC_LIB"))
      require "parsanol"
      ractor = Ractor.new { Parsanol.prepare_ractors! }
      puts "RESULT=#{ractor.respond_to?(:value) ? ractor.value : ractor.take}"
    RUBY

    out, status = run_script(script)

    expect(status).to be_success
    expect(out).to include("RESULT=false")
  end

  it "is idempotent and leaves the VM loaded" do
    script = <<~'RUBY'
      $LOAD_PATH.unshift(ENV.fetch("PARSANOL_SPEC_LIB"))
      require "parsanol"
      first = Parsanol.prepare_ractors!
      second = Parsanol.prepare_ractors!
      puts "RESULT=#{first},#{second},#{Parsanol.autoload?(:VM).nil?}"
    RUBY

    out, status = run_script(script)

    expect(status).to be_success
    expect(out).to include("RESULT=true,true,true")
  end
end
