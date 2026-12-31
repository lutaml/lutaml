# frozen_string_literal: true

module Lutaml
  module Lml
    module Interop
      # Builds the neutral schema graph from parsed LML documents.
      # Constructs with no counterpart in the bridge targets are
      # recorded on the report; package grouping is flattened (classes
      # are global in LinkML and Pydantic).
      class LmlReader
        WIRE_FORMATS = %w[json yaml toml key_value].freeze
        TYPE_TOKENS = %w[String Number Float Boolean Null Hash Instance].freeze
        DESCRIPTION_NAMES = %w[description definition].freeze

        attr_reader :report

        def initialize(documents, report: nil)
          @documents = Array(documents)
          @report = report || Report.new(
            direction: "export", source_format: "lml",
            target_format: "neutral"
          )
          @schema = Schema.new
        end

        def read
          @schema.name = document_name
          read_metadata
          read_namespaces
          @documents.each { |document| read_document(document) }
          read_document_mappings
          @schema
        end

        private

        def document_name
          @documents.each do |document|
            name = document.name.to_s
            return name unless name.empty?
          end
          nil
        end

        def read_metadata
          first = @documents.first
          return unless first

          @schema.title = first.title.to_s unless first.title.to_s.empty?
          @schema.description = first.caption.to_s unless first.caption.to_s.empty?
          version = version_for(first)
          @schema.version = version unless version.to_s.empty?
          report_document_extras(first)
        end

        def version_for(document)
          versions = document.model_versions || {}
          versions[document.name] || versions.values.find { |value| !value.to_s.empty? }
        end

        def report_document_extras(document)
          ignored = {
            diagrams: "diagrams are view metadata, not schema declarations",
            groups: "groups are view metadata, not schema declarations",
            fidelity: "fidelity flags are view metadata, not schema declarations",
            comments: "document comments are not schema declarations",
            view_imports: "view imports are not schema declarations",
            show_filter: "view filters are not schema declarations",
            hide_filter: "view filters are not schema declarations",
          }
          ignored.each do |attribute, detail|
            value = document.public_send(attribute)
            next if empty_declaration?(value)

            @report.add(construct: attribute.to_s, location: attribute.to_s,
                        disposition: "ignored", detail: detail)
          end

          [
            [:associations, "association", "association declarations are not schema declarations"],
            [:instances, "instance", "instance data is not a schema declaration"],
            [:grammars, "grammar", "grammar lenses are not represented in LinkML or Pydantic"],
          ].each do |attribute, construct, detail|
            value = document.public_send(attribute)
            next if empty_declaration?(value)

            @report.add(construct: construct, location: attribute.to_s,
                        disposition: "refused", detail: detail)
          end
        end

        def empty_declaration?(value)
          value.nil? ||
            (value.is_a?(Array) && value.empty?) ||
            (value.is_a?(String) && value.empty?)
        end

        def read_namespaces
          @documents.flat_map { |document| Array(document.namespaces) }.each do |namespace|
            name = namespace.name.to_s
            if name == "SchemaId"
              assign_schema_identity(namespace)
            else
              prefix = namespace.prefix.to_s.empty? ? name : namespace.prefix.to_s
              entry = [prefix, namespace.uri.to_s]
              @schema.prefixes << entry unless @schema.prefixes.include?(entry)
            end
          end
        end

        def assign_schema_identity(namespace)
          if @schema.id.nil? && @schema.default_prefix.nil?
            @schema.id = namespace.uri.to_s unless namespace.uri.to_s.empty?
            unless namespace.prefix.to_s.empty?
              @schema.default_prefix = namespace.prefix.to_s
            end
          else
            @report.add(
              construct: "namespace", location: "namespace SchemaId",
              disposition: "lossy",
              detail: "more than one SchemaId namespace; later declarations ignored"
            )
          end
        end

        def read_document(document)
          declarations = collect_declarations(document, [])
          declarations[:types].each { |type| read_type(type) }
          declarations[:enums].each { |enum| read_enum(enum) }
          declarations[:classes].each { |klass| read_class(klass, document) }
          declarations[:primitives].each { |primitive| read_primitive(primitive) }
        end

        def collect_declarations(document, prefix)
          collected = {
            classes: [], enums: [], types: [], primitives: []
          }
          collected[:classes].concat(Array(document.classes))
          collected[:enums].concat(Array(document.enums))
          collected[:types].concat(Array(document.data_types))
          collected[:primitives].concat(Array(document.primitives))
          Array(document.packages).each do |package|
            path = prefix + [package.name.to_s]
            @report.add(
              construct: "package", location: "package #{path.join('.')}",
              disposition: "normalized",
              detail: "LML package grouping is flattened; LinkML and Pydantic declare flat models"
            )
            nested = collect_declarations(package, path)
            collected.each_key { |key| collected[key].concat(nested[key]) }
          end
          collected
        end

        def read_type(data_type)
          type = TypeDef.new(
            name: data_type.name.to_s,
            description: definition_text(data_type.definition),
          )
          attributes = Array(data_type.attributes)
          value_attribute = attributes.find { |attr| attr.name.to_s == "value" }
          extras = attributes.reject { |attr| attr.equal?(value_attribute) }
          if extras.any? || (attributes.any? && value_attribute.nil?)
            @report.add(
              construct: "data_type attributes",
              location: "data_type #{type.name}",
              disposition: "lossy",
              detail: "only a single `value` attribute maps to a named scalar type",
            )
          end
          if value_attribute
            type.base = value_attribute.type.to_s unless value_attribute.type.to_s.empty?
            type.description ||= definition_text(value_attribute.definition)
            type.facets = attribute_facets(value_attribute)
          end
          @schema.types << type
        end

        def attribute_facets(attribute)
          facets = property_values(attribute).dup
          facets["pattern"] = unescape_pattern(attribute.pattern) unless attribute.pattern.nil?
          facets
        end

        def read_enum(enum_def)
          enum = EnumDef.new(
            name: enum_def.name.to_s,
            description: definition_text(enum_def.definition),
          )
          if !enum_def.from_table_name.to_s.empty?
            @report.add(
              construct: "from_table", location: "enum #{enum.name}",
              disposition: "refused",
              detail: "enum values expanded from an artifact table are not resolved by this reader"
            )
          end
          if Array(enum_def.member_fields).any?
            @report.add(
              construct: "member_fields", location: "enum #{enum.name}",
              disposition: "lossy",
              detail: "typed enum member payload fields are not represented in LinkML or Pydantic"
            )
          end
          Array(enum_def.attributes).each do |member|
            extras = Array(member.attributes).reject do |attribute|
              DESCRIPTION_NAMES.include?(attribute.name.to_s)
            end
            if extras.any? || Array(member.properties).any?
              @report.add(
                construct: "enum member payload",
                location: "enum #{enum.name}.#{member.name}",
                disposition: "lossy",
                detail: "enum member payload attributes are not represented in LinkML or Pydantic",
              )
            end
            enum.values << EnumValue.new(
              name: member.name.to_s,
              description: enum_value_description(member),
            )
          end
          @schema.enums << enum
        end

        def enum_value_description(member)
          nested = Array(member.attributes).find do |attribute|
            DESCRIPTION_NAMES.include?(attribute.name.to_s)
          end
          if nested
            text = nested.type || nested.definition || Interop.unwrap_literal(nested.value)
            return text.to_s unless text.nil? || text.to_s.empty?
          end
          property = Array(member.properties).find do |prop|
            DESCRIPTION_NAMES.include?(prop.name.to_s)
          end
          return nil unless property

          value = property_value(property)
          value.nil? || value.to_s.empty? ? nil : value.to_s
        end

        def read_primitive(primitive)
          name = primitive.name.to_s
          if %w[String Integer Float Boolean Date Time Uri].include?(name)
            @report.add(
              construct: "primitive", location: "primitive #{name}",
              disposition: "ignored",
              detail: "standard primitive is a built-in type"
            )
          else
            @report.add(
              construct: "primitive", location: "primitive #{name}",
              disposition: "lossy",
              detail: "primitive has no base type; exported as a string-based named type"
            )
            @schema.types << TypeDef.new(name: name, base: "String")
          end
        end

        def read_class(klass_def, document)
          klass = ClassDef.new(
            name: klass_def.name.to_s,
            description: definition_text(klass_def.definition),
            parent: parent_name(klass_def),
            abstract: !!(klass_def.is_abstract || klass_def.modifier.to_s == "abstract"),
          )
          report_class_extras(klass, klass_def)
          Array(klass_def.attributes).each do |attribute|
            klass.attributes << read_attribute(attribute, klass)
          end
          attach_mappings(klass, klass_def, document)
          @schema.classes << klass
        end

        def parent_name(klass_def)
          parent = klass_def.parent_class.to_s
          parent = klass_def.type.to_s if parent.empty?
          parent.empty? ? nil : parent
        end

        def report_class_extras(klass, klass_def)
          {
            operations: ["refused", "class operations are not represented in LinkML or Pydantic"],
            derived_fields: ["refused", "derived fields are not represented in LinkML or Pydantic"],
            string_formats: ["refused", "grammar string formats are not represented in LinkML or Pydantic"],
            constraints: ["refused", "class constraints are not represented in LinkML or Pydantic"],
            xml_namespace: ["lossy", "class XML namespace is not represented in LinkML or Pydantic"],
          }.each do |attribute, (disposition, detail)|
            value = klass_def.public_send(attribute)
            next if empty_declaration?(value)

            @report.add(
              construct: attribute.to_s.tr("_", " "),
              location: "class #{klass.name}.#{attribute}",
              disposition: disposition, detail: detail
            )
          end
        end

        def read_attribute(attribute, klass)
          name = attribute.name.to_s
          min, max = lml_cardinality(attribute.cardinality)
          properties = property_values(attribute)
          description = definition_text(attribute.definition)
          description = property_text(properties, "definition") if description.nil?
          description = property_text(properties, "description") if description.nil?
          pattern = attribute.pattern.nil? ? nil : unescape_pattern(attribute.pattern)
          pattern ||= property_text(properties, "pattern")
          default, default_set = read_default(attribute, properties)
          properties = properties.except("default", "definition", "description",
                                          "pattern")
          AttributeDef.new(
            name: name,
            type: attribute.type.to_s.empty? ? nil : attribute.type.to_s,
            min: min, max: max,
            description: description,
            pattern: pattern,
            default: default,
            default_set: default_set,
            properties: properties,
            value_set: Array(attribute.value_set).map(&:to_s)
          )
        rescue StandardError => e
          @report.add(
            construct: "attribute", location: "class #{klass.name}.#{name}",
            disposition: "refused", detail: e.message
          )
          AttributeDef.new(name: name, type: "String")
        end

        def property_text(properties, key)
          value = properties[key]
          return nil if value.nil? || value.to_s.empty?

          value.to_s
        end

        def read_default(attribute, properties)
          if properties.key?("default")
            return [properties["default"], true]
          end
          return [nil, false] if attribute.default.nil?

          [attribute.default, true]
        end

        def lml_cardinality(cardinality)
          return [0, 1] if cardinality.nil?

          min = cardinality_value(cardinality.min)
          max = cardinality_value(cardinality.max)
          max = min if cardinality.max.to_s.empty?
          [min || 0, max]
        end

        def cardinality_value(token)
          text = token.to_s
          return nil if text.empty?
          return nil if %w[* n N unbounded].include?(text)

          text.match?(/\A\d+\z/) ? text.to_i : nil
        end

        def attach_mappings(klass, klass_def, document)
          mappings = []
          mappings.concat(Array(klass_def.serialization_mappings))
          mappings.concat(document_serialization_mappings(document, klass.name))
          Array(klass_def.wire_mappings).each do |wire|
            format = wire.format.to_s
            add_mapping(klass, format, wire.wire.to_s, wire.to.to_s)
          end
          mappings.each { |mapping| read_serialization_mapping(klass, mapping) }
        end

        def document_serialization_mappings(document, target)
          Array(document.serialization_mappings).select do |mapping|
            mapping.target.to_s == target
          end
        end

        def read_document_mappings
          @documents.each do |document|
            Array(document.serialization_mappings).each do |mapping|
              target = mapping.target.to_s
              next if target.empty?
              next if @schema.class_named(target)

              @report.add(
                construct: "mapping", location: "mapping #{mapping.format} #{target}",
                disposition: "refused",
                detail: "mapping target #{target.inspect} is not a class in this document"
              )
            end
          end
        end

        def read_serialization_mapping(klass, mapping)
          format = mapping.format.to_s
          Array(mapping.rules).each do |rule|
            kind = rule.kind.to_s
            unless kind == "map"
              @report.add(
                construct: "serialization mapping",
                location: "class #{klass.name}.mappings.#{format}",
                disposition: "lossy",
                detail: "mapping rule kind #{kind.inspect} is not a wire-name mapping",
              )
              next
            end
            next if rule.wire.to_s.empty? || rule.field.to_s.empty?

            add_mapping(klass, format, rule.wire.to_s, rule.field.to_s)
          end
        end

        def add_mapping(klass, format, wire, field)
          return if format.empty? || wire.empty? || field.empty?

          entries = klass.mappings[format] ||= {}
          entries[wire] = field
        end

        # -- attribute helpers ---------------------------------------

        def property_values(attribute)
          Array(attribute.properties).each_with_object({}) do |prop, values|
            key = prop.name.to_s
            next if key.empty?

            values[key] = property_value(prop)
          end
        end

        def property_value(prop)
          value = Interop.unwrap_literal(prop.value)
          return value unless value.nil?
          return nil if prop.type.nil? || prop.type.to_s.empty?
          return nil if TYPE_TOKENS.include?(prop.type.to_s)

          prop.type
        end

        def definition_text(definition)
          return nil if definition.nil?

          text = definition.to_s
          text.empty? ? nil : text
        end

        def unescape_pattern(pattern)
          source = pattern.to_s
          out = +""
          index = 0
          while index < source.length
            char = source[index]
            if char == "\\" && source[index + 1] == "/"
              out << "/"
              index += 2
            elsif char == "\\"
              out << char
              out << source[index + 1].to_s
              index += 2
            else
              out << char
              index += 1
            end
          end
          out
        end
      end
    end
  end
end
