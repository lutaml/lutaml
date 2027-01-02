# frozen_string_literal: true

# Model declarations shared by the format comparison suite and the
# phase-level profiler. The key-value shape is the oneshot benchmark's
# repository tree (schemas -> entities -> attributes + where rules) with
# matching XML mappings so one model family exercises JSON, YAML, TOML,
# Hash, and clean XML documents without complement residue.

require "lutaml/model"

module CompetitiveBench
  module KvModels
    class WhereRule < Lutaml::Model::Serializable
      attribute :label, :string

      xml do
        element "whereRule"
        map_attribute "label", to: :label
      end

      key_value do
        map "label", to: :label
      end
    end

    class Attribute < Lutaml::Model::Serializable
      attribute :name, :string

      xml do
        element "attribute"
        map_attribute "name", to: :name
      end

      key_value do
        map "name", to: :name
      end
    end

    class Entity < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :attributes, Attribute, collection: true
      attribute :where_rules, WhereRule, collection: true

      xml do
        element "entity"
        map_attribute "name", to: :name
        map_element "attribute", to: :attributes
        map_element "whereRule", to: :where_rules
      end

      key_value do
        map "name", to: :name
        map "attributes", to: :attributes
        map "whereRules", to: :where_rules
      end
    end

    class Schema < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :version, :string
      attribute :entities, Entity, collection: true

      xml do
        element "schema"
        map_attribute "name", to: :name
        map_attribute "version", to: :version
        map_element "entity", to: :entities
      end

      key_value do
        map "name", to: :name
        map "version", to: :version
        map "entities", to: :entities
      end
    end

    class Repository < Lutaml::Model::Serializable
      attribute :schemas, Schema, collection: true

      xml do
        element "repository"
        map_element "schema", to: :schemas
      end

      key_value do
        map "schemas", to: :schemas
      end
    end

    MODEL_CLASSES = {
      "repository" => Repository,
      "schema" => Schema,
      "entity" => Entity,
      "attribute" => Attribute,
      "where_rule" => WhereRule,
    }.freeze
  end
end
