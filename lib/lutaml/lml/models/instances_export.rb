# frozen_string_literal: true

module Lutaml
  module Lml
    class InstancesExport < Lutaml::Model::Serializable
      attribute :format_type, :string
      attribute :attributes, "Lutaml::Lml::TopElementAttribute", collection: true, default: []

      xml do
        element "export"
        namespace TransferXmlNamespace
        map_element "format_type", to: :format_type
        map_element "attribute", to: :attributes
      end
    end
  end
end
