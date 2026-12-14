# frozen_string_literal: true

module Lutaml
  module Lml
    class InstancesImport < Lutaml::Model::Serializable
      attribute :format_type, :string
      attribute :file, :string
      attribute :attributes, "Lutaml::Lml::TopElementAttribute", collection: true, default: []

      xml do
        element "import"
        namespace TransferXmlNamespace
        map_element "format_type", to: :format_type
        map_element "file", to: :file
        map_element "attribute", to: :attributes
      end
    end
  end
end
