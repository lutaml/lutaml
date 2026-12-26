# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "tmpdir"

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

  it "carries class and attribute definitions into YAML Schema descriptions" do
    loaded = Lutaml::Lml.load(<<~LML)
      class Concept {
        definition { A unit of knowledge. }
        name: String {
          definition {
            The preferred name.
            Used as the public label.
          }
        }
        tags: String [0..*] {
          definition { Labels for discovery. }
        }
        status: Status {
          definition { The publication status. }
        }
      }
      enum Status {
        draft
        final
      }
    LML

    schema = YAML.safe_load(loaded.to_yaml_schema(root: :Concept))
    concept = schema.fetch("$defs").fetch("Concept")
    properties = concept.fetch("properties")

    expect(concept.fetch("description")).to eq("A unit of knowledge.")
    expect(properties.fetch("name").fetch("description"))
      .to eq("The preferred name.\nUsed as the public label.")
    expect(properties.fetch("tags")).to include(
      "description" => "Labels for discovery.",
      "type" => "array", "items" => { "type" => "string" }
    )
    expect(properties.fetch("status")).to include(
      "description" => "The publication status.", "$ref" => "#/$defs/Status",
    )
  end

  it "carries enum values into the definition referenced by an enum-typed attribute" do
    schema = YAML.safe_load(model.to_yaml_schema(root: :Concept))
    status = schema.fetch("$defs").fetch("Concept")
      .fetch("properties").fetch("status")
    definition_name = status.fetch("$ref").delete_prefix("#/$defs/")
    value = schema.fetch("$defs").fetch(definition_name)
      .fetch("properties").fetch("value")

    expect(value.fetch("enum")).to eq(%w[draft final])
    expect(value.fetch("type")).to eq(%w[string null])
  end

  it "uses an explicit namespace for single-line source" do
    namespace = Module.new
    loaded = Lutaml::Lml.load("class Concept {}", namespace: namespace)

    expect(loaded[:Concept]).to equal(namespace::Concept)
  end

  describe "multi-file inputs as documented" do
    let(:dir) { Dir.mktmpdir }
    let(:paths) { [File.join(dir, "concept.lml"), File.join(dir, "status.lml")] }

    before do
      File.write(File.join(dir, "concept.lml"), "class Concept {\n  status: Status\n}")
      File.write(File.join(dir, "status.lml"), "enum Status {\n  draft\n  final\n}")
      Dir.mkdir(File.join(dir, "nested"))
      File.write(File.join(dir, "nested", "extra.lml"), "class Extra {}")
    end

    after { FileUtils.remove_entry(dir) }

    it "loads a directory non-recursively and resolves types across files" do
      loaded = Lutaml::Lml.load(dir)

      expect(loaded).to be_an_instance_of(described_class)
      expect(loaded.classes.keys).to contain_exactly("Concept", "Status")
      expect(loaded[:Concept].attributes[:status].type).to equal(loaded[:Status])
      schema = YAML.safe_load(loaded.to_yaml_schema(root: :Concept))
      expect(schema.fetch("$defs").keys).to contain_exactly("Concept", "Status")
    end

    it "does not register a loaded directory in the Generated namespace" do
      Lutaml::Lml.load(dir)

      expect(defined?(Lutaml::Lml::Generated::Concept)).to be_nil
    end

    context "when loading a path array" do
      before { stub_const("Lutaml::Lml::Generated", Module.new) }

      it "returns a CompiledModel whose types resolve across the files" do
        loaded = Lutaml::Lml.load(paths)

        expect(loaded).to be_an_instance_of(described_class)
        expect(loaded.classes.keys).to contain_exactly("Concept", "Status")
        expect(loaded[:Concept].attributes[:status].type).to equal(loaded[:Status])
        expect(loaded.documents.size).to eq(2)
        schema = YAML.safe_load(loaded.to_yaml_schema(root: :Concept))
        definitions = schema.fetch("$defs")
        status_ref = definitions.fetch(schema.fetch("$ref").delete_prefix("#/$defs/"))
          .dig("properties", "status", "$ref")
        expect(definitions.size).to eq(2)
        expect(definitions.fetch(status_ref.delete_prefix("#/$defs/"))
          .dig("properties", "value", "enum")).to eq(%w[draft final])
      end

      it "registers the classes under the Generated namespace without namespace:" do
        loaded = Lutaml::Lml.load(paths)

        expect(Lutaml::Lml::Generated::Concept).to equal(loaded[:Concept])
        expect(loaded[:Concept].name).to eq("Lutaml::Lml::Generated::Concept")
      end

      it "registers the classes in an explicit namespace" do
        namespace = Module.new
        loaded = Lutaml::Lml.load(paths, namespace: namespace)

        expect(namespace::Concept).to equal(loaded[:Concept])
        expect(Lutaml::Lml::Generated.const_defined?(:Concept, false)).to be false
      end

      it "raises when two files define the same class name" do
        duplicate = File.join(dir, "duplicate.lml")
        File.write(duplicate, "class Concept {}")

        expect { Lutaml::Lml.load([*paths, duplicate]) }
          .to raise_error(ArgumentError, /Lutaml::Lml::Generated::Concept: constant already exists/)
        expect(Lutaml::Lml::Generated.const_defined?(:Concept, false)).to be false
      end
    end

    it "compiles path arrays to a Hash that CompiledModel can wrap for a schema" do
      classes = Lutaml::Lml.compile(paths, namespace: Module.new)

      expect(classes).to be_a(Hash)
      expect(classes.keys).to contain_exactly("Concept", "Status")
      schema = YAML.safe_load(described_class.new(classes).to_yaml_schema(root: :Concept))
      expect(schema.fetch("$defs").size).to eq(2)
    end

    it "compiles a directory recursively" do
      classes = Lutaml::Lml.compile(dir, namespace: Module.new)

      expect(classes.keys).to contain_exactly("Concept", "Status", "Extra")
    end
  end
end
