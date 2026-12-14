# frozen_string_literal: true

require "lutaml/lml/positioned"

module Lutaml
  module Lml
    # A named instances collection with its instances and imports/exports.
    class InstanceCollection < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :name, :string
      attribute :instances, "Lutaml::Lml::Instance", collection: true, default: []
      attribute :imports, "Lutaml::Lml::InstancesImport", collection: true, default: []
      attribute :exports, "Lutaml::Lml::InstancesExport", collection: true, default: []
      attribute :collections, "Lutaml::Lml::Collection", collection: true, default: []

      xml do
        element "instances"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "instance", to: :instances
        map_element "import", to: :imports
        map_element "export", to: :exports
        map_element "collection", to: :collections
      end
    end
  end
end
