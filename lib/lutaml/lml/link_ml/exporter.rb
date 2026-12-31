# frozen_string_literal: true

require "yaml"

module Lutaml
  module Lml
    module LinkMl
      # Renders the neutral Interop::Schema graph as a LinkML YAML
      # schema. Classes carry inline attributes (the canonical LinkML
      # form exported by this bridge); enums with description and
      # permissible_values; named types with typeof and value facets;
      # prefixes/default_prefix and id from the LML SchemaId namespace.
      class Exporter
        LML_TO_LINKML = {
          "String" => "string",
          "string" => "string",
          "Integer" => "integer",
          "integer" => "integer",
          "Float" => "float",
          "float" => "float",
          "Boolean" => "boolean",
          "boolean" => "boolean",
          "Date" => "date",
          "date_time" => "datetime",
          "DateTime" => "datetime",
          "Time" => "time",
          "time" => "time",
          "Uri" => "uri",
        }.freeze

        LINKML_TYPE_FACETS = %w[
          minimum_value maximum_value pattern equals_string equals_number
        ].freeze

        LINKML_SLOT_PROPERTIES = %w[
          minimum_value maximum_value equals_string equals_number
        ].freeze

        IDENTIFIER_FLAGS = %w[identifier key unique].freeze

        attr_reader :report

        def initialize(schema, report: nil, name: nil)
          @schema = schema
          @report = report || Interop::Report.new(
            direction: "export", source_format: "lml",
            target_format: "linkml"
          )
          @name = name
          @export_enums = Array(schema.enums).dup
          @taken_enum_names = @export_enums.map(&:name)
        end

        def export
          name = schema_name
          id = schema_id(name)
          types = build_types
          classes = build_classes
          enums = build_enums
          build_document(name, id, types, enums, classes)
        end

        private

        def schema_name
          raw = @name || @schema.name
          if raw.nil? || raw.to_s.empty?
            @report.add(
              construct: "name", location: "name", disposition: "normalized",
              detail: "LML document declares no model name; schema name defaults to lml_schema"
            )
            return "lml_schema"
          end

          name = raw.to_s
          return name if name.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)

          sanitized = name.gsub(/[^A-Za-z0-9_]/, "_")
          @report.add(
            construct: "name", location: "name", disposition: "normalized",
            detail: "schema name #{name.inspect} cannot be a LinkML identifier; " \
                    "normalized to #{sanitized.inspect}"
          )
          sanitized
        end

        def schema_id(name)
          return @schema.id unless @schema.id.nil? || @schema.id.empty?

          @report.add(
            construct: "id", location: "id", disposition: "normalized",
            detail: "LML document has no SchemaId namespace; synthesized schema id"
          )
          "https://example.org/#{name}"
        end

        def build_document(name, id, types, enums, classes)
          hash = { "id" => id, "name" => name }
          hash["title"] = @schema.title if present?(@schema.title)
          hash["description"] = @schema.description if present?(@schema.description)
          hash["version"] = @schema.version if present?(@schema.version)
          prefixes = prefixes_hash
          hash["prefixes"] = prefixes unless prefixes.empty?
          hash["default_prefix"] = @schema.default_prefix if present?(@schema.default_prefix)
          hash["imports"] = ["linkml:types"]
          hash["types"] = types unless types.empty?
          hash["enums"] = enums unless enums.empty?
          hash["classes"] = classes unless classes.empty?
          YAML.dump(hash).delete_prefix("---\n").to_s
        end

        def prefixes_hash
          @schema.prefixes.each_with_object({}) do |(prefix, uri), hash|
            key = prefix.to_s
            next if key.empty? || hash.key?(key)

            hash[key] = uri.to_s
          end
        end

        # -- types ---------------------------------------------------

        def build_types
          @schema.types.each_with_object({}) do |type, hash|
            entry = {}
            entry["typeof"] = linkml_type_name(type.base || "String",
                                                "types.#{type.name}.typeof")
            entry["description"] = type.description if present?(type.description)
            type.facets.each do |key, value|
              if LINKML_TYPE_FACETS.include?(key)
                entry[key] = value
              else
                @report.add(
                  construct: key, location: "types.#{type.name}.#{key}",
                  disposition: "refused",
                  detail: "type facet #{key.inspect} has no LinkML counterpart"
                )
              end
            end
            hash[type.name] = entry
          end
        end

        def linkml_type_name(name, location)
          key = name.to_s
          return LML_TO_LINKML[key] if LML_TO_LINKML.key?(key)
          return key if @schema.type_named(key)

          @report.add(
            construct: "range", location: location,
            disposition: "lossy",
            detail: "type base #{key.inspect} is not a built-in scalar or named type"
          )
          key
        end

        # -- enums ---------------------------------------------------

        def build_enums
          @export_enums.each_with_object({}) do |enum, hash|
            if enum.values.empty?
              @report.add(
                construct: "enum", location: "enum #{enum.name}",
                disposition: "refused",
                detail: "empty enum has no permissible values; omitted from LinkML"
              )
              next
            end
            entry = {}
            entry["description"] = enum.description if present?(enum.description)
            entry["permissible_values"] = permissible_values(enum)
            hash[enum.name] = entry
          end
        end

        def permissible_values(enum)
          enum.values.reject { |value| value.name.empty? }.to_h do |value|
            description = if present?(value.description)
                            { "description" => value.description }
                          end
            [value.name, description]
          end
        end

        def synthesize_enum(klass, attribute)
          base = "#{klass.name}#{camel(attribute.name)}Values"
          name = Interop::Naming.constant_name(base, fallback: "Values")
          if @taken_enum_names.include?(name)
            name = Interop::Naming.unique_name(name, @taken_enum_names)
          end
          @taken_enum_names << name
          enum = Interop::EnumDef.new(name: name)
          attribute.value_set.each { |value| enum.values << Interop::EnumValue.new(name: value.to_s) }
          @export_enums << enum
          @report.add(
            construct: "values", location: "classes.#{klass.name}.attributes.#{attribute.name}",
            disposition: "normalized",
            detail: "inline value set exported as generated enum #{name}"
          )
          name
        end

        def camel(name)
          parts = name.to_s.split(/[^A-Za-z0-9]+/).reject(&:empty?)
          result = parts.map { |part| part[0].upcase + part[1..].to_s }.join
          result.empty? ? "Field" : result
        end

        # -- classes -------------------------------------------------

        def build_classes
          @schema.classes.each_with_object({}) do |klass, hash|
            entry = {}
            entry["description"] = klass.description if present?(klass.description)
            if present?(klass.parent)
              unless @schema.class_named(klass.parent)
                @report.add(
                  construct: "is_a", location: "classes.#{klass.name}.is_a",
                  disposition: "lossy",
                  detail: "parent class #{klass.parent.inspect} is not declared in this schema"
                )
              end
              entry["is_a"] = klass.parent
            end
            entry["abstract"] = true if klass.abstract
            entry["attributes"] = build_attributes(klass)
            report_class_mappings(klass)
            hash[klass.name] = entry
          end
        end

        def build_attributes(klass)
          klass.attributes.to_h do |attribute|
            [attribute.name, build_slot(klass, attribute)]
          end
        end

        def build_slot(klass, attribute)
          location = "classes.#{klass.name}.attributes.#{attribute.name}"
          slot = {}
          slot["description"] = attribute.description if present?(attribute.description)
          slot["range"] = slot_range(klass, attribute, location)
          slot["required"] = true if required_slot?(attribute, location)
          slot["multivalued"] = true if multivalued_slot?(attribute, location)
          slot["pattern"] = attribute.pattern.to_s unless attribute.pattern.nil?
          emit_identifier_flags(slot, attribute, location)
          emit_properties(slot, attribute, location)
          emit_default(slot, attribute, location)
          slot
        end

        def slot_range(klass, attribute, location)
          return synthesize_enum(klass, attribute) if attribute.value_set?

          raw = attribute.type
          if raw.nil? || raw.to_s.empty?
            @report.add(
              construct: "range", location: location,
              disposition: "normalized",
              detail: "attribute has no type; defaulted to string"
            )
            return "string"
          end
          key = raw.to_s
          mapped = LML_TO_LINKML[key]
          return mapped if mapped
          return key if @schema.known_type?(key)

          @report.add(
            construct: "range", location: location,
            disposition: "refused",
            detail: "type #{key.inspect} is not a built-in scalar, class, enum, or named type"
          )
          key
        end

        def required_slot?(attribute, location)
          return false unless attribute.min.to_i >= 1

          if attribute.min.to_i > 1
            @report.add(
              construct: "cardinality", location: location,
              disposition: "lossy",
              detail: "minimum cardinality #{attribute.min} is not expressible " \
                      "in LinkML; exported as required: true"
            )
          end
          true
        end

        def multivalued_slot?(attribute, location)
          max = attribute.max
          return true if max.nil?
          return false if max.to_i <= 1

          @report.add(
            construct: "cardinality", location: location,
            disposition: "lossy",
            detail: "bounded maximum cardinality #{max} is not expressible " \
                    "in LinkML; exported as multivalued: true"
          )
          true
        end

        def emit_identifier_flags(slot, attribute, location)
          IDENTIFIER_FLAGS.each do |flag|
            next unless attribute.property?(flag)

            slot[flag] = true if attribute.property(flag) == true
            next if attribute.property(flag) == true || attribute.property(flag).nil?

            @report.add(
              construct: flag, location: "#{location}.#{flag}",
              disposition: "lossy",
              detail: "non-boolean #{flag} value #{attribute.property(flag).inspect} omitted"
            )
          end
        end

        def emit_properties(slot, attribute, location)
          attribute.properties.each do |key, value|
            next if IDENTIFIER_FLAGS.include?(key) || key == "default"

            if LINKML_SLOT_PROPERTIES.include?(key)
              slot[key] = value
              next
            end
            report_unmapped_property(key, value, location)
          end
        end

        def report_unmapped_property(key, value, location)
          detail = if key == "nullable" && value == true
                     "nullable has no LinkML equivalent; attribute stays optional"
                   elsif key == "collection_kind" && value.to_s != "list"
                     "collection kind #{value.inspect} exported as a multivalued list"
                   else
                     "property #{key.inspect} has no LinkML slot counterpart; omitted"
                   end
          @report.add(
            construct: key, location: "#{location}.#{key}",
            disposition: "lossy", detail: detail
          )
        end

        def emit_default(slot, attribute, location)
          return unless attribute.default_set

          value = attribute.default
          if value.nil?
            @report.add(
              construct: "default", location: "#{location}.default",
              disposition: "normalized",
              detail: "null default is represented by the optional LinkML slot"
            )
            return
          end
          slot["ifabsent"] = ifabsent_value(value)
        end

        def ifabsent_value(value)
          case value
          when true, false then "boolean(#{value})"
          when Integer then "int(#{value})"
          when Float then "float(#{value})"
          else "string(#{value})"
          end
        end

        def report_class_mappings(klass)
          klass.mappings.each do |format, entries|
            next if entries.empty?

            @report.add(
              construct: "wire mapping",
              location: "classes.#{klass.name}.mappings.#{format}",
              disposition: "lossy",
              detail: "LinkML has no per-format wire-name alias; mapping omitted",
            )
          end
        end

        def present?(value)
          !(value.nil? || value.to_s.empty?)
        end
      end
    end
  end
end
