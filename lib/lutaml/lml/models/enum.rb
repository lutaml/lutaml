# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # An enumeration declaration with its value members.
    class Enum < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      # From TopElement
      attribute :name, :string
      attribute :definition, Lutaml::Lml::Types::TextType
      attribute :keyword, :string, default: "enumeration"
      attribute :stereotype, :string, collection: true, default: -> { [] }
      attribute :visibility, :string, default: "public"

      # From UmlClassifier
      attribute :is_abstract, :boolean, default: false

      # From Enum
      attribute :attributes, "Lutaml::Lml::TopElementAttribute", collection: true,
                                                                 default: -> { [] }
      attribute :modifier, :string
      attribute :member_fields, "Lutaml::Lml::MemberField", collection: true, default: -> { [] }
      attribute :from_table_name, :string
      attribute :from_table_artifact, :string
      attribute :operations, "Lutaml::Lml::Operation", collection: true, default: -> { [] }
      attribute :values, "Lutaml::Lml::Value", collection: true, default: -> { [] }

      xml do
        element "enum"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "definition", to: :definition
        map_element "keyword", to: :keyword
        map_element "stereotype", to: :stereotype, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "visibility", to: :visibility
        map_element "is_abstract", to: :is_abstract
        map_element "attribute", to: :attributes
        map_element "modifier", to: :modifier
        map_element "from_table_name", to: :from_table_name
        map_element "from_table_artifact", to: :from_table_artifact
        map_element "operation", to: :operations
        map_element "value", to: :values
        map_element "member_field", to: :member_fields
      end

      def self.entity_type
        :enums
      end

      def self.classifiable?
        false
      end
    end
  end
end
