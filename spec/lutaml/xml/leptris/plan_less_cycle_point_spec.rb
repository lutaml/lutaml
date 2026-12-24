# frozen_string_literal: true

require "spec_helper"

# A mutual cycle whose cycle point later opts out (metanorma's
# ListItem ↔ UnorderedList): compiling ListItem reaches UnorderedList
# while ListItem is on the compile stack, so UnorderedList caches a
# plan with ListItem as a cyclic row. ListItem's own compile then opts
# out (its note and termnote rows share one nested collection) and
# resolves to nil. The plan serializer dereferenced that nil child
# plan in nested_child_ns; it now hands the document back to the
# interpretive writer.
module PlanLessCyclePoint
  class Note < Lutaml::Model::Serializable
    attribute :text, :string

    xml do
      element "note"
      map_content to: :text
    end
  end

  class ListItem < Lutaml::Model::Serializable
    attribute :text, :string
    attribute :notes, Note, collection: true
    attribute :ul, "PlanLessCyclePoint::UnorderedList"

    xml do
      element "li"
      map_element "p", to: :text
      map_element "note", to: :notes
      map_element "termnote", to: :notes
      map_element "ul", to: :ul
    end
  end

  class UnorderedList < Lutaml::Model::Serializable
    attribute :items, ListItem, collection: true

    xml do
      element "ul"
      map_element "li", to: :items
    end
  end
end

RSpec.describe "a cycle-point row whose class resolves to no plan" do
  let(:compiler) { Lutaml::Xml::Leptris::PlanCompiler }
  let(:list) do
    PlanLessCyclePoint::UnorderedList.new(
      items: [PlanLessCyclePoint::ListItem.new(
        text: "a",
        notes: [PlanLessCyclePoint::Note.new(text: "n")],
      )],
    )
  end

  before do
    # Compile from ListItem first: UnorderedList embeds it as the
    # cyclic row, then ListItem opts out.
    compiler.compile(PlanLessCyclePoint::ListItem, :default)
  end

  it "leaves the list's plan with a cyclic row to a plan-less class" do
    plan = compiler.compile(PlanLessCyclePoint::UnorderedList, :default)

    expect(compiler.compile(PlanLessCyclePoint::ListItem, :default)).to be_nil
    expect(plan[:rows].map { |row| [row[0].name, row[2]] })
      .to eq([["li", :ordered_deferred]])
  end

  it "answers nil from the plan serializer instead of raising" do
    plan = compiler.compile(PlanLessCyclePoint::UnorderedList, :default)

    expect(Lutaml::Xml::Leptris::PlanSerializer.call(list, plan)).to be_nil
  end

  it "serializes the list through the interpretive writer" do
    walk = Lutaml::Model::Config.with_adapter(xml: :nokogiri) do
      list.to_xml
    end

    expect(list.to_xml).to eq(walk)
    expect(list.to_xml).to include("<note>n</note>")
  end
end
