# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # A package grouping model definitions.
    class Package < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      # From TopElement
      attribute :name, :string
      attribute :definition, Lutaml::Lml::Types::TextType
      attribute :keyword, :string
      attribute :stereotype, :string, collection: true, default: -> { [] }
      attribute :visibility, :string, default: "public"

      # From Package
      attribute :contents, :string, collection: true, default: -> { [] }
      attribute :classes, "Lutaml::Lml::UmlClass", collection: true, default: -> { [] }
      attribute :enums, "Lutaml::Lml::Enum", collection: true, default: -> { [] }
      attribute :data_types, "Lutaml::Lml::DataType", collection: true, default: -> { [] }
      attribute :packages, "Lutaml::Lml::Package", collection: true, default: -> { [] }
      attribute :diagrams, "Lutaml::Lml::Diagram", collection: true, default: -> { [] }
      attribute :default_string_formats, "Lutaml::Lml::StringFormat", collection: true, default: -> { [] }

      xml do
        element "package"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "definition", to: :definition
        map_element "keyword", to: :keyword
        map_element "stereotype", to: :stereotype, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "visibility", to: :visibility
        map_element "contents", to: :contents, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "class", to: :classes
        map_element "enum", to: :enums
        map_element "data_type", to: :data_types
        map_element "package", to: :packages
        map_element "diagram", to: :diagrams
        map_element "default_string_format", to: :default_string_formats
      end
    end
  end
end
