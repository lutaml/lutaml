# frozen_string_literal: true

require "lutaml/model"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    class ViewImport < Lutaml::Model::Serializable
      attribute :path, :string

      xml do
        element "view_import"
        namespace TransferXmlNamespace
        map_element "path", to: :path
      end
    end
  end
end
