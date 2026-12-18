# frozen_string_literal: true

module Lutaml
  module Native
    # Projects a model instance into the attribute-keyed Hash the native
    # executor's `emit_kv` consumes, then converts the emitted wire Hash
    # back into the Ruby wire value types the Ruby serializer produces
    # (Integer/Float/Symbol/temporal values, format-specific spellings),
    # applying the key-value lane's nested-model empty-pruning rules.
    class KvEmitter
      class Unrepresentable < StandardError; end
      class ShapeMismatch < StandardError; end

      DROP = Object.new.freeze

      def self.attribute_hash(entry, instance, format:)
        new(entry, format).build_root(entry.root_node, instance)
      end

      def self.convert_wire(entry, wire_hash, format:)
        raise ShapeMismatch, "emitted wire value must be a Hash" unless wire_hash.is_a?(::Hash)

        new(entry, format).convert_root(wire_hash)
      end

      def initialize(entry, format)
        @entry = entry
        @format = format
      end

      # ---- Ruby instance -> attribute-keyed Hash -------------------------

      def build_root(node, instance)
        build_attribute_hash(node, instance, 0, {})
      end

      def convert_root(wire_hash)
        convert_node(@entry.root_node, wire_hash)
      end

      private

      def build_attribute_hash(node, instance, depth, active)
        unless instance.is_a?(node.model_class)
          raise Unrepresentable,
                "instance is a #{instance.class}, expected #{node.model_class}"
        end
        if depth > Lutaml::Native::MAX_NATIVE_DEPTH
          raise Unrepresentable,
                "model nesting exceeds the native safe depth #{Lutaml::Native::MAX_NATIVE_DEPTH}"
        end

        object_id = instance.object_id
        if active[object_id]
          raise ::Lutaml::Model::CyclicModelError.new(node.model_class)
        end

        active[object_id] = true
        begin
          result = {}
          processed = {}
          node.rows.each do |row|
            next if row.kind == :unmapped

            attribute = row.attribute.to_sym
            next if processed.key?(attribute)

            processed[attribute] = true
            value = instance.public_send(attribute)
            result[attribute] = build_attribute_value(
              node, row, instance, value, depth, active
            )
          end

          apply_unmapped_input(node, instance, result, processed)
          result
        ensure
          active.delete(object_id)
        end
      end

      def build_attribute_value(node, row, instance, value, depth, active)
        render = row.rule.serialize? && row.rule.render?(value, instance)
        unless render
          if row.render_nil == "omit"
            return nil
          end

          raise Unrepresentable,
                "skipped attribute #{row.attribute} carries render_nil #{row.render_nil}"
        end

        case row.kind
        when :scalar
          scalar_attribute_value(node, row, value)
        when :model
          model_attribute_value(node, row, value, depth, active)
        when :child_map
          child_map_attribute_value(node, row, value, depth, active)
        else
          raise Unrepresentable, "unknown row kind #{row.kind.inspect}"
        end
      end

      def scalar_attribute_value(node, row, value)
        return nil if value.nil?

        if row.collection
          items = value.is_a?(::Array) ? value : [value]
          items = items.compact
          items.map { |item| scalar_item_value(node, row, item) }
        else
          scalar_item_value(node, row, value)
        end
      end

      def scalar_item_value(node, row, value)
        return nil if value.nil?

        case row.builtin
        when "string"
          raise Unrepresentable, "non-String value for #{row.attribute}" unless value.is_a?(::String)

          value.instance_of?(::String) ? value : value.to_s
        when "integer", "positive_integer", "non_negative_integer"
          raise Unrepresentable, "non-Integer value for #{row.attribute}" unless value.is_a?(::Integer)

          value
        when "float"
          unless value.is_a?(::Float) && value.finite?
            raise Unrepresentable, "non-finite or non-Float value for #{row.attribute}"
          end

          value
        when "boolean"
          raise Unrepresentable, "non-Boolean value for #{row.attribute}" unless [true, false].include?(value)

          value
        when "symbol"
          raise Unrepresentable, "non-Symbol value for #{row.attribute}" unless value.is_a?(::Symbol)

          name = value.to_s
          if name.length >= 3 && name.start_with?(":") && name.end_with?(":")
            raise Unrepresentable,
                  "Symbol #{value.inspect} collides with the plan symbol wire form"
          end

          value
        when "date", "date_time", "time", "time_without_date"
          temporal_input_value(node, row, value)
        when "hash"
          unless neutral_safe?(value)
            raise Unrepresentable,
                  "hash attribute #{row.attribute} carries non-string-keyed or non-neutral values"
          end

          value
        else
          raise Unrepresentable, "unsupported scalar builtin #{row.builtin.inspect}"
        end
      end

      def temporal_input_value(node, row, value)
        wire = row.attr.serialize(value, @format, node.register)
        return wire if wire.is_a?(::String)

        if wire.is_a?(::Date) || wire.is_a?(::Time)
          lexical = row.type_class.serialize(wire)
          return lexical if lexical.is_a?(::String)
        end

        raise Unrepresentable,
              "temporal attribute #{row.attribute} has no lexical wire form"
      end

      def model_attribute_value(_node, row, value, depth, active)
        return nil if value.nil?

        child_node = @entry.nodes.fetch(row.child_plan_id)
        if row.collection
          items = value.is_a?(::Array) ? value : [value]
          items = items.compact
          items.map do |item|
            child = require_child_instance(row, item)
            build_attribute_hash(child_node, child, depth + 1, active)
          end
        else
          child = require_child_instance(row, value)
          build_attribute_hash(child_node, child, depth + 1, active)
        end
      end

      def child_map_attribute_value(_node, row, value, depth, active)
        return nil if value.nil?

        child_node = @entry.nodes.fetch(row.child_plan_id)
        items = value.is_a?(::Array) ? value : [value]
        items = items.compact
        items.map do |item|
          child = require_child_instance(row, item)
          build_attribute_hash(child_node, child, depth + 1, active)
        end
      end

      def require_child_instance(row, value)
        expected = row.child_class
        unless value.instance_of?(expected)
          raise Unrepresentable,
                "child of #{row.attribute} is a #{value.class}, expected #{expected}"
        end

        value
      end

      def apply_unmapped_input(node, instance, result, processed)
        unmapped = node.unmapped
        return unless unmapped

        target = unmapped[:target]
        symbol = target.to_sym
        return if processed[symbol]

        value = instance.public_send(symbol)
        return if value.nil?
        return unless value.is_a?(::Hash)

        unless neutral_safe?(value)
          raise Unrepresentable,
                "unmapped target #{target} carries non-string-keyed or non-neutral values"
        end

        extras_keys = value.keys.map(&:to_s)
        claimed = unmapped[:claimed]
        if extras_keys.any? { |key| claimed.include?(key) }
          raise Unrepresentable,
                "unmapped target #{target} collides with a claimed wire key"
        end

        result[symbol] = value
      end

      def neutral_safe?(value)
        case value
        when nil, true, false, ::String, ::Integer then true
        when ::Float then value.finite?
        when ::Array then value.all? { |item| neutral_safe?(item) }
        when ::Hash
          value.all? do |key, item|
            key.is_a?(::String) && neutral_safe?(item)
          end
        else
          false
        end
      end

      # ---- Emitted wire Hash -> Ruby wire Hash ---------------------------

      def convert_node(node, wire_hash)
        row_by_wire = {}
        node.rows.each do |row|
          next if row.kind == :unmapped

          row_by_wire[row.wire] = row
        end

        result = {}
        wire_hash.each do |wire, value|
          row = row_by_wire[wire]
          if row.nil?
            result[wire] = value
            next
          end

          converted = convert_row(row, value)
          next if converted.equal?(DROP)

          result[wire] = converted
        end
        result
      end

      def convert_row(row, value)
        case row.kind
        when :scalar
          convert_scalar(row, value)
        when :model
          convert_model(row, value)
        when :child_map
          convert_child_map(row, value)
        else
          raise ShapeMismatch, "unknown row kind #{row.kind.inspect}"
        end
      end

      def convert_scalar(row, value)
        return nil if value.nil?

        if row.collection
          if value.is_a?(::Array)
            value.map { |item| convert_scalar_item(row, item) }
          else
            convert_scalar_item(row, value)
          end
        else
          convert_scalar_item(row, value)
        end
      end

      def convert_scalar_item(row, value)
        return nil if value.nil?
        return value if value == ""

        case row.builtin
        when "integer", "positive_integer", "non_negative_integer"
          raise ShapeMismatch, "plan emitted #{value.inspect} for integer" unless value.is_a?(::String)

          begin
            Kernel.Integer(value, 10)
          rescue ArgumentError
            raise ShapeMismatch, "plan emitted non-integer #{value.inspect}"
          end
        when "float"
          if value.is_a?(::String)
            begin
              Kernel.Float(value)
            rescue ArgumentError
              raise ShapeMismatch, "plan emitted non-float #{value.inspect}"
            end
          elsif value.is_a?(::Numeric)
            value.to_f
          else
            raise ShapeMismatch, "plan emitted #{value.inspect} for float"
          end
        when "boolean"
          if @format == :toml
            return value.to_s if [true, false].include?(value)

            raise ShapeMismatch, "plan emitted #{value.inspect} for boolean"
          end
          unless [true, false].include?(value)
            raise ShapeMismatch, "plan emitted #{value.inspect} for boolean"
          end

          value
        when "symbol"
          raise ShapeMismatch, "plan emitted #{value.inspect} for symbol" unless value.is_a?(::String)

          case @format
          when :json, :toml then ":#{value}:"
          when :yaml, :hash then value.to_sym
          else value
          end
        when "string"
          raise ShapeMismatch, "plan emitted #{value.inspect} for string" unless value.is_a?(::String)

          value
        when "date", "date_time", "time", "time_without_date"
          raise ShapeMismatch, "plan emitted #{value.inspect} for temporal" unless value.is_a?(::String)

          if @format == :hash
            converted = row.type_class.cast(value)
            raise ShapeMismatch, "cannot cast #{value.inspect} back to #{row.type_class}" unless converted

            converted
          else
            value
          end
        when "hash"
          value
        else
          raise Unrepresentable, "unsupported scalar builtin #{row.builtin.inspect}"
        end
      end

      def convert_model(row, value)
        return nil if value.nil?

        child_node = @entry.nodes.fetch(row.child_plan_id)
        if row.collection
          raise ShapeMismatch, "collection model emitted #{value.class}" unless value.is_a?(::Array)

          value.each_with_object([]) do |item, out|
            if item.nil?
              # Ruby skips nil child values in collections.
              next
            end
            raise ShapeMismatch, "model collection item is #{item.class}" unless item.is_a?(::Hash)

            child = convert_node(child_node, item)
            next if child.empty?

            out << child
          end
        elsif value.is_a?(::Hash)
          child = convert_node(child_node, value)
          child.empty? ? DROP : child
        elsif value == ""
          ""
        else
          raise ShapeMismatch, "singular model emitted #{value.inspect}"
        end
      end

      def convert_child_map(row, value)
        return nil if value.nil?
        raise ShapeMismatch, "child_map emitted #{value.class}, expected Hash" unless value.is_a?(::Hash)

        child_node = @entry.nodes.fetch(row.child_plan_id)
        child_row_by_wire = {}
        child_row_by_attribute = {}
        child_node.rows.each do |child_row|
          next if child_row.kind == :unmapped

          child_row_by_wire[child_row.wire] = child_row
          child_row_by_attribute[child_row.attribute] = child_row
        end

        if row.keys_only
          return convert_keys_only_child_map(
            row, value, child_node, child_row_by_attribute
          )
        end

        value_row = nil
        path_entries = []
        row.child_mappings.each do |attr_name, path|
          wire = row.wire_names[attr_name] || attr_name
          effective = row.paths[attr_name] || path
          child_row = child_row_by_wire[wire]
          raise ShapeMismatch, "no child row for child_map attribute #{attr_name}" unless child_row

          case effective
          when "key"
            next
          when "value"
            raise Unrepresentable, "multiple :value child_map mappings" if value_row

            value_row = child_row
          when ::Array
            if effective.empty?
              raise Unrepresentable, "multiple :value child_map mappings" if value_row

              value_row = child_row
            else
              path_entries << [attr_name, effective, child_row]
            end
          else
            raise Unrepresentable, "unsupported child_map path #{effective.inspect}"
          end
        end

        if value_row
          result = {}
          value.each do |key, entry|
            next if entry.nil?

            converted = convert_child_value(value_row, entry)
            next if converted.equal?(DROP) || converted.nil?

            result[key] = converted
          end
          return result
        end

        result = {}
        value.each do |key, entry|
          next if entry.nil?
          raise ShapeMismatch, "child_map entry is #{entry.class}, expected Hash" unless entry.is_a?(::Hash)

          item_hash = {}
          path_entries.each do |_attr_name, path, child_row|
            raw_leaf = dig_path(entry, path)
            next if raw_leaf.nil?

            converted = convert_child_value(child_row, raw_leaf)
            next if converted.equal?(DROP) || converted.nil?

            insert_path(item_hash, path, converted)
          end
          next if item_hash.empty?

          result[key] = item_hash
        end
        result
      end

      def convert_keys_only_child_map(row, value, child_node, child_row_by_attribute)
        skipped = {}
        row.child_mappings.each_key { |attr_name| skipped[attr_name] = true }
        row.child_mappings.each do |attr_name, path|
          skipped[attr_name] = true if (row.paths[attr_name] || path) == "key"
        end
        attributes = child_node.model_class.attributes(child_node.register)

        result = {}
        value.each do |key, entry|
          next if entry.nil?
          raise ShapeMismatch, "keys_only child_map entry is #{entry.class}" unless entry.is_a?(::Hash)

          item_hash = {}
          attributes.each_key do |attr_sym|
            attr_name = attr_sym.to_s
            next if skipped[attr_name]

            child_row = child_row_by_attribute[attr_name]
            unless child_row
              raise Unrepresentable, "keys_only child attribute #{attr_name} is not in the plan"
            end
            next unless entry.key?(child_row.wire)

            converted = convert_child_value(child_row, entry[child_row.wire])
            next if converted.equal?(DROP) || converted.nil?

            item_hash[attr_name] = converted
          end
          next if item_hash.empty?

          result[key] = item_hash
        end
        result
      end

      def dig_path(entry, path)
        path.reduce(entry) do |current, part|
          return nil unless current.is_a?(::Hash)

          current[part]
        end
      end

      def insert_path(root, parts, value)
        current = root
        parts[0...-1].each do |part|
          current[part] ||= {}
          current = current[part]
        end
        current[parts.last] = value
      end

      def convert_child_value(child_row, value)
        return nil if value.nil?

        case child_row.kind
        when :scalar
          convert_scalar(child_row, value)
        when :model, :child_map
          convert_row(child_row, value)
        else
          value
        end
      end
    end
  end
end
