# frozen_string_literal: true

require "lutaml/lml/positioned"

module Lutaml
  module Lml
    # RS 3010 extension: a serialization mapping declared separately from
    # its class and linked by target name —
    #   mapping xml Ceramic { element "ceramic" … }
    class SerializationMapping < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :format, :string
      attribute :target, :string
      attribute :element_name, :string
      attribute :namespace_ref, :string
      attribute :mixed_content, :boolean, default: false
      attribute :rules, "Lutaml::Lml::MappingRule", collection: true, default: -> { [] }

      xml do
        element "serialization_mapping"
        namespace TransferXmlNamespace
        map_element "format", to: :format
        map_element "target", to: :target
        map_element "element_name", to: :element_name
        map_element "namespace_ref", to: :namespace_ref
        map_element "mixed_content", to: :mixed_content
        map_element "rule", to: :rules
      end
    end
  end
end
