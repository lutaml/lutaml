# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"

RSpec.describe Lutaml::Lml::CompiledModel do
  let(:source) do
    <<~LML
      class Concept {
        name: String
        status: Status
        tags: String [0..*]
      }
      enum Status {
        draft
        final
      }
    LML
  end
  let(:model) { Lutaml::Lml.load(source) }

  it "wraps an inline model's registry without registering default constants" do
    expect(model).to be_an_instance_of(described_class)
    expect(model).to be_a(Lutaml::Lml::LoadedModel)
    expect(model.classes.keys).to contain_exactly("Concept", "Status")
    expect(model[:Concept]).to equal(model.classes["Concept"])
    expect(model[:Concept].name).to eq("Concept")
  end

  it "generates YAML Schema for the keyword root" do
    output = model.to_yaml_schema(root: :Concept, id: "urn:concept",
                                  description: "Concept schema")

    expect(output).to start_with("%YAML 1.1")
    schema = YAML.safe_load(output)
    expect(schema).to include("$ref" => "#/$defs/Concept", "$id" => "urn:concept",
                              "description" => "Concept schema")
    concept = schema.fetch("$defs").fetch("Concept")
    expect(concept.fetch("properties")).to eq(
      "name" => { "type" => %w[string null], "default" => nil },
      "status" => { "$ref" => "#/$defs/Status" },
      "tags" => { "type" => "array", "items" => { "type" => "string" } },
    )
    expect(concept.fetch("required", [])).to be_empty
    expect(schema.dig("$defs", "Status", "properties", "value", "enum"))
      .to eq(%w[draft final])
  end

  it "rejects simultaneous positional and keyword roots" do
    expect { model.to_yaml_schema("Concept", root: :Concept) }
      .to raise_error(ArgumentError, /either positionally or with root:/)
  end

  it "uses an explicit namespace for single-line source" do
    namespace = Module.new
    loaded = Lutaml::Lml.load("class Concept {}", namespace: namespace)

    expect(loaded[:Concept]).to equal(namespace::Concept)
  end
end
