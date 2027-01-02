# frozen_string_literal: true

require "spec_helper"

RSpec.describe "XML prolog residue engine selection" do
  let(:serializer) do
    Object.new.extend(Lutaml::Xml::Adapter::XmlSerializer)
  end

  it "lists REXML and never Nokogiri as a prolog residue engine" do
    serializer_module = Lutaml::Xml::Adapter::XmlSerializer

    expect(serializer_module::PROLOG_RESIDUE_ENGINES).to eq([:rexml])
    expect(serializer_module::WORKER_PROLOG_RESIDUE_ENGINES).to eq([:rexml])
  end

  it "prefers REXML in the main context when it loads" do
    skip "rexml is not installed" unless serializer.engine_loads?(:rexml)

    expect(serializer.prolog_residue_engine(:leptris)).to eq(:rexml)
  end

  it "probes only candidate engines and never Nokogiri" do
    probed = []
    helper = Object.new.extend(Lutaml::Xml::Adapter::XmlSerializer)
    helper.define_singleton_method(:engine_loads?) do |engine|
      probed << engine
      true
    end

    expect(helper.prolog_residue_engine(:leptris)).to eq(:rexml)
    expect(probed).to eq([:rexml])
  end

  it "returns the caller's fallback when REXML does not load" do
    none = Object.new.extend(Lutaml::Xml::Adapter::XmlSerializer)
    none.define_singleton_method(:engine_loads?) { |_engine| false }

    expect(none.prolog_residue_engine(:leptris)).to eq(:leptris)
  end

  it "does not select Nokogiri when only Nokogiri loads" do
    nokogiri_only = Object.new.extend(Lutaml::Xml::Adapter::XmlSerializer)
    nokogiri_only.define_singleton_method(:engine_loads?) do |engine|
      engine == :nokogiri
    end

    expect(nokogiri_only.prolog_residue_engine(:leptris)).to eq(:leptris)
  end

  it "never selects Nokogiri for prolog residue in a worker Ractor" do
    skip_without_ractor_workers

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
    expect(result).to eq(:rexml).or eq(:leptris)
  end
end
