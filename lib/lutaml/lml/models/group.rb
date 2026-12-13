# frozen_string_literal: true

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    class Group < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :values, :string, collection: true
      attribute :groups, "Lutaml::Lml::Group", collection: true

      xml do
        element "group"
        namespace TransferXmlNamespace
        map_element "id", to: :id
        map_element "value", to: :values, with: { from: :values_from_xml }
        map_element "group", to: :groups
      end

      def values_from_xml(model, elements)
        model.values = TransferXmlText.entries(elements)
      end
    end
  end
end
