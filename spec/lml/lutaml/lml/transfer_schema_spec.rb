# frozen_string_literal: true

require "spec_helper"
require "json_schemer"
require "lutaml/lml"
require "rake"

Rake.load_rakefile(File.expand_path("../../../../rakelib/lml_schema.rake", __dir__))

RSpec.describe LmlTransferSchema do
  let(:artifact) { File.read(described_class.path, mode: "rb:UTF-8") }
  let(:validator) { JSONSchemer.schema(JSON.parse(artifact)) }

  it "matches the freshly generated schema byte for byte" do
    expect(artifact).to eq(described_class.generate)
  end

  Dir[File.expand_path("../../fixtures/rs3001/*.lml", __dir__)].each do |path|
    it "validates the JSON rendering of #{File.basename(path)}" do
      document = Lutaml::Lml.parse_document(File.read(path))
      errors = validator.validate(JSON.parse(document.to_json)).to_a

      expect(errors).to be_empty, errors.map { |error| error.fetch("error") }.join("\n")
    end
  end
end
