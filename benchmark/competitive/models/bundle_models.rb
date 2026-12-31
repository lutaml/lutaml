# frozen_string_literal: true

# Ruby-declared model used to export the portable LML bundle for the
# TypeScript lane.
#
# The LML-compiled Ruby classes currently carry explicit nil defaults on
# optional attributes, which `Lutaml::Model::Lml.export_bundle` refuses as
# non-serializable defaults; this Ruby class declaration expresses the same
# publication shape without those defaults so bundle export and TypeScript
# validation can be measured independently.

require "bigdecimal"
require "lutaml/model"

module CompetitiveBench
  module BundleModels
    class Author < Lutaml::Model::Serializable
      attribute :name, :string, required: true
      attribute :orcid, :string

      xml do
        element "author"
        map_element "name", to: :name
        map_element "orcid", to: :orcid
      end

      key_value do
        map "name", to: :name
        map "orcid", to: :orcid
      end
    end

    class Identifier < Lutaml::Model::Serializable
      attribute :scheme, :string, required: true
      attribute :value, :string, required: true

      xml do
        element "identifier"
        map_attribute "scheme", to: :scheme
        map_content to: :value
      end

      key_value do
        map "scheme", to: :scheme
        map "value", to: :value
      end
    end

    class Publication < Lutaml::Model::Serializable
      attribute :id, :string, required: true
      attribute :title, :string, required: true
      attribute :status, :string, required: true, values: %w[draft review final]
      attribute :issued, :string
      attribute :price, :decimal
      attribute :peer_reviewed, :boolean
      attribute :authors, Author, collection: true
      attribute :identifiers, Identifier, collection: true

      xml do
        element "publication"
        map_attribute "id", to: :id
        map_element "title", to: :title
        map_element "status", to: :status
        map_element "issued", to: :issued
        map_element "price", to: :price
        map_element "peer_reviewed", to: :peer_reviewed
        map_element "author", to: :authors
        map_element "identifier", to: :identifiers
      end

      key_value do
        map "id", to: :id
        map "title", to: :title
        map "status", to: :status
        map "issued", to: :issued
        map "price", to: :price
        map "peer_reviewed", to: :peer_reviewed
        map "authors", to: :authors
        map "identifiers", to: :identifiers
      end
    end
  end
end
