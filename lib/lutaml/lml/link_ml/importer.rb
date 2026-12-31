# frozen_string_literal: true

require "pathname"
require "stringio"
require "yaml"

module Lutaml
  module Lml
    module LinkMl
      # Reads a LinkML YAML schema into the neutral Interop::Schema
      # graph. The supported subset is the structural core: schema
      # metadata and prefixes, named types with value facets, enums with
      # permissible values, top-level slots, class attributes, slot_usage
      # and single inheritance. Constructs outside the subset are
      # recorded as refused/lossy findings.
      class Importer
        BUILTIN_RANGES = {
          "string" => "String",
          "ncname" => "String",
          "curie" => "String",
          "uri" => "String",
          "uriorcurie" => "String",
          "objectidentifier" => "String",
          "nodeidentifier" => "String",
          "jsonpointer" => "String",
          "jsonpath" => "String",
          "uuid" => "String",
          "anyuri" => "String",
          "date_or_datetime" => "String",
          "integer" => "Integer",
          "boolean" => "Boolean",
          "float" => "Float",
          "double" => "Float",
          "decimal" => "Float",
          "date" => "Date",
          "datetime" => "date_time",
          "time" => "Time",
        }.freeze

        XSD_RANGES = {
          "xs:string" => "String",
          "xs:normalizedString" => "String",
          "xs:token" => "String",
          "xs:anyURI" => "String",
          "xs:integer" => "Integer",
          "xs:int" => "Integer",
          "xs:long" => "Integer",
          "xs:boolean" => "Boolean",
          "xs:float" => "Float",
          "xs:double" => "Float",
          "xs:decimal" => "Float",
          "xs:date" => "Date",
          "xs:dateTime" => "date_time",
          "xs:time" => "Time",
        }.freeze

        SCHEMA_KEYS = %w[
          id name title description version prefixes default_prefix
          default_range imports types enums slots classes
        ].freeze

        TYPE_FACET_KEYS = %w[
          minimum_value maximum_value pattern equals_string equals_number
          min_length max_length
        ].freeze

        TYPE_KEYS = (["typeof", "description"] + TYPE_FACET_KEYS).freeze

        SLOT_KEYS = %w[
          range required multivalued identifier key unique pattern
          minimum_value maximum_value equals_string equals_number
          description ifabsent
        ].freeze

        ENUM_KEYS = %w[description permissible_values].freeze
        ENUM_VALUE_KEYS = %w[description].freeze

        CLASS_KEYS = %w[
          description slots attributes slot_usage is_a abstract
        ].freeze

        attr_reader :report, :schema

        def initialize(source, model_name: nil, report: nil)
          @source = source
          @model_name = model_name
          @report = report || Interop::Report.new(
            direction: "import", source_format: "linkml",
            target_format: "lml"
          )
          @schema = Interop::Schema.new
          @class_names = {}
          @enum_names = {}
          @type_names = {}
          @taken_constants = []
          @slot_specs = {}
          @used_slots = []
        end

        def import
          data = read_schema
          read_schema_metadata(data)
          register_declaration_names(data)
          read_types(data["types"])
          read_enums(data["enums"])
          read_slots(data["slots"])
          read_classes(data["classes"])
          check_unused_slots
          @schema
        end

        private

        # -- input ---------------------------------------------------

        def read_schema
          data = case @source
                 when ::Hash then @source
                 when Pathname then parse_yaml(File.read(@source.to_s))
                 when String then parse_yaml(read_string(@source))
                 when File, StringIO then parse_yaml(@source.read)
                 else
                   raise ArgumentError,
                         "cannot read LinkML from #{@source.class}; expected " \
                         "String, Pathname, IO, or Hash"
                 end
          unless data.is_a?(::Hash)
            raise ArgumentError, "LinkML schema must be a YAML mapping"
          end

          stringify(data)
        end

        def read_string(text)
          single_line = !text.include?("\n") && !text.include?("{")
          single_line && File.file?(text) ? File.read(text) : text
        end

        def parse_yaml(text)
          Lutaml::Model::Config.adapter_for(:yaml).parse(text)
        rescue StandardError => e
          raise ArgumentError, "invalid LinkML YAML: #{e.message}"
        end

        def stringify(node)
          case node
          when ::Hash
            node.each_with_object({}) do |(key, value), out|
              out[key.to_s] = stringify(value)
            end
          when Array then node.map { |item| stringify(item) }
          else node
          end
        end

        # -- schema metadata -----------------------------------------

        def read_schema_metadata(data)
          unknown = data.keys - SCHEMA_KEYS
          unknown.each do |key|
            @report.add(
              construct: key, location: key, disposition: "refused",
              detail: "schema-level key #{key.inspect} is not mapped to LML"
            )
          end

          @schema.id = scalar_string(data["id"])
          @schema.title = scalar_string(data["title"])
          @schema.description = scalar_string(data["description"])
          @schema.version = scalar_string(data["version"])
          @schema.name = model_name_for(data)
          @schema.prefixes = read_prefixes(data["prefixes"])
          @schema.default_prefix = scalar_string(data["default_prefix"])
          @default_range = data["default_range"]
          if present?(@default_range)
            @report.add(
              construct: "default_range", location: "default_range",
              disposition: "normalized",
              detail: "default_range is expanded into explicit attribute types"
            )
          end
          read_imports(data["imports"])
        end

        def model_name_for(data)
          candidate = @model_name || scalar_string(data["name"])
          if candidate.nil? || candidate.to_s.empty?
            @report.add(
              construct: "name", location: "name", disposition: "normalized",
              detail: "schema declares no name; model name defaults to LmlModel"
            )
            return "LmlModel"
          end

          name = Interop::Naming.word_name(candidate)
          if name != candidate.to_s
            @report.add(
              construct: "name", location: "name", disposition: "normalized",
              detail: "schema name #{candidate.inspect} normalized to #{name.inspect} for LML"
            )
          end
          name
        end

        def read_prefixes(prefixes)
          return [] unless prefixes.is_a?(::Hash)

          prefixes.filter_map do |prefix, uri|
            key = prefix.to_s
            if !key.empty? && !Interop::Naming::WORD.match?(key)
              @report.add(
                construct: "prefix", location: "prefixes.#{key}",
                disposition: "normalized",
                detail: "prefix key #{key.inspect} normalized to a valid LML namespace name"
              )
            end
            [key, uri.to_s]
          end
        end

        def read_imports(imports)
          return if imports.nil?

          Array(imports).each_with_index do |entry, index|
            value = entry.to_s
            if value == "linkml:types" || value.start_with?("linkml:types/")
              @report.add(
                construct: "import", location: "imports[#{index}]",
                disposition: "ignored",
                detail: "linkml:types built-in types are always available"
              )
            else
              @report.add(
                construct: "import", location: "imports[#{index}]",
                disposition: "refused",
                detail: "external schema import #{value.inspect} is not resolved; " \
                        "inline the referenced declarations or import them into LML separately"
              )
            end
          end
        end

        # -- name registration ---------------------------------------

        def register_declaration_names(data)
          register_names(data["types"], @type_names, "type", "Type")
          register_names(data["enums"], @enum_names, "enum", "Enum")
          register_names(data["classes"], @class_names, "class", "Model")
        end

        def register_names(entries, map, kind, fallback)
          return unless entries.is_a?(::Hash)

          entries.each_key do |raw|
            original = raw.to_s
            name = Interop::Naming.constant_name(original, fallback: fallback)
            if @taken_constants.include?(name)
              base = name
              name = Interop::Naming.unique_name(base, @taken_constants)
              @report.add(
                construct: kind, location: "#{kind}s.#{original}",
                disposition: "normalized",
                detail: "#{kind} name #{original.inspect} collides; renamed to #{name.inspect}"
              )
            elsif name != original
              @report.add(
                construct: kind, location: "#{kind}s.#{original}",
                disposition: "normalized",
                detail: "#{kind} name #{original.inspect} normalized to #{name.inspect} for LML"
              )
            end
            @taken_constants << name
            map[original] = name
          end
        end

        # -- types ---------------------------------------------------

        def read_types(types)
          return unless types.is_a?(::Hash)

          types.each do |raw_name, raw_def|
            name = @type_names.fetch(raw_name.to_s)
            definition = raw_def.is_a?(::Hash) ? raw_def : {}
            report_unknown_keys(definition, TYPE_KEYS, "types.#{raw_name}")
            base_raw = definition["typeof"]
            base = if base_raw.nil? || base_raw.to_s.empty?
                     @report.add(
                       construct: "typeof", location: "types.#{raw_name}",
                       disposition: "normalized",
                       detail: "named type has no typeof; defaulted to String"
                     )
                     "String"
                   else
                     resolve_range(base_raw, "types.#{raw_name}.typeof", fallback: "String")
                   end
            facets = {}
            TYPE_FACET_KEYS.each do |key|
              facets[key] = definition[key] if definition.key?(key)
            end
            @schema.types << Interop::TypeDef.new(
              name: name,
              base: base,
              description: scalar_string(definition["description"]),
              facets: facets,
            )
          end
        end

        # -- enums ---------------------------------------------------

        def read_enums(enums)
          return unless enums.is_a?(::Hash)

          enums.each do |raw_name, raw_def|
            name = @enum_names.fetch(raw_name.to_s)
            definition = raw_def.is_a?(::Hash) ? raw_def : {}
            report_unknown_keys(definition, ENUM_KEYS, "enums.#{raw_name}")
            enum = Interop::EnumDef.new(
              name: name,
              description: scalar_string(definition["description"]),
            )
            read_permissible_values(enum, definition["permissible_values"], raw_name)
            if enum.values.empty?
              @report.add(
                construct: "enum", location: "enums.#{raw_name}",
                disposition: "refused",
                detail: "empty enum has no permissible values and cannot be compiled by LML"
              )
              next
            end
            @schema.enums << enum
          end
        end

        def read_permissible_values(enum, values, raw_name)
          return unless values.is_a?(::Hash)

          values.each do |raw_value, raw_def|
            value_name = raw_value.to_s
            case raw_def
            when nil
              enum.values << Interop::EnumValue.new(name: value_name)
            when ::Hash
              location = "enums.#{raw_name}.permissible_values.#{value_name}"
              report_unknown_keys(raw_def, ENUM_VALUE_KEYS, location)
              enum.values << Interop::EnumValue.new(
                name: value_name,
                description: scalar_string(raw_def["description"]),
              )
            else
              @report.add(
                construct: "permissible value", location: "enums.#{raw_name}.permissible_values.#{value_name}",
                disposition: "refused",
                detail: "permissible value definition must be a mapping or empty"
              )
            end
          end
        end

        # -- slots ---------------------------------------------------

        def read_slots(slots)
          return unless slots.is_a?(::Hash)

          slots.each do |raw_name, raw_def|
            name = raw_name.to_s
            definition = raw_def.is_a?(::Hash) ? raw_def : {}
            report_unknown_keys(definition, SLOT_KEYS, "slots.#{name}")
            @slot_specs[name] = definition
          end
        end

        def check_unused_slots
          (@slot_specs.keys - @used_slots).each do |name|
            @report.add(
              construct: "slot", location: "slots.#{name}",
              disposition: "refused",
              detail: "top-level slot is not referenced by any class; LML declares attributes per class"
            )
          end
        end

        # -- classes -------------------------------------------------

        def read_classes(classes)
          return unless classes.is_a?(::Hash)

          classes.each do |raw_name, raw_def|
            name = @class_names.fetch(raw_name.to_s)
            definition = raw_def.is_a?(::Hash) ? raw_def : {}
            location = "classes.#{raw_name}"
            report_unknown_keys(definition, CLASS_KEYS, location)
            klass = Interop::ClassDef.new(
              name: name,
              description: scalar_string(definition["description"]),
              parent: read_parent(definition["is_a"], location),
              abstract: truthy?(definition["abstract"]),
            )
            read_class_attributes(klass, definition, raw_name)
            @schema.classes << klass
          end
        end

        def read_parent(raw_parent, location)
          return nil if raw_parent.nil? || raw_parent == false

          key = raw_parent.to_s
          parent = @class_names[key]
          if parent.nil?
            @report.add(
              construct: "is_a", location: "#{location}.is_a",
              disposition: "refused",
              detail: "is_a references unknown class #{key.inspect}"
            )
          end
          parent
        end

        def read_class_attributes(klass, definition, raw_name)
          location = "classes.#{raw_name}"
          usage = definition["slot_usage"].is_a?(::Hash) ? definition["slot_usage"].dup : {}
          if definition.key?("slot_usage") && !definition["slot_usage"].is_a?(::Hash)
            @report.add(
              construct: "slot_usage", location: "#{location}.slot_usage",
              disposition: "refused", detail: "slot_usage must be a mapping"
            )
          end

          taken = []
          slot_entries = definition["slots"]
          if slot_entries && !slot_entries.is_a?(Array)
            @report.add(
              construct: "slots", location: "#{location}.slots",
              disposition: "refused", detail: "class slots must be a list of slot names"
            )
            slot_entries = []
          end
          Array(slot_entries).each do |slot_entry|
            slot_name = slot_entry.to_s
            @used_slots << slot_name
            spec = @slot_specs[slot_name]
            if spec.nil?
              @report.add(
                construct: "slot", location: "#{location}.slots",
                disposition: "refused",
                detail: "slot #{slot_name.inspect} is not declared under slots"
              )
              next
            end
            fields = spec.dup
            if usage.key?(slot_name)
              override = usage.delete(slot_name)
              fields = apply_slot_usage(fields, override, "#{location}.slot_usage.#{slot_name}")
            end
            add_attribute(klass, slot_name, fields, "#{location}.slots.#{slot_name}", taken)
          end

          attributes = definition["attributes"]
          if attributes.is_a?(::Hash)
            attributes.each do |attr_name, raw_slot|
              slot = raw_slot.is_a?(::Hash) ? raw_slot.dup : {}
              report_unknown_keys(slot, SLOT_KEYS, "#{location}.attributes.#{attr_name}")
              if usage.key?(attr_name)
                override = usage.delete(attr_name)
                slot = apply_slot_usage(slot, override, "#{location}.slot_usage.#{attr_name}")
              end
              add_attribute(klass, attr_name.to_s, slot,
                            "#{location}.attributes.#{attr_name}", taken)
            end
          elsif definition.key?("attributes")
            @report.add(
              construct: "attributes", location: "#{location}.attributes",
              disposition: "refused", detail: "attributes must be a mapping"
            )
          end

          usage.each_key do |slot_name|
            @report.add(
              construct: "slot_usage", location: "#{location}.slot_usage.#{slot_name}",
              disposition: "refused",
              detail: "slot_usage targets #{slot_name.inspect}, which the class does not declare"
            )
          end
        end

        def apply_slot_usage(fields, override, location)
          return fields unless override.is_a?(::Hash)

          report_unknown_keys(override, SLOT_KEYS, location)
          fields.merge(override)
        end

        def add_attribute(klass, raw_name, fields, location, taken)
          name = Interop::Naming.attribute_name(raw_name)
          if name != raw_name
            @report.add(
              construct: "attribute", location: location,
              disposition: "normalized",
              detail: "attribute name #{raw_name.inspect} normalized to #{name.inspect} for LML"
            )
          end
          if taken.include?(name)
            renamed = Interop::Naming.unique_name(name, taken)
            @report.add(
              construct: "attribute", location: location,
              disposition: "normalized",
              detail: "duplicate attribute #{name.inspect} renamed to #{renamed.inspect}"
            )
            name = renamed
          end
          taken << name
          klass.attributes << build_attribute(name, fields, location)
        end

        def build_attribute(name, fields, location)
          min = truthy?(fields["required"]) ? 1 : 0
          max = truthy?(fields["multivalued"]) ? nil : 1
          range = fields.key?("range") ? fields["range"] : @default_range
          type = resolve_range(range, "#{location}.range", fallback: "String")
          properties = {}
          %w[identifier key unique].each do |flag|
            properties[flag] = true if truthy?(fields[flag])
          end
          %w[minimum_value maximum_value equals_string equals_number].each do |facet|
            properties[facet] = fields[facet] if fields.key?(facet)
          end
          default, default_set = read_ifabsent(fields, location)
          Interop::AttributeDef.new(
            name: name,
            type: type,
            min: min,
            max: max,
            description: scalar_string(fields["description"]),
            pattern: scalar_string(fields["pattern"]),
            default: default,
            default_set: default_set,
            properties: properties,
          )
        end

        def read_ifabsent(fields, location)
          return [nil, false] unless fields.key?("ifabsent")

          value = fields["ifabsent"]
          return [value, true] unless value.is_a?(String)
          return [nil, true] if value == "null"
          return [true, true] if value == "true"
          return [false, true] if value == "false"

          if (match = value.match(/\Astring\((.*)\)\z/m))
            [match[1], true]
          elsif (match = value.match(/\Aint\((-?\d+)\)\z/))
            [match[1].to_i, true]
          elsif (match = value.match(/\Afloat\((-?\d+(?:\.\d+)?)\)\z/))
            [match[1].to_f, true]
          elsif (match = value.match(/\Aboolean\((true|false)\)\z/))
            [match[1] == "true", true]
          elsif value.match?(/\A-?\d+\z/)
            [value.to_i, true]
          elsif value.match?(/\A-?\d+\.\d+\z/)
            [value.to_f, true]
          else
            @report.add(
              construct: "ifabsent", location: "#{location}.ifabsent",
              disposition: "refused",
              detail: "ifabsent expression #{value.inspect} is not a portable literal"
            )
            [nil, false]
          end
        end

        # -- helpers -------------------------------------------------

        def resolve_range(raw, location, fallback: "String")
          return fallback if raw.nil? || raw.to_s.empty?

          key = raw.to_s
          builtin = lookup_builtin(key)
          return builtin if builtin

          if key.start_with?("linkml:")
            builtin = lookup_builtin(key.delete_prefix("linkml:"))
            return builtin if builtin
          end

          mapped = @class_names[key] || @enum_names[key] || @type_names[key]
          return mapped if mapped

          @report.add(
            construct: "range", location: location,
            disposition: "refused",
            detail: "range #{key.inspect} is not a built-in type or a declared class, " \
                    "enum, or type"
          )
          fallback
        end

        def lookup_builtin(key)
          BUILTIN_RANGES[key] || XSD_RANGES[key]
        end

        def report_unknown_keys(hash, allowed, location)
          hash.each_key do |key|
            next if allowed.include?(key)

            @report.add(
              construct: key, location: "#{location}.#{key}",
              disposition: "refused",
              detail: "LinkML key #{key.inspect} is not mapped to LML"
            )
          end
        end

        def truthy?(value)
          value == true || value.to_s == "true"
        end

        def scalar_string(value)
          return nil if value.nil?

          text = value.to_s
          text.empty? ? nil : text
        end

        def present?(value)
          !(value.nil? || value.to_s.empty?)
        end
      end
    end
  end
end
