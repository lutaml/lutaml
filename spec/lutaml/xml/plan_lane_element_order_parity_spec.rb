# frozen_string_literal: true

require "spec_helper"

# lutaml/lutaml#1928: the interpretive lane records element_order for every
# instance it builds (ModelTransform#set_instance_ordering), and
# document-order consumers read it on models that are neither ordered nor
# content-bearing (metanorma renders example and note blocks from it). The
# leptris plan lane used to record it only for ordered, sequence and
# content-bearing models, which left those instances nil there.
module PlanLaneElementOrderParitySpecProbe
  class Paragraph
    include Lutaml::Model::Serialize

    attribute :id, :string
    attribute :content, :string

    xml do
      element "p"
      map_attribute "id", to: :id
      map_content to: :content
    end
  end

  class NoteBlock
    include Lutaml::Model::Serialize

    attribute :id, :string
    attribute :paragraphs, Paragraph, collection: true

    xml do
      element "note"
      map_attribute "id", to: :id
      map_element "p", to: :paragraphs
    end
  end

  class ExampleBlock
    include Lutaml::Model::Serialize

    attribute :id, :string
    attribute :name, :string
    attribute :paragraphs, Paragraph, collection: true
    attribute :notes, NoteBlock, collection: true

    xml do
      element "example"
      map_attribute "id", to: :id
      map_element "name", to: :name
      map_element "p", to: :paragraphs
      map_element "note", to: :notes
    end
  end

  class Root
    include Lutaml::Model::Serialize

    attribute :id, :string
    attribute :paragraphs, Paragraph, collection: true
    attribute :examples, ExampleBlock, collection: true
    attribute :notes, NoteBlock, collection: true

    xml do
      element "doc"
      map_attribute "id", to: :id
      map_element "p", to: :paragraphs
      map_element "example", to: :examples
      map_element "note", to: :notes
    end
  end

  DOCUMENT = '<doc id="d"><p id="p0">intro</p>' \
             '<example id="e1"><name>Title</name><p id="p1">one</p>' \
             '<note id="n1"><p id="p2">in note</p></note></example>' \
             '<note id="n2"><p id="p3">plain</p></note></doc>'

  # [node_type, name] pairs: the document-order summary consumers walk.
  def self.summary(instance)
    order = instance.element_order
    order&.map { |entry| [entry.node_type, entry.name] }
  end

  def self.records(lane)
    Lutaml::Model::Config.xml_adapter_type = lane
    root = Root.from_xml(DOCUMENT)
    example = root.examples.first
    note = root.notes.first
    {
      root: summary(root),
      example: summary(example),
      example_paragraph: summary(example.paragraphs.first),
      nested_note: summary(example.notes.first),
      note: summary(note),
      note_paragraph: summary(note.paragraphs.first),
    }
  end
end

RSpec.describe "element_order parity between the leptris plan lane and the interpretive lane (#1928)" do
  around do |example|
    previous_adapter = Lutaml::Model::Config.xml_adapter_type
    previous_tracking = Lutaml::Model::Config.instance.element_order_tracking
    example.run
  ensure
    Lutaml::Model::Config.xml_adapter_type = previous_adapter
    Lutaml::Model::Config.instance.element_order_tracking = previous_tracking
    Lutaml::Model::TransformationRegistry.instance.clear
  end

  it "records the same document-order summaries on unordered block models on both lanes" do
    interpretive = PlanLaneElementOrderParitySpecProbe.records(:nokogiri)
    plan = PlanLaneElementOrderParitySpecProbe.records(:leptris)

    expect(plan).to eq(interpretive)
    expect(plan[:root]).to eq([[:element, "p"], [:element, "example"], [:element, "note"]])
    expect(plan[:example]).to eq([[:element, "name"], [:element, "p"], [:element, "note"]])
    expect(plan[:nested_note]).to eq([[:element, "p"]])
    expect(plan[:note]).to eq([[:element, "p"]])
    expect(plan[:example_paragraph]).to eq([[:text, "text"]])
  end

  it "keeps the records frozen like the interpretive product" do
    Lutaml::Model::Config.xml_adapter_type = :leptris
    root = PlanLaneElementOrderParitySpecProbe::Root
      .from_xml(PlanLaneElementOrderParitySpecProbe::DOCUMENT)
    order = root.examples.first.element_order

    expect(order).to be_frozen
    expect(order).to all(be_frozen)
  end

  it "honours the element_order_tracking opt-out on both lanes" do
    Lutaml::Model::Config.instance.element_order_tracking = false

    %i[nokogiri leptris].each do |lane|
      records = PlanLaneElementOrderParitySpecProbe.records(lane)
      expect(records.values).to all(be_nil), "lane #{lane}: #{records.inspect}"
    end
  end
end
