# frozen_string_literal: true

# RDF/Turtle model declarations for the format comparison suite and the
# phase-level profiler: a concept set with member concepts exercising the
# RDF mapping and the RDF::Turtle reader/writer path.

require "lutaml/turtle"

module CompetitiveBench
  module RdfModels
    class SkosNamespace < Lutaml::Rdf::Namespace
      uri "http://www.w3.org/2004/02/skos/core#"
      prefix "skos"
    end

    class BenchNamespace < Lutaml::Rdf::Namespace
      uri "http://example.org/lutaml/bench/"
      prefix "bench"
    end

    class Concept < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :description, :string
      attribute :code, :string
      attribute :labels, :string, collection: true

      rdf do
        namespace SkosNamespace

        subject { |model| "http://example.org/lutaml/bench/concept/#{model.code}" }
        type "skos:Concept"

        predicate :prefLabel, namespace: SkosNamespace, to: :name
        predicate :definition, namespace: SkosNamespace, to: :description
        predicate :notation, namespace: SkosNamespace, to: :code
        predicate :altLabel, namespace: SkosNamespace, to: :labels
      end
    end

    class ConceptSet < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :concepts, Concept, collection: true

      rdf do
        namespace BenchNamespace

        subject { |model| "http://example.org/lutaml/bench/set/#{model.id}" }
        type "bench:ConceptSet"
        predicate :prefLabel, namespace: SkosNamespace, to: :id
        members :concepts
      end
    end

    MODEL_CLASSES = {
      "concept_set" => ConceptSet,
      "concept" => Concept,
    }.freeze
  end
end
