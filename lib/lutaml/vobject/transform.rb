# frozen_string_literal: true

module Lutaml
  module Vobject
    # Maps between models and the component tree of Parser/Serializer.
    #
    # Property values stay raw in the tree. This layer decodes them:
    # structured values are split at unescaped ";" (fields) and, for
    # collection attributes, at unescaped "," (list items) before each
    # piece is unescaped; text (:string) values are unescaped; other
    # value types receive the raw text through their from_vobject.
    # Writing reverses each step.
    class Transform < Lutaml::Model::Transform
      def data_to_model(data, _format = :vobject, _options = {})
        mapping = mappings_for(:vobject, lutaml_register)
        name = required_component_root(mapping)
        instances = root_components(data, name).map do |component|
          build_component(model_class, mapping, attributes, component)
        end
        instances.one? ? instances.first : instances
      end

      def model_to_data(model, _format = :vobject, _options = {})
        mapping = mappings_for(:vobject, lutaml_register)
        [write_component(mapping, attributes, model)]
      end

      private

      # --- reading -------------------------------------------------

      def required_component_root(mapping)
        name = mapping.component_root
        return name.upcase if name

        raise ArgumentError, "#{model_class} declares no vobject component_root"
      end

      def root_components(data, name)
        components = case data
                     when Document then data.components
                     when Hash then [data]
                     else Array(data)
                     end
        found = components.select { |component| component[:name] == name }
        return found unless found.empty?

        raise ArgumentError, "No BEGIN:#{name} component found"
      end

      def build_component(klass, mapping, attrs, component)
        instance = klass.new
        entries = component.fetch(:entries)

        mapping.mappings.each do |rule|
          attribute = attrs[rule.to]
          next unless attribute

          type = attribute.type(lutaml_register)
          matches = matching_entries(entries, rule)
          values = matches.map do |entry|
            if rule.component?
              child_mapping = type.mappings_for(:vobject, lutaml_register)
              build_component(type, child_mapping,
                              type.attributes(lutaml_register), entry)
            else
              read_property(type, entry, property_encoding(mapping, rule))
            end
          end
          next if values.empty?

          assign(instance, rule, attribute, values)
          unless rule.component? || model_type?(type)
            remember_scalar_metadata(instance, rule, attribute, matches)
          end
        end

        instance
      end

      # Scalars cannot all carry metadata themselves (for example integers).
      # Keep parsed groups and parameters with the assigned value at each occurrence.
      def remember_scalar_metadata(instance, rule, attribute, matches)
        return unless matches.any? { |entry| entry[:group] || !entry.fetch(:params, {}).empty? }

        assigned = instance.public_send(rule.to)
        values = attribute.collection? ? Array(assigned) : [assigned]
        metadata = instance.instance_variable_get(:@vobject_scalar_metadata) || {}
        metadata[rule.name] = values.zip(matches)
        instance.instance_variable_set(:@vobject_scalar_metadata, metadata)
      end

      def matching_entries(entries, rule)
        name = rule.vobject_name
        entries.select do |entry|
          entry[:name] == name && entry.key?(:entries) == rule.component?
        end
      end

      def read_property(type, property, encoding)
        unless model_type?(type)
          return read_scalar(type, property[:value], encoding: encoding)
        end

        mapping = type.mappings_for(:vobject, lutaml_register)
        attrs = type.attributes(lutaml_register)
        instance = type.new
        fields = nil
        if property[:group]
          instance.instance_variable_set(:@vobject_property_group, property[:group])
        end
        params = property.fetch(:params, {})
        instance.instance_variable_set(:@vobject_property_params, params) unless params.empty?

        mapping.mappings.each do |rule|
          attribute = attrs[rule.to]
          next unless attribute

          child_type = attribute.type(lutaml_register)
          value = if rule.field?
                    fields ||= split_unescaped(property[:value], ";")
                    read_field(child_type, attribute, fields[rule.name])
                  elsif rule.type == :property_group
                    cast(child_type, property[:group]) if property[:group]
                  elsif rule.value?
                    read_value(rule, child_type, property[:value], encoding)
                  elsif rule.parameter?
                    read_parameter(rule, child_type, attribute,
                                   params[rule.vobject_name])
                  end
          next if value.nil?

          instance.public_send(:"#{rule.to}=", value)
        end

        instance
      end

      def read_field(type, attribute, raw)
        return nil if raw.nil?

        if attribute.collection?
          return [] if raw.empty?

          split_unescaped(raw, ",").map do |item|
            cast(type, TextValue.unescape(item))
          end
        else
          cast(type, TextValue.unescape(raw))
        end
      end

      def read_parameter(rule, type, attribute, values)
        return nil if values.nil? || values.empty?

        values = split_parameter_list(values) if rule.options[:comma_list]
        casted = values.map { |value| cast(type, value) }
        attribute.collection? ? casted : casted.first
      end

      def split_parameter_list(values)
        values.flat_map { |value| value.split(",", -1) }
      end

      def read_value(rule, type, raw, encoding)
        if rule.type == :structured_fields
          return split_unescaped(raw, ";").map do |field|
            cast(type, TextValue.unescape(field))
          end
        end

        read_scalar(type, raw, encoding: value_encoding(rule, encoding))
      end

      def read_scalar(type, raw, encoding:)
        return nil if raw.nil?

        return cast(type, raw) if encoding == :raw || !text_type?(type)

        if encoding == :structured
          return cast(type, StructuredString.new(raw))
        end

        cast(type, TextValue.unescape(raw))
      end

      def cast(type, text)
        type.respond_to?(:from_vobject) ? type.from_vobject(text) : text
      end

      def assign(instance, rule, attribute, values)
        value = attribute.collection? ? values : values.first
        instance.public_send(:"#{rule.to}=", value)
      end

      # Splits at separators not preceded by an escaping backslash; the
      # pieces keep their escapes.
      def split_unescaped(text, separator)
        parts = [+""]
        escaped = false
        text.each_char do |char|
          if escaped
            escaped = false
          elsif char == "\\"
            escaped = true
          elsif char == separator
            parts << +""
            next
          end
          parts.last << char
        end
        parts
      end

      # --- writing -------------------------------------------------

      def write_component(mapping, attrs, model)
        name = mapping.component_root
        unless name
          raise ArgumentError,
                "#{model.class} declares no vobject component_root"
        end

        entries = []
        mapping.mappings.each do |rule|
          attribute = attrs[rule.to]
          next unless attribute

          type = attribute.type(lutaml_register)
          metadata = model.instance_variable_get(:@vobject_scalar_metadata)&.[](rule.name)
          mapped_values(model, rule, attribute).each_with_index do |value, index|
            entries << if rule.component?
                         write_component(
                           type.mappings_for(:vobject, lutaml_register),
                           type.attributes(lutaml_register), value
                         )
                       else
                         property = write_property(rule, type, value,
                                                   property_encoding(mapping, rule))
                         original, entry = metadata&.[](index)
                         if entry && original.equal?(value)
                           property[:group] = entry[:group]
                           property[:params] = entry.fetch(:params, {})
                         end
                         property
                       end
          end
        end

        { name: name.upcase, entries: entries }
      end

      def write_property(rule, type, value, encoding)
        property = { name: rule.vobject_name, group: nil, params: {} }
        unless model_type?(type)
          return property.merge(value: write_scalar(type, value,
                                                   encoding: encoding))
        end

        property[:group] = value.instance_variable_get(:@vobject_property_group)
        original_params = value.instance_variable_get(:@vobject_property_params) || {}
        mapping = type.mappings_for(:vobject, lutaml_register)
        attrs = type.attributes(lutaml_register)
        text = nil
        fields = []

        mapping.mappings.each do |child_rule|
          attribute = attrs[child_rule.to]
          next unless attribute

          child_type = attribute.type(lutaml_register)
          child_value = present(value.public_send(child_rule.to))
          if child_rule.field?
            fields[child_rule.name] = write_field(child_type, child_value)
          elsif child_rule.type == :property_group
            property[:group] = child_value.nil? ? nil : serialize(child_type, child_value)
          elsif child_rule.value?
            unless child_value.nil?
              text = write_value(child_rule, child_type, child_value, encoding)
            end
          elsif child_rule.parameter? && !child_value.nil?
            name = child_rule.vobject_name
            property[:params][name] = write_parameter(
              child_rule, child_type, child_value, original_params[name]
            )
          end
        end

        mapped_names = mapping.mappings.select(&:parameter?).map(&:vobject_name)
        original_params.each do |name, values|
          property[:params][name] = values unless mapped_names.include?(name)
        end

        property.merge(value: field_text(mapping, fields) || text.to_s)
      end

      def write_parameter(rule, type, value, original)
        values = Array(value).map { |item| serialize(type, item) }
        # Preserve the original quoting of a list until its values change.
        if rule.options[:comma_list] && original &&
            split_parameter_list(original) == values
          return original
        end

        values
      end

      def field_text(mapping, fields)
        return nil unless mapping.field_set?

        count = [mapping.field_set[:count].to_i, fields.size].max
        Array.new(count) { |index| fields[index] || "" }.join(";")
      end

      def write_field(type, value)
        return "" if value.nil?

        Array(value).map do |item|
          TextValue.escape(serialize(type, item))
        end.join(",")
      end

      def write_value(rule, type, value, encoding)
        if rule.type == :structured_fields
          return value.map { |field| TextValue.escape(serialize(type, field)) }
              .join(";")
        end

        write_scalar(type, value, encoding: value_encoding(rule, encoding))
      end

      def write_scalar(type, value, encoding:)
        text = serialize(type, value)
        return text if encoding == :raw || !text_type?(type)
        return TextValue.escape(text) unless encoding == :structured

        if value.is_a?(StructuredString) && value == text
          original = value.original_encoding
          return original if original
        end

        text.split(";", -1).map { |field| TextValue.escape(field) }.join(";")
      end

      def property_encoding(mapping, rule)
        return rule.type if %i[raw structured].include?(rule.type)

        case rule.vobject_name
        when "GEO", "RRULE", "URL" then :raw
        when "ADR", "N", "ORG"
          mapping.component_root.to_s.upcase == "VCARD" ? :structured : :text
        else :text
        end
      end

      def value_encoding(rule, fallback)
        rule.type == :raw ? :raw : fallback
      end

      def serialize(type, value)
        return value.to_vobject.to_s if value.is_a?(Lutaml::Model::Type::Value)

        type.respond_to?(:serialize) ? type.serialize(value).to_s : value.to_s
      end

      def mapped_values(model, rule, attribute)
        value = present(model.public_send(rule.to))
        return [] if value.nil?

        attribute.collection? ? Array(value) : [value]
      end

      def present(value)
        Lutaml::Model::Utils.uninitialized?(value) ? nil : value
      end

      def model_type?(type)
        type.is_a?(Class) && type <= Lutaml::Model::Serialize
      end

      def text_type?(type)
        type.is_a?(Class) && type <= Lutaml::Model::Type::String &&
          !(type <= Lutaml::Model::Type::Uri)
      end
    end
  end
end
