# frozen_string_literal: true

require "spec_helper"

# A type-only model (no `element` declaration) used as a child compiles
# as a rootless child plan: the embedding row's wire name spells the
# element, exactly as the interpretive writer does. Before this, the
# child row was a :child_deferred island and every occurrence bridged
# through the interpretive machinery (the dominant cost of the
# one-shot XML fixture).
module TypeOnlyChildPlanSpec
  class Leaf < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      map_attribute "name", to: :name
    end
  end

  class Address < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :street, :string
    attribute :city, :string
    attribute :codes, :string, collection: true

    xml do
      map_attribute "id", to: :id
      map_element "street", to: :street
      map_element "city", to: :city
      map_element "code", to: :codes
    end
  end

  class Sequenced < Lutaml::Model::Serializable
    attribute :street, :string
    attribute :city, :string

    xml do
      sequence do
        map_element "street", to: :street
        map_element "city", to: :city
      end
    end
  end

  class Entity < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :attributes, Leaf, collection: true

    xml do
      element "entity"
      map_attribute "name", to: :name
      map_element "attribute", to: :attributes
    end
  end

  class Repository < Lutaml::Model::Serializable
    attribute :entities, Entity, collection: true
    attribute :addresses, Address, collection: true
    attribute :sequenced, Sequenced

    xml do
      element "repository"
      map_element "entity", to: :entities
      map_element "address", to: :addresses
      map_element "sequenced", to: :sequenced
    end
  end
end

RSpec.describe "type-only child plans on the XML plan lane" do
  around do |example|
    previous_fast = Lutaml::Model::Config.instance.xml_plan_fast_path
    previous_ordered = Lutaml::Model::Config.instance.xml_plan_ordered_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.instance.xml_plan_ordered_path = true
    example.run
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous_fast
    Lutaml::Model::Config.instance.xml_plan_ordered_path = previous_ordered
    Lutaml::Model::Config.xml_adapter_type = nil
  end

  let(:xml) do
    <<~XML
      <repository>
        <entity name="e1">
          <attribute name="a1"/>
          <attribute name="a2"/>
        </entity>
        <address id="ad1">
          <street>1 Main</street>
          <city>Boston</city>
          <code>02101</code>
          <code>02102</code>
        </address>
        <sequenced>
          <city>Boston</city>
          <street>1 Main</street>
        </sequenced>
      </repository>
    XML
  end

  def parse_in(adapter)
    Lutaml::Model::Config.xml_adapter_type = adapter
    TypeOnlyChildPlanSpec::Repository.from_xml(xml)
  end

  def serialize_in(adapter, instance)
    Lutaml::Model::Config.xml_adapter_type = adapter
    TypeOnlyChildPlanSpec::Repository.to_xml(instance)
  end

  it "compiles rootless child plans and nests their rows" do
    compiler = Lutaml::Xml::Leptris::PlanCompiler
    register = Lutaml::Model::Config.default_register
    leaf_plan = compiler.compile(TypeOnlyChildPlanSpec::Leaf, register)
    address_plan = compiler.compile(TypeOnlyChildPlanSpec::Address, register)
    sequenced_plan = compiler.compile(
      TypeOnlyChildPlanSpec::Sequenced, register
    )
    entity_plan = compiler.compile(TypeOnlyChildPlanSpec::Entity, register)
    repository_plan = compiler.compile(
      TypeOnlyChildPlanSpec::Repository, register
    )

    expect(leaf_plan[:rootless]).to be(true)
    expect(leaf_plan[:rows]).to be_empty
    expect(address_plan[:rootless]).to be(true)
    expect(sequenced_plan).not_to be_nil

    attribute_row = entity_plan[:rows].find { |r| r[0].name.to_s == "attribute" }
    expect(attribute_row[2]).to eq(:nested)
    expect(entity_plan[:tree][:children].find do |r|
      r[:name] == "attribute"
    end[:plan]).to equal(leaf_plan[:tree])

    address_row = repository_plan[:rows].find { |r| r[0].name.to_s == "address" }
    expect(address_row[2]).to eq(:nested)
    expect(repository_plan[:tree][:children].find do |r|
      r[:name] == "address"
    end[:plan]).to equal(address_plan[:tree])
  end

  it "hydrates values and element_order identically on both lanes" do
    fast = parse_in(:leptris)
    walk = parse_in(:nokogiri)

    expect(fast.entities.map { |e| [e.name, e.attributes.map(&:name)] })
      .to eq(walk.entities.map { |e| [e.name, e.attributes.map(&:name)] })
    expect(fast.addresses.map { |a| [a.id, a.street, a.city, a.codes] })
      .to eq(walk.addresses.map { |a| [a.id, a.street, a.city, a.codes] })
    expect([fast.sequenced.street, fast.sequenced.city])
      .to eq([walk.sequenced.street, walk.sequenced.city])

    expect(fast.entities.first.attributes.first.element_order).to eq([])
    expect(fast.entities.first.attributes.first.element_order).to be_frozen
    expect(fast.addresses.first.element_order.map { |e| [e.type, e.name] })
      .to eq(walk.addresses.first.element_order.map { |e| [e.type, e.name] })
  end

  it "serializes constructed and parsed models byte-equal to the interpretive lane" do
    constructed = TypeOnlyChildPlanSpec::Repository.new(
      entities: [
        TypeOnlyChildPlanSpec::Entity.new(
          name: "e1",
          attributes: [TypeOnlyChildPlanSpec::Leaf.new(name: "a1")],
        ),
      ],
      addresses: [
        TypeOnlyChildPlanSpec::Address.new(
          id: "ad1", street: "1 Main", city: "Boston", codes: %w[02101 02102],
        ),
      ],
      sequenced: TypeOnlyChildPlanSpec::Sequenced.new(
        street: "1 Main", city: "Boston",
      ),
    )

    expect(serialize_in(:leptris, constructed))
      .to eq(serialize_in(:nokogiri, constructed))

    parsed_fast = parse_in(:leptris)
    parsed_walk = parse_in(:nokogiri)
    expect(serialize_in(:leptris, parsed_fast))
      .to eq(serialize_in(:nokogiri, parsed_walk))
  end

  it "keeps standalone type-only serialization on the interpretive error" do
    expect do
      TypeOnlyChildPlanSpec::Leaf.new(name: "a1").to_xml
    end.to raise_error(Lutaml::Model::TypeOnlyMappingError)
  end
end
