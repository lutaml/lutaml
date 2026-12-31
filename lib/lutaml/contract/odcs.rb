# frozen_string_literal: true

module Lutaml
  module Contract
    # ODCS v3.2 contract export (Open Data Contract Standard, Bitol).
    #
    # A LutaML model graph becomes an ODCS DataContract document: one
    # schema object per root model with nested object properties, logical
    # types, requiredness, enums, string/numeric options and data-quality
    # checks derived from declared constraints. The contract identity and
    # the original LutaML type of each property travel in ODCS
    # customProperties so the modeled schema metadata round-trips.
    module Odcs
      API_VERSION = "v3.2.0"
      KIND = "DataContract"
      IDENTITY_PROPERTY = "lutamlContractIdentity"
      MODEL_PROPERTY = "lutamlModel"
      TYPE_PROPERTY = "lutamlType"
      MAX_QUALITY_ITEMS = 20

      module_function

      def export(roots, profile: :permissive, encoding: :ruby_native,
                 name: nil, id: nil, version: "1.0.0", status: "active",
                 description: nil, root: nil, register: nil)
        classes = Source.roots(roots, root: root)
        prof = Profile.fetch(profile, encoding)
        identity = Identity.build(classes, profile: prof, register: register)
        Builder.new(prof, register).document(
          classes,
          identity,
          name: name, id: id, version: version, status: status,
          description: description
        )
      end

      # Builds the ODCS document from resolved classes.
      class Builder
        attr_reader :profile, :register

        def initialize(profile, register)
          @profile = profile
          @register = register
        end

        def document(classes, identity, name:, id:, version:, status:,
                     description:)
          root_class = classes.first
          {
            "version" => version,
            "apiVersion" => API_VERSION,
            "kind" => KIND,
            "id" => id || identity.id,
            "name" => name || default_name(root_class),
            "status" => status,
            "description" => description_block(description || root_class.desc),
            "schema" => classes.map { |klass| schema_object(klass, []) },
            "customProperties" => [
              custom_property(IDENTITY_PROPERTY, identity.to_annotation),
            ],
          }.compact
        end

        private

        def schema_object(klass, stack)
          if stack.include?(klass)
            raise UnsupportedError.new(
              :recursive_schema,
              "ODCS cannot inline recursive model #{klass.name}; the cycle " \
              "has no faithful object-property form",
            )
          end

          meta = ModelMeta.new(klass, register)
          {
            "name" => short_name(klass),
            "logicalType" => "object",
            "description" => klass.desc,
            "properties" => meta.attributes.each_value.map do |attr|
              schema_property(attr, meta, stack + [klass])
            end,
            "customProperties" => [custom_property(MODEL_PROPERTY, klass.name)],
          }.compact
        end

        def schema_property(attr, meta, stack)
          type = attr.type(meta.register)
          prop = {
            "name" => attr.name.to_s,
            "description" => attr.desc,
            "required" => (true if meta.required?(attr)),
            "customProperties" => [
              custom_property(TYPE_PROPERTY, type_label(type, attr, meta.register)),
            ],
          }.compact
          fill_type!(prop, attr, type, meta, stack)
          merge_quality!(prop, attr, meta, stack)
          prop
        end

        # --- logical types ------------------------------------------------

        def fill_type!(prop, attr, type, meta, stack)
          enum_class = enum_like_class(type)
          if attr.collection?
            fill_array!(prop, attr, type, meta, stack, enum_class)
          elsif enum_class || attr.enum?
            apply_scalar!(prop, type, attr, enum_class || attr.enum_values)
          elsif serializable_type?(type)
            fill_object!(prop, type, stack)
          else
            apply_scalar!(prop, type, attr, nil)
          end
        end

        def fill_array!(prop, attr, type, meta, stack, enum_class)
          prop["logicalType"] = "array"
          item = { "name" => "item" }
          values = enum_class || (attr.enum? ? attr.enum_values : nil)
          if !values.nil?
            apply_scalar!(item, type, attr, values)
          elsif serializable_type?(type)
            fill_object!(item, type, stack)
          else
            apply_scalar!(item, type, attr, nil)
          end
          prop["items"] = item

          options = collection_options(meta.collection_bounds(attr))
          prop["logicalTypeOptions"] = options unless options.empty?
        end

        def fill_object!(prop, type, stack)
          if stack.include?(type)
            raise UnsupportedError.new(
              :recursive_schema,
              "ODCS cannot inline recursive model #{type.name}; the cycle " \
              "has no faithful object-property form",
            )
          end

          prop["logicalType"] = "object"
          nested_meta = ModelMeta.new(type, register)
          prop["properties"] = nested_meta.attributes.each_value.map do |attr|
            schema_property(attr, nested_meta, stack + [type])
          end
        end

        def apply_scalar!(target, type, attr, enum_values)
          logical = logical_type(type)
          target["logicalType"] = logical
          if enum_values && !enum_values.empty?
            target["enum"] = enum_values.map do |value|
              { "value" => enum_value(value, logical) }
            end
          end
          options = scalar_options(type, attr, logical)
          target["logicalTypeOptions"] = options unless options.empty?
        end

        def logical_type(type)
          return "string" unless type.is_a?(::Class) && type <= Lutaml::Model::Type::Value

          if type <= Lutaml::Model::Type::Boolean
            "boolean"
          elsif type <= Lutaml::Model::Type::Integer
            "integer"
          elsif type <= Lutaml::Model::Type::Float ||
              type <= Lutaml::Model::Type::Decimal
            "number"
          elsif type <= Lutaml::Model::Type::DateTime
            "timestamp"
          elsif type <= Lutaml::Model::Type::Date
            "date"
          elsif type <= Lutaml::Model::Type::Time
            "time"
          elsif type <= Lutaml::Model::Type::Hash
            "object"
          else
            "string"
          end
        end

        def scalar_options(type, attr, logical)
          facets = type_facets(type)
          options = {}
          case logical
          when "string"
            add_string_options!(options, facets, attr, type)
          when "integer", "number"
            add_numeric_options!(options, facets)
          end
          options.compact
        end

        def add_string_options!(options, facets, attr, type)
          options["minLength"] = facets[:min_length] if facets[:min_length].is_a?(::Integer)
          options["maxLength"] = facets[:max_length] if facets[:max_length].is_a?(::Integer)
          pattern = single_pattern(attr, facets)
          options["pattern"] = pattern if pattern
          format = json_schema_format(type)
          options["format"] = format if format
        end

        def single_pattern(attr, facets)
          patterns = []
          patterns << [attr.pattern, false] if attr.pattern
          Array(facets[:pattern]).each { |regexp| patterns << [regexp, true] }
          if patterns.size > 1
            raise UnsupportedError.new(
              :conjunctive_pattern,
              "ODCS carries one pattern per property; #{attr.name} declares #{patterns.size}",
            )
          end
          return nil if patterns.empty?

          regexp, from_facet = patterns.first
          source = regexp.source
          return source unless from_facet

          source.delete_prefix('\\A').delete_suffix('\\z').then { |body| "^#{body}$" }
        end

        def json_schema_format(type)
          return nil unless type.is_a?(::Class) && type <= Lutaml::Model::Type::Value

          type.json_schema_format
        end

        def add_numeric_options!(options, facets)
          {
            min_inclusive: "minimum",
            min_exclusive: "exclusiveMinimum",
            max_inclusive: "maximum",
            max_exclusive: "exclusiveMaximum",
          }.each do |facet, keyword|
            value = facets[facet]
            next if value.nil?

            options[keyword] = numeric_value(value)
          end
        end

        def numeric_value(value)
          return value if value.is_a?(::Integer) || value.is_a?(::Float)

          value.to_f
        end

        def collection_options(bounds)
          return {} unless bounds

          min, max = bounds
          options = {}
          options["minItems"] = min if min && min >= 1
          options["maxItems"] = max.to_i if max.is_a?(::Numeric) && max.finite?
          options
        end

        # --- enum value spelling -----------------------------------------

        def enum_value(value, logical)
          return value.to_s if value.is_a?(::Symbol)
          return value unless profile.portable?

          case logical
          when "integer" then value.to_s
          when "number" then float_wire(value)
          else value
          end
        end

        def float_wire(value)
          case value
          when ::Integer, ::Float then Lutaml::Model::Lml::DocumentValidator.float_wire(value)
          when ::BigDecimal then value.to_s("F")
          else value.to_s
          end
        rescue ArgumentError
          value.to_s
        end

        # --- quality metadata --------------------------------------------

        def merge_quality!(prop, attr, meta, stack)
          checks = []
          checks << not_null_check(prop["name"]) if meta.required?(attr)
          text = constraint_text(attr, meta, stack)
          if text
            checks << {
              "name" => "#{prop['name']}_constraints",
              "type" => "text",
              "description" => text,
            }
          end
          prop["quality"] = checks.first(MAX_QUALITY_ITEMS) unless checks.empty?
        end

        def not_null_check(name)
          {
            "name" => "#{name}_not_null",
            "type" => "library",
            "metric" => "nullValues",
            "mustBe" => 0,
            "description" => "The value must be present and not null or empty.",
          }
        end

        def constraint_text(attr, meta, _stack)
          parts = []
          if attr.enum?
            parts << "Allowed values: #{attr.enum_values.join(', ')}"
          end
          parts << "Must match pattern #{attr.pattern.inspect}" if attr.pattern
          bounds = meta.collection_bounds(attr)
          if bounds
            min, max = bounds
            parts << "At least #{min} item(s)" if min >= 1
            parts << "At most #{max} item(s)" if max.is_a?(::Numeric) && max.finite?
          end
          parts.empty? ? nil : parts.join(". ")
        end

        # --- helpers -------------------------------------------------------

        def custom_property(property, value)
          { "property" => property, "value" => value }
        end

        # ODCS v3.2 carries the contract description as a structured block
        # (usage / purpose / limitations / ...), not a bare string.
        def description_block(text)
          return nil if text.nil? || text.to_s.empty?

          { "purpose" => text.to_s }
        end

        def default_name(klass)
          short_name(klass).gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase
        end

        def short_name(klass)
          klass.name.split("::").last
        end

        def serializable_type?(type)
          type.is_a?(::Class) && type <= Lutaml::Model::Serializable
        end

        # An LML enum compiles to a Serializable with a value attribute
        # carrying the allowed set; it is a scalar enum on the wire, not a
        # nested object.
        def enum_like_class(type)
          return nil unless serializable_type?(type)

          attrs = type.attributes
          return nil unless attrs.key?(:value)
          return nil unless (attrs.keys - %i[value description]).empty?

          values = attrs[:value].enum_values
          values.empty? ? nil : values
        end

        def type_label(type, attr, register)
          builtin = builtin_name(type)
          return builtin if builtin
          return type.name if type.is_a?(::Class) && type.name

          attr.type(register).to_s
        end

        def builtin_name(type)
          registry = Lutaml::Model::TypeRegistry.new
          Lutaml::Model::Type.register_builtin_types_in(registry)
          registry.types.find { |_, klass| klass == type }&.first&.to_s
        end

        def type_facets(type)
          return {} unless type.is_a?(::Class) && type <= Lutaml::Model::Type::Value

          type.facets || {}
        end
      end
    end
  end
end
