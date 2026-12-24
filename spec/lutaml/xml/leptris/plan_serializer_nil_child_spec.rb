# frozen_string_literal: true

require "spec_helper"

# lutaml#1886: an ordered/nested child that opts out of plan
# compilation (PlanCompiler.compile answers nil) must not be
# dereferenced as a compiled child plan in PlanSerializer. The parent's
# plan carries an ordered_deferred row for the cycle point while the
# child has no plan; the serializer hands the document to the
# interpretive writer instead of raising on the nil child plan.
module PlanSerializerNilChildSpec
  class Inline < Lutaml::Model::Serializable
    attribute :text, :string

    xml do
      element "inline"
      map_content to: :text
    end
  end

  class Paragraph < Lutaml::Model::Serializable; end

  class Footnote < Lutaml::Model::Serializable
    attribute :reference, :string
    attribute :paragraphs, Paragraph, collection: true

    xml do
      element "fn"
      map_attribute "reference", to: :reference
      map_element "p", to: :paragraphs
    end
  end

  class Paragraph
    attribute :text, :string, collection: true
    attribute :footnotes, Footnote, collection: true
    attribute :inlines, Inline, collection: true

    xml do
      element "p"
      map_content to: :text
      map_element "fn", to: :footnotes
      map_element "strong", to: :inlines
      map_element "em", to: :inlines
    end
  end
end

RSpec.describe "PlanSerializer with an opted-out child plan" do
  around do |example|
    previous_fast = Lutaml::Model::Config.instance.xml_plan_fast_path
    previous_ordered = Lutaml::Model::Config.instance.xml_plan_ordered_path
    Lutaml::Model::Config.instance.xml_plan_fast_path = true
    Lutaml::Model::Config.instance.xml_plan_ordered_path = true
    Lutaml::Model::Config.with_adapter(xml: :leptris) { example.run }
  ensure
    Lutaml::Model::Config.instance.xml_plan_fast_path = previous_fast
    Lutaml::Model::Config.instance.xml_plan_ordered_path = previous_ordered
  end

  it "serializes through the interpretive writer when the child opt-outs" do
    compiler = Lutaml::Xml::Leptris::PlanCompiler
    register = Lutaml::Model::Config.default_register

    # Compile from the paragraph side first, as a document traversal
    # does: the paragraph opts out, while the footnote compiles with an
    # ordered_deferred row whose child plan is nil.
    expect(compiler.compile(PlanSerializerNilChildSpec::Paragraph, register))
      .to be_nil
    footnote_plan = compiler.compile(
      PlanSerializerNilChildSpec::Footnote, register
    )
    expect(footnote_plan[:rows].map { |row| row[2] })
      .to include(:ordered_deferred)

    document = PlanSerializerNilChildSpec::Footnote.new(
      reference: "4",
      paragraphs: [PlanSerializerNilChildSpec::Paragraph.new(text: ["hi"])],
    )

    expect { document.to_xml }.not_to raise_error
    expect(document.to_xml).to include("<fn", "<p>hi</p>")
  end
end
