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
end
