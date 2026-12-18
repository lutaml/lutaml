# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "tmpdir"
require "fileutils"

# Dogfood surface: models generated from LML run a real model's
# round-trip behavior through the generated Ruby source files (not the
# in-process compiler), exercising the XML and key-value lenses on the
# resulting constants.
RSpec.describe "generated models from LML round-trip behavior" do
  let(:lml) do
    <<~LML
      lml "1.0"

      namespace Namespace {
        uri "http://www.niso.org/schemas/ali/1.0/"
        prefix "ali"
      }

      class FreeToRead {
        attribute start_date, Date
        attribute end_date, Date
      }

      class Container {
        attribute free_to_read, FreeToRead { cardinality 0..n }
      }

      mapping xml FreeToRead {
        element "free_to_read"
        namespace Namespace
        map_attribute "start_date" start_date
        map_attribute "end_date" end_date
      }

      mapping xml Container {
        element "ali-container"
        namespace Namespace
        map_element "free_to_read" free_to_read
      }

      mapping key_value FreeToRead {
        map "start_date" start_date
        map "end_date" end_date
      }

      mapping key_value Container {
        map "free_to_read" free_to_read
      }
    LML
  end

  let(:namespace) { "GeneratedAli#{object_id.abs}" }
  let(:output_dir) { Dir.mktmpdir("lml-dogfood") }
  let(:namespace_holder) { stub_const(namespace, Module.new) }
  let(:loaded) { Lutaml::Lml.load(lml) }
  let(:entrypoint) do
    namespace_holder
    Lutaml::Lml.generate_ruby(loaded, namespace: namespace,
                                      out_dir: output_dir).first
  end

  after do
    FileUtils.remove_entry(output_dir) if File.directory?(output_dir)
  end

  def models
    require entrypoint
    namespace_holder
  end

  it "emits module constants with the declared XML namespace and classes" do
    mod = models
    expect(mod::Namespace.uri).to eq("http://www.niso.org/schemas/ali/1.0/")
    expect(mod::Namespace.prefix_default).to eq("ali")
    expect(mod::Container).to be < Lutaml::Model::Serializable
    expect(mod::Container.attributes[:free_to_read]).to be_collection
  end

  it "parses and re-emits a namespaced XML document through the generated classes" do
    content = <<~XML
      <ali-container xmlns="http://www.niso.org/schemas/ali/1.0/">
        <free_to_read start_date="2014-01-01" end_date="2014-12-31"/>
        <free_to_read start_date="2015-02-03"/>
      </ali-container>
    XML
    mod = models
    parsed = mod::Container.from_xml(content)

    expect(parsed.free_to_read.length).to eq(2)
    expect(parsed.free_to_read.first).to be_a(mod::FreeToRead)
    expect(parsed.free_to_read.first.start_date).to eq(Date.new(2014, 1, 1))
    expect(parsed.free_to_read.last.end_date).to be_nil

    expect(parsed.to_xml).to be_xml_equivalent_to(content)
  end

  it "round-trips the generated models through JSON and YAML" do
    mod = models
    instance = mod::Container.new(
      free_to_read: [mod::FreeToRead.new(start_date: Date.new(2020, 1, 2))],
    )

    json = instance.to_json
    expect(mod::Container.from_json(json).free_to_read.first.start_date)
      .to eq(Date.new(2020, 1, 2))

    yaml = instance.to_yaml
    expect(mod::Container.from_yaml(yaml).free_to_read.first.start_date)
      .to eq(Date.new(2020, 1, 2))
  end

  it "matches the in-process compiler's serialization for the same instance" do
    generated = models
    compiled = Lutaml::Lml.compile(lml, namespace: Module.new)

    generated_instance = generated::Container.new(
      free_to_read: [generated::FreeToRead.new(start_date: Date.new(2021, 5, 6))],
    )
    compiled_instance = compiled["Container"].new(
      free_to_read: [compiled["FreeToRead"].new(start_date: Date.new(2021, 5, 6))],
    )

    expect(generated_instance.to_xml).to eq(compiled_instance.to_xml)
    expect(generated_instance.to_json).to eq(compiled_instance.to_json)
  end
end
