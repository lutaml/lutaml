# frozen_string_literal: true

require "spec_helper"
require "json"
require "json_schemer"
require "yaml"
require "stringio"
require "tmpdir"
require "lutaml/contract"
require "lutaml/lml"

# lutaml/lutaml#2105: one contract bridge for JSON Schema 2020-12, OpenAPI
# 3.1 components, AsyncAPI 3 components, MCP tool schemas and ODCS v3.2:
# import to LML, generate runtime code, round-trip data, report lossy
# conversions explicitly, refuse unsupported constructs by name, and diff
# breaking changes between contract versions.
module ContractBridgeSpec
  class Address < Lutaml::Model::Serializable
    attribute :city, :string, required: true, desc: "City name."
    attribute :zip, :string, desc: "Postal code."
    desc "A postal address."
  end

  class Person < Lutaml::Model::Serializable
    attribute :name, :string, required: true, desc: "Full name."
    attribute :age, :integer, desc: "Age in years."
    attribute :active, :boolean
    attribute :tags, :string, collection: true, desc: "Tags."
    attribute :address, Address, desc: "Home address."
    desc "A person record."
  end

  class Rich < Lutaml::Model::Serializable
    attribute :code, :string, pattern: /^[A-Z]{3}$/
    attribute :score, :integer
    attribute :kind, :string, values: %w[a b]
  end

  class DiffOld < Lutaml::Model::Serializable
    attribute :name, :string, required: true
    attribute :age, :integer
    attribute :legacy, :string
    attribute :kind, :string, values: %w[a b]
  end

  class DiffNew < Lutaml::Model::Serializable
    attribute :name, :string, required: true
    attribute :age, :string
    attribute :kind, :string, values: %w[a]
    attribute :extra, :string, required: true
  end

  class DiffSafe < Lutaml::Model::Serializable
    attribute :name, :string, required: true
    attribute :age, :integer
    attribute :legacy, :string
    attribute :kind, :string, values: %w[a b c]
    attribute :optional, :string
  end
end

RSpec.describe "unified contract bridge (#2105)" do
  let(:contract) { Lutaml::Contract }

  def schema_errors(schema, doc)
    JSONSchemer.schema(schema).validate(doc).to_a
  end

  def definition(schema, name)
    schema.fetch("$defs").fetch(name)
  end

  describe "contract import to LML and generated runtime code" do
    it "round-trips a JSON Schema through LML, compiled classes and generated Ruby" do
      source = contract.json_schema_hash(ContractBridgeSpec::Person)
      result = contract.import(source)
      expect(result.format).to eq(:json_schema)
      expect(result.identity).to eq(contract.identity(ContractBridgeSpec::Person).to_annotation)
      expect(result.models).to contain_exactly("ContractBridgeSpecPerson",
                                               "ContractBridgeSpecAddress")
      expect(result.root_names).to eq(["ContractBridgeSpecPerson"])
      expect(result.lml).to include("class ContractBridgeSpecPerson {")
      expect(result.lml).to include("definition { A person record. }")
      expect(result.lml).to include("cardinality 1")
      expect(result.lml).to include("type ContractBridgeSpecAddress")
      expect(result.lml).to include("attribute tags {")

      classes = result.classes
      person = classes.fetch("ContractBridgeSpecPerson")
      fixture = {
        "name" => "Ann", "age" => 3, "tags" => %w[a b],
        "address" => { "city" => "X" }
      }
      parsed = person.from_json(JSON.generate(fixture))
      expect(parsed.name).to eq("Ann")
      expect(parsed.age).to eq(3)
      expect(parsed.tags).to eq(%w[a b])
      expect(parsed.address.city).to eq("X")
      expect(JSON.parse(parsed.to_json)).to eq(fixture)

      expect(result.report.lossy_entries.map(&:kind).uniq).to contain_exactly("name", "constraint")
    end

    it "re-exports a structurally equivalent JSON Schema from the imported model" do
      source = contract.json_schema_hash(ContractBridgeSpec::Person)
      result = contract.import(source)
      reexported = contract.json_schema_hash(
        result.classes.values_at("ContractBridgeSpecPerson", "ContractBridgeSpecAddress"),
      )
      expect(JSONSchemer.valid_schema?(reexported)).to be(true)

      original_person = definition(source, "ContractBridgeSpec_Person")
      new_person = definition(reexported, "ContractBridgeSpecPerson")
      expect(new_person["required"]).to eq(original_person["required"])
      expect(new_person["description"]).to eq(original_person["description"])
      %w[name age active].each do |prop|
        expect(new_person["properties"][prop]["type"])
          .to eq(original_person["properties"][prop]["type"])
        expect(new_person["properties"][prop]["description"])
          .to eq(original_person["properties"][prop]["description"])
      end
      expect(new_person["properties"]["tags"]["type"])
        .to eq(original_person["properties"]["tags"]["type"])
      expect(new_person["properties"]["address"]["anyOf"].last["$ref"])
        .to end_with("ContractBridgeSpecAddress")

      original_address = definition(source, "ContractBridgeSpec_Address")
      new_address = definition(reexported, "ContractBridgeSpecAddress")
      expect(new_address["required"]).to eq(original_address["required"])
      expect(new_address["properties"].keys)
        .to eq(original_address["properties"].keys)
      expect(new_address["description"]).to eq(original_address["description"])
    end

    it "generates standalone Ruby runtime code from the LML model" do
      source = contract.json_schema_hash(ContractBridgeSpec::Person)
      result = contract.import(source)
      sources = result.ruby_source(namespace: "ContractBridgeGen")
      expect(sources.keys).to include(
        "contract_bridge_gen.rb", "contract_bridge_gen/contract_bridge_spec_person.rb"
      )
      expect(sources["contract_bridge_gen/contract_bridge_spec_person.rb"])
        .to include("class ContractBridgeSpecPerson")
      expect(sources["contract_bridge_gen/contract_bridge_spec_person.rb"])
        .to include("attribute :name")
      expect(sources["contract_bridge_gen/contract_bridge_spec_person.rb"])
        .to include('desc: "Full name."')
      Dir.mktmpdir("contract-ruby") do |dir|
        paths = result.ruby_source(namespace: "ContractBridgeGen", out_dir: dir)
        expect(paths).not_to be_empty
        expect(File.file?(File.join(dir, "contract_bridge_gen.rb"))).to be(true)
      end
    end

    it "imports OpenAPI 3.1 components and MCP tool schemas" do
      openapi = contract.openapi(ContractBridgeSpec::Person)
      from_openapi = contract.import(openapi)
      expect(from_openapi.format).to eq(:openapi)
      expect(from_openapi.models).to contain_exactly("ContractBridgeSpecPerson",
                                                     "ContractBridgeSpecAddress")
      expect(from_openapi.lml).to include("class ContractBridgeSpecPerson {")

      tool = contract.mcp_tool(ContractBridgeSpec::Person, name: "person_lookup")
      from_mcp = contract.import({ "tools" => [tool] })
      expect(from_mcp.format).to eq(:mcp)
      expect(from_mcp.models).to contain_exactly("ContractBridgeSpecPerson",
                                                 "ContractBridgeSpecAddress")
      expect(from_mcp.root_names).to eq(["ContractBridgeSpecPerson"])
      expect(from_mcp.identity).to eq(tool.dig("_meta", "x-lutaml-contract"))

      asyncapi = contract.asyncapi(ContractBridgeSpec::Person)
      from_asyncapi = contract.import(asyncapi)
      expect(from_asyncapi.format).to eq(:asyncapi)
      expect(from_asyncapi.models).to contain_exactly("ContractBridgeSpecPerson",
                                                      "ContractBridgeSpecAddress")
    end

    it "imports an ODCS v3.2 contract, preserving types, requiredness and metadata" do
      document = contract.odcs(ContractBridgeSpec::Person)
      result = contract.import(document)
      expect(result.format).to eq(:odcs)
      expect(result.models).to contain_exactly("Person", "Address")
      expect(result.root_names).to contain_exactly("Person")
      expect(result.lml).to include("class Person {")
      expect(result.lml).to include("attribute name {")
      expect(result.lml).to include("type Integer")
      expect(result.lml).to include("type Boolean")
      expect(result.lml).to include("cardinality 1")
      expect(result.lml).to include("attribute active {")
      expect(result.lml).to include("attribute tags {")
      expect(result.identity).to eq(
        document["customProperties"].first["value"],
      )
      expect(result.report.lossy_entries.map(&:kind)).to include("mapping")
      expect(result.classes.keys).to contain_exactly("Person", "Address")
    end

    it "reports lossy conversions explicitly" do
      source = {
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "x-lutaml-contract" => { "id" => "sha256:#{'0' * 64}" },
        "$defs" => {
          "RichThing" => {
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["code"],
            "properties" => {
              "code" => {
                "type" => "string", "pattern" => "^[A-Z]{3}$",
                "minLength" => 3, "format" => "uuid"
              },
              "score" => { "type" => "integer", "minimum" => 1 },
              "kind" => { "type" => "string", "enum" => %w[a b] },
            },
          },
        },
      }
      result = contract.import(source)
      kinds = result.report.lossy_entries.map(&:kind)
      paths = result.report.lossy_entries.map(&:path)
      expect(result.report.lossy?).to be(true)
      expect(kinds).to include("closure", "constraint", "format", "enum")
      expect(paths).to include("RichThing", "RichThing.score", "RichThing.code",
                               "RichThing.kind")
      expect(result.report.preserved).to include(
        "contract identity", "description", "required", "types",
        "collection bounds"
      )
      expect(result.lml).to include("pattern /^[A-Z]{3}$/")
      expect(result.lml).not_to include("values {")
      expect(result.lml).to include("cardinality 1")
    end

    it "refuses unsupported constructs with named reasons" do
      union_schema = {
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$defs" => {
          "Thing" => {
            "type" => "object",
            "properties" => {
              "value" => {
                "anyOf" => [{ "type" => "string" }, { "type" => "integer" }],
              },
            },
          },
        },
      }
      expect { contract.import(union_schema) }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:union_type)
        end

      external = {
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$defs" => {
          "Thing" => {
            "type" => "object",
            "properties" => { "other" => { "$ref" => "other.json#/Thing" } },
          },
        },
      }
      expect { contract.import(external) }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:external_ref)
        end

      map = {
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$defs" => {
          "Thing" => {
            "type" => "object",
            "properties" => {
              "labels" => {
                "type" => "object",
                "additionalProperties" => { "type" => "string" },
              },
            },
          },
        },
      }
      expect { contract.import(map) }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:map_type)
        end

      draft7 = {
        "$schema" => "http://json-schema.org/draft-07/schema#",
        "type" => "object",
        "properties" => { "name" => { "type" => "string" } },
      }
      expect { contract.import(draft7) }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:unsupported_dialect)
        end
    end
  end

  describe "contract diff" do
    def rename_defs(doc, from, to)
      copy = JSON.parse(JSON.generate(doc))
      if copy["$defs"]
        copy["$defs"][to] = copy["$defs"].delete(from)
      elsif copy.dig("components", "schemas")
        copy["components"]["schemas"][to] = copy["components"]["schemas"].delete(from)
      elsif copy["schema"].is_a?(Array)
        copy["schema"].each { |entry| entry["name"] = to if entry["name"] == from }
      elsif copy["tools"].is_a?(Array)
        fields = %w[inputSchema outputSchema]
        copy["tools"].each do |tool|
          fields.each do |field|
            schema = tool[field]
            next unless schema.is_a?(Hash) && schema["$defs"]

            schema["$defs"][to] = schema["$defs"].delete(from)
          end
        end
      end
      rewrite_refs(copy, from, to)
      copy
    end

    def rewrite_refs(node, from, to)
      case node
      when Hash
        node.each do |key, value|
          if key == "$ref" && value.is_a?(String)
            node[key] = value
              .sub("#/$defs/#{from}", "#/$defs/#{to}")
              .sub("#/components/schemas/#{from}", "#/components/schemas/#{to}")
          else
            rewrite_refs(value, from, to)
          end
        end
      when Array then node.each { |item| rewrite_refs(item, from, to) }
      end
    end

    def old_schema
      rename_defs(
        contract.json_schema_hash(ContractBridgeSpec::DiffOld),
        "ContractBridgeSpec_DiffOld", "Item"
      )
    end

    def new_schema
      rename_defs(
        contract.json_schema_hash(ContractBridgeSpec::DiffNew),
        "ContractBridgeSpec_DiffNew", "Item"
      )
    end

    def safe_schema
      rename_defs(
        contract.json_schema_hash(ContractBridgeSpec::DiffSafe),
        "ContractBridgeSpec_DiffSafe", "Item"
      )
    end

    it "detects breaking changes between model versions" do
      result = contract.diff(old_schema, new_schema)
      expect(result.breaking?).to be(true)
      changes = result.to_h["changes"]
      expect(changes.map { |change| change["change"] }).to include(
        "property_removed", "type_changed", "required_property_added",
        "enum_narrowed"
      )
      expect(changes.select { |change| change["breaking"] }.map { |c| c["path"] })
        .to include("Item.age", "Item.legacy", "Item.kind", "Item.extra")
      expect(result.to_h.dig("summary", "breaking")).to be >= 4
    end

    it "classifies additive and widening changes as non-breaking" do
      result = contract.diff(old_schema, safe_schema)
      expect(result.breaking?).to be(false)
      expect(result.to_h["changes"].map { |change| change["change"] })
        .to include("property_added", "enum_widened")
    end

    it "diffs contract documents from OpenAPI, ODCS and MCP exports" do
      openapi_result = contract.diff(
        rename_defs(contract.openapi(ContractBridgeSpec::DiffOld),
                    "ContractBridgeSpec_DiffOld", "Item"),
        rename_defs(contract.openapi(ContractBridgeSpec::DiffNew),
                    "ContractBridgeSpec_DiffNew", "Item"),
      )
      expect(openapi_result.breaking?).to be(true)

      odcs_result = contract.diff(
        rename_defs(contract.odcs(ContractBridgeSpec::DiffOld), "DiffOld", "Item"),
        rename_defs(contract.odcs(ContractBridgeSpec::DiffNew), "DiffNew", "Item"),
      )
      expect(odcs_result.breaking?).to be(true)
      expect(odcs_result.to_h["changes"].map { |change| change["change"] })
        .to include("property_removed")

      old_tools = contract.mcp_tools(ContractBridgeSpec::DiffOld)
      new_tools = contract.mcp_tools(ContractBridgeSpec::DiffNew)
      old_tools["tools"].each { |tool| tool["name"] = "item" }
      new_tools["tools"].each { |tool| tool["name"] = "item" }
      old_def = old_tools.dig("tools", 0, "inputSchema", "$defs").keys.first
      new_def = new_tools.dig("tools", 0, "inputSchema", "$defs").keys.first
      old_tools = rename_defs(old_tools, old_def, "Item")
      new_tools = rename_defs(new_tools, new_def, "Item")
      old_tools["tools"].each { |tool| tool["inputSchema"]["$ref"] = "#/$defs/Item" }
      new_tools["tools"].each { |tool| tool["inputSchema"]["$ref"] = "#/$defs/Item" }
      mcp_result = contract.diff(old_tools, new_tools)
      expect(mcp_result.breaking?).to be(true)
    end

    it "parses YAML contract documents and refuses invalid ones" do
      odcs = contract.odcs(ContractBridgeSpec::DiffOld)
      yaml_text = YAML.dump(odcs)
      result = contract.diff(yaml_text, odcs)
      expect(result.breaking?).to be(false)

      expect { contract.diff("not: [valid", "kind: thing") }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:invalid_document)
        end
    end
  end
end
