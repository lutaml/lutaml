# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"

# lutaml/lutaml#1628: a malformed transfer document must fail with an
# LML structured diagnostic that names the transfer format, with the
# underlying parser failure preserved as the cause and its line number
# when the parser reports one. Valid transfers are unaffected.
RSpec.describe "LML transfer parse diagnostics" do
  def document
    Lutaml::Lml.parse_document("lml \"1.0\"\nmodels M {\n  class A {}\n}\n")
  end

  %i[json yaml xml].each do |format|
    it "raises a transfer diagnostic for a malformed #{format} document" do
      expect do
        Lutaml::Lml::Document.public_send(:"from_#{format}", "{ broken")
      end.to raise_error(Lutaml::Lml::ParsingError) { |error|
        expect(error.diagnostic.code).to eq("transfer/LML-T01")
        expect(error.message).to include(format.to_s)
        expect(error.cause).to be_a(Lutaml::Model::InvalidFormatError)
      }
    end
  end

  it "reports the parser's line number when it carries one" do
    expect do
      Lutaml::Lml::Document.from_yaml("---\nlml_version: 1.0\nbad key: [\n")
    end.to raise_error(Lutaml::Lml::ParsingError) { |error|
      expect(error.diagnostic.message).to match(/line \d+/)
    }
  end

  it "leaves valid transfers unaffected" do
    document = Lutaml::Lml.parse_document(
      "lml \"1.0\"\nmodels Shop {\n  class Item { attribute name, String }\n}\n",
    )

    expect(Lutaml::Lml::Document.from_json(document.to_json).lml_version).to eq("1.0")
    expect(Lutaml::Lml::Document.from_yaml(document.to_yaml).lml_version).to eq("1.0")
    expect(Lutaml::Lml::Document.from_xml(document.to_xml).lml_version).to eq("1.0")
  end
end
