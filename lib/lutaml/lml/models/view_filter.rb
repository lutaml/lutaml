# frozen_string_literal: true

require "lutaml/model"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    class ViewFilter < Lutaml::Model::Serializable
      attribute :entity_names, :string, collection: true

      xml do
        element "view_filter"
        namespace TransferXmlNamespace
        map_element "entity_name", to: :entity_names, with: { from: :entity_names_from_xml }
      end

      def entity_names_from_xml(model, elements)
        model.entity_names = TransferXmlText.entries(elements)
      end
    end
  end
end
