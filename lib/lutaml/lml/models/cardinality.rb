# frozen_string_literal: true

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    class Cardinality < Lutaml::Model::Serializable
      attribute :min, :string
      attribute :max, :string

      xml do
        element "cardinality"
        namespace TransferXmlNamespace
        map_element "min", to: :min
        map_element "max", to: :max
      end
    end
  end
end
