# frozen_string_literal: true

require "spec_helper"

# A mixed_content child compiles to an :ordered_deferred row: it
# hydrates natively from its node. Hydration does not model an element
# the child has no mapping for, so the ComplementScanner captures the
# child's residue on its complement (and the hydrator attaches it) —
# the document stays on the plan lane, and the round trip keeps the
# element as the interpretive lane does.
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

  FAST_PATH_SETTINGS = [true, false].freeze
end

RSpec.describe "Leptris ordered child residue" do
  # Checked in a before hook: skip raised from an around hook is
  # reported as a failure.
  let!(:original_adapter) { Lutaml::Model::Config.xml_adapter }
  let!(:original_fast_path) do
    Lutaml::Model::Config.instance.xml_plan_fast_path
  end

  before do
    Moxml::Adapter.load(:leptris)
  rescue Moxml::AdapterError
    skip "leptris not available"
  end

  after do
    Lutaml::Model::Config.xml_adapter = original_adapter
    Lutaml::Model::Config.instance.xml_plan_fast_path = original_fast_path
  end

  def round_trip(lane, xml, fast_path: true)
    Lutaml::Model::Config.instance.xml_plan_fast_path = fast_path
    Lutaml::Model::Config.xml_adapter_type = lane
    OrderedChildResidueSpec::Wrap.from_xml(xml).to_xml
  end

  def parse_on_plan_lane(xml)
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.xml_adapter_type = :leptris
    OrderedChildResidueSpec::Wrap.from_xml(xml)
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
    OrderedChildResidueSpec::FAST_PATH_SETTINGS.each do |fast_path|
      it "keeps an unknown element inside a mixed child #{label} " \
         "(xml_plan_fast_path: #{fast_path}), as nokogiri does" do
        leptris = round_trip(:leptris, xml, fast_path: fast_path)
        nokogiri = round_trip(:nokogiri, xml)

        expect(leptris).to eq(nokogiri)
        expect(leptris).to include("<u>unk2</u>")
      end
    end
  end

  it "keeps an unknown element in a mixed child on the plan lane" do
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      OrderedChildResidueSpec::Wrap, :default
    )
    document = Leptris::XML.parse("<w><m>a<c>y</c><u>unk2</u>b</m></w>")

    report = Lutaml::Xml::Leptris::ComplementScanner.scan(document, plan)

    expect(report.clauses).to be_empty
    mixed = report.child_complements.values.first
    expect(mixed.unknown_children.keys).to eq(["u"])
    expect(mixed.unknown_children["u"].first.raw).to eq("<u>unk2</u>")
  end

  it "hydrates the mixed child's residue on its complement without a fallback clause" do
    previous = ENV.fetch("PLAN_COMPILE_STATS", nil)
    ENV["PLAN_COMPILE_STATS"] = "1"
    Lutaml::Xml::Leptris::PlanCompiler.plan_stats.clear
    model = parse_on_plan_lane("<w><m>a<c>y</c><u>unk2</u>b</m></w>")

    expect(Lutaml::Xml::Leptris::PlanCompiler.plan_stats.keys)
      .not_to include(:complement_unknown_children)
    expect(model.m.complement.unknown_children.keys).to eq(["u"])
    expect(model.complement.nested_residue?).to be(true)
  ensure
    Lutaml::Xml::Leptris::PlanCompiler.plan_stats.clear
    ENV["PLAN_COMPILE_STATS"] = previous
  end

  it "keeps a mixed child with only modeled elements on the native lane" do
    plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
      OrderedChildResidueSpec::Wrap, :default
    )
    document = Leptris::XML.parse("<w><m>a<c>y</c>b</m></w>")

    report = Lutaml::Xml::Leptris::ComplementScanner.scan(document, plan)

    expect(report.clauses).to be_empty
    expect(report.child_complements).to be_empty
  end
end
