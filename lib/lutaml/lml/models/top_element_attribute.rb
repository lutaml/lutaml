# frozen_string_literal: true

require "json"
require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # An attribute declaration or instance assignment entry.
    class TopElementAttribute < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      # Core attributes
      attribute :name, :string
      attribute :visibility, :string, default: "public"
      attribute :type, :string
      attribute :id, :string
      attribute :contain, :string
      attribute :static, :string
      attribute :cardinality, "Lutaml::Lml::Cardinality"
      attribute :literal, :boolean, default: false
      attribute :is_derived, :boolean, default: false
      attribute :is_static, :boolean, default: false
      attribute :is_read_only, :boolean, default: false
      attribute :stereotype, :string, collection: true, default: -> { [] }
      attribute :definition, Lutaml::Lml::Types::TextType
      attribute :association, :string
      attribute :default, :string
      attribute :value_set, :string, collection: true, default: -> { [] }
      attribute :pattern, :string
      # `as :element` / `as :attribute`: the XML node kind (issue #49)
      attribute :xml_role, :string

      # LML-specific attributes
      attribute :properties, "Lutaml::Lml::TopElementAttribute", collection: true, default: -> { [] }
      attribute :value, LiteralValue
      attribute :attributes, "Lutaml::Lml::TopElementAttribute", collection: true, default: -> { [] }
      attribute :extended, :boolean
      attribute :instances, "Lutaml::Lml::Instance", collection: true, default: -> { [] }

      xml do
        element "attribute"
        namespace TransferXmlNamespace
        map_element "name", to: :name
        map_element "visibility", to: :visibility
        map_element "type", to: :type
        map_element "id", to: :id
        map_element "contain", to: :contain
        map_element "static", to: :static
        map_element "cardinality", to: :cardinality
        map_element "literal", to: :literal
        map_element "is_derived", to: :is_derived
        map_element "is_static", to: :is_static
        map_element "is_read_only", to: :is_read_only
        map_element "stereotype", to: :stereotype, with: { from: TransferXmlText::READ_ENTRIES }
        map_element "definition", to: :definition
        map_element "association", to: :association
        map_element "default", to: :default
        map_element "allowed_value", to: :value_set, with: { from: :value_set_from_xml }
        map_element "pattern", to: :pattern
        map_element "xml_role", to: :xml_role
        map_element "property", to: :properties
        # XML element text needs an explicit encoding to distinguish 1 from "1".
        map_element "literal_value", to: :value, render_empty: true, transform: {
          export: ->(literal) { JSON.generate(TopElementAttribute.unwrap_literal(literal)) },
          import: ->(text) { LiteralValue.new(JSON.parse(text)) unless text.nil? },
        }
        map_element "attribute", to: :attributes
        map_element "extended", to: :extended
        map_element "instance", to: :instances
      end

      # A keyword-body `definition { ... }` line is captured as a raw
      # property because the keyword body grammar has no dedicated
      # definition rule; surface its text for the compiler and the Ruby
      # source generator.
      def keyword_definition
        entry = Array(properties).find { |prop| prop.name.to_s == "definition" }
        return nil unless entry

        text = entry.value
        text = text.value if text.is_a?(LiteralValue)
        text.to_s.strip.sub(/\A\{\s*/, "").sub(/\s*\}\z/, "").strip
      end

      # A map literal may be wrapped on its own or as an item in a list.
      def self.unwrap_literal(value)
        return value.map { |item| unwrap_literal(item) } if value.is_a?(::Array)

        value.is_a?(LiteralValue) ? value.value : value
      end

      def value_set_from_xml(model, elements)
        model.value_set = TransferXmlText.entries(elements)
      end

      # Declared in full because a mapping block replaces the defaults. The
      # rules below are the defaults, 1:1, except for `value`.
      #
      # `value` needs custom methods because a list literal reaches the model
      # as a bare Array, and lutaml refuses one on a non-collection
      # attribute: Attribute#cast splits it, then valid_collection! raises
      # CollectionTrueMissingError. A custom `from` returns before that check,
      # so a non-empty list survives a round trip without changing the
      # serialized form. An empty list still does not: the transform skips a
      # blank value before reaching the custom method, so `[]` reloads as nil.
      key_value do
        map "name", to: :name
        map "visibility", to: :visibility
        map "type", to: :type
        map "id", to: :id
        map "contain", to: :contain
        map "static", to: :static
        map "cardinality", to: :cardinality
        map "literal", to: :literal
        map "is_derived", to: :is_derived
        map "is_static", to: :is_static
        map "is_read_only", to: :is_read_only
        map "stereotype", to: :stereotype
        map "definition", to: :definition
        map "association", to: :association
        map "default", to: :default
        map "value_set", to: :value_set
        map "pattern", to: :pattern
        map "xml_role", to: :xml_role
        map "properties", to: :properties
        map "value", to: :value, with: { to: :value_to, from: :value_from }
        map "attributes", to: :attributes
        map "extended", to: :extended
        map "instances", to: :instances
      end

      # Public because lutaml invokes mapping methods via public_send.
      #
      # Skipping nil keeps the key out of the output, which is what the default
      # mapping does. `false` is a real literal, so the guard tests for nil
      # rather than truthiness.
      def value_to(model, doc)
        literal = model.value
        return if literal.nil?

        doc["value"] = TopElementAttribute.unwrap_literal(literal)
      end

      # lutaml runs this on a throwaway mapper instance, so `self` is not
      # the object being deserialized - `model` is. Writing to `self.value`
      # here would update an object that is discarded a moment later.
      def value_from(model, value)
        model.value = value
      end

      # RS 3001 par. Value type: the typed view of a reference value
      # (`reference:(...)` / `ref:(...)`). Nil for every other value shape;
      # for a list of references, the first reference.
      def reference
        literal = value.respond_to?(:value) ? value.value : value
        cargo = literal.is_a?(::Array) ? literal.first : literal
        cargo = cargo.value if cargo.is_a?(LiteralValue)
        return nil unless cargo.is_a?(::Hash)

        # Parsed literals carry symbol keys; a document reloaded from a
        # transfer syntax (JSON, YAML) carries string keys.
        path = cargo[:reference] || cargo["reference"]
        return nil unless path

        Reference.new(path: path.to_s)
      end
    end
  end
end
