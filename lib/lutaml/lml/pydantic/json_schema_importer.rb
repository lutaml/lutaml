# frozen_string_literal: true

module Lutaml
  module Lml
    module Pydantic
      # Reads Pydantic v2 JSON Schema output (`model_json_schema()`) into
      # the neutral Interop::Schema graph. Objects become classes, enums
      # become LML enums, `$ref`/`anyOf` nullability, required/list
      # cardinality, constraints (pattern/minimum/maximum/length) and
      # defaults map to attributes; constrained types are inlined as
      # attribute constraints because Pydantic inlines them in JSON
      # Schema.
      class JsonSchemaImporter
        TOP_LEVEL_KEYS = %w[
          $schema $defs definitions title description type properties
          required $ref enum additionalProperties examples default
        ].freeze

        PROPERTY_KEYS = %w[
          $ref title description type properties required enum const
          anyOf allOf default pattern format minimum maximum
          exclusiveMinimum exclusiveMaximum minLength maxLength minItems
          maxItems items uniqueItems examples deprecated $defs
          additionalProperties
        ].freeze

        DEF_KEYS = %w[
          title description type properties required enum items
          additionalProperties
        ].freeze

        attr_reader :report, :schema

        def initialize(data, model_name: nil, report: nil)
          @data = data
          @model_name = model_name
          @report = report || Interop::Report.new(
            direction: "import", source_format: "pydantic-json-schema",
            target_format: "lml"
          )
          @schema = Interop::Schema.new
          @class_names = {}
          @enum_names = {}
          @taken_constants = []
          @def_schemas = {}
        end

        def import
          unless @data.is_a?(::Hash)
            raise ArgumentError, "JSON Schema input must be a JSON object"
          end

          collect_definitions
          register_def_names
          parse_definitions
          parse_root
          assign_schema_name
          @schema
        end

        private

        def collect_definitions
          %w[$defs definitions].each do |key|
            defs = @data[key]
            next unless defs.is_a?(::Hash)

            defs.each { |name, schema| @def_schemas[name.to_s] = schema }
          end
        end

        def register_def_names
          @def_schemas.each do |raw, schema|
            if schema.is_a?(::Hash) && schema.key?("enum")
              register_constant(raw, @enum_names, "enum")
            elsif schema.is_a?(::Hash)
              register_constant(raw, @class_names, "class")
            else
              @report.add(
                construct: "$defs", location: "$defs.#{raw}",
                disposition: "refused",
                detail: "definition must be an object schema"
              )
            end
          end
        end

        def register_constant(raw, map, kind)
          constant = Interop::Naming.constant_name(raw, fallback: kind == "enum" ? "Enum" : "Model")
          if @taken_constants.include?(constant)
            renamed = Interop::Naming.unique_name(constant, @taken_constants)
            @report.add(
              construct: kind, location: "$defs.#{raw}",
              disposition: "normalized",
              detail: "#{kind} name #{raw.inspect} collides; renamed to #{renamed.inspect}"
            )
            constant = renamed
          elsif constant != raw
            @report.add(
              construct: kind, location: "$defs.#{raw}",
              disposition: "normalized",
              detail: "#{kind} name #{raw.inspect} normalized to #{constant.inspect} for LML"
            )
          end
          @taken_constants << constant
          map[raw] = constant
        end

        def parse_definitions
          @def_schemas.each do |raw, schema|
            next unless schema.is_a?(::Hash)

            if schema.key?("enum")
              parse_enum_def(@enum_names.fetch(raw), schema, "$defs.#{raw}")
            else
              parse_class_def(@class_names.fetch(raw), schema, "$defs.#{raw}")
            end
          end
        end

        def parse_root
          report_unknown_keys(@data, TOP_LEVEL_KEYS, "$")
          if @data.key?("$ref")
            target = resolve_ref(@data["$ref"])
            if target.nil?
              @report.add(
                construct: "$ref", location: "$",
                disposition: "refused",
                detail: "root $ref #{@data['$ref'].inspect} does not resolve"
              )
            end
            return
          end

          title = @data["title"]
          if @data.key?("enum")
            raw = title.to_s
            raw = "RootEnum" if raw.empty?
            constant = register_root_constant(raw, @enum_names, "enum")
            parse_enum_def(constant, @data, "$")
            return
          end

          return unless object_schema?(@data)

          raw = title.to_s
          raw = @model_name.to_s if raw.empty?
          raw = "Root" if raw.empty?
          if @class_names.key?(raw)
            parse_class_def(@class_names.fetch(raw), @data, "$")
          else
            constant = register_root_constant(raw, @class_names, "class")
            parse_class_def(constant, @data, "$")
          end
        end

        def register_root_constant(raw, map, kind)
          return map.fetch(raw) if map.key?(raw)

          constant = Interop::Naming.constant_name(raw, fallback: kind == "enum" ? "Enum" : "Model")
          if @taken_constants.include?(constant)
            constant = Interop::Naming.unique_name(constant, @taken_constants)
          elsif constant != raw
            @report.add(
              construct: kind, location: "title",
              disposition: "normalized",
              detail: "#{kind} name #{raw.inspect} normalized to #{constant.inspect} for LML"
            )
          end
          @taken_constants << constant
          map[raw] = constant
          constant
        end

        def object_schema?(schema)
          schema.is_a?(::Hash) &&
            (schema["properties"].is_a?(::Hash) || schema["type"] == "object")
        end

        def assign_schema_name
          raw = @model_name || "PydanticModels"
          name = Interop::Naming.word_name(raw)
          if name != raw
            @report.add(
              construct: "name", location: "name", disposition: "normalized",
              detail: "model name #{raw.inspect} normalized to #{name.inspect} for LML"
            )
          end
          @schema.name = name
        end

        # -- declarations --------------------------------------------

        def parse_class_def(name, schema, location)
          report_unknown_keys(schema, DEF_KEYS, location)
          klass = Interop::ClassDef.new(
            name: name,
            description: text_value(schema["description"]),
          )
          properties = schema["properties"]
          if properties.is_a?(::Hash)
            required = Array(schema["required"]).map(&:to_s)
            properties.each do |prop_name, prop_schema|
              attribute = parse_property(prop_name.to_s, prop_schema,
                                         required.include?(prop_name.to_s),
                                         "#{location}.properties.#{prop_name}")
              klass.attributes << attribute if attribute
            end
          elsif schema.key?("properties")
            @report.add(
              construct: "properties", location: "#{location}.properties",
              disposition: "refused", detail: "properties must be an object"
            )
          end
          @schema.classes.reject! { |klass| klass.name == name }
          @schema.classes << klass
        end

        def parse_enum_def(name, schema, location)
          report_unknown_keys(schema, DEF_KEYS, location)
          enum = Interop::EnumDef.new(
            name: name,
            description: text_value(schema["description"]),
          )
          Array(schema["enum"]).each do |value|
            if value.nil?
              @report.add(
                construct: "enum", location: location, disposition: "lossy",
                detail: "null enum member omitted"
              )
              next
            end
            unless value.is_a?(String)
              @report.add(
                construct: "enum", location: location, disposition: "lossy",
                detail: "non-string enum value #{value.inspect} converted to a string member"
              )
            end
            enum.values << Interop::EnumValue.new(name: value.to_s)
          end
          if enum.values.empty?
            @report.add(
              construct: "enum", location: location,
              disposition: "refused",
              detail: "empty enum has no members and cannot be compiled by LML"
            )
            return
          end
          @schema.enums << enum
        end

        # -- properties ----------------------------------------------

        def parse_property(raw_name, prop_schema, required, location)
          unless prop_schema.is_a?(::Hash)
            @report.add(
              construct: "property", location: location,
              disposition: "refused", detail: "property schema must be an object"
            )
            return nil
          end
          report_unknown_keys(prop_schema, PROPERTY_KEYS, location)
          name = Interop::Naming.attribute_name(raw_name)
          if name != raw_name
            @report.add(
              construct: "attribute", location: location,
              disposition: "normalized",
              detail: "attribute name #{raw_name.inspect} normalized to #{name.inspect} for LML"
            )
          end
          spec = empty_property
          apply_property_schema(spec, prop_schema, location)
          return nil if spec[:inline_object]

          collection = spec[:collection]
          properties = spec[:properties].dup
          properties["nullable"] = true if spec[:nullable]
          properties["collection_kind"] = "set" if spec[:set]
          default_set = false
          default = nil
          if prop_schema.key?("default")
            value = prop_schema["default"]
            if collection && value.is_a?(Array) && value.empty?
              @report.add(
                construct: "default", location: location,
                disposition: "normalized",
                detail: "empty collection default is represented by an optional collection"
              )
            elsif value.is_a?(Array) || value.is_a?(::Hash)
              @report.add(
                construct: "default", location: location,
                disposition: "refused",
                detail: "structured default values are not portable to LML"
              )
            else
              default_set = true
              default = value
              properties["nullable"] = true if value.nil?
            end
          end

          Interop::AttributeDef.new(
            name: name,
            type: spec[:base_type],
            min: required ? 1 : 0,
            max: collection ? nil : 1,
            description: spec[:description],
            pattern: spec[:pattern],
            default: default,
            default_set: default_set,
            properties: properties,
            value_set: spec[:value_set],
          )
        end

        def empty_property
          {
            base_type: "String",
            collection: false,
            nullable: false,
            set: false,
            value_set: [],
            properties: {},
            pattern: nil,
            description: nil,
            inline_object: false,
          }
        end

        def apply_property_schema(spec, schema, location)
          spec[:description] ||= text_value(schema["description"])
          spec[:pattern] ||= text_value(schema["pattern"])

          if schema.key?("$ref")
            apply_ref(spec, schema["$ref"], location)
          end
          if schema.key?("const")
            spec[:value_set] = [schema["const"].to_s]
          end
          if schema["enum"].is_a?(Array)
            apply_enum_values(spec, schema["enum"], location)
          end
          if schema["anyOf"].is_a?(Array)
            apply_any_of(spec, schema["anyOf"], location)
          elsif schema["allOf"].is_a?(Array)
            apply_all_of(spec, schema["allOf"], location)
          end

          apply_type(spec, schema, location)

          if schema.key?("items") && spec[:collection]
            apply_items(spec, schema["items"], location)
          end
          if schema["uniqueItems"] == true && spec[:collection]
            spec[:set] = true
          end
          apply_constraints(spec, schema, location)
          spec
        end

        def apply_ref(spec, ref, location)
          target = resolve_ref(ref)
          if target.nil?
            @report.add(
              construct: "$ref", location: location,
              disposition: "refused",
              detail: "reference #{ref.inspect} does not resolve to a $defs entry"
            )
            return
          end
          spec[:base_type] = target
        end

        def resolve_ref(ref)
          name = ref.to_s[/\A#\/(?:\$defs|definitions)\/(.+)\z/, 1]
          return nil unless name

          raw = name.to_s
          @class_names[raw] || @enum_names[raw]
        end

        def apply_enum_values(spec, values, location)
          members = values.compact
          if values.include?(nil)
            spec[:nullable] = true
          end
          if members.any? { |value| !value.is_a?(String) }
            @report.add(
              construct: "enum", location: location, disposition: "lossy",
              detail: "non-string inline enum values converted to string members"
            )
          end
          spec[:value_set] = members.map(&:to_s)
        end

        def apply_any_of(spec, branches, location)
          non_null = branches.reject { |branch| null_schema?(branch) }
          spec[:nullable] = true if non_null.length < branches.length
          if non_null.length == 1
            apply_property_schema(spec, non_null.first, location)
          else
            @report.add(
              construct: "anyOf", location: location,
              disposition: "refused",
              detail: "anyOf with #{non_null.length} non-null branches is not represented in LML"
            )
          end
        end

        def apply_all_of(spec, branches, location)
          if branches.length == 1 && branches.first.is_a?(::Hash)
            apply_property_schema(spec, branches.first, location)
          else
            @report.add(
              construct: "allOf", location: location,
              disposition: "refused",
              detail: "allOf with #{branches.length} branches is not represented in LML"
            )
          end
        end

        def null_schema?(schema)
          schema.is_a?(::Hash) &&
            (schema["type"] == "null" || schema["enum"] == [nil])
        end

        def apply_type(spec, schema, location)
          type = schema["type"]
          if type.is_a?(Array)
            if type.include?("null")
              spec[:nullable] = true
              type = type.reject { |entry| entry == "null" }.first
            else
              type = type.first
            end
          end
          return if type.nil?

          case type.to_s
          when "string"
            spec[:base_type] = string_format_type(schema["format"], location)
          when "integer" then spec[:base_type] = "Integer"
          when "number" then spec[:base_type] = "Float"
          when "boolean" then spec[:base_type] = "Boolean"
          when "array" then spec[:collection] = true
          when "object"
            if schema["properties"].is_a?(::Hash)
              @report.add(
                construct: "inline object", location: location,
                disposition: "refused",
                detail: "inline object properties are not represented in LML; " \
                        "declare the object as a named class"
              )
              spec[:inline_object] = true
            end
          when "null"
            # Handled by anyOf nullability.
          else
            @report.add(
              construct: "type", location: location, disposition: "refused",
              detail: "JSON Schema type #{type.inspect} is not supported"
            )
          end
          apply_format(spec, schema["format"], location)
        end

        def string_format_type(format, location)
          case format.to_s
          when "date" then "Date"
          when "date-time" then "date_time"
          when "time" then "Time"
          else
            if !format.to_s.empty? &&
                !%w[email uri hostname ipv4 ipv6 uuid].include?(format.to_s)
              @report.add(
                construct: "format", location: location,
                disposition: "lossy",
                detail: "string format #{format.inspect} mapped to String"
              )
            elsif %w[email uri hostname ipv4 ipv6 uuid].include?(format.to_s)
              @report.add(
                construct: "format", location: location,
                disposition: "lossy",
                detail: "string format #{format.inspect} mapped to String"
              )
            end
            "String"
          end
        end

        def apply_format(spec, format, location)
          return if format.nil? || format.to_s.empty?

          if spec[:base_type] == "String" && !%w[date date-time time].include?(format.to_s)
            # Already reported by string_format_type.
          elsif !%w[date date-time time].include?(format.to_s) &&
              !%w[email uri hostname ipv4 ipv6 uuid].include?(format.to_s)
            @report.add(
              construct: "format", location: location, disposition: "lossy",
              detail: "format #{format.inspect} is not represented in LML"
            )
          end
        end

        def apply_items(spec, items, location)
          unless items.is_a?(::Hash)
            @report.add(
              construct: "items", location: location, disposition: "normalized",
              detail: "untyped array items map to String"
            )
            spec[:base_type] = "String"
            return
          end
          inner = empty_property
          apply_property_schema(inner, items, "#{location}.items")
          if inner[:collection] || inner[:inline_object]
            @report.add(
              construct: "items", location: "#{location}.items",
              disposition: "refused",
              detail: "nested arrays or inline objects are not represented in LML attributes"
            )
          end
          spec[:base_type] = inner[:base_type]
          spec[:value_set] = inner[:value_set] if inner[:value_set].any?
          spec[:nullable] = true if inner[:nullable]
          spec[:properties].merge!(inner[:properties])
        end

        def apply_constraints(spec, schema, location)
          {
            "minimum" => "minimum_value",
            "maximum" => "maximum_value",
            "exclusiveMinimum" => "exclusive_minimum",
            "exclusiveMaximum" => "exclusive_maximum",
            "minLength" => "min_length",
            "maxLength" => "max_length",
            "minItems" => "min_length",
            "maxItems" => "max_length",
          }.each do |key, property|
            spec[:properties][property] = schema[key] if schema.key?(key)
          end
          if schema.key?("examples") || schema.key?("deprecated")
            @report.add(
              construct: "metadata", location: location,
              disposition: "lossy",
              detail: "examples/deprecated annotations are not represented in LML"
            )
          end
        end

        # -- helpers -------------------------------------------------

        def report_unknown_keys(hash, allowed, location)
          hash.each_key do |key|
            next if allowed.include?(key)

            @report.add(
              construct: key, location: "#{location}.#{key}",
              disposition: "refused",
              detail: "JSON Schema keyword #{key.inspect} is not mapped to LML"
            )
          end
        end

        def text_value(value)
          return nil if value.nil?

          text = value.to_s
          text.empty? ? nil : text
        end
      end
    end
  end
end
