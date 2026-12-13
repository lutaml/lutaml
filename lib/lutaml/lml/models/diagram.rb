# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # A diagram declaration.
    class Diagram < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :name, :string
      attribute :definition, Lutaml::Lml::Types::TextType
      attribute :keyword, :string
      attribute :stereotype, :string, collection: true, default: -> { [] }
      attribute :visibility, :string, default: "public"

      attribute :package_id, :string
      attribute :package_name, :string
      attribute :diagram_type, :string

      xml do
        element "diagram"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "definition", to: :definition
        map_element "keyword", to: :keyword
        map_element "stereotype", to: :stereotype, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "visibility", to: :visibility
        map_element "package_id", to: :package_id
        map_element "package_name", to: :package_name
        map_element "diagram_type", to: :diagram_type
      end
    end
  end
end
