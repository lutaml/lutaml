# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"

module GlossaristFixtures
  ROOT = File.expand_path(
    "../../fixtures/real_world/glossarist-concept-model", __dir__
  )

  def self.files
    Dir.glob("#{ROOT}/**/*.lutaml")
  end

  def self.schema_paths
    paths = Dir.glob("#{ROOT}/{concepts,data_types,basic_document}/**/*.lutaml")
    # Keep the subset from "LML parser: parse Glossarist TextElementType.lutaml".
    # The corrected fixture also runs in the whole-model example below.
    paths - [File.join(ROOT, "basic_document/TextElementType.lutaml")]
  end

  def self.name_of(path)
    path.delete_prefix("#{ROOT}/")
  end

  def self.wrap(content)
    content.strip.start_with?("diagram") ? content : "diagram Test {\n#{content}\n}"
  end

  def self.combined_source(paths)
    wrap(paths.map { |path| File.read(path) }.join("\n"))
  end
end

# Glossarist concept-model (glossarist/concept-model/models) as a real-world
# LML corpus: does it parse, compile and turn into a YAML Schema?
# See lutaml/lutaml#1478.
RSpec.describe "Glossarist concept-model LML to YAML Schema" do
  describe "parsing every fixture" do
    it "finds the copied fixtures" do
      expect(GlossaristFixtures.files).not_to be_empty
    end

    GlossaristFixtures.files.each do |path|
      it "parses #{GlossaristFixtures.name_of(path)}" do
        doc = Lutaml::Lml.parse_document(
          GlossaristFixtures.wrap(File.read(path)),
        )
        expect(doc).to be_a(Lutaml::Lml::Document)
      end
    end
  end

  describe "Concept to YAML Schema" do
    it "compiles Concept and generates a YAML Schema from the whole model" do
      compiled = Lutaml::Lml.compile(
        GlossaristFixtures.combined_source(GlossaristFixtures.files),
      )
      schema = Lutaml::Yaml::Schema::YamlSchema.generate(compiled["Concept"])

      expect(schema).to include("Concept")
    end

    it "compiles Concept and generates a YAML Schema from every fixture" do
      compiled = Lutaml::Lml.compile(
        GlossaristFixtures.combined_source(GlossaristFixtures.files),
      )
      expect(compiled).to have_key("Concept")

      schema = Lutaml::Yaml::Schema::YamlSchema.generate(compiled["Concept"])
      expect(schema).to include("%YAML 1.1", "#/$defs/Concept")
    end

    it "compiles the concepts directory with cross-file classes and enums" do
      stub_const("Lutaml::Lml::Generated", Module.new)
      compiled = Lutaml::Lml.compile(File.join(GlossaristFixtures::ROOT, "concepts"))

      expect(compiled["Concept"]).to equal(Lutaml::Lml::Generated::Concept)

      expect(compiled).to include("Concept", "LocalizedConcept", "Designation",
                                 "DetailedDefinition", "ConceptStatus", "GrammarGender")
      expect(compiled["Concept"].attributes[:designations].type)
        .to eq(compiled["Designation"])
      expect(compiled["LocalizedConcept"].attributes[:concept].type)
        .to eq(compiled["Concept"])
    end

    it "generates a schema from an array of fixture paths" do
      stub_const("GlossaristCompiledSpec", Module.new)
      compiled = Lutaml::Lml.compile(GlossaristFixtures.files,
                                     namespace: "GlossaristCompiledSpec")
      schema = Lutaml::Yaml::Schema::YamlSchema.generate(compiled["Concept"])

      expect(schema).to include("%YAML 1.1", "#/$defs/GlossaristCompiledSpec_Concept")
      expect(compiled["Concept"].name).to eq("GlossaristCompiledSpec::Concept")
    end
  end

  describe "YAML Schemas loaded from Glossarist paths" do
    before { stub_const("Lutaml::Lml::Generated", Module.new) }

    let(:model) { Lutaml::Lml.load(GlossaristFixtures.schema_paths) }
    let(:schema) { YAML.safe_load(model.to_yaml_schema(root: root)) }
    let(:definition) { referenced_definition(schema, root) }
    let(:properties) { definition.fetch("properties") }

    def referenced_definition(property, type)
      key = "Lutaml_Lml_Generated_#{type}"
      expect(property).not_to include("type" => "array")
      expect(property.fetch("$ref")).to eq("#/$defs/#{key}")
      schema.fetch("$defs").fetch(key)
    end

    def expect_collection(name, type, min: 0)
      property = properties.fetch(name)
      expect(property.fetch("type")).to eq("array")
      expect(property.fetch("minItems", 0)).to eq(min)
      expect(property).not_to have_key("maxItems")
      referenced_definition(property.fetch("items"), type)
    end

    def enum_values(property, type)
      referenced_definition(property, type).dig("properties", "value", "enum")
    end

    def v2_properties(name)
      path = File.join(GlossaristFixtures::ROOT, "yaml_schemas", "#{name}-v2-schema.yaml")
      reference = YAML.safe_load_file(path)
      expect(reference.fetch("$schema")).to eq("http://json-schema.org/draft-06/schema")
      reference.fetch("properties")
    end

    context "with Concept as root" do
      let(:root) { :Concept }

      it "requires at least one designation and leaves the other collections optional" do
        expect(definition.fetch("required")).to eq(%w[designations])
        %w[id domain subject].each do |name|
          expect(properties.fetch(name).fetch("type")).not_to eq("array")
        end
        expect_collection("designations", :Designation, min: 1)
        expect_collection("definition", :DetailedDefinition)
        expect_collection("nonverbalrep", :NonVerbRep)
        expect_collection("notes", :DetailedDefinition)
        expect_collection("examples", :DetailedDefinition)
        expect_collection("sources", :ConceptSource)
        expect_collection("related", :RelatedConcept)
      end

      it "lists the normative statuses of a designation" do
        designation = referenced_definition(properties.dig("designations", "items"), :Designation)
        status = designation.dig("properties", "normativeStatus")
        expect(enum_values(status, :NormativeStatus)).to eq(%w[preferred admitted deprecated])
      end
    end

    context "with LocalizedConcept as root" do
      let(:root) { :LocalizedConcept }

      it "preserves the V2 collections carried by the embedded concept" do
        data = v2_properties("localized-concept").fetch("data").fetch("properties")
        concept = referenced_definition(properties.fetch("concept"), :Concept)

        %w[definition notes examples sources].each do |name|
          collection = concept.fetch("properties").fetch(name)
          expect(collection.fetch("type")).to eq(data.fetch(name).fetch("type"))
          expect(collection.fetch("minItems", 0)).to eq(data.fetch(name).fetch("minItems", 0))
        end
      end

      it "resolves the single language, script and concept across files" do
        attributes = model[root].attributes
        expect(attributes.fetch(:language).type).to equal(model[:Iso639ThreeCharCode])
        expect(attributes.fetch(:script).type).to equal(model[:Iso15924Code])

        expect(definition.fetch("required", [])).to be_empty
        referenced_definition(properties.fetch("language"), :Iso639ThreeCharCode)
        referenced_definition(properties.fetch("script"), :Iso15924Code)
        referenced_definition(properties.fetch("concept"), :Concept)
      end
    end

    context "with ManagedConcept as root" do
      let(:root) { :ManagedConcept }

      it "includes the draft-06 concept status examples in the model vocabulary" do
        examples = v2_properties("concept").fetch("status").fetch("examples")
        statuses = enum_values(properties.fetch("status"), :ConceptStatus)

        expect(statuses.map { |value| Lutaml::Model::Utils.snake_case(value) })
          .to include(*examples)
      end

      it "allows one localization and any number of related terms, dates and sources" do
        expect(definition.fetch("required", [])).to be_empty
        referenced_definition(properties.fetch("localizedConcepts"), :LocalizedConcept)
        expect_collection("related", :RelatedConcept)
        expect_collection("dates", :ConceptDate)
        expect_collection("sources", :ConceptSource)
      end

      it "lists the concept statuses" do
        expect(enum_values(properties.fetch("status"), :ConceptStatus))
          .to eq(%w[draft notValid valid superseded retired])
      end
    end

    # AbbreviationDesignation is not reachable from the three concept roots.
    context "with AbbreviationDesignation as root" do
      let(:root) { :AbbreviationDesignation }

      it "lists the abbreviation types" do
        expect(enum_values(properties.fetch("abbreviationType"), :AbbreviationType))
          .to eq(%w[truncation acronym initialism])
      end
    end
  end

  # The Glossarist files have no explicit [1..1] declarations.
  it "requires a single value for an explicit [1..1] attribute" do
    model = Lutaml::Lml.load("class Concept {\n  id: String [1..1]\n}")
    schema = YAML.safe_load(model.to_yaml_schema(root: :Concept))
    concept = schema.fetch("$defs").fetch("Concept")

    expect(concept.fetch("required")).to eq(%w[id])
    expect(concept.dig("properties", "id", "type")).to include("string")
  end
end
