# frozen_string_literal: true

module Lutaml
  module Lml
    class Collection < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :includes, :string, collection: true
      attribute :validations, :string, collection: true

      xml do
        element "collection"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "include", to: :includes, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "validation", to: :validations, with: { from: TransferXmlText::READ_ENTRIES }
      end
    end
  end
end
