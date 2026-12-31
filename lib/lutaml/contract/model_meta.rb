# frozen_string_literal: true

module Lutaml
  module Contract
    # Reads the declaration metadata every contract projection needs from
    # one model class: schema property names, requiredness, collection
    # bounds and declared defaults. Ruby models declare requiredness on the
    # attribute; LML-compiled classes declare it through lml_cardinality
    # (the same capability hook the YAML schema generator reads).
    class ModelMeta
      attr_reader :klass, :register

      def initialize(klass, register = nil)
        @klass = klass
        @register = Source.register_for(klass, register)
        @attributes = klass.attributes(@register)
        # Capability detection, not type dispatch: only LML-compiled
        # classes define this singleton method.
        @cardinality = if klass.respond_to?(:lml_cardinality)
                         klass.lml_cardinality
                       else
                         {}
                       end
      end

      def attributes
        @attributes
      end

      def attributes_by_schema_name
        @attributes_by_schema_name ||= @attributes.each_value.to_h do |attr|
          [schema_name(attr), attr]
        end
      end

      def attribute_for(name)
        attributes_by_schema_name[name]
      end

      def schema_name(attr)
        attr.name.to_s.gsub("::", "_")
      end

      def required_names
        @required_names ||= @attributes.each_value
          .select { |attr| required?(attr) }
          .map { |attr| schema_name(attr) }
      end

      def required?(attr)
        return false if attr.choice

        bounds = @cardinality[attr.name]
        if bounds
          return false if attr.options.key?(:default)

          return bounds[0].to_i >= 1
        end

        return false unless attr.options[:required]

        !non_nil_default?(attr)
      end

      def procedural_default?(attr)
        attr.default_kind == :proc && !attr.implicit_collection_default?
      end

      # The declared collection bounds [min, max] for an attribute, from
      # the LML cardinality when present and from a Ruby Range otherwise.
      # max is Float::INFINITY when unbounded; nil when not a collection.
      def collection_bounds(attr)
        cardinality_bounds(attr) || range_bounds(attr)
      end

      # LML-compiled classes carry the exact cardinality map.
      def cardinality_bounds(attr)
        bounds = @cardinality[attr.name]
        return nil unless bounds

        max = bounds[1]
        return nil unless max == Float::INFINITY || (max.is_a?(::Numeric) && max > 1)
        return nil if bounds[0] == max

        [bounds[0].to_i, max]
      end

      private

      def range_bounds(attr)
        range = attr.options[:collection]
        return nil unless range.is_a?(::Range)
        return nil unless range.end.nil? || range.end > 1

        [range.begin.to_i, range.end.nil? ? Float::INFINITY : range.end]
      end

      def non_nil_default?(attr)
        return false unless attr.options.key?(:default)

        default = attr.options[:default]
        return true if default.is_a?(::Proc)
        return false if default.nil?

        !empty_default?(default)
      end

      # The runtime's required check treats an empty string, array or
      # hash as missing, so such a default does not satisfy requiredness.
      def empty_default?(value)
        (value.is_a?(::String) || value.is_a?(::Array) ||
          value.is_a?(::Hash)) && value.empty?
      end
    end
  end
end
