# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    class OperationParameter < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :name, :string
      attribute :type, :string
      attribute :direction, :string, default: "in"
      attribute :default, :string

      xml do
        element "parameter"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "type", to: :type
        map_element "direction", to: :direction
        map_element "default", to: :default
      end
    end
  end
end
