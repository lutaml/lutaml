# frozen_string_literal: true

require "spec_helper"
require "json"
require "lutaml/jsonld"
require "lutaml/yamlld"
require "lutaml/turtle"
require "lutaml/model/lml"

module LmlRdfFixtures # rubocop:disable Lint/ConstantDefinitionInBlock -- named fixtures
  class SkosNs < Lutaml::Rdf::Namespace
    uri "http://www.w3.org/2004/02/skos/core#"
    prefix "skos"
  end

  class ExNs < Lutaml::Rdf::Namespace
    uri "http://example.org/"
    prefix "ex"
  end

  class Concept < Lutaml::Model::Serializable
    attribute :code, :string
    attribute :name, :string
    attribute :related, :string

    rdf do
      namespace SkosNs, ExNs

      subject "http://example.org/concept/{code}"
      type "skos:Concept"
      predicate :notation, namespace: SkosNs, to: :code
      predicate :prefLabel, namespace: SkosNs, to: :name
      predicate :related, namespace: SkosNs, to: :related, uri_reference: true
    end
  end

  class Child < Lutaml::Model::Serializable
    attribute :cid, :string
    attribute :label, :string

    rdf do
      namespace SkosNs, ExNs

      subject "http://example.org/item/{cid}"
      type "skos:Concept"
      predicate :prefLabel, namespace: SkosNs, to: :label
    end
  end

  class Group < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :children, Child, collection: true

    rdf do
      namespace SkosNs, ExNs

      subject "http://example.org/group/{name}"
      type "skos:Collection"
      predicate :prefLabel, namespace: SkosNs, to: :name
      members :children, predicate_name: :member, namespace: SkosNs
    end
  end

  class LinkGroup < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :children, Child, collection: true

    rdf do
      namespace SkosNs, ExNs

      subject "http://example.org/group/{name}"
      type "skos:Collection"
      predicate :prefLabel, namespace: SkosNs, to: :name
      members :children, link: "skos:member"
    end
  end

  # Predicate namespace not part of the mapping's declared namespace set.
  class UriNamespaceModel < Lutaml::Model::Serializable
    attribute :name, :string

    rdf do
      namespace SkosNs

      subject "http://example.org/name/{name}"
      predicate :name, namespace: ExNs, to: :name
    end
  end

  class BlockSubject < Lutaml::Model::Serializable
    attribute :name, :string

    rdf do
      namespace SkosNs

      subject { |m| "http://example.org/#{m.name}" }
      predicate :prefLabel, namespace: SkosNs, to: :name
    end
  end

  class BlockLink < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :children, Child, collection: true

    rdf do
      namespace SkosNs

      subject "http://example.org/group/{name}"
      members :children, link: ->(m) { "skos:#{m.cid}" }
    end
  end

  class UnknownPlaceholder < Lutaml::Model::Serializable
    attribute :name, :string

    rdf do
      namespace SkosNs

      subject "http://example.org/{missing}"
      predicate :prefLabel, namespace: SkosNs, to: :name
    end
  end

  class UnknownTarget < Lutaml::Model::Serializable
    attribute :name, :string

    rdf do
      namespace SkosNs

      predicate :prefLabel, namespace: SkosNs, to: :missing
    end
  end

  class UnknownMember < Lutaml::Model::Serializable
    attribute :name, :string

    rdf do
      namespace SkosNs

      subject "http://example.org/{name}"
      members :missing
    end
  end

  class NonStringType < Lutaml::Model::Serializable
    attribute :name, :string

    rdf do
      namespace SkosNs

      subject "http://example.org/{name}"
      type 42
      predicate :prefLabel, namespace: SkosNs, to: :name
    end
  end

  class SplitFormats < Lutaml::Model::Serializable
    attribute :name, :string

    rdf do
      namespace SkosNs

      subject "http://example.org/{name}"
      predicate :prefLabel, namespace: SkosNs, to: :name
    end

    jsonld do
      namespace SkosNs

      subject "http://example.org/other/{name}"
      predicate :prefLabel, namespace: SkosNs, to: :name
    end
  end
end

RSpec.describe "LML v2 RDF mapping wire" do
  let(:lml) { Lutaml::Model::Lml }
  let(:fx) { LmlRdfFixtures }
  let(:rejected) { Lutaml::Model::Lml::RejectedError }
  let(:concept_id) { "LmlRdfFixtures::Concept@default" }

  def project(klass)
    lml::Exporter.project(klass)
  end

  def bundle_hash(klass)
    JSON.parse(JSON.generate(lml.export_bundle(klass).to_h))
  end

  def export_refusal(klass)
    project(klass)
    nil
  rescue rejected => e
    e
  end

  def validate_bundle(hash)
    lml::DocumentValidator.validate!(hash, kind: :bundle)
  end

  def import_refusal(hash)
    lml.import_bundle(hash)
    nil
  rescue rejected => e
    e
  end

  describe "export projection" do
    it "projects one mappings.rdf declaration shared by the RDF formats" do
      document = project(fx::Concept)
      expect(document["mappings"].keys).to eq(["rdf"])
      expect(document["mappings"]["rdf"]).to eq(
        "version" => 1,
        "namespaces" => [
          { "prefix" => "skos", "uri" => "http://www.w3.org/2004/02/skos/core#" },
          { "prefix" => "ex", "uri" => "http://example.org/" },
        ],
        "subject" => { "template" => "http://example.org/concept/{code}" },
        "types" => ["skos:Concept"],
        "predicates" => [
          { "predicate" => "notation", "to" => "code", "kind" => "plain", "namespace" => "skos" },
          { "predicate" => "prefLabel", "to" => "name", "kind" => "plain", "namespace" => "skos" },
          { "predicate" => "related", "to" => "related", "kind" => "uri_reference",
            "namespace" => "skos" },
        ],
      )
      expect(document.keys).not_to include("jsonld", "yamlld", "turtle")
    end

    it "derives the rdf capability from the single declaration" do
      bundle = lml.export_bundle(fx::Concept)
      expect(bundle.capabilities).to eq(["rdf"])
      expect(bundle.models[concept_id]["mappings"].keys).to eq(["rdf"])
    end

    it "projects predicate and string member links" do
      predicate_members = project(fx::Group)["mappings"]["rdf"]["members"]
      expect(predicate_members).to eq(
        [{ "attr" => "children",
           "link" => { "predicate" => "member", "namespace" => "skos" } }],
      )
      string_members = project(fx::LinkGroup)["mappings"]["rdf"]["members"]
      expect(string_members).to eq([{ "attr" => "children", "link" => "skos:member" }])
    end

    it "keeps namespace_uri for a predicate namespace outside the declared set" do
      declaration = project(fx::UriNamespaceModel)["mappings"]["rdf"]
      expect(declaration["namespaces"]).to eq(
        [{ "prefix" => "skos", "uri" => "http://www.w3.org/2004/02/skos/core#" }],
      )
      expect(declaration["predicates"]).to eq(
        [{ "predicate" => "name", "to" => "name", "kind" => "plain",
           "namespace_uri" => "http://example.org/" }],
      )
    end

    it "refuses executable subject and member link blocks by name" do
      subject = export_refusal(fx::BlockSubject)
      expect(subject).to have_attributes(reason: :unsupported_mapping)
      expect(subject.detail).to include("RDF subject block has no portable form")
      link = export_refusal(fx::BlockLink)
      expect(link).to have_attributes(reason: :unsupported_mapping)
      expect(link.detail).to include("RDF member link block")
    end

    it "refuses unknown placeholders, targets and non-string types" do
      placeholder = export_refusal(fx::UnknownPlaceholder)
      expect(placeholder).to have_attributes(reason: :dangling_reference)
      expect(placeholder.detail).to include('unknown attribute "missing"')
      target = export_refusal(fx::UnknownTarget)
      expect(target).to have_attributes(reason: :dangling_reference)
      expect(target.detail).to include('"missing" is not an attribute')
      member = export_refusal(fx::UnknownMember)
      expect(member).to have_attributes(reason: :dangling_reference)
      expect(member.detail).to include('"missing" is not an attribute')
      type = export_refusal(fx::NonStringType)
      expect(type).to have_attributes(reason: :unsupported_mapping)
      expect(type.detail).to include("must be a string")
    end

    it "refuses format-specific RDF mappings that differ" do
      error = export_refusal(fx::SplitFormats)
      expect(error).to have_attributes(reason: :unsupported_mapping)
      expect(error.detail).to include("declare different mappings")
    end
  end

  describe "document validation" do
    it "accepts the exported declaration" do
      tree = validate_bundle(bundle_hash(fx::Group))
      declaration = tree["models"]["LmlRdfFixtures::Group@default"]["mappings"]["rdf"]
      expect(declaration["version"]).to eq(1)
      expect(declaration["members"].first["link"]["predicate"]).to eq("member")
    end

    it "refuses malformed declarations by name and location" do
      base = bundle_hash(fx::Concept)
      path = "/models/#{concept_id}/mappings/rdf"
      cases = {
        "unsupported version" => [
          ->(rdf) { rdf["version"] = 2 }, :unsupported_version, "#{path}/version"
        ],
        "subject with template and host" => [
          ->(rdf) { rdf["subject"]["host"] = "subject" }, :invalid_document, "#{path}/subject"
        ],
        "unknown template attribute" => [
          ->(rdf) { rdf["subject"]["template"] = "http://example.org/{missing}" },
          :dangling_reference, "#{path}/subject/template"
        ],
        "unclosed template placeholder" => [
          ->(rdf) { rdf["subject"]["template"] = "http://example.org/{code" },
          :invalid_document, "#{path}/subject/template"
        ],
        "unknown predicate target" => [
          ->(rdf) { rdf["predicates"][0]["to"] = "missing" },
          :dangling_reference, "#{path}/predicates/0/to"
        ],
        "predicate flags conflict" => [
          lambda do |rdf|
            rdf["predicates"][0]["lang_tagged"] = true
            rdf["predicates"][0]["uri_reference"] = true
          end,
          :invalid_document, "#{path}/predicates/0"
        ],
        "predicate kind conflict" => [
          lambda do |rdf|
            rdf["predicates"][0]["kind"] = "lang_tagged"
            rdf["predicates"][0]["uri_reference"] = true
          end,
          :invalid_document, "#{path}/predicates/0"
        ],
        "undeclared namespace prefix" => [
          ->(rdf) { rdf["predicates"][0]["namespace"] = "nope" },
          :dangling_reference, "#{path}/predicates/0/namespace"
        ],
        "unknown member attribute" => [
          ->(rdf) { rdf["members"] = [{ "attr" => "missing" }] },
          :dangling_reference, "#{path}/members/0/attr"
        ],
        "leading-at context container" => [
          lambda do |rdf|
            rdf["context"] = { "terms" => [{ "name" => "related", "container" => "@language" }] }
          end,
          :invalid_document, "#{path}/context/terms/0/container"
        ],
        "unknown rdf key" => [
          ->(rdf) { rdf["mystery"] = true }, :unsupported_mapping, "#{path}/mystery"
        ],
      }
      cases.each do |name, (mutate, reason, location)|
        hash = JSON.parse(JSON.generate(base))
        mutate.call(hash["models"][concept_id]["mappings"]["rdf"])
        error = begin
          validate_bundle(hash)
          nil
        rescue rejected => e
          e
        end
        expect(error).not_to be_nil, name
        expect(error.reason).to eq(reason), "#{name}: #{error.detail}"
        expect(error.location).to eq(location), "#{name}: #{error.detail}"
      end
    end
  end

  describe "import and round trip" do
    it "re-derives exported RDF declarations and restores equivalent Ruby mappings" do
      [fx::Concept, fx::Group, fx::LinkGroup, fx::UriNamespaceModel].each do |klass|
        bundle = lml.export_bundle(klass)
        expect(lml.verify_materialization(bundle)).to eq(bundle), klass.name
      end
    end

    it "keeps generated classes serializing like the source models" do
      bundle = lml.export_bundle(fx::Group)
      holder = stub_const("LmlRdfImport", Module.new)
      classes = lml.import_bundle(bundle, namespace: holder)
      generated_group = classes["LmlRdfFixtures::Group@default"]
      generated_child = classes["LmlRdfFixtures::Child@default"]

      source = fx::Group.new(name: "grp1", children: [fx::Child.new(cid: "a", label: "Alpha")])
      generated = generated_group.new(
        name: "grp1",
        children: [generated_child.new(cid: "a", label: "Alpha")],
      )
      expect(generated.to_jsonld).to eq(source.to_jsonld)
      expect(generated.to_yamlld).to eq(source.to_yamlld)
      expect(generated.to_turtle).to eq(source.to_turtle)

      concept_bundle = lml.export_bundle(fx::Concept)
      concept_holder = stub_const("LmlRdfImportConcept", Module.new)
      imported = lml.import_bundle(concept_bundle, namespace: concept_holder)
      generated_concept = imported[concept_id]
      source_concept = fx::Concept.new(code: "c1", name: "Name", related: "skos:Other")
      generated_instance = generated_concept.new(code: "c1", name: "Name", related: "skos:Other")
      expect(generated_instance.to_jsonld).to eq(source_concept.to_jsonld)
      expect(generated_instance.to_yamlld).to eq(source_concept.to_yamlld)
      expect(generated_instance.to_turtle).to eq(source_concept.to_turtle)
    end

    it "refuses host bindings and explicit context transforms without a Ruby reconstruction" do
      context_hash = bundle_hash(fx::Concept)
      context_hash["models"][concept_id]["mappings"]["rdf"]["context"] =
        { "vocab" => "http://example.org/" }
      context_error = import_refusal(context_hash)
      expect(context_error).to have_attributes(reason: :unsupported_mapping)
      expect(context_error.detail).to include("context transforms")

      subject_hash = bundle_hash(fx::Concept)
      subject_hash["models"][concept_id]["mappings"]["rdf"]["subject"] = { "host" => "subject" }
      subject_error = import_refusal(subject_hash)
      expect(subject_error).to have_attributes(reason: :unsupported_mapping)
      expect(subject_error.detail).to include("host binding")

      link_hash = bundle_hash(fx::Group)
      link_hash["models"]["LmlRdfFixtures::Group@default"]["mappings"]["rdf"]["members"][0]["link"] =
        { "host" => "link" }
      link_error = import_refusal(link_hash)
      expect(link_error).to have_attributes(reason: :unsupported_mapping)
      expect(link_error.detail).to include("host binding")
    end
  end
end
