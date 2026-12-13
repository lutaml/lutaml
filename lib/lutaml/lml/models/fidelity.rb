# frozen_string_literal: true

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    class Fidelity < Lutaml::Model::Serializable
      attribute :hideMembers, :boolean
      attribute :hideOtherClasses, :boolean

      xml do
        element "fidelity"
        namespace TransferXmlNamespace
        map_element "hideMembers", to: :hideMembers
        map_element "hideOtherClasses", to: :hideOtherClasses
      end
    end
  end
end
