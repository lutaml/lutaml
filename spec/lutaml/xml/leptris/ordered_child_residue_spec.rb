# frozen_string_literal: true

require "spec_helper"

# A mixed_content child compiles to an :ordered_deferred row: it
# hydrates natively from its node and gets no complement. Native
# hydration drops an element the child does not model, which the
# interpretive lane keeps, so the ComplementScanner must send such a
# document to the interpretive lane. It used to look only for processing
# instructions below an ordered child; the unknown element only survived
# when some other residue (a comment in a non-mixed content sibling)
# happened to force the fallback.
module OrderedChildResidueSpec
  class Child < Lutaml::Model::Serializable
    attribute :content, :string

    xml do
      element "c"
      map_content to: :content
    end
  end

  class NonMixed < Lutaml::Model::Serializable
    attribute :text, :string
    attribute :c, Child

    xml do
      element "p"
      map_content to: :text
      map_element "c", to: :c
    end
  end

  class Mixed < Lutaml::Model::Serializable
    attribute :text, :string, collection: true
    attribute :c, Child

    xml do
      element "m"
      mixed_content
      map_content to: :text
      map_element "c", to: :c
    end
  end

  class Wrap < Lutaml::Model::Serializable
    attribute :p, NonMixed
    attribute :m, Mixed

    xml do
      element "w"
      map_element "p", to: :p
      map_element "m", to: :m
    end
  end
end

RSpec.describe "Leptris ordered child residue" do
  # Checked in a before hook: skip raised from an around hook is
  # reported as a failure.
  let!(:original_adapter) { Lutaml::Model::Config.xml_adapter }

  before do
    Moxml::Adapter.load(:leptris)
  rescue Moxml::AdapterError
    skip "leptris not available"
  end

  after do
    Lutaml::Model::Config.xml_adapter = original_adapter
  end

  def round_trip(lane, xml)
    Lutaml::Model::Config.xml_adapter_type = lane
    OrderedChildResidueSpec::Wrap.from_xml(xml).to_xml
  end

  {
    "beside a non-mixed content sibling holding a comment and an unknown element" =>
      "<w><p>hi<!-- n1 --><c>x</c><u>unk</u></p>" \
      "<m>a<!-- n2 --><c>y</c><u>unk2</u>b</m></w>",
    "beside a clean non-mixed content sibling" =>
      "<w><p>hi<c>x</c></p><m>a<!-- n2 --><c>y</c><u>unk2</u>b</m></w>",
    "with no other residue in the document" =>
      "<w><m>a<c>y</c><u>unk2</u>b</m></w>",
  }.each do |label, xml|
    it "keeps an unknown element inside a mixed child #{label}, as nokogiri does" do
      leptris = round_trip(:leptris, xml)
      nokogiri = round_trip(:nokogiri, xml)

      expect(leptris).to eq(nokogiri)
      expect(leptris).to include("<u>unk2</u>")
    end
  end

  it "routes the document to the interpretive lane with the unknown-children clause" do
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      OrderedChildResidueSpec::Wrap, :default
    )
    document = Leptris::XML.parse("<w><m>a<c>y</c><u>unk2</u>b</m></w>")

    report = Lutaml::Xml::Leptris::ComplementScanner.scan(document, plan)

    expect(report.clauses).to include(:complement_unknown_children)
  end

  it "keeps a mixed child with only modeled elements on the native lane" do
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      OrderedChildResidueSpec::Wrap, :default
    )
    document = Leptris::XML.parse("<w><m>a<c>y</c>b</m></w>")

    report = Lutaml::Xml::Leptris::ComplementScanner.scan(document, plan)

    expect(report.clauses).to be_empty
  end
end
