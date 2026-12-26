# frozen_string_literal: true

require "spec_helper"

# lutaml/lutaml#1927: a worker reaching the XML mapping import path and
# the schema registry generator must not read main-only class state.
module RactorImportResolutionSpecProbe
  class DeferredRun
    include Lutaml::Model::Serialize

    attribute :t, :string

    import_model_attributes :deferred_extra

    xml do
      root "run"
      ordered
      sequence do
        import_model_mappings :deferred_extra
        map_element "t", to: :t
      end
    end
  end

  # Declared after the importer so the import is pending when the
  # importer's mapping snapshot is published.
  class DeferredExtra
    include Lutaml::Model::Serialize

    attribute :b, :string

    xml do
      map_element "b", to: :b
    end
  end

  # Main never uses this model, so its deferred import stays pending in
  # the snapshot a worker reads: the worker gets the contract error
  # instead of a raw Ractor::IsolationError from the import chain.
  class NeverResolvedRun
    include Lutaml::Model::Serialize

    attribute :t, :string

    xml do
      root "nrr"
      ordered
      sequence do
        import_model_mappings :deferred_extra
        map_element "t", to: :t
      end
    end
  end

  # The generated registries register every model by symbol and then run
  # ensure_imports! on each; the deferred imports above resolve through
  # this registration, which comes after every class so NeverResolvedRun's
  # import is pending in its published snapshot.
  Lutaml::Model::GlobalRegister.lookup(Lutaml::Model::Config.default_register)
    .register_model(DeferredExtra, id: :deferred_extra)

  RUN_XML = "<run><b>x</b><t>y</t></run>"

  def self.run_in_main
    parsed = DeferredRun.from_xml(RUN_XML)
    [parsed.b, parsed.t, parsed.to_xml]
  end

  def self.run_in_worker
    parsed = DeferredRun.from_xml(RUN_XML)
    [parsed.b, parsed.t, parsed.to_xml]
  end

  def self.parse_unresolved_in_worker
    NeverResolvedRun.from_xml("<nrr><b>x</b><t>y</t></nrr>").to_xml
  end

  def self.registry_in_worker
    entry = Lutaml::Model::Schema::CompiledOutput::Entry.new("ProbeEntry", nil, :model)
    Lutaml::Model::Schema::RegistryGenerator.generate(
      [entry], module_namespace: "RactorImportResolutionSpecProbe::Generated"
    )
  end
end

def ractor_import_resolution_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

RSpec.describe "import resolution and schema registry generation in a worker Ractor (#1927)" do
  before do
    skip_without_ractor_workers
    # Ruby 3.3 refuses a require by autoload in a worker; the
    # documented warm-up resolves them on the main Ractor (#1866).
    Lutaml.warm_for_ractors!
  end

  it "resolves a deferred XML mapping import the main Ractor resolved first" do
    expected = RactorImportResolutionSpecProbe.run_in_main
    expect(expected.first(2)).to eq(%w[x y])

    answer = ractor_import_resolution_value(Ractor.new do
      RactorImportResolutionSpecProbe.run_in_worker
    end)
    expect(answer).to eq(expected)
  end

  it "refuses, with the contract error, a mapping whose deferred imports
      the main Ractor never resolved" do
    expect do
      ractor_import_resolution_value(Ractor.new do
        RactorImportResolutionSpecProbe.parse_unresolved_in_worker
      end)
    end.to raise_error(Ractor::RemoteError) do |error|
      expect(error.cause).to be_a(Lutaml::Model::Error)
      expect(error.cause.message).to include("NeverResolvedRun", "deferred imports")
    end
  end

  it "generates a schema registry in a worker" do
    source = ractor_import_resolution_value(Ractor.new do
      RactorImportResolutionSpecProbe.registry_in_worker
    end)
    expect(source).to include("autoload :ProbeEntry")
  end
end
