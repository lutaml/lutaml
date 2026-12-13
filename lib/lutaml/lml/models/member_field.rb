# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # A typed payload field declared on an enum:
    #   member_fields { abbreviation String  urn_segment String }
    class MemberField < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :name, :string
      attribute :type, :string

      xml do
        element "member_field"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "type", to: :type
      end
    end
  end
end
