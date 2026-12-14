# frozen_string_literal: true

require "lutaml/lml/positioned"

module Lutaml
  module Lml
    # An instance with attribute assignments.
    class Instance < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :name, :string
      attribute :type, :string
      attribute :isa, :string
      attribute :attributes, "Lutaml::Lml::TopElementAttribute", collection: true
      attribute :instance, "Lutaml::Lml::Instance"
      attribute :template, "Lutaml::Lml::TopElementAttribute", collection: true
      attribute :parent, :string

      xml do
        element "instance"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "type", to: :type
        map_element "isa", to: :isa
        map_element "attribute", to: :attributes
        map_element "instance", to: :instance
        map_element "template", to: :template
        map_element "parent", to: :parent
      end

      def each_attribute
        return enum_for(:each_attribute) unless block_given?

        Array(attributes).each do |attr|
          yield attr.name, attr.value, Array(attr.instances)
        end
      end
    end
  end
end
