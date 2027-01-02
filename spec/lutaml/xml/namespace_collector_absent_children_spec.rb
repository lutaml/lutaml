# frozen_string_literal: true

require "spec_helper"

# A mapping can declare many element rules while an instance sets a few. The
# namespace collector skips the rules whose child is absent (nil or an empty
# collection), so the declarations of a serialized instance must depend only
# on the children it actually holds.
module AbsentChildrenSpec
  class NsA < Lutaml::Xml::W3c::XmlNamespace
    uri "urn:a"
    prefix_default "a"
  end

  class NsB < Lutaml::Xml::W3c::XmlNamespace
    uri "urn:b"
    prefix_default "b"
  end

  class NsC < Lutaml::Xml::W3c::XmlNamespace
    uri "urn:c"
    prefix_default "c"
  end

  class BItem < Lutaml::Model::Serializable
    attribute :v, :string
    xml do
      element "bitem"
      namespace NsB
      map_element "v", to: :v
    end
  end

  class CItem < Lutaml::Model::Serializable
    attribute :v, :string
    xml do
      element "citem"
      namespace NsC
      map_element "v", to: :v
    end
  end

  class Inner < Lutaml::Model::Serializable
    attribute :bs, BItem, collection: true
    attribute :c, CItem
    attribute :n, :string
    xml do
      element "inner"
      namespace NsA
      map_element "b", to: :bs
      map_element "c", to: :c
      map_element "n", to: :n
    end
  end

  class Root < Lutaml::Model::Serializable
    attribute :bs, BItem, collection: true
    attribute :cs, CItem, collection: true
    attribute :one_b, BItem
    attribute :inner, Inner
    attribute :t, :string
    xml do
      element "root"
      namespace NsA
      map_element "b", to: :bs
      map_element "c", to: :cs
      map_element "oneb", to: :one_b
      map_element "inner", to: :inner
      map_element "t", to: :t
    end
  end

  class LazyItem < Lutaml::Model::Serializable
    attribute :items, :string, collection: true
    attribute :n, :string
    xml do
      element "lazy-item"
      map_element "item", to: :items
      map_element "n", to: :n
    end
  end

  class LazyRoot < Lutaml::Model::Serializable
    attribute :children, LazyItem, collection: true
    xml do
      element "lazy-root"
      map_element "child", to: :children
    end
  end
end

RSpec.describe Lutaml::Xml::NamespaceCollector do
  def xml_of(model)
    model.to_xml.gsub(/\s+/, " ")
  end

  let(:root) { AbsentChildrenSpec::Root }
  let(:b_item) { AbsentChildrenSpec::BItem }
  let(:c_item) { AbsentChildrenSpec::CItem }
  let(:inner) { AbsentChildrenSpec::Inner }

  it "declares only the root namespace when every child is absent" do
    expect(xml_of(root.new)).to eq('<root xmlns="urn:a"/>')
  end

  it "does not declare the namespace of an empty collection" do
    expect(xml_of(root.new(bs: [], cs: [], t: "x")))
      .to eq('<root xmlns="urn:a"> <t xmlns="">x</t> </root>')
  end

  it "declares the namespace of a collection that has members" do
    expect(xml_of(root.new(bs: [b_item.new(v: "1")])))
      .to eq('<root xmlns="urn:a"> <b xmlns="urn:b"> <v xmlns="">1</v> </b> </root>')
  end

  it "declares only the namespace of the collection that is present" do
    expect(xml_of(root.new(cs: [c_item.new(v: "1")], t: "y")))
      .to eq('<root xmlns="urn:a"> <c xmlns="urn:c"> <v xmlns="">1</v> </c> ' \
             '<t xmlns="">y</t> </root>')
  end

  it "declares the namespace of a single child that is present" do
    expect(xml_of(root.new(one_b: b_item.new(v: "2"))))
      .to eq('<root xmlns="urn:a"> <oneb xmlns="urn:b"> <v xmlns="">2</v> </oneb> </root>')
  end

  it "does not declare a nested model's absent children" do
    expect(xml_of(root.new(inner: inner.new(n: "q"))))
      .to eq('<root xmlns="urn:a"> <inner> <n xmlns="">q</n> </inner> </root>')
  end

  it "declares the namespace of a nested model's present child" do
    expect(xml_of(root.new(inner: inner.new(c: c_item.new(v: "9"), n: "z"))))
      .to eq('<root xmlns="urn:a"> <inner> <c xmlns="urn:c"> <v xmlns="">9</v> </c> ' \
             '<n xmlns="">z</n> </inner> </root>')
  end

  it "computes presence signatures without materializing lazy collections" do
    instance = AbsentChildrenSpec::LazyRoot.from_xml(
      "<lazy-root><child><n>a</n></child><child><n>b</n></child></lazy-root>",
    )
    children = instance.children
    collector = described_class.new

    collector.collect(instance, AbsentChildrenSpec::LazyRoot.mappings_for(:xml))

    expect(children.map { |child| child.instance_variable_get(:@items) })
      .to eq([nil, nil])
  end
end
