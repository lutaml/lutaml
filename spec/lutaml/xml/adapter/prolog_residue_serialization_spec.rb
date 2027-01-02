# frozen_string_literal: true

require "spec_helper"

module PrologResidueSerializationSpec
  class Record < Lutaml::Model::Serializable
    attribute :title, :string

    xml do
      element "record"
      map_element "title", to: :title
    end
  end
end

RSpec.describe "XML prolog and epilog residue serialization" do
  def serialize(xml, title: "new")
    model = PrologResidueSerializationSpec::Record.from_xml(xml)
    model.title = title
    model.to_xml
  end

  def residue_entries(xml)
    PrologResidueSerializationSpec::Record
      .from_xml(xml).complement.document_residue
      .map { |entry| [entry.kind, entry.name, entry.text, entry.location] }
  end

  context "with the Leptris engine configured" do
    before do
      require "leptris/xml"
      # The prolog-residue fallback only runs on the Leptris lane.
      skip "leptris not available" unless Lutaml::Xml.moxml_engine == :leptris
    rescue LoadError
      skip "leptris not available"
    end

    it "serializes prolog residue before the root with no declaration" do
      output = serialize(
        "<!--before--><?pi-top data?><record><title>old</title></record>",
      )

      expect(output).to eq(
        "<!--before--><?pi-top data?>" \
        "<record>\n  <title>new</title>\n</record>",
      )
    end

    it "keeps the declaration, prolog, root and epilog in document order" do
      xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" \
            "<!--before--><?pi-top data?>" \
            "<record><title>old</title></record>" \
            "<!--after--><?pi-end z?>"

      output = serialize(xml)

      expect(output).to eq(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" \
        "<!--before--><?pi-top data?>" \
        "<record>\n  <title>new</title>\n</record>" \
        "<!--after--><?pi-end z?>",
      )
      expect(residue_entries(output)).to eq(
        [
          [:comment, nil, "before", :before_root],
          [:processing_instruction, "pi-top", "data", :before_root],
          [:comment, nil, "after", :after_root],
          [:processing_instruction, "pi-end", "z", :after_root],
        ],
      )
    end

    it "round-trips the residue-bearing output byte-identically" do
      xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" \
            "<!--before--><?pi-top data?>" \
            "<record><title>old</title></record>" \
            "<!--after--><?pi-end z?>"
      output = serialize(xml)

      expect(
        PrologResidueSerializationSpec::Record.from_xml(output).to_xml,
      ).to eq(output)
    end

    it "keeps epilog-only nodes in document order on the configured engine" do
      output = serialize(
        "<record><title>old</title></record>" \
        "<!--a1--><?pi-end z?><!--a2-->",
      )

      expect(output).to eq(
        "<record>\n  <title>new</title>\n</record>" \
        "\n<!--a1-->\n<?pi-end z?>\n<!--a2-->\n",
      )
    end
  end

  it "formats a REXML document in child order with the adapter's formatter" do
    builder = Lutaml::Xml::Builder::Base.build(
      engine: :rexml,
      include_declaration: true,
      xml_declaration: { version: "1.0", encoding: "UTF-8" },
    ) do |xml|
      xml.add_document_comment("before", before_root: true)
      xml.add_document_processing_instruction("pi-top", "data",
                                              before_root: true)
      xml.create_and_add_element("record") { |element| element.text("x") }
      xml.add_document_comment("after", before_root: false)
      xml.add_document_processing_instruction("pi-end", "z",
                                              before_root: false)
    end

    expect(builder.to_xml).to eq(
      "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" \
      "<!--before--><?pi-top data?>" \
      "<record>x</record>" \
      "<!--after--><?pi-end z?>",
    )
  end
end
