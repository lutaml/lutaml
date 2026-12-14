# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # A user-defined data type declaration.
    class DataType < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      # From TopElement
      attribute :name, :string
      attribute :wire_mappings, "Lutaml::Lml::Mapping", collection: true, default: -> { [] }
      attribute :derived_fields, "Lutaml::Lml::DerivedField", collection: true, default: -> { [] }
      attribute :serialization_mappings, "Lutaml::Lml::SerializationMapping", collection: true, default: -> { [] }
      attribute :definition, Lutaml::Lml::Types::TextType
      attribute :keyword, :string, default: "dataType"
      attribute :stereotype, :string, collection: true, default: -> { [] }
      attribute :visibility, :string, default: "public"

      # From UmlClassifier
      attribute :is_abstract, :boolean, default: false

      # From DataType
      attribute :nested_classifier, :string, collection: true, default: -> { [] }
      attribute :type, :string
      attribute :attributes, "Lutaml::Lml::TopElementAttribute", collection: true
      attribute :modifier, :string
      attribute :constraints, "Lutaml::Lml::Constraint", collection: true
      attribute :operations, "Lutaml::Lml::Operation", collection: true
      attribute :data_types, "Lutaml::Lml::DataType", collection: true
      attribute :associations, "Lutaml::Lml::Association", collection: true

      xml do
        element "data_type"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "definition", to: :definition
        map_element "keyword", to: :keyword
        map_element "stereotype", to: :stereotype, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "visibility", to: :visibility
        map_element "is_abstract", to: :is_abstract
        map_element "nested_classifier", to: :nested_classifier, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "type", to: :type
        map_element "attribute", to: :attributes
        map_element "modifier", to: :modifier
        map_element "constraint", to: :constraints
        map_element "operation", to: :operations
        map_element "data_type", to: :data_types
        map_element "association", to: :associations
        map_element "wire_mapping", to: :wire_mappings
        map_element "derived_field", to: :derived_fields
        map_element "serialization_mapping", to: :serialization_mappings
      end

      def self.entity_type
        :data_types
      end

      def self.classifiable?
        true
      end
    end
  end
end
