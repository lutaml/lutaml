# frozen_string_literal: true

require "lutaml/model"
require "lutaml/xml/leptris"

# `method:`-backed (derived) attributes are computed by the model's own
# reader, never stored on the instance. The plan compiler used to opt the
# whole model out at the first derived attribute (Relaton::Bib::Bibdata's
# schema-version rows), leaving the plan lane unusable for every model
# carrying one. Derived rows now compile like any other row: the
# serializer reads the value through the model's reader, and hydration
# skips the row exactly as the interpretive reader does.
module DerivedAttributePlanSpec
  class Entry < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :schema_version, :string, method: :get_schema_version
    attribute :computed, :string, method: :get_computed
    attribute :tags, :string, collection: true, method: :get_tags

    xml do
      element "entry"
      map_attribute "id", to: :id
      map_attribute "schema-version", to: :schema_version, render_default: true
      map_element "computed", to: :computed
      map_element "tag", to: :tags
    end

    def get_schema_version = "v1.2"
    def get_computed = "#{id}-computed"
    def get_tags = %w[alpha beta]
  end
end

RSpec.describe "derived attributes on the XML plan lane" do
  around do |example|
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  let(:entry) { DerivedAttributePlanSpec::Entry.new(id: "e1") }
  let(:register) { Lutaml::Model::Config.default_register }
  let(:plan) do
    Lutaml::Xml::Leptris::PlanCompiler.compile(
      DerivedAttributePlanSpec::Entry, register
    )
  end

  def interpretive(instance)
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    instance.to_xml
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def parse_interpretive(klass, xml)
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    klass.from_xml(xml)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  it "compiles a model carrying derived attributes" do
    expect(plan).not_to be_nil
    expect(plan[:rows].map { |row| [row[0].name, row[2]] }).to include(
      ["tag", :collection_native], ["computed", :scalar],
    )
    expect(plan[:attr_rows].map { |row| [row[0].name, row[2]] }).to include(
      ["schema-version", "schema-version"],
    )
  end

  it "serializes the derived values through the plan lane" do
    expect(Lutaml::Xml::Leptris::PlanSerializer.serializable?(plan)).to be(true)

    out = Lutaml::Xml::Leptris::PlanSerializer.call(entry, plan, register)

    expect(out).to include(%(schema-version="v1.2"))
    expect(out).to include("<computed>e1-computed</computed>")
    expect(out).to include("<tag>alpha</tag>")
  end

  it "matches the interpretive serializer" do
    expect(entry.to_xml).to eq(interpretive(entry))
  end

  it "does not overwrite derived values on deserialization" do
    xml = <<~XML
      <entry id="e9" schema-version="decoy">
        <computed>decoy</computed>
        <tag>decoy-tag</tag>
      </entry>
    XML

    parsed = DerivedAttributePlanSpec::Entry.from_xml(xml)

    expect(parsed.id).to eq("e9")
    expect(parsed.schema_version).to eq("v1.2")
    expect(parsed.computed).to eq("e9-computed")
    expect(parsed.tags).to eq(%w[alpha beta])
  end

  it "hydrates the same state on both lanes" do
    xml = %(<entry id="e9"><computed>decoy</computed><tag>decoy-tag</tag></entry>)
    fast = DerivedAttributePlanSpec::Entry.from_xml(xml)
    slow = parse_interpretive(DerivedAttributePlanSpec::Entry, xml)

    expect(fast.id).to eq(slow.id)
    expect(fast.schema_version).to eq(slow.schema_version)
    expect(fast.computed).to eq(slow.computed)
    expect(fast.tags).to eq(slow.tags)
  end
end
