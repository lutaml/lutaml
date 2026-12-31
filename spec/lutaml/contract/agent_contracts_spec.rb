# frozen_string_literal: true

require "spec_helper"
require "json"
require "json_schemer"
require "bigdecimal"
require "lutaml/contract"
require "lutaml/lml"

# lutaml/lutaml#2100: agent contract layer — JSON Schema 2020-12
# (strict/permissive profiles), MCP tool schemas, ODCS v3.2 contracts and
# versioned contract identities. Every generated document is validated
# against the real standard metaschema (JSONSchemer for 2020-12/OpenAPI
# 3.1/AsyncAPI 3, the vendored ODCS v3.2 schema for ODCS).
module ContractAgentSpec
  class Address < Lutaml::Model::Serializable
    attribute :city, :string, required: true, desc: "City name."
    attribute :zip, :string, pattern: /^\d{5}$/, desc: "Postal code."
    desc "A postal address."
  end

  class Person < Lutaml::Model::Serializable
    attribute :name, :string, required: true, desc: "Full name."
    attribute :age, :integer, desc: "Age in years."
    attribute :score, :float
    attribute :amount, :decimal
    attribute :active, :boolean, default: true
    attribute :kind, :string, values: %w[admin user]
    attribute :tags, :string, collection: true
    attribute :address, Address
    desc "A person record."
  end

  class ChoiceOne < Lutaml::Model::Serializable
    choice(min: 1, max: 1) do
      attribute :email, :string
      attribute :phone, :string
    end
  end

  class SearchRequest < Lutaml::Model::Serializable
    attribute :query, :string, required: true
    attribute :limit, :integer
  end

  class SearchResponse < Lutaml::Model::Serializable
    attribute :items, :string, collection: true
    attribute :total, :integer
  end

  class LambdaDefault < Lutaml::Model::Serializable
    attribute :labels, :string, collection: true, default: -> { [] }
  end

  class NestedChoice < Lutaml::Model::Serializable
    choice(min: 1, max: 1) do
      choice(min: 1, max: 1) do
        attribute :a, :string
        attribute :b, :string
      end
      attribute :c, :string
    end
  end

  class RecursiveNode < Lutaml::Model::Serializable
    attribute :name, :string
  end
  RecursiveNode.attribute :child, RecursiveNode
end

RSpec.describe "agent contract layer (#2100)" do
  let(:contract) { Lutaml::Contract }
  let(:fixture_dir) { File.expand_path("../../fixtures/contracts", __dir__) }

  def definition(schema, name)
    schema.fetch("$defs").fetch(name)
  end

  def schema_errors(schema, doc)
    JSONSchemer.schema(schema).validate(doc).to_a
  end

  def runtime_errors(klass, doc)
    instance = klass.from_json(JSON.generate(doc))
    instance.validate.map { |error| error.class.name }
  rescue StandardError => e
    [e.class.name]
  end

  describe "versioned contract identity" do
    it "binds the model checksum, profile, encoding and generator" do
      identity = contract.identity(ContractAgentSpec::Person)
      annotation = identity.to_annotation

      expect(annotation).to include(
        "format" => "lutaml-contract-identity-1",
        "model_checksum" => a_string_starting_with("sha256:"),
        "profile" => "permissive",
        "encoding" => "ruby-native-v1",
        "generator" => "lutaml-contract/1",
        "roots" => ["ContractAgentSpec::Person@default"],
      )
      expect(annotation["id"]).to match(/\Asha256:\h{64}\z/)
      expect(identity.generator).to eq("lutaml-contract/1")
    end

    it "is stable for the same declaration and profile" do
      first = contract.identity(ContractAgentSpec::Person, profile: :strict)
      second = contract.identity(ContractAgentSpec::Person, profile: :strict)

      expect(first.id).to eq(second.id)
      expect(first.model_checksum).to eq(second.model_checksum)
    end

    it "changes the id with the profile or encoding but not the model checksum" do
      base = contract.identity(ContractAgentSpec::Person)
      strict = contract.identity(ContractAgentSpec::Person, profile: :strict)
      portable = contract.identity(ContractAgentSpec::Person, encoding: :portable)

      expect(strict.model_checksum).to eq(base.model_checksum)
      expect(strict.id).not_to eq(base.id)
      expect(portable.id).not_to eq(base.id)
      expect(portable.model_checksum).to eq(base.model_checksum)
    end

    it "changes the model checksum when the declaration changes" do
      base = contract.identity(ContractAgentSpec::Person)
      request = contract.identity(ContractAgentSpec::SearchRequest)

      expect(request.model_checksum).not_to eq(base.model_checksum)
      expect(request.id).not_to eq(base.id)
    end

    it "refuses a model with a Proc default without evaluating it" do
      expect { contract.identity(ContractAgentSpec::LambdaDefault) }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:lambda_default)
        end
      expect { contract.json_schema_hash(ContractAgentSpec::LambdaDefault) }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:lambda_default)
        end
    end
  end

  describe "JSON Schema 2020-12 export" do
    let(:schema) { contract.json_schema_hash(ContractAgentSpec::Person) }
    let(:strict_schema) do
      contract.json_schema_hash(ContractAgentSpec::Person, profile: :strict)
    end
    let(:portable_schema) do
      contract.json_schema_hash(ContractAgentSpec::Person, encoding: :portable)
    end

    it "emits a valid JSON Schema 2020-12 document with the contract identity" do
      expect(JSONSchemer.valid_schema?(schema)).to be(true)
      expect(schema["$schema"]).to eq("https://json-schema.org/draft/2020-12/schema")
      expect(schema["$ref"]).to eq("#/$defs/ContractAgentSpec_Person")
      expect(schema["x-lutaml-contract"]).to eq(
        contract.identity(ContractAgentSpec::Person).to_annotation,
      )
      expect(definition(schema, "ContractAgentSpec_Person")["description"])
        .to eq("A person record.")
    end

    it "carries required attributes, nested descriptions and enum constraints" do
      person = definition(schema, "ContractAgentSpec_Person")
      address = definition(schema, "ContractAgentSpec_Address")

      expect(person["required"]).to eq(["name"])
      expect(address["required"]).to eq(["city"])
      expect(person["properties"]["name"]["description"]).to eq("Full name.")
      expect(person["properties"]["kind"]).to include(
        "type" => %w[string null],
        "enum" => ["admin", "user", nil],
      )
      expect(person["properties"]["tags"]).to eq("type" => %w[array null], "items" => { "type" => "string" })
      expect(person["properties"]["age"]["minLength"]).to be_nil
    end

    it "matches LutaML runtime validation on shared fixtures" do
      fixtures = {
        valid: { "name" => "Ann", "age" => 3, "address" => { "city" => "X" } },
        missing_required: { "age" => 3 },
        empty_required: { "name" => "" },
        bad_enum: { "name" => "Ann", "kind" => "boss" },
        null_optional_enum: { "name" => "Ann", "kind" => nil },
        null_optional_model: { "name" => "Ann", "address" => nil },
        null_optional_collection: { "name" => "Ann", "tags" => nil },
        nested_required_missing: { "name" => "Ann", "address" => {} },
        bad_pattern: { "name" => "Ann", "address" => { "city" => "X", "zip" => "abc" } },
        unknown_key: { "name" => "Ann", "bogus" => 1 },
      }

      fixtures.each do |label, doc|
        schema_valid = schema_errors(schema, doc).empty?
        runtime_valid = runtime_errors(ContractAgentSpec::Person, doc).empty?
        expect(schema_valid).to eq(runtime_valid),
                                "#{label}: schema=#{schema_valid} runtime=#{runtime_valid}"
      end
    end

    it "closes objects only in the strict profile" do
      permissive_person = definition(schema, "ContractAgentSpec_Person")
      strict_person = definition(strict_schema, "ContractAgentSpec_Person")

      expect(permissive_person["additionalProperties"]).to be(true)
      expect(strict_person["additionalProperties"]).to be(false)
      doc = { "name" => "Ann", "bogus" => 1 }
      expect(schema_errors(schema, doc)).to be_empty
      expect(schema_errors(strict_schema, doc)).not_to be_empty
      expect(JSONSchemer.valid_schema?(strict_schema)).to be(true)
    end

    it "encodes exact numbers as strings only in the portable profile" do
      person = definition(portable_schema, "ContractAgentSpec_Person")
      expect(JSONSchemer.valid_schema?(portable_schema)).to be(true)
      expect(person["properties"]["age"]).to include(
        "type" => %w[string null],
        "pattern" => "^-?(?:0|[1-9][0-9]*)$",
      )
      expect(person["properties"]["score"]).to include(
        "type" => %w[string null],
        "pattern" => "^-?\\d+\\.\\d+(?:e-?\\d+)?$",
      )
      expect(person["properties"]["amount"]).to include(
        "type" => %w[string null],
        "pattern" => "^-?\\d+\\.\\d+$",
      )

      instance = ContractAgentSpec::Person.new(
        name: "Ann", age: 3, score: 1.5, amount: BigDecimal("2.50"),
      )
      portable = Lutaml::Model::Lml.portable_json(instance)
      expect(schema_errors(portable_schema, JSON.parse(portable))).to be_empty
      expect(schema_errors(schema, JSON.parse(portable))).not_to be_empty
      expect(schema_errors(schema, JSON.parse(instance.to_json))).to be_empty
      expect(schema_errors(portable_schema, JSON.parse(instance.to_json))).not_to be_empty
    end

    it "enforces choice bounds like runtime validation and refuses nested choices" do
      choice_schema = contract.json_schema_hash(ContractAgentSpec::ChoiceOne)
      expect(JSONSchemer.valid_schema?(choice_schema)).to be(true)
      {
        {} => false,
        { "email" => "a" } => true,
        { "email" => "a", "phone" => "b" } => false,
        { "email" => nil } => false,
      }.each do |doc, expected|
        expect(schema_errors(choice_schema, doc).empty?).to eq(expected),
                                                             "#{doc.inspect} should be #{expected}"
        instance = ContractAgentSpec::ChoiceOne.from_json(JSON.generate(doc))
        expect(instance.validate.empty?).to eq(expected)
      end

      expect { contract.json_schema_hash(ContractAgentSpec::NestedChoice) }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:nested_choice_schema)
        end
    end

    it "projects LML compiled declarations with cardinality bounds" do
      loaded = Lutaml::Lml.load(<<~LML)
        class Concept {
          name: String [1]
          tags: String [1..3]
          related: RelatedConcept [0..*]
        }
        class RelatedConcept {
          id: String [1]
        }
      LML
      lml_schema = contract.json_schema_hash(loaded, root: "Concept")
      expect(JSONSchemer.valid_schema?(lml_schema)).to be(true)
      concept = definition(lml_schema, "Concept")
      expect(concept["required"]).to include("name")
      expect(concept["properties"]["tags"]).to include("minItems" => 1, "maxItems" => 3)
      expect(concept["properties"]["related"]["type"]).to eq(%w[array null])
      expect(concept["properties"]["related"]["items"]).to eq("$ref" => "#/$defs/RelatedConcept")
      expect(lml_schema["x-lutaml-contract"]["roots"]).to eq(["Concept@default"])
    end
  end

  describe "MCP tool definitions" do
    let(:tool) do
      contract.mcp_tool(
        ContractAgentSpec::SearchRequest,
        output: ContractAgentSpec::SearchResponse,
        name: "search_items",
        description: "Search items by query.",
      )
    end

    it "emits inputSchema and outputSchema valid under JSON Schema 2020-12" do
      expect(tool["name"]).to eq("search_items")
      expect(tool["description"]).to eq("Search items by query.")
      expect(JSONSchemer.valid_schema?(tool["inputSchema"])).to be(true)
      expect(JSONSchemer.valid_schema?(tool["outputSchema"])).to be(true)
      expect(definition(tool["inputSchema"], "ContractAgentSpec_SearchRequest")["required"])
        .to eq(["query"])
      expect(tool["inputSchema"]["x-lutaml-contract"]).to eq(
        tool.dig("_meta", "x-lutaml-contract"),
      )
      expect(tool.dig("_meta", "x-lutaml-contract", "roots"))
        .to eq(["ContractAgentSpec::SearchRequest@default",
                "ContractAgentSpec::SearchResponse@default"])
    end

    it "omits outputSchema when no output model is declared" do
      single = contract.mcp_tool(ContractAgentSpec::SearchRequest)
      expect(single).not_to have_key("outputSchema")
      expect(single["name"]).to eq("search_request")
      expect(single.dig("_meta", "x-lutaml-contract", "roots"))
        .to eq(["ContractAgentSpec::SearchRequest@default"])
    end

    it "lists one tool per root and validates names" do
      list = contract.mcp_tools([ContractAgentSpec::SearchRequest,
                                 ContractAgentSpec::SearchResponse])
      expect(list["tools"].map { |entry| entry["name"] })
        .to eq(%w[search_request search_response])
      expect { contract.mcp_tool(ContractAgentSpec::SearchRequest, name: "bad name!") }
        .to raise_error(ArgumentError, /invalid MCP tool name/)
    end
  end

  describe "ODCS v3.2 contract export" do
    let(:odcs_schema) { JSON.parse(File.read(File.join(fixture_dir, "odcs-json-schema-v3.2.0.json"))) }
    let(:document) { contract.odcs(ContractAgentSpec::Person) }

    it "validates against the ODCS v3.2 JSON Schema" do
      errors = JSONSchemer.schema(odcs_schema).validate(document).to_a
      expect(errors.map { |e| [e["data_pointer"], e["error"]] }).to be_empty
    end

    it "carries schema, semantics, quality metadata and the contract identity" do
      expect(document).to include(
        "version" => "1.0.0",
        "apiVersion" => "v3.2.0",
        "kind" => "DataContract",
        "name" => "person",
      )
      identity = document["customProperties"].find do |prop|
        prop["property"] == "lutamlContractIdentity"
      end
      expect(identity["value"]).to eq(
        contract.identity(ContractAgentSpec::Person).to_annotation,
      )

      person = document["schema"].first
      expect(person).to include("name" => "Person", "logicalType" => "object",
                                "description" => "A person record.")
      props = person["properties"].to_h { |prop| [prop["name"], prop] }
      expect(props["name"]).to include("logicalType" => "string", "required" => true,
                                       "description" => "Full name.")
      expect(props["age"]).to include("logicalType" => "integer")
      expect(props["amount"]).to include("logicalType" => "number")
      expect(props["kind"]["enum"]).to eq([{ "value" => "admin" }, { "value" => "user" }])
      expect(props["tags"]).to include("logicalType" => "array")
      expect(props["tags"]["items"]).to include("logicalType" => "string")
      expect(props["address"]).to include("logicalType" => "object")
      expect(props["address"]["properties"].map { |prop| prop["name"] })
        .to eq(%w[city zip])
      quality = props["name"]["quality"]
      expect(quality.first).to include("type" => "library", "metric" => "nullValues")
      address_props = props["address"]["properties"].to_h { |prop| [prop["name"], prop] }
      expect(address_props["city"]).to include("required" => true)
      expect(address_props["city"]["quality"].first).to include("metric" => "nullValues")
    end

    it "round-trips the modeled schema metadata through an LML import" do
      result = contract.import(document)
      expect(result.models).to contain_exactly("Person", "Address")
      expect(result.lml).to include("class Person {")
      expect(result.lml).to include("attribute name {")
      expect(result.lml).to include("type String")
      expect(result.lml).to include("cardinality 1")
      expect(result.lml).to include("definition { Full name. }")
      expect(result.lml).not_to include("values {")
      expect(result.identity).to eq(
        document["customProperties"].first["value"],
      )
      enum_entry = result.report.lossy_entries.find { |entry| entry.kind == "enum" }
      expect(enum_entry.path).to eq("Person.kind")
      expect(enum_entry.detail).to include('["admin", "user"]')
      classes = result.classes
      expect(classes.keys).to contain_exactly("Person", "Address")
    end

    it "refuses recursive models that ODCS cannot inline" do
      expect { contract.odcs(ContractAgentSpec::RecursiveNode) }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:recursive_schema)
        end
    end
  end

  describe "OpenAPI 3.1 and AsyncAPI 3 components" do
    it "emits a valid OpenAPI 3.1 document with rewritten component refs" do
      doc = contract.openapi(ContractAgentSpec::Person)
      errors = JSONSchemer.openapi31_document.validate(doc).to_a
      expect(errors.map { |e| [e["data_pointer"], e["error"]] }).to be_empty
      schemas = doc.dig("components", "schemas")
      expect(schemas.keys).to contain_exactly("ContractAgentSpec_Person",
                                              "ContractAgentSpec_Address")
      expect(schemas["ContractAgentSpec_Person"]["properties"]["address"]["anyOf"])
        .to eq([{ "type" => "null" },
                { "$ref" => "#/components/schemas/ContractAgentSpec_Address" }])
      expect(doc["x-lutaml-contract"]).to eq(
        contract.identity(ContractAgentSpec::Person).to_annotation,
      )
    end

    it "emits an AsyncAPI 3 document valid against the AsyncAPI 3.0 schema" do
      doc = contract.asyncapi(ContractAgentSpec::Person)
      asyncapi_schema = JSON.parse(
        File.read(File.join(fixture_dir, "asyncapi-3.0.0-schema.json")),
      )
      # The upstream schema spells draft-07 without the trailing "#";
      # JSONSchemer's built-in registry keys the meta-schema by its
      # canonical URI, so normalize the dialect pointer on the copy under
      # test (the fixture stays byte-identical to upstream).
      asyncapi_schema["$schema"] = "http://json-schema.org/draft-07/schema#"
      definitions = asyncapi_schema.fetch("definitions")
      resolver = proc do |uri|
        key = uri.to_s
        definitions.fetch(key) { definitions.fetch(key.sub(/\Ahttp:/, "https:")) }
      end
      errors = JSONSchemer.schema(asyncapi_schema, ref_resolver: resolver).validate(doc).to_a
      expect(errors.map { |e| [e["data_pointer"], e["error"]] }).to be_empty
      expect(doc["asyncapi"]).to eq("3.0.0")
      expect(doc.dig("components", "schemas", "ContractAgentSpec_Address")).to be_a(Hash)
      expect(doc["x-lutaml-contract"]).to eq(
        contract.identity(ContractAgentSpec::Person).to_annotation,
      )
    end

    it "rejects unknown formats with a named refusal" do
      expect { contract.export(ContractAgentSpec::Person, format: "soap") }
        .to raise_error(Lutaml::Contract::UnsupportedError) do |error|
          expect(error.reason).to eq(:unknown_format)
        end
    end
  end

  describe "profile validation" do
    it "refuses unknown profiles and encodings" do
      expect { contract.identity(ContractAgentSpec::Person, profile: :loose) }
        .to raise_error(Lutaml::Contract::ProfileError, /unknown contract profile/)
      expect { contract.identity(ContractAgentSpec::Person, encoding: :binary) }
        .to raise_error(Lutaml::Contract::ProfileError, /unknown contract encoding/)
    end
  end
end
