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
        map_element "entity_name", to: :entity_names
      end
    end
  end
end
