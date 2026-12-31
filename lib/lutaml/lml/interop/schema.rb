# frozen_string_literal: true

module Lutaml
  module Lml
    module Interop
      # Neutral schema graph shared by every import/export bridge.
      #
      # It carries the structural subset that LinkML, Pydantic v2 and
      # LML all express: named classes with attributes, enums, named
      # scalar types, namespaces/prefixes and wire-name aliases, plus
      # declaration metadata (descriptions, patterns, defaults,
      # cardinality and generic LML properties such as `identifier` or
      # `minimum_value`). Anything outside that subset is reported as a
      # Finding rather than encoded here.
      class Schema
        attr_accessor :name, :title, :description, :version, :id,
                      :default_prefix, :prefixes, :types, :enums, :classes

        def initialize(name: nil)
          @name = name
          @prefixes = []
          @types = []
          @enums = []
          @classes = []
        end

        def class_named(name)
          classes.find { |klass| klass.name == name.to_s }
        end

        def enum_named(name)
          enums.find { |enum| enum.name == name.to_s }
        end

        def type_named(name)
          types.find { |type| type.name == name.to_s }
        end

        def known_type?(name)
          !class_named(name).nil? || !enum_named(name).nil? ||
            !type_named(name).nil?
        end
      end

      # A named scalar type (LinkML `types`, LML `data_type` with a
      # single `value` attribute, Pydantic type alias).
      class TypeDef
        attr_accessor :name, :base, :description, :facets

        def initialize(name:, base: nil, description: nil, facets: {})
          @name = name.to_s
          @base = base
          @description = description
          @facets = facets
        end
      end

      # An enumeration with its members.
      class EnumDef
        attr_accessor :name, :description, :values

        def initialize(name:, description: nil)
          @name = name.to_s
          @description = description
          @values = []
        end
      end

      # One enumeration member.
      class EnumValue
        attr_accessor :name, :description

        def initialize(name:, description: nil)
          @name = name.to_s
          @description = description
        end
      end

      # A class/model declaration.
      class ClassDef
        attr_accessor :name, :description, :parent, :abstract, :attributes,
                      :mappings

        def initialize(name:, description: nil, parent: nil, abstract: false)
          @name = name.to_s
          @description = description
          @parent = parent
          @abstract = abstract
          @attributes = []
          # format => { wire name => attribute name }
          @mappings = {}
        end

        def attribute_named(name)
          attributes.find { |attribute| attribute.name == name.to_s }
        end

        def wire_name_for(attribute_name, formats: %w[json key_value yaml toml])
          formats.each do |format|
            entries = mappings[format]
            next if entries.nil?

            wire = entries.find { |_, field| field == attribute_name }&.first
            return [format, wire] if wire
          end
          nil
        end
      end

      # One attribute/slot/field declaration.
      class AttributeDef
        attr_accessor :name, :type, :min, :max, :description, :pattern,
                      :default, :default_set, :properties, :value_set

        def initialize(name:, type: nil, min: 0, max: 1, description: nil,
                       pattern: nil, default: nil, default_set: false,
                       properties: {}, value_set: [])
          @name = name.to_s
          @type = type
          @min = min
          @max = max
          @description = description
          @pattern = pattern
          @default = default
          @default_set = default_set
          @properties = properties
          @value_set = Array(value_set)
        end

        def required?
          min.to_i >= 1
        end

        def multivalued?
          max.nil? || max.to_i > 1
        end

        def value_set?
          !value_set.empty?
        end

        def nullable?
          properties["nullable"] == true
        end

        def property(name)
          properties[name.to_s]
        end

        def property?(name)
          properties.key?(name.to_s)
        end
      end
    end
  end
end
