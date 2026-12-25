# frozen_string_literal: true

require "rb_sys/extensiontask"
require "rb_sys/toolchain_info"

# Load gemspec directly if GEMSPEC constant is not defined
gemspec = defined?(GEMSPEC) ? GEMSPEC : Gem::Specification.load("parsanol.gemspec")

RbSys::ExtensionTask.new("parsanol_native", gemspec) do |ext|
  ext.lib_dir = "lib/parsanol"

  # Vendor the pure-portable cdylib into platform gems (TODO.perf/9).
  # Runs inside the rake process at platform-spec finalization: derive
  # the triple from rb_sys's own platform table, build, and declare the
  # file — rake-compiler stages callback-added files from the tree
  # (define_staging_file_tasks). No workflow env or shell splicing.
  ext.cross_compiling do |spec|
    next if spec.platform == Gem::Platform::RUBY

    plat = spec.platform.to_s
    # ruby#710: the glibc Linux platforms are named -linux-gnu; rb_sys's
    # table keeps the bare -linux keys (the -gnu names are aliases), and
    # arm has no alias entry.
    alias_data = RbSys::ToolchainInfo::DATA.values.find { |d| Array(d["aliases"]).include?(plat) }
    data = RbSys::ToolchainInfo::DATA[plat] || alias_data
    triple = if data
               data.fetch("rust-target")
             else
               { "arm-linux-gnu" => "arm-unknown-linux-gnueabihf",
                 "arm-linux-musl" => "arm-unknown-linux-musleabihf" }.fetch(plat)
             end

    sh "cargo", "build", "--release", "-p", "parsanol_cdylib", "--target", triple
    art = Dir["target/#{triple}/release/libparsanol.{so,dylib,dll}",
              "target/#{triple}/release/parsanol.dll"].first
    raise "cdylib artifact not found for #{plat} (#{triple})" unless art

    # rake-compiler derives required_ruby_version from the built Ruby set
    # ("< 4.1.dev" when 4.0 is the newest binary), which refuses every
    # newer Ruby outright: the platform gems blocked the Ruby 4.1 release
    # build (fontist#642). Keep the gemspec's own floor instead — a Ruby
    # past the built binaries runs the ffi cdylib tier (or the Ruby engine).
    spec.required_ruby_version = gemspec.required_ruby_version

    # rake-compiler stages callback-added files FROM the project tree —
    # the source file must exist there when the staging task runs.
    cp art, "lib/parsanol/native/"
    spec.files << "lib/parsanol/native/#{File.basename(art)}"
  end
end
