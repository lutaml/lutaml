# frozen_string_literal: true

require "spec_helper"

RSpec.describe "XML prolog residue engine selection" do
  let(:serializer) do
    Object.new.extend(Lutaml::Xml::Adapter::XmlSerializer)
  end

  it "prefers Nokogiri in the main context when it loads" do
    skip "nokogiri is not installed" unless serializer.engine_loads?(:nokogiri)

    expect(serializer.prolog_residue_engine(:leptris)).to eq(:nokogiri)
  end

  it "falls back to an engine that loads when Nokogiri does not" do
    only_rexml = Object.new.extend(Lutaml::Xml::Adapter::XmlSerializer)
    def only_rexml.engine_loads?(engine)
      engine == :rexml
    end

    expect(only_rexml.prolog_residue_engine(:leptris)).to eq(:rexml)
  end

  it "returns the caller's fallback when no candidate engine loads" do
    none = Object.new.extend(Lutaml::Xml::Adapter::XmlSerializer)
    def none.engine_loads?(_engine)
      false
    end

    expect(none.prolog_residue_engine(:leptris)).to eq(:leptris)
  end

  it "never selects Nokogiri for prolog residue in a worker Ractor" do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)

    port = defined?(Ractor::Port) ? Ractor::Port.new : nil
    ractor = Ractor.new(port) do |result_port|
      helper = Object.new.extend(Lutaml::Xml::Adapter::XmlSerializer)
      result = helper.prolog_residue_engine(:leptris)
      result_port ? result_port.send(result) : result
    end
    result = if port
               port.receive
             elsif ractor.respond_to?(:value)
               ractor.value
             else
               ractor.take
             end
    expect(result).not_to eq(:nokogiri)
  end
end
