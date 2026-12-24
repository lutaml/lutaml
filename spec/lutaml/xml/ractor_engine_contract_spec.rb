# frozen_string_literal: true

require "spec_helper"

module RactorEngineContractSpecProbe
  class Doc
    include Lutaml::Model::Serialize

    attribute :name, :string

    xml do
      element "doc"
      map_element "name", to: :name
    end
  end
end

def ractor_engine_contract_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

def ractor_engine_available?(engine)
  Moxml::Adapter.load(engine)
  true
rescue LoadError
  false
end

# The nokogiri XML engine is flagged Ractor-unsafe by its gem
# (Nokogiri::XML::Document.new), so a worker that resolves it must
# fail fast with the contract error instead of a raw
# Ractor::UnsafeError from inside moxml (lutaml/lutaml#1906).
RSpec.describe "the XML engine contract in a non-main Ractor" do
  before do
    skip_without_ractor_workers
    # Ruby 3.3 refuses a require by autoload in a worker; the
    # documented warm-up resolves them on the main Ractor (#1866).
    Lutaml.warm_for_ractors!
  end

  it "raises the contract error when a worker serializes XML on the nokogiri engine" do
    skip "nokogiri engine is not installed" unless
      ractor_engine_available?(:nokogiri)

    Lutaml::Model::Config.xml_adapter_type = :nokogiri

    error = ractor_engine_contract_value(Ractor.new do
      RactorEngineContractSpecProbe::Doc.new(name: "worker").to_xml
    rescue StandardError => e
      [e.class.name, e.message]
    end)

    expect(error&.first).to eq("Lutaml::Xml::Error::XmlConfigurationError")
    expect(error&.last).to include(":nokogiri", "non-main Ractor",
                                   "leptris")
  end

  it "raises the contract error when a worker parses XML on the nokogiri engine" do
    skip "nokogiri engine is not installed" unless
      ractor_engine_available?(:nokogiri)

    Lutaml::Model::Config.xml_adapter_type = :nokogiri

    error = ractor_engine_contract_value(Ractor.new do
      RactorEngineContractSpecProbe::Doc.from_xml("<doc><name>w</name></doc>")
    rescue StandardError => e
      [e.class.name, e.message]
    end)

    expect(error&.first).to eq("Lutaml::Xml::Error::XmlConfigurationError")
  end

  it "keeps the leptris engine usable in a worker" do
    # Ruby 3.3 refuses autoload requires in workers (#1866) and the
    # worker XML path still resolves one; the warm only reaches the
    # first autoload layers.
    skip "Ruby 3.3 cannot resolve the worker XML autoloads" if
      RUBY_VERSION < "3.4"
    skip "leptris engine is not installed" unless
      ractor_engine_available?(:leptris)

    Lutaml::Model::Config.xml_adapter_type = :leptris

    xml = ractor_engine_contract_value(Ractor.new do
      RactorEngineContractSpecProbe::Doc.new(name: "worker").to_xml
    end)

    expect(xml).to include("<name>worker</name>")
  end
end
