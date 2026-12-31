# frozen_string_literal: true

module Lutaml
  module Lml
    module Pydantic
      # Renders the neutral Interop::Schema graph as Pydantic v2 Python
      # model source: BaseModel subclasses with annotations and
      # Field(...) constraints, str Enum classes, and Annotated type
      # aliases for named scalar types.
      class PythonExporter
        LML_TO_PYTHON = {
          "String" => "str",
          "string" => "str",
          "Integer" => "int",
          "integer" => "int",
          "Float" => "float",
          "float" => "float",
          "Boolean" => "bool",
          "boolean" => "bool",
          "Date" => "date",
          "date_time" => "datetime",
          "DateTime" => "datetime",
          "Time" => "time",
          "time" => "time",
          "Uri" => "str",
        }.freeze

        DATE_TYPES = %w[date datetime time].freeze
        KEY_VALUE_FORMATS = %w[json key_value yaml toml].freeze
        LML_ONLY_PROPERTIES = %w[nullable collection_kind default].freeze

        PROPERTY_TO_FIELD = {
          "minimum_value" => "ge",
          "maximum_value" => "le",
          "exclusive_minimum" => "gt",
          "exclusive_maximum" => "lt",
          "min_length" => "min_length",
          "max_length" => "max_length",
        }.freeze

        TYPE_FACET_TO_FIELD = {
          "minimum_value" => "ge",
          "maximum_value" => "le",
          "pattern" => "pattern",
          "min_length" => "min_length",
          "max_length" => "max_length",
        }.freeze

        attr_reader :report

        def initialize(schema, report: nil, name: nil)
          @schema = schema
          @report = report || Interop::Report.new(
            direction: "export", source_format: "lml",
            target_format: "pydantic-python"
          )
          @name = name
          @imports = []
          @typing_imports = []
          @pydantic_imports = []
          @date_imports = []
        end

        def export
          types = build_types
          enums = build_enums
          classes = build_classes
          sections = []
          header = import_header
          sections << header unless header.empty?
          sections.concat(types)
          sections.concat(enums)
          sections.concat(classes)
          if model_name
            @report.add(
              construct: "module name", location: "name",
              disposition: "ignored",
              detail: "LML models name #{model_name.inspect} is not represented in Python source"
            )
          end
          "#{sections.join("\n\n").rstrip}\n"
        end

        private

        def model_name
          @name || @schema.name
        end

        def import_header
          lines = ["from __future__ import annotations", ""]
          stdlib = []
          unless @date_imports.empty?
            stdlib << "from datetime import #{@date_imports.uniq.sort.join(', ')}"
          end
          stdlib << "from enum import Enum" if @enum_used
          unless @typing_imports.empty?
            stdlib << "from typing import #{@typing_imports.uniq.sort.join(', ')}"
          end
          stdlib.each { |line| lines << line }
          lines << "" unless stdlib.empty?
          unless @pydantic_imports.empty?
            lines << "from pydantic import #{@pydantic_imports.uniq.sort.join(', ')}"
          end
          lines.pop while lines.last == ""
          lines.join("\n")
        end

        # -- type aliases --------------------------------------------

        def build_types
          @schema.types.map do |type|
            location = "type #{type.name}"
            base = python_scalar(type.base || "String", location)
            arguments = []
            if present?(type.description)
              arguments << "description=#{python_string(type.description)}"
            end
            type.facets.each do |key, value|
              field = TYPE_FACET_TO_FIELD[key]
              if field.nil?
                @report.add(
                  construct: key, location: "#{location}.#{key}",
                  disposition: "lossy",
                  detail: "type facet #{key.inspect} has no Pydantic Field counterpart; omitted"
                )
                next
              end
              arguments << "#{field}=#{python_literal(value)}"
            end
            if arguments.empty?
              "#{type.name} = #{base}"
            else
              add_typing("Annotated")
              add_pydantic("Field")
              "#{type.name} = Annotated[#{base}, Field(#{arguments.join(', ')})]"
            end
          end
        end

        # -- enums ---------------------------------------------------

        def build_enums
          @enum_used = true unless @schema.enums.empty?
          @schema.enums.filter_map do |enum|
            if enum.values.empty?
              @report.add(
                construct: "enum", location: "enum #{enum.name}",
                disposition: "refused",
                detail: "empty enum has no members; omitted from Pydantic output"
              )
              next
            end
            lines = ["class #{enum.name}(str, Enum):"]
            if present?(enum.description)
              lines << docstring(enum.description, indent: "    ")
              lines << "" unless enum.values.empty?
            end
            taken = []
            values = enum.values
            values.each do |value|
              member = Interop::Naming.python_identifier(value.name)
              if member != value.name
                @report.add(
                  construct: "enum member", location: "enum #{enum.name}.#{value.name}",
                  disposition: "normalized",
                  detail: "enum member #{value.name.inspect} normalized to #{member.inspect} " \
                          "for Python; the original name is kept as the member value"
                )
              end
              if taken.include?(member)
                renamed = Interop::Naming.unique_name(member, taken)
                @report.add(
                  construct: "enum member", location: "enum #{enum.name}.#{value.name}",
                  disposition: "lossy",
                  detail: "enum member #{member.inspect} collides; renamed to #{renamed.inspect}"
                )
                member = renamed
              end
              taken << member
              lines << "    #{member} = #{python_string(value.name)}"
            end
            lines.join("\n")
          end
        end

        # -- classes -------------------------------------------------

        def build_classes
          @schema.classes.map do |klass|
            check_class_name(klass)
            add_pydantic("BaseModel")
            lines = ["class #{klass.name}(#{class_base(klass)}):"]
            if present?(klass.description)
              lines << docstring(klass.description, indent: "    ")
              lines << "" if !klass.attributes.empty? || report_class_mappings_dry?(klass)
            end
            mappings = report_class_mappings(klass)
            if mappings
              add_pydantic("ConfigDict")
              lines << "    model_config = ConfigDict(populate_by_name=True)"
            end
            if klass.attributes.empty?
              lines << "    pass"
            else
              lines << "" if mappings
              klass.attributes.each do |attribute|
                lines << "    #{field_line(klass, attribute)}"
              end
            end
            lines.join("\n")
          end
        end

        def report_class_mappings_dry?(klass)
          !alias_mappings(klass).empty?
        end

        def check_class_name(klass)
          return if klass.name.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)

          @report.add(
            construct: "class", location: "class #{klass.name}",
            disposition: "refused",
            detail: "class name #{klass.name.inspect} is not a valid Python identifier"
          )
        end

        def class_base(klass)
          if present?(klass.parent)
            unless @schema.class_named(klass.parent)
              @report.add(
                construct: "is_a", location: "class #{klass.name}",
                disposition: "lossy",
                detail: "parent class #{klass.parent.inspect} is not declared in this schema; " \
                        "Pydantic cannot import it from this module"
              )
            end
            klass.parent
          else
            "BaseModel"
          end
        end

        def docstring(text, indent:)
          escaped = text.gsub('"""', '\\"\\"\\"')
          lines = escaped.split("\n", -1)
          if lines.length == 1
            %(#{indent}"""#{lines.first}""")
          else
            ["#{indent}\"\"\"#{lines.first}"] +
              lines[1..-2].map { |line| line.empty? ? "" : "#{indent}#{line}" } +
              ["#{indent}#{lines.last}\"\"\""]
          end.then { |value| value.is_a?(Array) ? value.join("\n") : value }
        end

        def field_line(klass, attribute)
          location = "class #{klass.name}.#{attribute.name}"
          python_type = python_type_for(attribute, location)
          metadata = field_metadata(klass, attribute, location)
          default_argument = field_default_argument(attribute)
          if metadata.empty? && default_argument.nil?
            "#{attribute.name}: #{python_type}"
          elsif metadata.empty? && default_argument.start_with?("default=")
            "#{attribute.name}: #{python_type} = #{default_argument.delete_prefix('default=')}"
          else
            add_pydantic("Field")
            arguments = [default_argument || "..."] + metadata
            "#{attribute.name}: #{python_type} = Field(#{arguments.join(', ')})"
          end
        end

        def field_default_argument(attribute)
          if attribute.default_set
            return "default=#{python_literal(attribute.default)}"
          end

          if collection?(attribute)
            if attribute.min.to_i.zero? && !attribute.nullable?
              return "default_factory=#{collection_constructor(attribute)}"
            end
            return "default=None" if optional_type?(attribute)

            return nil
          end
          return "default=None" if optional_type?(attribute) && attribute.min.to_i.zero?

          nil
        end

        def field_metadata(klass, attribute, location)
          metadata = []
          wire_info = wire_mapping_for(klass, attribute)
          metadata << "alias=#{python_string(wire_info[1])}" if wire_info
          if present?(attribute.description)
            metadata << "description=#{python_string(attribute.description)}"
          end
          metadata << "pattern=#{python_string(attribute.pattern)}" unless attribute.pattern.nil?
          PROPERTY_TO_FIELD.each do |key, field|
            next unless attribute.property?(key)

            metadata << "#{field}=#{python_literal(attribute.property(key))}"
          end
          attribute.properties.each_key do |key|
            next if PROPERTY_TO_FIELD.key?(key)
            next if LML_ONLY_PROPERTIES.include?(key)

            report_property(key, attribute.property(key), location,
                            "no Pydantic Field counterpart")
          end
          metadata
        end

        def report_property(key, _value, location, reason)
          @report.add(
            construct: key, location: "#{location}.#{key}",
            disposition: "lossy",
            detail: "property #{key.inspect} has #{reason}; omitted"
          )
        end

        def alias_mappings(klass)
          klass.mappings.select do |format, entries|
            KEY_VALUE_FORMATS.include?(format) && entries.any? { |_, field| !field.empty? }
          end
        end

        def wire_mapping_for(klass, attribute)
          preferred = KEY_VALUE_FORMATS
          found = []
          preferred.each do |format|
            entries = klass.mappings[format]
            next unless entries

            entries.each do |wire, field|
              found << [format, wire] if field == attribute.name
            end
          end
          return nil if found.empty?

          if found.length > 1
            @report.add(
              construct: "wire mapping",
              location: "class #{klass.name}.#{attribute.name}",
              disposition: "lossy",
              detail: "multiple wire aliases declared (#{found.map(&:last).join(', ')}); " \
                      "Pydantic uses #{found.first.last.inspect}",
            )
          end
          found.first
        end

        def report_class_mappings(klass)
          alias_mappings(klass).any? do |format, _entries|
            if format != "json"
              @report.add(
                construct: "wire mapping",
                location: "class #{klass.name}.mappings.#{format}",
                disposition: "normalized",
                detail: "list mapping format #{format} exported as Pydantic JSON alias",
              )
            end
            true
          end.then do |used|
            klass.mappings.each do |format, entries|
              next if entries.empty? || KEY_VALUE_FORMATS.include?(format)

              @report.add(
                construct: "wire mapping",
                location: "class #{klass.name}.mappings.#{format}",
                disposition: "lossy",
                detail: "mapping format #{format} is not represented in Pydantic",
              )
            end
            used
          end
        end

        # -- types ---------------------------------------------------

        def python_type_for(attribute, location)
          inner = if attribute.value_set?
                    add_typing("Literal")
                    "Literal[#{attribute.value_set.map { |value| python_string(value) }.join(', ')}]"
                  else
                    python_scalar(attribute.type || "String", location)
                  end
          inner = collection_wrapper(attribute, inner)
          if optional_type?(attribute)
            add_typing("Optional")
            "Optional[#{inner}]"
          else
            inner
          end
        end

        def collection_wrapper(attribute, inner)
          return inner unless collection?(attribute)

          case attribute.property("collection_kind")
          when "set" then "set[#{inner}]"
          when "frozenset" then "frozenset[#{inner}]"
          when "tuple" then "tuple[#{inner}, ...]"
          else "list[#{inner}]"
          end
        end

        def python_scalar(name, location)
          key = name.to_s
          mapped = LML_TO_PYTHON[key]
          if mapped
            @date_imports << mapped if DATE_TYPES.include?(mapped)
            return mapped
          end
          return key if @schema.type_named(key) || @schema.enum_named(key) || @schema.class_named(key)

          @report.add(
            construct: "type", location: location,
            disposition: "refused",
            detail: "type #{key.inspect} is not a built-in scalar, named type, enum, or class"
          )
          "str"
        end

        def collection?(attribute)
          attribute.multivalued?
        end

        def optional_type?(attribute)
          return true if attribute.nullable?
          return true if attribute.default_set && attribute.default.nil?
          return false if collection?(attribute)
          return false if attribute.default_set

          attribute.min.to_i.zero?
        end

        def collection_constructor(attribute)
          case attribute.property("collection_kind")
          when "set" then "set"
          when "frozenset" then "frozenset"
          when "tuple" then "tuple"
          else "list"
          end
        end

        # -- literals / imports --------------------------------------

        def python_literal(value)
          case value
          when nil then "None"
          when true then "True"
          when false then "False"
          when Integer, Float then value.to_s
          when String then python_string(value)
          when Array then "[#{value.map { |item| python_literal(item) }.join(', ')}]"
          when ::Hash
            pairs = value.map do |key, item|
              "#{python_string(key.to_s)}: #{python_literal(item)}"
            end
            "{#{pairs.join(', ')}}"
          else
            python_string(value.to_s)
          end
        end

        def python_string(value)
          value.to_s.inspect
        end

        def add_typing(symbol)
          @typing_imports << symbol
        end

        def add_pydantic(symbol)
          @pydantic_imports << symbol
        end

        def present?(value)
          !(value.nil? || value.to_s.empty?)
        end
      end
    end
  end
end
