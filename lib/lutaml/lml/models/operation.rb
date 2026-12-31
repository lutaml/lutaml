# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # A class operation with parameters and a return type.
    class Operation < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      # From TopElement
      attribute :name, :string
      attribute :definition, Lutaml::Lml::Types::TextType
      attribute :keyword, :string
      attribute :stereotype, :string, collection: true, default: -> { [] }
      attribute :visibility, :string, default: "public"

      # From Operation
      attribute :id, :string
      attribute :return_type, :string
      attribute :return_cardinality, "Lutaml::Lml::Cardinality"
      attribute :parameter_type, :string
      attribute :is_static, :boolean, default: false
      attribute :is_abstract, :boolean, default: false
      attribute :owned_parameter, "Lutaml::Lml::OperationParameter", collection: true,
                                                                     default: -> { [] }

      xml do
        element "operation"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "definition", to: :definition
        map_element "keyword", to: :keyword
        map_element "stereotype", to: :stereotype, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "visibility", to: :visibility
        map_element "id", to: :id
        map_element "return_type", to: :return_type
        map_element "return_cardinality", to: :return_cardinality
        map_element "parameter_type", to: :parameter_type
        map_element "is_static", to: :is_static
        map_element "is_abstract", to: :is_abstract
        map_element "parameter", to: :owned_parameter
      end
    end
  end
end
