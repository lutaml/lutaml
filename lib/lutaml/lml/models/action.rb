# frozen_string_literal: true

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    class Action < Lutaml::Model::Serializable
      attribute :verb, :string
      attribute :direction, :string

      xml do
        element "action"
        namespace TransferXmlNamespace
        map_element "verb", to: :verb
        map_element "direction", to: :direction
      end
    end
  end
end
