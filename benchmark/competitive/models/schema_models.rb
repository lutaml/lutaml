# frozen_string_literal: true

# Ruby model declarations used by the JSON Schema generation/validation
# standards case. Constraints declared here (required, values, pattern,
# collection bounds) are carried by LutaML's schema generator; the LML
# compiler currently exposes only a subset of these on compiled classes.

require "lutaml/model"

module CompetitiveBench
  module SchemaModels
    class Author < Lutaml::Model::Serializable
      attribute :name, :string, required: true
      attribute :orcid, :string
    end

    class Identifier < Lutaml::Model::Serializable
      attribute :scheme, :string, required: true, pattern: /^(doi|isbn|urn)$/
      attribute :value, :string, required: true
    end

    class Publication < Lutaml::Model::Serializable
      attribute :id, :string, required: true
      attribute :title, :string, required: true
      attribute :status, :string, required: true, values: %w[draft review final]
      attribute :issued, :date
      attribute :price, :float
      attribute :peer_reviewed, :boolean
      attribute :authors, Author, collection: 1.., required: true
      attribute :identifiers, Identifier, collection: true
    end
  end
end
