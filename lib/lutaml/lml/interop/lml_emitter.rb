# frozen_string_literal: true

require "lutaml/lml/quoting"

module Lutaml
  module Lml
    module Interop
      # Renders the neutral schema graph as deterministic LML source
      # text. The grammar forms emitted here are pinned by the interop
      # specs: the output parses with Lutaml::Lml.parse_document and
      # compiles with Lutaml::Lml.compile.
      class LmlEmitter
        include Lutaml::Lml::Quoting

        def initialize(schema)
          @schema = schema
          @lines = []
        end

        def emit
          line('lml "1.0"')
          blank
          emit_models
          "#{@lines.join("\n").rstrip}\n"
        end

        private

        def emit_models
          header = "models #{Naming.word_name(@schema.name)}"
          header << " version #{quote_always(@schema.version)}" if present?(@schema.version)
          block(header) do
            emit_scalar("title", @schema.title)
            emit_scalar("caption", @schema.description)
            emit_namespaces
            @schema.types.each { |type| emit_type(type) }
            @schema.enums.each { |enum| emit_enum(enum) }
            @schema.classes.each { |klass| emit_class(klass) }
          end
        end

        def emit_scalar(keyword, value)
          return unless present?(value)

          line("#{keyword} #{quote_always(value)}")
          blank
        end

        def emit_namespaces
          if present?(@schema.id) || present?(@schema.default_prefix)
            block("namespace SchemaId") do
              line("uri #{quote_always(@schema.id)}") if present?(@schema.id)
              if present?(@schema.default_prefix)
                line("prefix #{quote_always(@schema.default_prefix)}")
              end
            end
            blank
          end

          taken = ["SchemaId"]
          @schema.prefixes.each do |prefix, uri|
            name = prefix.to_s
            name = "#{name}Prefix" if taken.include?(name)
            name = Naming.word_name(name)
            name = Naming.unique_name(name, taken)
            taken << name
            block("namespace #{name}") do
              line("uri #{quote_always(uri)}") if present?(uri)
              line("prefix #{quote_always(prefix)}") unless prefix.to_s.empty?
            end
            blank
          end
        end

        def emit_type(type)
          block("data_type #{type.name}") do
            line("definition #{quote_always(type.description)}") if present?(type.description)
            if present?(type.base)
              emit_type_value(type)
            elsif type.facets.any?
              line("attribute value, String {")
              @level += 1
              type.facets.each { |key, value| line("#{key} = #{literal(value)}") }
              @level -= 1
              line("}")
            end
          end
          blank
        end

        def emit_type_value(type)
          if type.facets.empty?
            line("attribute value, #{type.base}")
            return
          end

          block("attribute value, #{type.base}") do
            type.facets.each { |key, value| line("#{key} = #{literal(value)}") }
          end
        end

        def emit_enum(enum)
          block("enum #{enum.name}") do
            line("definition #{quote_always(enum.description)}") if present?(enum.description)
            blank if present?(enum.description) && enum.values.any?
            values = enum.values
            values.each do |value|
              name = quote_scalar(value.name)
              if present?(value.description)
                block("value #{name}") do
                  line("definition #{quote_always(value.description)}")
                end
              else
                line("value #{name}")
              end
            end
          end
          blank
        end

        def emit_class(klass)
          header = +""
          header << "abstract " if klass.abstract
          header << "class #{klass.name}"
          header << " < #{klass.parent}" if present?(klass.parent)
          block(header) do
            if present?(klass.description)
              line("definition #{quote_always(klass.description)}")
              blank if klass.attributes.any? || klass.mappings.any?
            end
            klass.attributes.each { |attribute| emit_attribute(attribute) }
            emit_mappings(klass.mappings)
          end
          blank
        end

        def emit_attribute(attribute)
          if bare_attribute?(attribute)
            emit_bare_attribute(attribute)
          else
            emit_keyword_attribute(attribute)
          end
        end

        # An attribute whose only metadata is its description uses the
        # canonical `name: Type [card] { definition "..." }` form, which
        # attaches the definition to the LML attribute itself (the
        # compiler turns it into the compiled attribute's desc). The
        # keyword block below carries options; inside it a description
        # is the `definition = "..."` property.
        def bare_attribute?(attribute)
          present?(attribute.description) &&
            attribute.pattern.nil? &&
            !attribute.value_set? &&
            attribute.properties.empty? &&
            !attribute.default_set
        end

        def emit_bare_attribute(attribute)
          header = "#{bare_name(attribute.name)}: #{type_name(attribute)}"
          header << " #{cardinality_brackets(attribute)}"
          block(header) do
            line("definition #{quote_always(attribute.description)}")
          end
          blank
        end

        def emit_keyword_attribute(attribute)
          block("attribute #{Naming.attribute_name(attribute.name)}") do
            line("type #{type_name(attribute)}")
            line("cardinality #{cardinality_token(attribute)}")
            emit_values(attribute)
            line("pattern /#{escape_pattern(attribute.pattern)}/") unless attribute.pattern.nil?
            line("default = #{literal(attribute.default)}") if attribute.default_set
            if present?(attribute.description)
              line("definition = #{quote_always(attribute.description)}")
            end
            attribute.properties.keys.sort.each do |key|
              next if key == "default"

              line("#{key} = #{literal(attribute.properties[key])}")
            end
          end
          blank
        end

        def emit_values(attribute)
          return unless attribute.value_set?

          values = attribute.value_set.map { |value| quote_scalar(value) }.join(", ")
          line("values { #{values} }")
        end

        def emit_mappings(mappings)
          mappings.each do |format, entries|
            next if entries.empty?

            block("mapping #{format}") do
              entries.each { |wire, field| line("map #{quote_always(wire)} #{field}") }
            end
            blank
          end
        end

        def type_name(attribute)
          attribute.type.to_s.empty? ? "String" : attribute.type.to_s
        end

        def bare_name(name)
          name.to_s.match?(%r{\A[A-Za-z0-9_/+]+\z}) ? name.to_s : quote_always(name)
        end

        def cardinality_token(attribute)
          max = attribute.max
          min = attribute.min.to_i
          return min.to_s if !max.nil? && max.to_i == min
          return "#{min}..n" if max.nil?

          "#{min}..#{max}"
        end

        def cardinality_brackets(attribute)
          "[#{cardinality_token(attribute)}]"
        end

        # Escape unescaped `/` delimiters only; backslash sequences in
        # the regex source are kept verbatim.
        def escape_pattern(pattern)
          source = pattern.to_s
          out = +""
          index = 0
          while index < source.length
            char = source[index]
            if char == "\\"
              out << char
              out << source[index + 1].to_s
              index += 2
            elsif char == "/"
              out << "\\/"
              index += 1
            else
              out << char
              index += 1
            end
          end
          out
        end

        def literal(value)
          case value
          when nil then "null"
          when true, false, Integer then value.to_s
          when Float then number_scalar(value)
          when Array then "[#{value.map { |item| literal(item) }.join(', ')}]"
          else quote_always(value.to_s)
          end
        end

        def present?(value)
          !(value.nil? || value.to_s.empty?)
        end

        def block(header)
          line("#{header} {")
          @level = @level.to_i + 1
          yield
          @level -= 1
          @lines.pop while @lines.last == ""
          line("}")
        end

        def line(text)
          @lines << "#{'  ' * @level.to_i}#{text}"
        end

        def blank
          @lines << "" unless @lines.empty? || @lines.last == ""
        end
      end
    end
  end
end
