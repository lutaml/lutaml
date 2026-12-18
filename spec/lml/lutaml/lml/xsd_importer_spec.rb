# frozen_string_literal: true

require "spec_helper"
require "lutaml/lml"
require "lutaml/model"
require "lutaml/xml"
require "lutaml/xml/schema"

RSpec.describe Lutaml::Lml::XsdImporter do
  let(:person_xsd) do
    File.read(File.expand_path("../../../fixtures/xml/validate_xml_with_person.xsd", __dir__))
  end

  it "imports an XSD schema into parseable LML model source" do
    lml = Lutaml::Lml.from_xsd(person_xsd)

    expect(lml).to include('lml "1.0"')
    expect(lml).to include("class Person")
    expect(lml).to include("attribute name, String")
    expect(lml).to include("attribute age, Integer")
    expect(lml).to include('element "person"')
    expect { Lutaml::Lml.parse_document(lml) }.not_to raise_error
  end

  it "names the imported root class" do
    expect(described_class.root_class(person_xsd)).to eq("Person")
  end

  it "round-trips XSD -> LML -> XSD Canon-equivalent on the corpus schema" do
    lml = Lutaml::Lml.from_xsd(person_xsd)
    namespace = Module.new
    classes = Lutaml::Lml.compile(lml, namespace: namespace)
    klass = classes.fetch("Person")

    regenerated = Lutaml::Xml::Schema::XsdSchema.generate(klass)

    expect(regenerated).to be_xml_equivalent_to(person_xsd)
  end

  it "produces a model that parses and emits the schema's instance documents" do
    lml = Lutaml::Lml.from_xsd(person_xsd)
    klass = Lutaml::Lml.compile(lml, namespace: Module.new).fetch("Person")

    parsed = klass.from_xml("<person><name>Ada</name><age>36</age></person>")
    expect(parsed.name).to eq("Ada")
    expect(parsed.age).to eq(36)
    expect(parsed.to_xml).to be_xml_equivalent_to(
      "<person><name>Ada</name><age>36</age></person>",
    )
  end

  it "reads a schema path as well as schema text" do
    path = File.expand_path("../../../fixtures/xml/validate_xml_with_person.xsd", __dir__)
    expect(Lutaml::Lml.from_xsd(path)).to eq(Lutaml::Lml.from_xsd(person_xsd))
  end

  it "keeps a blank-model LML shape for schemas with no supported roots" do
    xsd = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:element name="note" type="xs:string"/>
      </xs:schema>
    XSD
    lml = Lutaml::Lml.from_xsd(xsd)
    expect { Lutaml::Lml.parse_document(lml) }.not_to raise_error
    expect(described_class.root_class(xsd)).to be_nil
  end
end
