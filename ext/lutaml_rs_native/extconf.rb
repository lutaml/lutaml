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

# The extension's feature set when LUTAML_RS_NATIVE_FEATURES is not pinned.
# The crate declares rust-version = "1.85": its default `canon` feature
# (canon-rs) builds on that floor, while `grammar` pulls parsanol, whose
# declared Rust floor is 1.86. Enabling `grammar` only on toolchains that
# meet parsanol's floor keeps a 1.85 install working (KV/graph/registry/
# canon lanes; the Ruby LML lanes stay on the reference path through the
# capability probes) and gives modern toolchains the bundled native LML
# entries. The release workflow pins Rust 1.100.1 and sets the feature list
# explicitly.
def toolchain_supports_grammar?
  output = IO.popen(["rustc", "--version"], "r", err: File::NULL, &:read)
  match = output.to_s.match(/\Arustc\s+(\d+)\.(\d+)/)
  return false unless match

  major = match[1].to_i
  minor = match[2].to_i
  major > 1 || (major == 1 && minor >= 86)
rescue StandardError
  false
end

def native_features_from_toolchain
  toolchain_supports_grammar? ? %w[grammar canon] : %w[canon]
end

def native_features_requested
  if ENV.key?("LUTAML_RS_NATIVE_FEATURES")
    ENV["LUTAML_RS_NATIVE_FEATURES"].split(",").map(&:strip).reject(&:empty?)
  else
    native_features_from_toolchain
  end
end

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
  features = native_features_requested
  config.features = features unless features.empty?
  # TEMP 2166: allow lock update for local path patch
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
