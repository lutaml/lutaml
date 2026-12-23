# frozen_string_literal: true

require "spec_helper"

module RactorWarmSpecProbe
  class Doc
    include Lutaml::Model::Serialize

    attribute :name, :string

    xml do
      element "doc"
      map_element "name", to: :name
    end
  end
end

def ractor_warm_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

RSpec.describe "Lutaml.warm_for_ractors!" do
  it "resolves the serialization autoloads in the main Ractor" do
    Lutaml.warm_for_ractors!
    expect(Lutaml::Model.autoload?(:CompiledRule)).to be_nil
    expect(Lutaml::Xml.autoload?(:Decisions)).to be_nil
    expect(Lutaml::Xml::TransformationSupport.autoload?(:RuleCompiler))
      .to be_nil
  end

  it "leaves no dangling register autoload behind" do
    expect(Lutaml::Model::Register.const_defined?(:ModelTreeImporter, false))
      .to be(false)
    expect(Lutaml::Model::ModelTreeImporter).to be_a(Class)
  end

  it "lets a worker Ractor serialize XML after the warm" do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)

    Lutaml.warm_for_ractors!
    outcome = ractor_warm_value(Ractor.new do
      RactorWarmSpecProbe::Doc.new(name: "worker").to_xml
    end)
    expect(outcome).to include("worker")
  end
end
