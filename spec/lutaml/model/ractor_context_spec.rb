# frozen_string_literal: true

require "spec_helper"

module RactorContextSpecProbe
  class Thing
    include Lutaml::Model::Serialize

    attribute :name, :string

    xml do
      root "thing"
      map_element "name", to: :name
    end
  end

  def self.run(which)
    case which
    when :resolve
      klass = Lutaml::Model::GlobalContext.resolve_type(:thing, :ractor_probe)
      klass.name
    when :parse
      klass = Lutaml::Model::GlobalContext.resolve_type(:thing, :ractor_probe)
      klass.from_xml("<thing><name>worker</name></thing>",
                     register: :ractor_probe).name
    end
  end
end

def ractor_context_result(which)
  ractor = Ractor.new(which) do |operation|
    RactorContextSpecProbe.run(operation)
  end
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

RSpec.describe "Ractor-safe GlobalContext seeding" do
  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
    # Same gate as the other Ractor specs: Ractor::Port is the 4.0
    # Ractor API; Ruby < 4.0 does not support require/autoload inside a
    # non-main Ractor, so the worker's first parse would hit the
    # lazily-loaded XML adapter.
    skip "Ractor::Port is required" unless defined?(Ractor::Port)

    unless Lutaml::Model::GlobalContext.context(:ractor_probe)
      Lutaml::Model::GlobalContext.create_context(
        id: :ractor_probe, fallback_to: [:default],
      )
    end
    context = Lutaml::Model::GlobalContext.context(:ractor_probe)
    context.registry.register(:thing, RactorContextSpecProbe::Thing)
    # Publish the model's global read-only state in the main Ractor: a
    # worker may not modify a class another Ractor created (Ruby 4.1).
    RactorContextSpecProbe::Thing.publish_ractor_state!(:ractor_probe)
  end

  after do
    unless defined?(Ractor) && Ractor.current != Ractor.main
      Lutaml::Model::GlobalContext.unregister_context(:ractor_probe)
    end
  end

  it "resolves a main-defined context and type in a worker Ractor" do
    expect(ractor_context_result(:resolve))
      .to eq("RactorContextSpecProbe::Thing")
  end

  it "deserializes a model through the seeded context in a worker Ractor" do
    expect(ractor_context_result(:parse)).to eq("worker")
  end
end
