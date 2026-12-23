# frozen_string_literal: true

require "spec_helper"

module RactorSerializationSpecProbe
  class Address
    include Lutaml::Model::Serialize

    attribute :city, :string

    xml do
      root "address"
      map_element "city", to: :city
    end

    key_value do
      map "city", to: :city
    end
  end

  class Person
    include Lutaml::Model::Serialize

    attribute :name, :string
    attribute :age, :integer
    attribute :tags, :string, collection: true
    attribute :address, Address

    xml do
      root "person"
      map_element "name", to: :name
      map_element "age", to: :age
      map_element "tag", to: :tags
      map_element "address", to: :address
    end

    key_value do
      map "name", to: :name
      map "age", to: :age
      map "tags", to: :tags
      map "address", to: :address
    end
  end

  class SequencedChoice
    include Lutaml::Model::Serialize

    attribute :a, :string
    attribute :b, :string
    attribute :c, :string

    xml do
      root "cs"
      sequence do
        map_element "a", to: :a
        choice(min: 1, max: 1) do
          map_element "b", to: :b
          map_element "c", to: :c
        end
      end
    end

    key_value do
      map "a", to: :a
      map "b", to: :b
      map "c", to: :c
    end
  end

  class Carrier
    include Lutaml::Model::Serialize

    attribute :name, :string
    attribute :choice, SequencedChoice

    xml do
      root "carrier"
      map_element "name", to: :name
      map_element "choice", to: :choice
    end

    key_value do
      map "name", to: :name
      map "choice", to: :choice
    end
  end

  class ForwardParent
    include Lutaml::Model::Serialize

    attribute :child, "RactorSerializationSpecProbe::ForwardChild"

    key_value do
      map "child", to: :child
    end
  end

  class ForwardChild
    include Lutaml::Model::Serialize

    attribute :name, :string

    key_value do
      map "name", to: :name
    end
  end

  class DocNamespace < Lutaml::Xml::Namespace
    uri "http://example.com/ns/doc"
    prefix_default "d"
  end

  class NamespacedPerson
    include Lutaml::Model::Serialize

    attribute :name, :string

    xml do
      root "person"
      namespace DocNamespace
      map_element "name", to: :name
    end
  end

  def self.person
    Person.new(
      name: "Ada",
      age: 36,
      tags: %w[math engines],
      address: Address.new(city: "London"),
    )
  end

  def self.run(which)
    case which
    when :serialize_xml
      person.to_xml
    when :roundtrip_xml
      source = "<person><name>Ada</name><age>36</age>" \
               "<tag>math</tag><tag>engines</tag>" \
               "<address><city>London</city></address></person>"
      p = Person.from_xml(source)
      [p.name, p.age, p.tags, p.address.city]
    when :serialize_json
      person.to_json
    when :roundtrip_json
      source = '{"name":"Ada","age":36,"tags":["math","engines"],' \
               '"address":{"city":"London"}}'
      p = Person.from_json(source)
      [p.name, p.age, p.tags, p.address.city]
    when :serialize_yaml
      person.to_yaml
    when :roundtrip_yaml
      source = "---\nname: Ada\nage: 36\ntags:\n- math\n- engines\n" \
               "address:\n  city: London\n"
      p = Person.from_yaml(source)
      [p.name, p.age, p.tags, p.address.city]
    when :roundtrip_toml
      source = "name = 'Ada'\nage = 36\n" \
               "tags = ['math', 'engines']\n[address]\ncity = 'London'\n"
      p = Person.from_toml(source)
      [p.name, p.age, p.tags, p.address.city]
    when :serialize_hash
      person.to_hash
    when :roundtrip_hash
      source = {
        "name" => "Ada",
        "age" => 36,
        "tags" => %w[math engines],
        "address" => { "city" => "London" },
      }
      p = Person.from_hash(source)
      [p.name, p.age, p.tags, p.address.city]
    when :xsd_schema
      Lutaml::Xml::Schema::XsdSchema.generate(Person)
    when :relaxng_schema
      Lutaml::Xml::Schema::RelaxngSchema.generate(Person)
    when :adapter_for
      adapter = Lutaml::Model::Config.adapter_for(:json)
      [adapter.is_a?(Class), adapter.name]
    when :forward_reference
      parent = ForwardParent.from_json('{"child":{"name":"Grace"}}')
      [parent.child.class.name, parent.child.name]
    when :sequence_choice
      source = Carrier.new(
        name: "n",
        choice: SequencedChoice.new(a: "1", b: "2"),
      ).to_xml
      parsed_xml = Carrier.from_xml(source)
      parsed_json = Carrier.from_json(
        '{"name":"n","choice":{"a":"1","c":"3"}}',
      )
      [parsed_xml.name, parsed_xml.choice.a, parsed_xml.choice.b,
       parsed_json.choice.a, parsed_json.choice.c]
    when :multi_format
      instance = person
      xml = Person.from_xml(instance.to_xml)
      json = Person.from_json(instance.to_json)
      yaml = Person.from_yaml(instance.to_yaml)
      hash = Person.from_hash(instance.to_hash)
      [xml.name, json.name, yaml.name, hash.name]
    when :namespaced_xml
      source = '<d:person xmlns:d="http://example.com/ns/doc">' \
               "<d:name>Ada</d:name></d:person>"
      doc = NamespacedPerson.from_xml(source)
      [doc.name, doc.to_xml]
    end
  end
end

def ractor_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

def ractor_serialization_worker(which)
  Ractor.new(which) do |method_name|
    RactorSerializationSpecProbe.run(method_name)
  end
end

def ractor_serialization_result(which)
  ractor_value(ractor_serialization_worker(which))
end

RSpec.describe "Ractor-safe serialization and schema generation" do
  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
    # Publish the probe models' global read-only state in the main
    # Ractor: a worker may not modify a class another Ractor created
    # (Ruby 4.1 raises Ractor::IsolationError).
    [
      RactorSerializationSpecProbe::Address,
      RactorSerializationSpecProbe::Person,
      RactorSerializationSpecProbe::SequencedChoice,
      RactorSerializationSpecProbe::Carrier,
      RactorSerializationSpecProbe::ForwardParent,
      RactorSerializationSpecProbe::ForwardChild,
      RactorSerializationSpecProbe::NamespacedPerson,
    ].each(&:publish_ractor_state!)
    # The XML adapter is global read-only content too: load it in the
    # main Ractor, because Ruby < 4.0 cannot require it in a worker.
    Lutaml::Model::Config.adapter_for(:xml)
  end

  around do |example|
    previous_adapter_type = Lutaml::Model::Config.json_adapter_type
    previous_fast_path = Lutaml::Model::Config.instance.xml_plan_fast_path
    previous_default_register = Lutaml::Model::Config.instance.default_register
    example.run
  ensure
    Lutaml::Model::Config.json_adapter_type = previous_adapter_type
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous_fast_path
    Lutaml::Model::Config.instance.default_register = previous_default_register
  end

  it "serializes a model in a Ractor" do
    xml = ractor_serialization_result(:serialize_xml)
    expect(xml).to include("<person>", "<name>Ada</name>",
                           "<address>", "<city>London</city>")

    json = ractor_serialization_result(:serialize_json)
    expect(JSON.parse(json)).to include(
      "name" => "Ada",
      "age" => 36,
      "tags" => %w[math engines],
      "address" => { "city" => "London" },
    )

    yaml = ractor_serialization_result(:serialize_yaml)
    expect(yaml).to include("name: Ada", "age: 36", "city: London")

    expect(ractor_serialization_result(:serialize_hash)).to eq(
      "name" => "Ada",
      "age" => 36,
      "tags" => %w[math engines],
      "address" => { "city" => "London" },
    )
  end

  it "deserializes XML, JSON, YAML, TOML and Hash in a Ractor" do
    expected = ["Ada", 36, %w[math engines], "London"]
    %i[roundtrip_xml roundtrip_json roundtrip_yaml roundtrip_toml
       roundtrip_hash].each do |operation|
      expect(ractor_serialization_result(operation)).to eq(expected)
    end
  end

  it "round-trips several formats in the same worker Ractor" do
    expect(ractor_serialization_result(:multi_format)).to eq(
      %w[Ada Ada Ada Ada],
    )
  end

  it "generates XSD and RELAX NG schemas in a Ractor" do
    xsd = ractor_serialization_result(:xsd_schema)
    expect(xsd).to include('<xs:element name="person">',
                           '<xs:element name="name"')
    expect(xsd).to include('<xs:element name="address"')

    relaxng = ractor_serialization_result(:relaxng_schema)
    expect(relaxng).to include("<grammar",
                               '<define name="RactorSerializationSpecProbe::Person">',
                               '<element name="name"')
  end

  it "resolves adapters and forward-reference types in a Ractor" do
    adapter = ractor_serialization_result(:adapter_for)
    expect(adapter.first).to be(true)
    expect(adapter.last).to end_with("Adapter")

    expect(ractor_serialization_result(:forward_reference)).to eq(
      ["RactorSerializationSpecProbe::ForwardChild", "Grace"],
    )
  end

  it "round-trips sequence/choice mappings in a Ractor" do
    expect(ractor_serialization_result(:sequence_choice)).to eq(
      ["n", "1", "2", "1", "3"],
    )
  end

  it "round-trips a namespaced XML model in a Ractor" do
    name, xml = ractor_serialization_result(:namespaced_xml)
    expect(name).to eq("Ada")
    expect(xml).to include(
      'xmlns:d="http://example.com/ns/doc"', "<d:name>Ada</d:name>"
    )
  end

  it "falls back to the standard JSON/YAML adapters in a Ractor when
      the yeptris adapter was resolved in the main Ractor" do
    require "lutaml/json/adapter/yeptris_adapter"
    require "lutaml/yaml/adapter/yeptris_adapter"
    skip "yeptris native engine not available" unless
      Lutaml::Json::Adapter::YeptrisAdapter.available? &&
        Lutaml::Yaml::Adapter::YeptrisAdapter.available?

    # Warm adapter resolution in the main Ractor: the shared adapter
    # state now names the yeptris adapter class, which a worker Ractor
    # receives. The yeptris native methods are not declared Ractor-safe,
    # so the adapters ride the standard lane there.
    Lutaml::Model::Config.adapter_for(:json)
    Lutaml::Model::Config.adapter_for(:yaml)

    expected = ["Ada", 36, %w[math engines], "London"]
    expect(ractor_serialization_result(:roundtrip_json)).to eq(expected)
    expect(ractor_serialization_result(:roundtrip_yaml)).to eq(expected)
  end

  it "runs independent workers concurrently" do
    ractors = Array.new(4) do
      Ractor.new do
        RactorSerializationSpecProbe.run(:multi_format)
      end
    end

    results = ractors.map { |ractor| ractor_value(ractor) }
    expect(results).to all(eq(%w[Ada Ada Ada Ada]))
  end
end
