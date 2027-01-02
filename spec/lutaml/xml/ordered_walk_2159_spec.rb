# frozen_string_literal: true

require "spec_helper"

# lutaml/lutaml#2159: the interpretive ordered walk keeps byte-identical
# output while memoizing its per-compiled-rules views, skipping
# reconciliation on a pristine parsed instance whose order covers every
# value, and reading untouched defaults through the sparse state.
class OrderedWalk2159Item < Lutaml::Model::Serializable
  attribute :name, :string
  attribute :value, :string

  xml do
    element "item"
    map_element "name", to: :name
    map_element "value", to: :value
  end
end

class OrderedWalk2159Doc < Lutaml::Model::Serializable
  attribute :id, :string
  attribute :title, :string
  attribute :item, OrderedWalk2159Item, collection: true
  attribute :note, :string
  attribute :extra, :string, collection: true
  attribute :code, :string
  attribute :flag, :string
  attribute :unused_a, :string, collection: true
  attribute :unused_b, :string, collection: true

  xml do
    element "doc"
    ordered
    map_attribute "id", to: :id
    map_element "title", to: :title
    map_element "item", to: :item
    map_element "note", to: :note
    map_element "extra", to: :extra
    map_element "code", to: :code
    map_element "flag", to: :flag
    map_element "unused-a", to: :unused_a
    map_element "unused-b", to: :unused_b
  end
end

RSpec.describe "ordered walk optimization (#2159)" do
  let(:source) do
    '<doc id="d1"><title>Hello</title>' \
      "<item><name>a</name><value>1</value></item>" \
      "<note>N</note>" \
      "<item><name>b</name><value>2</value></item>" \
      "<extra>x</extra><code>C</code></doc>"
  end

  let(:expected_round_trip) do
    <<~XML.strip
      <doc id="d1">
        <title>Hello</title>
        <item>
          <name>a</name>
          <value>1</value>
        </item>
        <note>N</note>
        <item>
          <name>b</name>
          <value>2</value>
        </item>
        <extra>x</extra>
        <code>C</code>
      </doc>
    XML
  end

  around do |example|
    previous_adapter = Lutaml::Model::Config.xml_adapter_type
    begin
      example.run
    ensure
      Lutaml::Model::Config.xml_adapter_type = previous_adapter
      Lutaml::Model::TransformationRegistry.instance.clear
    end
  end

  # Both the interpretive lane (pinned with the nokogiri adapter) and
  # the default leptris lane must produce the same bytes.
  def each_lane
    %i[nokogiri leptris].each do |lane|
      Lutaml::Model::Config.xml_adapter_type = lane
      Lutaml::Model::TransformationRegistry.instance.clear
      yield lane
    end
  end

  it "round-trips a parsed ordered document byte-identically" do
    each_lane do |lane|
      instance = OrderedWalk2159Doc.from_xml(source)

      expect(instance.to_xml).to eq(expected_round_trip), "lane #{lane}"
      expect(instance.to_xml).to eq(expected_round_trip)
    end
  end

  it "leaves untouched lazy collections unmaterialized by to_xml" do
    each_lane do |lane|
      instance = OrderedWalk2159Doc.from_xml(source)

      expect(instance.mutated_after_parse?).to be(false), "lane #{lane}"
      expect(instance.lutaml_attribute_untouched?(:unused_a)).to be(true)
      expect(instance.lutaml_attribute_untouched?(:unused_b)).to be(true)

      expect(instance.to_xml).to eq(expected_round_trip)

      expect(instance.lutaml_attribute_untouched?(:unused_a)).to be(true),
                                                                   "lane #{lane}"
      expect(instance.lutaml_attribute_untouched?(:unused_b)).to be(true),
                                                                   "lane #{lane}"
      expect(instance.unused_a).to eq([]), "lane #{lane}"
      expect(instance.lutaml_attribute_untouched?(:unused_a)).to be(false),
                                                                   "lane #{lane}"
    end
  end

  it "reconciles in-place growth of an untouched lazy collection" do
    each_lane do |lane|
      instance = OrderedWalk2159Doc.from_xml(source)
      instance.unused_a << "z"

      expect(instance.mutated_after_parse?).to be(false), "lane #{lane}"
      expect(instance.lutaml_attribute_untouched?(:unused_a)).to be(false)

      output = instance.to_xml
      expect(output).to include("<unused-a>z</unused-a>"), "lane #{lane}"
      expect(output.index("<unused-a>z</unused-a>")).to be > output.index("<code>C</code>"),
                                                     "lane #{lane}"
      expect(output).to eq(instance.to_xml), "lane #{lane} (repeat)"
    end
  end

  it "reconciles in-place growth of a parsed collection in place" do
    each_lane do |lane|
      instance = OrderedWalk2159Doc.from_xml(source)
      instance.item << OrderedWalk2159Item.new(name: "c", value: "3")

      expect(instance.mutated_after_parse?).to be(false), "lane #{lane}"

      output = instance.to_xml
      expect(output).to include("<name>c</name>"), "lane #{lane}"
      expect(output).to include("<value>3</value>"), "lane #{lane}"
      expect(output.index("<name>c</name>")).to be > output.index("<name>b</name>"),
                                               "lane #{lane}"
      expect(output.index("<name>c</name>")).to be < output.index("<extra>x</extra>"),
                                               "lane #{lane}"
    end
  end

  it "reconciles writer mutations and later in-place growth" do
    each_lane do |lane|
      instance = OrderedWalk2159Doc.from_xml(source)
      instance.note = "Updated"
      instance.flag = "F"
      instance.unused_b << "w"

      expect(instance.mutated_after_parse?).to be(true), "lane #{lane}"

      output = instance.to_xml
      expect(output).to include("<note>Updated</note>"), "lane #{lane}"
      expect(output).to include("<flag>F</flag>"), "lane #{lane}"
      expect(output).to include("<unused-b>w</unused-b>"), "lane #{lane}"
      expect(output.index("<note>Updated</note>")).to be > output.index("<item>"),
                                                     "lane #{lane}"
      expect(output.index("<note>Updated</note>")).to be < output.index("<extra>x</extra>"),
                                                     "lane #{lane}"
      expect(output.index("<flag>F</flag>")).to be > output.index("<code>C</code>"),
                                               "lane #{lane}"
    end
  end

  it "leaves the model's own element_order untouched" do
    each_lane do |lane|
      instance = OrderedWalk2159Doc.from_xml(source)
      order = instance.element_order.dup

      instance.to_xml
      instance.unused_a << "z"
      instance.note = "Updated"
      instance.to_xml

      expect(instance.element_order).to eq(order), "lane #{lane}"
    end
  end
end
