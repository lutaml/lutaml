# frozen_string_literal: true

require "lutaml/model"
require "lutaml/xml/leptris"

# A plan-less child (its own PlanCompiler.compile returned nil) gets a
# :child_deferred row on the parent's plan. Serialization used to reject
# the whole plan, falling back to the interpretive writer for every
# model carrying such a child. PlanSerializer now serializes the
# deferred subtree through the interpretive transformation rule
# application in the parent element's namespace context.
module ChildDeferredSerializationSpec
  class Inner < Lutaml::Model::Serializable
    attribute :val, :string
    attribute :num, :integer

    xml do
      element "inner"
      map_attribute "val", to: :val
      map_element "num", to: :num
    end
  end

  # Opts out of plan compilation: a Hash-typed attribute.
  class HashLeaf < Lutaml::Model::Serializable
    attribute :lookup, Lutaml::Model::Type::Hash
    attribute :note, :string
    attribute :inner, Inner
    attribute :markup, :string

    xml do
      element "leaf"
      map_attribute "note", to: :note
      map_element "lookup", to: :lookup
      map_element "inner", to: :inner
      map_element "markup", to: :markup, cdata: true
    end
  end

  class Container < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :item, HashLeaf
    attribute :items, HashLeaf, collection: true

    xml do
      element "container"
      map_attribute "name", to: :name
      map_element "leaf", to: :item
      map_element "leaves", to: :items
    end
  end

  # Raw-mapping child: element_name + map_all opts out
  # (:element_with_raw).
  class RawLeaf < Lutaml::Model::Serializable
    attribute :raw, :string

    xml do
      element "raw-leaf"
      map_all to: :raw
    end
  end

  class RawContainer < Lutaml::Model::Serializable
    attribute :leaf, RawLeaf

    xml do
      element "raw-container"
      map_element "leaf", to: :leaf
    end
  end

  class OrderedLeaf < Lutaml::Model::Serializable
    attribute :lookup, Lutaml::Model::Type::Hash
    attribute :val, :string
    attribute :vals, :string, collection: true

    xml do
      element "ordered-leaf"
      ordered
      map_element "val", to: :val
      map_element "data", to: :lookup
      map_element "v", to: :vals
    end
  end

  class OrderedContainer < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :items, OrderedLeaf, collection: true

    xml do
      element "ordered-container"
      ordered
      map_element "name", to: :name
      map_element "leaf", to: :items
    end
  end

  class ParentNs < Lutaml::Xml::Namespace
    uri "http://example.com/deferred/parent"
    prefix_default "p"
  end

  class ChildNs < Lutaml::Xml::Namespace
    uri "http://example.com/deferred/child"
    prefix_default "c"
  end

  class NsLeaf < Lutaml::Model::Serializable
    attribute :lookup, Lutaml::Model::Type::Hash
    attribute :note, :string

    xml do
      element "leaf"
      namespace ChildNs
      map_attribute "note", to: :note
      map_element "data", to: :lookup
    end
  end

  class NsContainer < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :leaf, NsLeaf

    xml do
      element "container"
      namespace ParentNs
      map_attribute "name", to: :name
      map_element "leaf", to: :leaf
    end
  end

  class SameNsLeaf < Lutaml::Model::Serializable
    attribute :lookup, Lutaml::Model::Type::Hash
    attribute :note, :string

    xml do
      element "leaf"
      namespace ParentNs
      map_attribute "note", to: :note
      map_element "data", to: :lookup
    end
  end

  class SameNsContainer < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :leaf, SameNsLeaf

    xml do
      element "container"
      namespace ParentNs
      map_attribute "name", to: :name
      map_element "leaf", to: :leaf
    end
  end

  class NilLeafContainer < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :item, HashLeaf

    xml do
      element "container"
      map_attribute "name", to: :name
      map_element "leaf", to: :item, render_nil: true
    end
  end

  class BlankCollectionContainer < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :items, HashLeaf, collection: true

    xml do
      element "container"
      map_attribute "name", to: :name
      map_element "leaves", to: :items, render_empty: :as_blank
    end
  end

  class NilCollectionContainer < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :items, HashLeaf, collection: true

    xml do
      element "container"
      map_attribute "name", to: :name
      map_element "leaves", to: :items, render_nil: true
    end
  end

  class OrderedNilContainer < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :item, HashLeaf

    xml do
      element "ordered-nil"
      ordered
      map_attribute "name", to: :name
      map_element "leaf", to: :item, render_nil: true
    end
  end
end

RSpec.describe "child_deferred rows on the XML plan serializer" do
  around do |example|
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  let(:register) { Lutaml::Model::Config.default_register }
  let(:leaf) do
    ChildDeferredSerializationSpec::HashLeaf.new(
      lookup: { "k" => "v & <x>", "n" => "2" },
      note: "first & <note> &nbsp;",
      inner: ChildDeferredSerializationSpec::Inner.new(val: "iv", num: 3),
      markup: "cdata < & > text",
    )
  end
  let(:container) do
    ChildDeferredSerializationSpec::Container.new(
      name: "c1",
      item: leaf,
      items: [
        leaf,
        ChildDeferredSerializationSpec::HashLeaf.new(
          lookup: { "x" => "y" }, note: "second",
        ),
      ],
    )
  end

  def fast_to_xml(instance, options = {})
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    instance.to_xml(options)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def interpretive_to_xml(instance, options = {})
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    instance.to_xml(options)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  def parse_interpretively(klass, xml)
    previous = Lutaml::Model::Config.instance.xml_plan_fast_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = false
    klass.from_xml(xml)
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous
  end

  it "compiles the parent with child_deferred rows and accepts the plan" do
    hash_leaf_plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      ChildDeferredSerializationSpec::HashLeaf, register
    )
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      ChildDeferredSerializationSpec::Container, register
    )

    expect(hash_leaf_plan).to be_nil
    expect(plan).not_to be_nil
    expect(plan[:rows].map { |row| row[2] }).to eq(
      %i[child_deferred child_deferred],
    )
    expect(Lutaml::Xml::Leptris::PlanSerializer.serializable?(plan)).to be(true)
  end

  it "serializes a single deferred child through the plan lane" do
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      ChildDeferredSerializationSpec::Container, register
    )
    out = Lutaml::Xml::Leptris::PlanSerializer.call(
      container, plan, register
    )

    expect(out).to include(%(<leaf note="first &amp; &lt;note&gt; &amp;nbsp;">))
    expect(out).to include("<k>v &amp; &lt;x&gt;</k>")
    expect(out).to include("<num>3</num>")
    expect(out).to include("<markup><![CDATA[cdata < & > text]]></markup>")
  end

  it "matches the interpretive serializer for single and collection values" do
    expect(fast_to_xml(container)).to eq(interpretive_to_xml(container))
  end

  it "matches the interpretive serializer for the PDFA option shape" do
    options = {
      declaration: true, encoding: "UTF-8", escape_entities: true, indent: 0
    }

    out = fast_to_xml(container, options)

    expect(out).to start_with(
      %(<?xml version="1.0" encoding="UTF-8"?>\n<container name="c1">),
    )
    expect(out).to include("first &amp; &lt;note&gt; &amp;nbsp;")
    expect(out).not_to include("\n  <leaf")
    expect(out).to eq(interpretive_to_xml(container, options))
  end

  it "matches the interpretive serializer for pretty output" do
    expect(fast_to_xml(container, pretty: true)).to eq(
      interpretive_to_xml(container, pretty: true),
    )
  end

  it "serializes an empty deferred row without rejecting the plan" do
    empty = ChildDeferredSerializationSpec::Container.new(name: "c2")

    expect(fast_to_xml(empty)).to eq(interpretive_to_xml(empty))
    expect(fast_to_xml(empty)).not_to include("<leaf")
  end

  it "matches the interpretive serializer for a raw-mapping deferred child" do
    raw = ChildDeferredSerializationSpec::RawLeaf.new(
      raw: %(<extra a="b">x &amp; y &nbsp;</extra><!-- note --><![CDATA[a < b]]>),
    )
    instance = ChildDeferredSerializationSpec::RawContainer.new(leaf: raw)

    expect(ChildDeferredSerializationSpec::RawLeaf.then do |klass|
      Lutaml::Xml::Leptris::PlanCompiler.compile(klass, register)
    end).to be_nil
    expect(fast_to_xml(instance)).to eq(interpretive_to_xml(instance))
    expect(fast_to_xml(instance, escape_entities: true)).to eq(
      interpretive_to_xml(instance, escape_entities: true),
    )
  end

  it "matches the interpretive serializer for an ordered parent with deferred children" do
    xml = %(<ordered-container><name>n</name><leaf><val>V</val><data><k>x</k></data><v>p</v></leaf><leaf><val>W</val><data><k>y</k></data><v>q</v></leaf></ordered-container>)
    instance = parse_interpretively(
      ChildDeferredSerializationSpec::OrderedContainer, xml
    )

    expect(fast_to_xml(instance)).to eq(interpretive_to_xml(instance))
    options = { declaration: true, indent: 0, escape_entities: true }
    expect(fast_to_xml(instance, options)).to eq(
      interpretive_to_xml(instance, options),
    )
  end

  it "matches the interpretive serializer for an ordered deferred child with comments" do
    xml = %(<ordered-container><name>n</name><leaf><val>V</val><data><k>x</k></data><!-- a comment --><v>p</v></leaf></ordered-container>)
    instance = parse_interpretively(
      ChildDeferredSerializationSpec::OrderedContainer, xml
    )

    expect(fast_to_xml(instance)).to include("<!-- a comment -->")
    expect(fast_to_xml(instance)).to eq(interpretive_to_xml(instance))
  end

  it "matches the interpretive serializer for a namespaced deferred child" do
    instance = ChildDeferredSerializationSpec::NsContainer.new(
      name: "p",
      leaf: ChildDeferredSerializationSpec::NsLeaf.new(
        note: "n", lookup: { "a" => "1" },
      ),
    )

    out = fast_to_xml(instance)
    expect(out).to include(%(<leaf xmlns="http://example.com/deferred/child"))
    expect(out).to eq(interpretive_to_xml(instance))
  end

  it "matches the interpretive serializer for a deferred child sharing the parent namespace" do
    instance = ChildDeferredSerializationSpec::SameNsContainer.new(
      name: "p",
      leaf: ChildDeferredSerializationSpec::SameNsLeaf.new(
        note: "n", lookup: { "a" => "1" },
      ),
    )

    out = fast_to_xml(instance)
    expect(out).to include(%(<container xmlns="http://example.com/deferred/parent"))
    expect(out).to eq(interpretive_to_xml(instance))
  end

  it "renders a nil deferred child's render_nil placeholder" do
    instance = ChildDeferredSerializationSpec::NilLeafContainer.new(name: "n")

    expect(fast_to_xml(instance)).to eq(interpretive_to_xml(instance))
    expect(fast_to_xml(instance)).to include(%(<leaf xsi:nil="true"/>))
  end

  it "renders empty and nil deferred collections with their render policy" do
    blank = ChildDeferredSerializationSpec::BlankCollectionContainer.new(
      name: "n", items: [],
    )
    expect(fast_to_xml(blank)).to eq(interpretive_to_xml(blank))
    expect(fast_to_xml(blank)).to include("<leaves/>")

    nil_coll = ChildDeferredSerializationSpec::NilCollectionContainer.new(
      name: "n",
    )
    expect(fast_to_xml(nil_coll)).to eq(interpretive_to_xml(nil_coll))
    expect(fast_to_xml(nil_coll)).to include(%(<leaves xsi:nil="true"/>))
  end

  it "renders an ordered deferred child's placeholder when its value was cleared" do
    parsed = parse_interpretively(
      ChildDeferredSerializationSpec::OrderedNilContainer,
      %(<ordered-nil name="n"><leaf note="x"><lookup><k>v</k></lookup></leaf></ordered-nil>),
    )
    parsed.item = nil

    expect(fast_to_xml(parsed)).to eq(interpretive_to_xml(parsed))
    expect(fast_to_xml(parsed)).to include(%(<leaf xsi:nil="true"/>))
  end

  it "keeps named entities in raw deferred fragments inline and literal" do
    option_sets = [
      {},
      { escape_entities: true },
      { indent: 0, escape_entities: true },
    ]
    [
      "<x>&nbsp;</x>",
      %(<x a="&nbsp; &amp;">t&nbsp;u</x>),
    ].each do |raw_markup|
      raw = ChildDeferredSerializationSpec::RawLeaf.new(raw: raw_markup)
      instance = ChildDeferredSerializationSpec::RawContainer.new(leaf: raw)

      option_sets.each do |options|
        out = fast_to_xml(instance, options)
        expect(out).to eq(interpretive_to_xml(instance, options))
        expect(out).to include(raw_markup)
        expect(out).not_to include("&amp;nbsp;")
      end
    end
  end
end
