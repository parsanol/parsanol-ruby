# frozen_string_literal: true

# The Rust extension targets the CRuby C API through rb_sys/magnus. On
# engines whose C-extension story cannot build it (TruffleRuby compiles C
# extensions through Sulong and cannot load magnus-produced cdylibs; JRuby
# has no C-extension support), or when the pure-Ruby backend is requested
# explicitly, emit a no-op Makefile so the ruby-platform gem installs
# cleanly. Parsanol::Native already falls back to the pure-Ruby parser at
# runtime (lib/parsanol/native.rb rescues LoadError), so skipping the
# build here is sufficient — see
# https://github.com/parsanol/parsanol-ruby/issues/23
if ENV["PARSANOL_PURE_RUBY"] == "1" || ENV["PARSANOL_NATIVE"] == "0" ||
    RUBY_ENGINE != "ruby"
  # No mkmf yet (and not wanted on engines without a C toolchain): the
  # hand-written no-op Makefile is the whole contract.
  File.write("Makefile", <<~MAKEFILE)
    all:
    install:
    clean:
  MAKEFILE
  warn "parsanol: skipping the Rust extension on #{RUBY_ENGINE} " \
       "(pure-Ruby backend will be used)"
  exit 0
end

require "mkmf"
require "rb_sys/mkmf"

create_rust_makefile("parsanol/parsanol_native") do |r|
  # Create debug builds in dev, release in production
  r.profile = ENV.fetch("RB_SYS_CARGO_PROFILE", :dev).to_sym

  # Persist RubyInstaller's headers into Make's later Cargo subprocess.
  if RUBY_PLATFORM.include?("mingw") && ENV.key?("RI_DEVKIT") && ENV.key?("MSYSTEM_PREFIX")
    sysroot = ENV.fetch("RI_DEVKIT").tr("\\", "/") + ENV.fetch("MSYSTEM_PREFIX")
    r.env["BINDGEN_EXTRA_CLANG_ARGS"] = ENV.fetch("BINDGEN_EXTRA_CLANG_ARGS") do
      "--target=x86_64-pc-windows-gnu --sysroot=#{sysroot} " \
        "-D__AVX512VLFP16INTRIN_H -D__AVX512FP16INTRIN_H"
    end
  end

  # cargo rustc builds dependency cdylibs verbatim, and parsanol ships
  # a cdylib crate-type (the ffi tier). On macOS every dylib in the
  # build resolves ruby symbols from the host process at load time, so
  # every link must tolerate undefined symbols. (extconf runs as a
  # subprocess, so this must be baked into the Makefile — env changes
  # here would not survive it.)
  if RbConfig::CONFIG["host_os"].include?("darwin")
    r.extra_rustflags = %w[-C link-arg=-Wl,-undefined,dynamic_lookup]
  end

  # Ruby 4.1 mswin (parsanol-ruby#794, the rhoella/rhoella#428 fix): the
  # source build on the Windows MSVC Ruby 4.1 takes two seams.
  #
  # 1. rb-sys's bindgen parse: the mswin Windows headers pull clang 20+'s
  #    intrinsics headers (avx512fintrin.h, ...) through <intrin.h>, and
  #    the libclang doing the parse fails on their elementwise-fshr/fshl
  #    calls ("invalid conversion between vector type '__m512i' ... and
  #    integer type 'int'"). The parse needs no intrinsics — shadow
  #    <intrin.h> with an empty shim for the parse only, via bindgen's
  #    BINDGEN_EXTRA_CLANG_ARGS (an absolute forward-slash path: bindgen
  #    shlex-splits the value, and it runs in the rb-sys crate's dir).
  # 2. the link: mswin Ruby 4.1's compiler is clang-cl, and rb-sys
  #    forwards any non-"cl" CC as `-C linker=<cc>`; rustc 1.101 passes
  #    raw MSVC link.exe flags (/NOLOGO, /LIBPATH:...) that clang-cl
  #    rejects ("no such file or directory: '/NOLOGO'"). rb-sys's "cl"
  #    branch is the working mswin route: rustc's own MSVC linker and the
  #    -l libruby flags.
  if RUBY_PLATFORM.include?("mswin")
    shim = File.expand_path("bindgen_shims", __dir__).tr("\\", "/")
    arg = shim.include?(" ") ? "'-I#{shim}'" : "-I#{shim}"
    existing = r.env["BINDGEN_EXTRA_CLANG_ARGS"].to_s
    existing = ENV["BINDGEN_EXTRA_CLANG_ARGS"].to_s if existing.empty?
    r.env["BINDGEN_EXTRA_CLANG_ARGS"] = [existing, arg].reject(&:empty?).join(" ")
    if RbConfig::MAKEFILE_CONFIG["CC"].to_s.start_with?("clang-cl")
      RbConfig::MAKEFILE_CONFIG["CC"] = "cl"
    end
  end

  # Enable stable API compiled fallback for ruby-head and older Ruby versions
  r.use_stable_api_compiled_fallback = true

  # Force install rust toolchain if needed (can also set RB_SYS_FORCE_INSTALL_RUST_TOOLCHAIN=true)
  r.force_install_rust_toolchain = false
end
