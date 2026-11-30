# frozen_string_literal: true

require "spec_helper"

RSpec.describe "lutaml delegates to the canonical runtime" do
  it "resolves Lutaml::Lml from lutaml-model, not from this gem" do
    require "lutaml"
    model = Gem.loaded_specs.fetch("lutaml-model")

    expect(defined?(Lutaml::Lml)).not_to be_nil
    expect(File).not_to exist(
      File.join(Gem.loaded_specs.fetch("lutaml").full_gem_path,
                "lib/lutaml/lml.rb"),
    )
    expect($LOADED_FEATURES.grep(%r{/lutaml/lml\.rb}).first)
      .to start_with(model.full_gem_path)
  end

  it "keeps the runtime floor at the LML subsume release" do
    model = Gem.loaded_specs.fetch("lutaml-model")
    expect(model.version).to be >= Gem::Version.new("0.8.188")
  end
end
