# frozen_string_literal: true

require "lutaml/lml/positioned"

module Lutaml
  module Lml
    # One line of a serialization mapping: what kind of mapping (element,
    # attribute, content, map, key, value), the serialization-side wire
    # name, the model attribute it binds, and the qualifier mode for
    # key/value collections (to_instance, as_attribute).
    class MappingRule < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :kind, :string
      attribute :wire, :string
      attribute :field, :string
      attribute :mode, :string

      xml do
        element "rule"
        namespace TransferXmlNamespace
        map_element "kind", to: :kind
        map_element "wire", to: :wire
        map_element "field", to: :field
        map_element "mode", to: :mode
      end
    end
  end
end
