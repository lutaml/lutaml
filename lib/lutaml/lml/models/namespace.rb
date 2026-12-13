# frozen_string_literal: true

require "lutaml/lml/positioned"

module Lutaml
  module Lml
    # Namespace of the LML transfer syntax, independent of model declarations.
    class TransferXmlNamespace < Lutaml::Xml::Namespace
      uri "https://www.lutaml.org/ns/lml"
      prefix_default "lml"
      element_form_default :qualified
    end

    # Each string entry has its own element, even when its text is empty.
    module TransferXmlText
      READ_ENTRIES = ->(elements) { TransferXmlText.entries(elements) }

      def self.entries(elements)
        elements.map do |element|
          element.children.filter_map do |child|
            child.text if child.text? || child.cdata?
          end.join
        end
      end
    end

    # RS 3010 extension: a declared XML namespace (uri + optional prefix).
    # The compiler generates the corresponding Lutaml::Model::XmlNamespace
    # subclass for the compiled model namespace.
    class Namespace < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      attribute :name, :string
      attribute :uri, :string
      attribute :prefix, :string

      xml do
        element "namespace"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "uri", to: :uri
        map_element "prefix", to: :prefix
      end
    end
  end
end
