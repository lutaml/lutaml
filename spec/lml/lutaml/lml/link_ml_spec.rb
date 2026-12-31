# frozen_string_literal: true

require "spec_helper"
require "lutaml/lml"
require "json"
require "yaml"

RSpec.describe "LinkML import/export bridge" do
  let(:root) { File.expand_path("../../../fixtures/interop/linkml", __dir__) }
  let(:person_schema) { File.read(File.join(root, "person_schema.yaml")) }
  let(:unsupported_schema) { File.read(File.join(root, "unsupported.yaml")) }

  def parse_yaml(text)
    YAML.safe_load(text)
  end

  describe "importing a representative LinkML schema" do
    let(:result) { Lutaml::Lml::LinkMl.import(person_schema) }
    let(:lml) { result.output }

    it "emits LML declarations for the supported subset" do
      expect(lml).to include('lml "1.0"')
      expect(lml).to include('models person version "1.2.0"')
      expect(lml).to include('title "Person schema"')
      expect(lml).to include('caption "A representative LinkML schema for the interop bridge."')
      expect(lml).to include("data_type Age")
      expect(lml).to include("minimum_value = 0")
      expect(lml).to include("maximum_value = 150")
      expect(lml).to include("enum Status")
      expect(lml).to include('value "in-progress"')
      expect(lml).to include("abstract class Entity")
      expect(lml).to include("class Person < Entity")
      expect(lml).to include("identifier = true")
      expect(lml).to include("pattern /^[^@]+@[^@]+$/")
      expect(lml).to include("type Status")
      expect(lml).to include("type Age")
      expect(lml).to include("default = 0.0")
    end

    it "records the standard linkml:types import as ignored and nothing as refused" do
      expect(result.report.refused?).to be(false)
      expect(result.report.lossy).to be_empty
      expect(result.report.ignored.map(&:location)).to eq(["imports[0]"])
      expect(result.report.lossless?).to be(true)
    end

    it "produces LML that parses, validates and compiles in LutaML" do
      document = Lutaml::Lml.parse_document(lml)
      expect(Lutaml::Lml::Validator.violations(document)).to be_empty

      classes = Lutaml::Lml.compile(lml, namespace: Module.new)
      expect(classes.keys).to contain_exactly("Entity", "Person", "Status", "Age")
      expect(document.classes.find { |klass| klass.name == "Person" }.parent_class).to eq("Entity")
      expect(classes["Person"].attributes).to include(:name, :status, :tags, :email, :age, :score, :best_friend)
      expect(classes["Status"].values.map(&:name)).to eq(%w[active in-progress retired])
    end

    it "round-trips back to an equivalent LinkML schema" do
      export = Lutaml::Lml::LinkMl.export(lml)
      expect(export.report.findings).to be_empty
      schema = parse_yaml(export.output)

      expect(schema["id"]).to eq("https://example.org/person")
      expect(schema["name"]).to eq("person")
      expect(schema["title"]).to eq("Person schema")
      expect(schema["description"]).to eq("A representative LinkML schema for the interop bridge.")
      expect(schema["version"]).to eq("1.2.0")
      expect(schema["default_prefix"]).to eq("person")
      expect(schema["prefixes"]).to include(
        "linkml" => "https://w3id.org/linkml/",
        "person" => "https://example.org/person/",
        "xsd" => "http://www.w3.org/2001/XMLSchema#",
      )
      expect(schema["imports"]).to eq(["linkml:types"])
      expect(schema["types"]["Age"]).to include(
        "typeof" => "integer", "minimum_value" => 0, "maximum_value" => 150,
      )
      expect(schema["enums"]["Status"]["permissible_values"]).to include(
        "active" => { "description" => "Active record" },
        "in-progress" => { "description" => "Work in progress" },
      )
      expect(schema["classes"]["Entity"]).to include(
        "abstract" => true,
        "attributes" => {
          "id" => {
            "description" => "Primary identifier", "range" => "string",
            "required" => true, "identifier" => true
          },
        },
      )
      person = schema["classes"]["Person"]
      expect(person["is_a"]).to eq("Entity")
      expect(person["attributes"]["name"]).to include(
        "description" => "Full display name", "range" => "string",
        "required" => true
      )
      expect(person["attributes"]["email"]["pattern"]).to eq("^[^@]+@[^@]+$")
      expect(person["attributes"]["score"]).to include(
        "range" => "float", "minimum_value" => 0.0, "maximum_value" => 100.0,
        "ifabsent" => "float(0.0)"
      )
      expect(person["attributes"]["best_friend"]["range"]).to eq("Person")
    end

    it "re-imports the exported schema to the identical LML source" do
      exported = Lutaml::Lml::LinkMl.export(lml)
      reimported = Lutaml::Lml::LinkMl.import(exported.output, model_name: "person")
      expect(reimported.output).to eq(lml)
    end

    it "exports to Pydantic Python and re-imports inheritance correctly" do
      python = Lutaml::Lml::Pydantic.export(lml)
      expect(python.output).to include("class Entity(BaseModel):")
      expect(python.output).to include("class Person(Entity):")

      reimported = Lutaml::Lml::Pydantic.import(python.output, model_name: "person")
      expect(reimported.output).to include("class Person < Entity")
      classes = Lutaml::Lml.compile(reimported.output, namespace: Module.new)
      expect(classes.keys).to include("Entity", "Person", "Status", "Age")
    end
  end

  describe "explicit fidelity reporting for unsupported constructs" do
    let(:result) { Lutaml::Lml::LinkMl.import(unsupported_schema) }

    it "reports every unsupported construct instead of dropping it silently" do
      refused = result.report.refused.map { |finding| [finding.construct, finding.location] }
      expect(refused).to include(
        ["import", "imports[1]"],
        ["tree_root", "classes.Record.tree_root"],
        ["class_uri", "classes.Record.class_uri"],
        ["mixins", "classes.Record.mixins"],
        ["unique_keys", "classes.Record.unique_keys"],
        ["rules", "classes.Record.rules"],
        ["aliases", "classes.Record.attributes.payload.aliases"],
        ["any_of", "classes.Record.attributes.payload.any_of"],
        ["slot", "slots.unused_slot"],
      )
    end

    it "still emits and compiles the supported part of the schema" do
      expect(result.output).to include("class Record")
      expect(result.output).to include("identifier = true")
      document = Lutaml::Lml.parse_document(result.output)
      expect(Lutaml::Lml::Validator.violations(document)).to be_empty
      classes = Lutaml::Lml.compile(result.output, namespace: Module.new)
      expect(classes.keys).to eq(["Record"])
    end

    it "raises UnsupportedConstructError in strict mode, carrying the report" do
      expect do
        Lutaml::Lml::LinkMl.import(unsupported_schema, strict: true)
      end.to raise_error(Lutaml::Lml::Interop::UnsupportedConstructError) do |error|
        expect(error.report.refused?).to be(true)
        expect(error.message).to include("classes.Record.tree_root")
      end
    end
  end

  describe "API entry points and report serialization" do
    it "exposes from_linkml / to_linkml convenience methods" do
      lml = Lutaml::Lml.from_linkml(person_schema)
      expect(lml).to eq(Lutaml::Lml::LinkMl.import(person_schema).output)
      expect(Lutaml::Lml.to_linkml(lml)).to include("name: person")
    end

    it "accepts a schema path and a parsed hash" do
      path = File.join(root, "person_schema.yaml")
      expect(Lutaml::Lml::LinkMl.import(path).output).to eq(
        Lutaml::Lml::LinkMl.import(parse_yaml(person_schema)).output,
      )
    end

    it "accepts a loaded LML model as export input" do
      lml = Lutaml::Lml.from_linkml(person_schema)
      loaded = Lutaml::Lml.load(lml)
      expect(Lutaml::Lml::LinkMl.export(loaded).output).to eq(
        Lutaml::Lml::LinkMl.export(lml).output,
      )
    end

    it "serializes the fidelity report as JSON and reloads it" do
      report = Lutaml::Lml::LinkMl.import(unsupported_schema).report
      data = JSON.parse(report.to_json)
      expect(data["direction"]).to eq("import")
      expect(data["source_format"]).to eq("linkml")
      expect(data["target_format"]).to eq("lml")
      expect(data["findings"].map { |finding| finding["disposition"] }).to include("refused")

      reloaded = Lutaml::Lml::Interop::Report.from_json(report.to_json)
      expect(reloaded.findings.length).to eq(report.findings.length)
      expect(reloaded.refused.map(&:location)).to eq(report.refused.map(&:location))

      reloaded_yaml = Lutaml::Lml::Interop::Report.from_yaml(report.to_yaml)
      expect(reloaded_yaml.refused.map(&:location)).to eq(report.refused.map(&:location))
    end
  end
end
