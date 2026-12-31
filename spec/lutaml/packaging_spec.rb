# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

RSpec.describe "lutaml gem packaging" do
  let(:gemspec) do
    Gem::Specification.load(
      File.expand_path("../../lutaml.gemspec", __dir__),
    )
  end

  it "excludes specs, docs, CI config and benchmarks from the gem" do
    expect(gemspec.files).not_to include(
      a_string_starting_with("spec/"),
      a_string_starting_with("docs/"),
      a_string_starting_with(".github/"),
      a_string_starting_with("benchmark/"),
    )
  end

  it "ships runtime code and the native build fixture deterministically" do
    expect(gemspec.files).to include(
      "lib/lutaml/model.rb",
      "exe/lutaml",
      "exe/lutaml-model",
      "ext/lutaml_rs_native/extconf.rb",
      "ext/lutaml_rs_native/fixtures/ruby_portable_interop.json",
    )
  end

  it "ships the unified lutaml and legacy lutaml-model executables" do
    # lutaml/lutaml#2081 keeps exe/lutaml-model indefinitely as a
    # compatibility shim, alongside the unified lutaml entrypoint.
    expect(gemspec.executables).to include("lutaml", "lutaml-model")
  end

  describe "platform gem naming" do
    let(:gnu_platforms) { %w[x86_64-linux-gnu aarch64-linux-gnu arm-linux-gnu] }

    it "does not let the glibc platform names match a musl runtime" do
      gnu_platforms.each do |platform|
        musl = Gem::Platform.new(platform.sub(/-gnu\z/, "-musl"))
        expect(Gem::Platform.new(platform) === musl).to be(false)
      end
    end

    it "keeps the glibc platform names matching glibc runtimes" do
      gnu_platforms.each do |platform|
        generic = Gem::Platform.new(platform.delete_suffix("-gnu"))
        expect(Gem::Platform.new(platform) === generic).to be(true)
      end
    end

    it "lists the gnu platform names in the Rakefile and the release verifier" do
      root = File.expand_path("../..", __dir__)
      rake = File.read(File.join(root, "Rakefile"))
      expect(rake[/NATIVE_PLATFORMS = %w\[([^\]]*)\]/, 1].split)
        .to include(*gnu_platforms)
      verifier = File.read(
        File.join(root, ".github/scripts/verify_platform_artifacts.rb"),
      )
      expect(verifier[/EXPECTED_PLATFORMS = %w\[([^\]]*)\]/, 1].split)
        .to include(*gnu_platforms)
    end

    it "verifies every published platform plus the source gem after release" do
      root = File.expand_path("../..", __dir__)
      artifact_platforms = File.read(
        File.join(root, ".github/scripts/verify_platform_artifacts.rb"),
      )[/EXPECTED_PLATFORMS = %w\[([^\]]*)\]/, 1].split
      published_platforms = File.read(
        File.join(root, ".github/scripts/verify_published_gems.rb"),
      )[/EXPECTED_PLATFORMS = %w\[([^\]]*)\]/, 1].split
      expect(published_platforms).to eq(artifact_platforms + ["ruby"])
    end
  end

  describe "native crate Cargo manifest" do
    let(:crate_dir) { File.expand_path("../../ext/lutaml_rs_native", __dir__) }
    let(:manifest_path) { File.join(crate_dir, "Cargo.toml") }

    it "declares the crate its own Cargo workspace root" do
      # Cargo walks parent directories looking for a `[workspace]` root, so a
      # source-gem build under a consumer Cargo workspace tree (e.g. the
      # consumer's own repo root) fails with "current package believes it's in
      # a workspace when it's not" (lutaml#1954).
      expect(File.read(manifest_path)).to match(/^\[workspace\]\s*$/)
    end

    it "stays out of an ancestor Cargo workspace when built from source" do
      cargo = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
        .map { |dir| File.join(dir, "cargo") }
        .find { |bin| File.executable?(bin) }
      skip "cargo is not on PATH" unless cargo

      Dir.mktmpdir do |dir|
        # A consumer repo whose root manifest is a workspace, with the gem
        # installed beneath it -- the layout bundler produces under
        # `vendor/bundle`.
        FileUtils.mkdir_p(File.join(dir, "crate-a/src"))
        File.write(File.join(dir, "Cargo.toml"), <<~WORKSPACE)
          [workspace]
          members = ["crate-a"]
        WORKSPACE
        File.write(File.join(dir, "crate-a/Cargo.toml"), <<~CRATE)
          [package]
          name = "crate-a"
          version = "0.1.0"
          edition = "2021"
        CRATE
        File.write(File.join(dir, "crate-a/src/lib.rs"), "pub fn a() {}\n")

        crate = File.join(dir, "vendor/bundle/ruby/#{RUBY_VERSION}/gems",
                          "lutaml-0.12.48/ext/lutaml_rs_native")
        FileUtils.mkdir_p(File.dirname(crate))
        FileUtils.cp_r(crate_dir, crate)

        metadata, stderr, status =
          Open3.capture3(cargo, "metadata", "--no-deps", "--offline",
                         "--format-version", "1", chdir: crate)
        expect(stderr).to be_empty
        expect(status).to be_success
        expect(JSON.parse(metadata).fetch("workspace_root"))
          .to eq(File.realpath(crate))
      end
    end
  end
end
