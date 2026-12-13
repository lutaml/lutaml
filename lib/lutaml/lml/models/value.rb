# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # A value construct member.
    class Value < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :name, :string
      attribute :id, :string
      attribute :type, :string
      attribute :definition, Lutaml::Lml::Types::TextType

      xml do
        element "value"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "id", to: :id
        map_element "type", to: :type
        map_element "definition", to: :definition
      end
    end
  end
end
