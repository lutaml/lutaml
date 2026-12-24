# frozen_string_literal: true

require "spec_helper"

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
      "exe/lutaml-model",
      "ext/lutaml_rs_native/extconf.rb",
      "ext/lutaml_rs_native/fixtures/ruby_portable_interop.json",
    )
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
  end
end
