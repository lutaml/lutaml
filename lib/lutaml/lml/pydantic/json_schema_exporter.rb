# frozen_string_literal: true

require "json"

module Lutaml
  module Lml
    module Pydantic
      # Renders the neutral Interop::Schema graph as Pydantic v2-style
      # JSON Schema: the root model inline at the top level, other
      # models and enums in `$defs`, Optional fields as `anyOf` with
      # `{"type": "null"}`, lists as arrays, and named scalar types
      # expanded inline into property keywords.
      class JsonSchemaExporter
        LML_TO_JSON = {
          "String" => ["string", nil],
          "string" => ["string", nil],
          "Integer" => ["integer", nil],
          "integer" => ["integer", nil],
          "Float" => ["number", nil],
          "float" => ["number", nil],
          "Boolean" => ["boolean", nil],
          "boolean" => ["boolean", nil],
          "Date" => ["string", "date"],
          "date_time" => ["string", "date-time"],
          "DateTime" => ["string", "date-time"],
          "Time" => ["string", "time"],
          "time" => ["string", "time"],
          "Uri" => ["string", "uri"],
        }.freeze

        LML_ONLY_PROPERTIES = %w[nullable collection_kind default].freeze

        PROPERTY_TO_JSON = {
          "minimum_value" => "minimum",
          "maximum_value" => "maximum",
          "exclusive_minimum" => "exclusiveMinimum",
          "exclusive_maximum" => "exclusiveMaximum",
          "min_length" => "minLength",
          "max_length" => "maxLength",
        }.freeze

        attr_reader :report

        def initialize(schema, report: nil, name: nil, root: nil)
          @schema = schema
          @report = report || Interop::Report.new(
            direction: "export", source_format: "lml",
            target_format: "pydantic-json-schema"
          )
          @name = name
          @root_option = root
        end

        def export
          root = select_root
          defs = {}
          @schema.enums.each do |enum|
            if enum.values.empty?
              @report.add(
                construct: "enum", location: "enum #{enum.name}",
                disposition: "refused",
                detail: "empty enum has no members; omitted from JSON Schema $defs"
              )
              next
            end
            defs[enum.name] = enum_schema(enum)
          end
          @schema.classes.each do |klass|
            next if klass.equal?(root)

            defs[klass.name] = class_schema(klass, root: false)
          end

          document = if root
                       class_schema(root, root: true)
                     else
                       {}
                     end
          if root && root_referenced?(root)
            defs[root.name] = class_schema(root, root: false)
          end
          document["$defs"] = defs unless defs.empty?
          if root.nil? && @name
            document["title"] = @name.to_s
          end
          report_name_ignored(root)
          "#{JSON.pretty_generate(document)}\n"
        end

        private

        def root_referenced?(root)
          @schema.classes.any? do |klass|
            klass.attributes.any? { |attribute| attribute.type.to_s == root.name }
          end
        end

        def report_name_ignored(root)
          return unless @name && root

          @report.add(
            construct: "module name", location: "name",
            disposition: "ignored",
            detail: "LML models name #{@name.inspect} is not represented in JSON Schema"
          )
        end

        def select_root
          return nil if @schema.classes.empty?

          if @root_option
            klass = @schema.class_named(@root_option)
            unless klass
              raise ArgumentError,
                    "unknown root class #{@root_option.inspect}; " \
                    "candidates: #{@schema.classes.map(&:name).join(', ')}"
            end
            return klass
          end

          if @schema.classes.length > 1
            chosen = @schema.class_named(@schema.name) || @schema.classes.first
            others = @schema.classes.reject { |klass| klass.equal?(chosen) }
            @report.add(
              construct: "root", location: "classes",
              disposition: "normalized",
              detail: "multiple models exported; #{chosen.name} is the root schema and " \
                      "#{others.map(&:name).join(', ')} are in $defs"
            )
            return chosen
          end
          @schema.classes.first
        end

        def class_schema(klass, root:)
          schema = {}
          schema["description"] = klass.description if present?(klass.description)
          properties = {}
          required = []
          all_attributes(klass).each do |attribute|
            location = "class #{klass.name}.#{attribute.name}"
            name = property_name(klass, attribute)
            properties[name] = property_schema(attribute, location)
            required << name if attribute.required?
            report_cardinality_bounds(attribute, location)
          end
          report_class_mappings(klass)
          schema["properties"] = properties
          schema["required"] = required unless required.empty?
          schema["title"] = klass.name
          schema["type"] = "object"
          if root && present?(klass.parent)
            @report.add(
              construct: "is_a", location: "class #{klass.name}",
              disposition: "lossy",
              detail: "Pydantic JSON Schema inlines inherited fields; parent " \
                      "#{klass.parent} is not referenced"
            )
          end
          schema
        end

        def all_attributes(klass)
          inherited = []
          parent = klass.parent && @schema.class_named(klass.parent)
          seen = [klass.name]
          while parent && !seen.include?(parent.name)
            seen << parent.name
            inherited = parent.attributes + inherited
            parent = parent.parent && @schema.class_named(parent.parent)
          end
          own_names = klass.attributes.map(&:name)
          inherited.reject { |attribute| own_names.include?(attribute.name) } +
            klass.attributes
        end

        def report_class_mappings(klass)
          klass.mappings.each do |format, entries|
            next if entries.empty? || format == "json"

            @report.add(
              construct: "wire mapping", location: "class #{klass.name}.mappings.#{format}",
              disposition: "lossy",
              detail: "mapping format #{format} is not represented in JSON Schema"
            )
          end
        end

        def report_cardinality_bounds(attribute, location)
          min = attribute.min.to_i
          max = attribute.max
          if min > 1
            @report.add(
              construct: "cardinality", location: location,
              disposition: "lossy",
              detail: "minimum cardinality #{min} is not expressible in the " \
                      "Pydantic JSON Schema subset; required flag only"
            )
          end
          return if max.nil? || max.to_i <= 1

          @report.add(
            construct: "cardinality", location: location,
            disposition: "lossy",
            detail: "bounded maximum cardinality #{max} is not expressible in the " \
                    "Pydantic JSON Schema subset"
          )
        end

        def property_name(klass, attribute)
          entries = klass.mappings["json"]
          return attribute.name unless entries

          entries.each do |wire, field|
            return wire if field == attribute.name
          end
          attribute.name
        end

        def property_schema(attribute, location)
          {}
          if attribute.value_set?
            enum_schema = { "enum" => attribute.value_set.dup, "type" => "string" }
            core = if collection?(attribute)
                     array_schema(enum_schema, attribute, location)
                   else
                     enum_schema
                   end
          else
            core = type_schema(attribute, location)
            core = if collection?(attribute)
                     array_schema(merge_type_schema(core, attribute, location),
                                         attribute, location)
                   else
                     merge_type_schema(core, attribute, location)
                   end
          end

          schema = if attribute.nullable?
                     { "anyOf" => [core, { "type" => "null" }] }
                   else
                     core
                   end
          schema["description"] = attribute.description if present?(attribute.description)
          schema["default"] = attribute.default if attribute.default_set
          schema
        end

        def array_schema(item, attribute, location)
          schema = { "type" => "array", "items" => item }
          kind = attribute.property("collection_kind")
          case kind
          when "set", "frozenset"
            schema["uniqueItems"] = true
          when "tuple"
            @report.add(
              construct: "collection_kind", location: "#{location}.collection_kind",
              disposition: "lossy",
              detail: "tuple collection exported as a JSON array"
            )
          when nil, "list"
            # plain list
          else
            @report.add(
              construct: "collection_kind", location: "#{location}.collection_kind",
              disposition: "lossy",
              detail: "collection kind #{kind.inspect} exported as a JSON array"
            )
          end
          schema
        end

        def merge_type_schema(core, attribute, location)
          schema = core.dup
          schema["pattern"] = attribute.pattern unless attribute.pattern.nil?
          attribute.properties.each do |key, value|
            if PROPERTY_TO_JSON.key?(key)
              schema[PROPERTY_TO_JSON[key]] = value
            elsif LML_ONLY_PROPERTIES.include?(key)
              next
            else
              @report.add(
                construct: key, location: "#{location}.#{key}",
                disposition: "lossy",
                detail: "property #{key.inspect} has no JSON Schema counterpart; omitted"
              )
            end
          end
          schema
        end

        def type_schema(attribute, location)
          raw = attribute.type
          if raw.nil? || raw.to_s.empty?
            @report.add(
              construct: "type", location: location, disposition: "normalized",
              detail: "attribute has no type; defaulted to string"
            )
            return { "type" => "string" }
          end
          key = raw.to_s
          if @schema.class_named(key) || @schema.enum_named(key)
            return { "$ref" => "#/$defs/#{key}" }
          end

          type_def = @schema.type_named(key)
          if type_def
            @report.add(
              construct: "type alias", location: location,
              disposition: "normalized",
              detail: "type alias #{key} is expanded inline in its property schema"
            )
            return type_def_schema(type_def, location)
          end
          mapped = LML_TO_JSON[key]
          return json_type_schema(mapped) if mapped

          @report.add(
            construct: "type", location: location, disposition: "refused",
            detail: "type #{key.inspect} is not a built-in scalar, named type, enum, or class"
          )
          { "type" => "string" }
        end

        def json_type_schema(mapped)
          schema = { "type" => mapped[0] }
          schema["format"] = mapped[1] if mapped[1]
          schema
        end

        def type_def_schema(type_def, location)
          base = type_def.base || "String"
          mapped = LML_TO_JSON[base.to_s]
          schema = if mapped
                     json_type_schema(mapped)
                   elsif @schema.type_named(base)
                     type_def_schema(@schema.type_named(base), location)
                   else
                     @report.add(
                       construct: "type", location: location, disposition: "refused",
                       detail: "type alias base #{base.inspect} is not a built-in scalar"
                     )
                     { "type" => "string" }
                   end
          type_def.facets.each do |key, value|
            json_key = key == "pattern" ? "pattern" : PROPERTY_TO_JSON[key]
            if json_key
              schema[json_key] = value
            else
              @report.add(
                construct: key, location: "#{location}.#{key}",
                disposition: "lossy",
                detail: "type facet #{key.inspect} has no JSON Schema counterpart; omitted"
              )
            end
          end
          schema["description"] = type_def.description if present?(type_def.description)
          schema
        end

        def enum_schema(enum)
          schema = {}
          schema["description"] = enum.description if present?(enum.description)
          schema["enum"] = enum.values.map(&:name)
          schema["title"] = enum.name
          schema["type"] = "string"
          schema
        end

        def collection?(attribute)
          attribute.multivalued?
        end

        def present?(value)
          !(value.nil? || value.to_s.empty?)
        end
      end
    end
  end
end
