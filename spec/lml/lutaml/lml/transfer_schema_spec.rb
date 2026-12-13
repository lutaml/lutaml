# frozen_string_literal: true

require "spec_helper"
require "json_schemer"
require "lutaml/lml"
require "rake"
require "tempfile"

Rake.load_rakefile(File.expand_path("../../../../rakelib/lml_schema.rake", __dir__))

RSpec.describe LmlTransferSchema do
  let(:artifact) do
    File.read(described_class.path, encoding: "UTF-8", universal_newline: true)
  end
  let(:validator) { JSONSchemer.schema(JSON.parse(artifact)) }

  it "matches the freshly generated schema after normalizing line endings" do
    expect(artifact).to eq(described_class.generate)
  end

  it "matches the freshly generated schema from a CRLF checkout" do
    generated = described_class.generate
    checkout_bytes = File.binread(described_class.path).gsub(/\r?\n/, "\r\n")
    Tempfile.create do |file|
      File.binwrite(file.path, checkout_bytes)
      allow(described_class).to receive(:path).and_return(file.path)

      expect(artifact).to eq(generated)
    end
  end

  Dir[File.expand_path("../../fixtures/rs3001/*.lml", __dir__)].each do |path|
    it "validates the JSON rendering of #{File.basename(path)}" do
      document = Lutaml::Lml.parse_document(File.read(path))
      errors = validator.validate(JSON.parse(document.to_json)).to_a

      expect(errors).to be_empty, errors.map { |error| error.fetch("error") }.join("\n")
    end
  end
end
