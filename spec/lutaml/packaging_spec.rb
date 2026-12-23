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
end
