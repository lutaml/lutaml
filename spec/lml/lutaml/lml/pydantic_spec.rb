# frozen_string_literal: true

require "spec_helper"
require "lutaml/lml"
require "json"
require "tmpdir"
require "open3"

RSpec.describe "Pydantic v2 import/export bridge" do
  let(:root) { File.expand_path("../../../fixtures/interop/pydantic", __dir__) }
  let(:python_source) { File.read(File.join(root, "models.py")) }
  let(:json_schema_source) { File.read(File.join(root, "person_schema.json")) }

  def python_with_pydantic?
    @python_with_pydantic ||= begin
      _out, _err, status = Open3.capture3("python3", "-c", "import pydantic")
      status.success?
    rescue Errno::ENOENT
      false
    end
  end

  describe "importing Pydantic v2 Python model source" do
    let(:result) { Lutaml::Lml::Pydantic.import(python_source, model_name: "PydanticModels") }
    let(:lml) { result.output }

    it "emits LML declarations for fields, aliases, defaults and collections" do
      expect(lml).to include("models PydanticModels")
      expect(lml).to include("data_type Age")
      expect(lml).to include('definition "Age in years"')
      expect(lml).to include("minimum_value = 0")
      expect(lml).to include("maximum_value = 150")
      expect(lml).to include("enum Status")
      expect(lml).to include('value "in-progress"')
      expect(lml).to include("class Address")
      expect(lml).to include("class Person")
      expect(lml).to include('default = "Unknown"')
      expect(lml).to include("pattern /^[0-9]{5}$/")
      expect(lml).to include("nullable = true")
      expect(lml).to include("default = null")
      expect(lml).to include('collection_kind = "set"')
      expect(lml).to include("values { person, organization }")
      expect(lml).to include('map "full_name" name')
      expect(lml).to include("type date_time")
      expect(lml).to include("type Date")
    end

    it "reports validators, renamed enum members and normalizations explicitly" do
      expect(result.report.refused.map(&:construct)).to include("validator")
      expect(result.report.refused.first.location).to eq("class Person.check_name")
      lossy = result.report.lossy.map(&:construct)
      expect(lossy).to include("enum member")
      normalized = result.report.normalized.map(&:construct)
      expect(normalized).to include(
        "model_config.populate_by_name", "default_factory"
      )
    end

    it "produces LML that parses, validates and compiles in LutaML" do
      document = Lutaml::Lml.parse_document(lml)
      expect(Lutaml::Lml::Validator.violations(document)).to be_empty

      classes = Lutaml::Lml.compile(lml, namespace: Module.new)
      expect(classes.keys).to contain_exactly(
        "Address", "Person", "Status", "Age", "PersonKindValues"
      )
      expect(classes["Person"].attributes).to include(
        :name, :age, :status, :tags, :aliases, :best_friend, :address,
        :score, :kind
      )
      expect(classes["Person"].attributes[:aliases].collection?).to be(true)
    end

    it "round-trips through exported Pydantic Python source to identical LML" do
      exported = Lutaml::Lml::Pydantic.export(lml)
      expect(exported.output).to include("from pydantic import BaseModel, ConfigDict, Field")
      expect(exported.output).to include("class Person(BaseModel):")
      expect(exported.output).to include('Field(..., alias="full_name", description="Display name")')
      expect(exported.output).to include("tags: list[str] = Field(default_factory=list)")
      expect(exported.output).to include("aliases: set[str] = Field(default_factory=set)")
      expect(exported.output).to include("kind: Literal[\"person\", \"organization\"] = \"person\"")
      expect(exported.output).to include("Age = Annotated[int, Field(description=\"Age in years\", ge=0, le=150)]")

      reimported = Lutaml::Lml::Pydantic.import(exported.output, model_name: "PydanticModels")
      expect(reimported.output).to eq(lml)
    end

    it "executes the exported Python model under real Pydantic when available" do
      skip "python3 with pydantic is not available" unless python_with_pydantic?

      exported = Lutaml::Lml::Pydantic.export(lml).output
      Dir.mktmpdir("pydantic-interop") do |dir|
        path = File.join(dir, "generated_models.py")
        File.write(path, exported)
        script = <<~PY
          import importlib.util, json, sys
          spec = importlib.util.spec_from_file_location("generated_models", #{path.inspect})
          mod = importlib.util.module_from_spec(spec)
          sys.modules["generated_models"] = mod
          spec.loader.exec_module(mod)
          person = mod.Person(
              id="1", full_name="Ada", age=36, status=mod.Status.active,
              address=mod.Address(street="Main Street"), joined="2026-01-01",
          )
          schema = mod.Person.model_json_schema()
          print(json.dumps({
              "defs": sorted(schema.get("$defs", {}).keys()),
              "dumped": json.loads(person.model_dump_json()),
          }))
        PY
        stdout, stderr, status = Open3.capture3(
          { "PYTHONDONTWRITEBYTECODE" => "1" }, "python3", "-c", script
        )
        expect(status.success?).to be(true), stderr
        payload = JSON.parse(stdout)
        expect(payload["defs"]).to include("Address", "Person", "Status")
        expect(payload["dumped"]).to include(
          "name" => "Ada", "age" => 36, "status" => "active",
          "kind" => "person"
        )
      end
    end

    it "raises UnsupportedConstructError in strict mode" do
      expect do
        Lutaml::Lml::Pydantic.import(python_source, strict: true)
      end.to raise_error(Lutaml::Lml::Interop::UnsupportedConstructError) do |error|
        expect(error.report.refused.map(&:construct)).to include("validator")
      end
    end
  end

  describe "JSON Schema (Pydantic model_json_schema output) bridge" do
    let(:imported) { Lutaml::Lml::Pydantic.import(json_schema_source, model_name: "JsonSchemaModels") }

    it "imports $defs, refs, anyOf nullability, constraints and uniqueItems" do
      expect(imported.report.findings).to be_empty
      lml = imported.output
      expect(lml).to include("class Address")
      expect(lml).to include("class Person")
      expect(lml).to include("enum Status")
      expect(lml).to include("attribute aliases")
      expect(lml).to include('collection_kind = "set"')
      expect(lml).to include("minimum_value = 0")
      expect(lml).to include("maximum_value = 150")
      expect(lml).to include("pattern /^[0-9]{5}$/")
      expect(lml).to include("type date_time")
      expect(lml).to include("values { person, organization }")

      document = Lutaml::Lml.parse_document(lml)
      expect(Lutaml::Lml::Validator.violations(document)).to be_empty
      classes = Lutaml::Lml.compile(lml, namespace: Module.new)
      expect(classes.keys).to contain_exactly(
        "Address", "Person", "Status", "PersonKindValues"
      )
    end

    it "exports a Pydantic-style JSON Schema that re-imports to identical LML" do
      exported = Lutaml::Lml::Pydantic.export(
        imported.output, format: :json_schema, root: "Person"
      )
      expect(exported.report.findings).to be_empty
      schema = JSON.parse(exported.output)
      expect(schema["title"]).to eq("Person")
      expect(schema["$defs"].keys).to include("Address", "Status", "Person")
      expect(schema["properties"]["status"]).to eq("$ref" => "#/$defs/Status")
      expect(schema["properties"]["age"]).to include(
        "type" => "integer", "minimum" => 0, "maximum" => 150,
      )
      expect(schema["properties"]["aliases"]).to include(
        "type" => "array", "uniqueItems" => true,
      )
      expect(schema["properties"]["best_friend"]["anyOf"]).to include(
        { "$ref" => "#/$defs/Person" }, { "type" => "null" }
      )
      expect(schema["required"]).to contain_exactly(
        "address", "age", "full_name", "id", "joined", "status"
      )

      reimported = Lutaml::Lml::Pydantic.import(exported.output, model_name: "JsonSchemaModels")
      expect(reimported.output).to eq(imported.output)

      reexported = Lutaml::Lml::Pydantic.export(
        reimported.output, format: :json_schema, root: "Person"
      )
      expect(JSON.parse(reexported.output)).to eq(schema)
    end

    it "maps every original fixture keyword into the exported schema" do
      exported = Lutaml::Lml::Pydantic.export(
        imported.output, format: :json_schema, root: "Person"
      ).output
      original = JSON.parse(json_schema_source)
      original_root = original["properties"] || original.dig("$defs", "Person")
      schema = JSON.parse(exported)
      expect(schema["properties"].keys).to match_array(original_root["properties"].keys)
      expect(schema["required"]).to match_array(original_root["required"])
      expect(schema["$defs"].keys).to match_array(original["$defs"].keys)
    end
  end

  describe "API entry points" do
    it "exposes from_pydantic and to_pydantic convenience methods" do
      lml = Lutaml::Lml.from_pydantic(python_source)
      expect(lml).to eq(
        Lutaml::Lml::Pydantic.import(python_source, model_name: "PydanticModels").output,
      )
      python = Lutaml::Lml.to_pydantic(lml)
      expect(python).to include("class Person(BaseModel):")
    end

    it "imports an empty str Enum class body written with pass" do
      source = <<~PY
        from enum import Enum

        class Empty(str, Enum):
            pass
      PY
      result = Lutaml::Lml::Pydantic.import(source, model_name: "EmptyModels")
      expect(result.output).not_to include("enum Empty")
      expect(result.report.refused.map(&:construct)).to eq(["enum"])
      expect(Lutaml::Lml.compile(result.output, namespace: Module.new)).to be_empty
    end

    it "rejects unknown export formats" do
      lml = Lutaml::Lml.from_pydantic(python_source, model_name: "PydanticModels")
      expect do
        Lutaml::Lml::Pydantic.export(lml, format: :unknown)
      end.to raise_error(ArgumentError, /unknown Pydantic export format/)
    end
  end
end
