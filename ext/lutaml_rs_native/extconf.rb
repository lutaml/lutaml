# frozen_string_literal: true

# The Rust extension (rb_sys/magnus) provides the native KV lane and
# Lutaml::Native APIs. On engines without C extensions, or when no Rust
# toolchain is available, install a no-op Makefile so the base lutaml gem
# still installs and uses the pure-Ruby lane.
def write_noop_makefile!(reason)
  File.write("Makefile", <<~MAKEFILE)
    all:
    install:
    clean:
  MAKEFILE
  warn "lutaml: skipping the Rust extension (#{reason}) " \
       "(pure-Ruby lane will be used)"
  exit 0
end

write_noop_makefile!("LUTAML_PURE_RUBY=1") if ENV["LUTAML_PURE_RUBY"] == "1"
write_noop_makefile!(RUBY_ENGINE) if RUBY_ENGINE != "ruby"

require "mkmf"

unless ENV["LUTAML_NATIVE"] == "1" || find_executable("cargo")
  write_noop_makefile!("no cargo on PATH")
end

require "rb_sys/mkmf"

# RubyInstaller Rubies (mingw) need the Rust target matching the Ruby
# platform: rustup's default host toolchain on Windows is MSVC, whose
# linker cannot consume the mingw Ruby import libs (LNK1181 pthread.lib).
# Derive the target from RUBY_PLATFORM when the caller has not chosen one
# (oxidize-rb's setup-ruby-and-rust does).
if RUBY_PLATFORM.include?("mingw") &&
    ENV["CARGO_BUILD_TARGET"].to_s.empty? && ENV["RUST_TARGET"].to_s.empty?
  ENV["RUST_TARGET"] =
    if RUBY_PLATFORM.include?("arm") || RUBY_PLATFORM.include?("aarch")
      "aarch64-pc-windows-gnullvm"
    else
      "x86_64-pc-windows-gnu"
    end
end

create_rust_makefile("lutaml_rs/lutaml_rs_native") do |config|
  features = ENV.fetch("LUTAML_RS_NATIVE_FEATURES", "")
                .split(",").map(&:strip).reject(&:empty?)
  config.features = features unless features.empty?
  config.extra_cargo_args = ["--locked"]
  if RbConfig::CONFIG["host_os"].include?("darwin")
    config.extra_rustflags = ["-C", "link-arg=-Wl,-undefined,dynamic_lookup"]
  end
  config.use_stable_api_compiled_fallback = true
  config.force_install_rust_toolchain = false

  # Ruby 4.1 mswin (lutaml/lutaml#2028): the source build on the Windows
  # MSVC Ruby 4.1 takes two seams.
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
    existing = ENV["BINDGEN_EXTRA_CLANG_ARGS"].to_s
    config.env["BINDGEN_EXTRA_CLANG_ARGS"] =
      [existing, arg].reject(&:empty?).join(" ")
    if RbConfig::MAKEFILE_CONFIG["CC"].to_s.start_with?("clang-cl")
      RbConfig::MAKEFILE_CONFIG["CC"] = "cl"
    end
  end
end
