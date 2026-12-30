# frozen_string_literal: true

module Lutaml
  module Model
    # Shared render policy mixin for determining what values to skip/render.
    #
    # Used by both Xml::Transformation and KeyValue::Transformation to provide
    # consistent behavior across serialization formats.
    #
    # All render/skip decisions are made through the value_map, which is the
    # single source of truth. The user-facing render_nil/render_empty DSL
    # options are normalized into value_map entries at MappingRule construction
    # time, so downstream code never needs to re-interpret them.
    module RenderPolicy
      # Isolated holder: host transformations freeze after compile; an
      # ivar cache on them raises FrozenError (learned the hard way).
      SKIP_PLANS = ::Class.new do
        def self.cache
          @cache ||= {}.compare_by_identity
        end
      end.cache

      # The uninitialized marker: a frozen singleton, compared by identity.
      UNINITIALIZED = Lutaml::Model::UninitializedClass::INSTANCE

      def self.derived_attribute_for?(context_obj, attr_name)
        return false unless context_obj.is_a?(Lutaml::Model::Serialize)

        register = context_obj.lutaml_register
        attr = context_obj.class.attributes(register)&.[](attr_name)
        attr ? attr.derived? : false
      end

      # Check if value should be skipped based on render options
      #
      # @param value [Object] The value to check
      # @param rule [CompiledRule, MappingRule] The rule
      # @param model_instance [Object] The model instance
      # @return [Boolean] true if should skip
      def should_skip_value?(value, rule, model_instance)
        check_skip_logic?(value, rule, model_instance)
      end

      # Check if delegated value should be skipped
      #
      # @param value [Object] The value to check
      # @param rule [CompiledRule, MappingRule] The rule
      # @param delegate_obj [Object] The delegated object instance
      # @return [Boolean] true if should skip
      def should_skip_delegated_value?(value, rule, delegate_obj)
        return true if delegate_obj.nil?

        check_skip_logic?(value, rule, delegate_obj)
      end

      private

      # Unified skip logic check
      #
      # @param value [Object] The value to check
      # @param rule [CompiledRule, MappingRule] The rule
      # @param context_obj [Object] The context object (model_instance or delegate_obj)
      # @return [Boolean] true if should skip
      def check_skip_logic?(value, rule, context_obj)
        # Rule-constant parts (attribute name, :to value map, render_default,
        # collection status) are frozen per rule; recomputing them per
        # value showed in the to_yaml wall profile. The cache lives in an
        # isolated holder (TypeProbeCache precedent): host transformations
        # freeze after compile, and a rule's parts depend on the rule
        # alone, so one identity-keyed rule -> plan table serves every
        # host.
        if rule.is_a?(CompiledRule)
          attr_name = rule.attribute_name
          to_map = rule.value_map_to_option
          render_default = rule.render_default_option
          collection = rule.collection_flag
        else
          plans = if Lutaml::Context.main?
                    SKIP_PLANS
                  else
                    Lutaml::Context.local(:__lutaml_render_skip_plans__) do
                      {}.compare_by_identity
                    end
                  end
          skip_plan = plans[rule] ||= [
            extract_attribute_name(rule),
            to_value_map(rule),
            !!extract_option(rule, :render_default),
            !!collection?(rule),
          ].freeze
          attr_name, to_map, render_default, collection = skip_plan
        end

        if to_map.empty?
          # No value_map: nil and empty values never skip, the
          # uninitialized marker always does, and booleans fall through
          # to the default check.
          return true if value.equal?(UNINITIALIZED)
          return false if value.nil?

          if (value.is_a?(::String) || value.is_a?(::Array) ||
              value.is_a?(::Hash)) && value.empty?
            return false
          end

          return skip_default_value?(context_obj, attr_name, render_default,
                                     collection)
        end

        # Plain conditionals, not `when ->(v)` literals: each lambda
        # literal in a case/when allocates on every call — two per
        # value here, 16% of to_yaml's allocations in the object-mode
        # profile.
        if value.nil?
          return to_map[:nil] == :omitted
        end
        if (value.is_a?(::String) || value.is_a?(::Array) ||
            value.is_a?(::Hash)) && value.empty?
          return to_map[:empty] == :omitted
        end
        if value.equal?(UNINITIALIZED)
          return to_map[:omitted] == :omitted || to_map[:omitted].nil?
        end

        # Handle boolean value_map for true/false values
        if value.equal?(true) || value.equal?(false)
          mode = to_map[value]
          return true if mode == :omitted
        end

        # Skip if context object is using default and render_default is false
        # But for collections, check if they were mutated (non-empty)
        skip_default_value?(context_obj, attr_name, render_default, collection)
      end

      # Extract the :to value_map from a rule
      #
      # @param rule [CompiledRule, MappingRule] The rule
      # @return [Hash] The :to value map
      def to_value_map(rule)
        vm = extract_option(rule, :value_map)
        vm[:to] || vm || {}
      end

      # Check if value using default should be skipped
      #
      # @param value [Object] The value
      # @param rule [CompiledRule, MappingRule] The rule
      # @param context_obj [Object] The context object
      # @param attr_name [Symbol] The attribute name
      # @param render_default [Boolean] the rule's cached :render_default flag
      # @param collection [Boolean] the rule's cached collection status
      # @return [Boolean] true if should skip
      def should_skip_default?(_value, rule, context_obj, attr_name,
                                render_default = nil, collection = nil)
        if render_default.nil?
          render_default = !!extract_option(rule, :render_default)
        end
        collection = !!collection?(rule) if collection.nil?
        skip_default_value?(context_obj, attr_name, render_default, collection)
      end

      # The default-skip decision with the rule's render_default and
      # collection flags already resolved.
      def skip_default_value?(context_obj, attr_name, render_default, collection)
        # Skip if context object is using default and render_default is false
        # But for collections, check if they were mutated (non-empty)
        return false if render_default

        if context_obj.is_a?(Lutaml::Model::Serialize) &&
            context_obj.using_default?(attr_name)
          return false if derived_attribute?(context_obj, attr_name)
          return false if collection

          return true
        end

        false
      end

      # Extract option from rule (works with CompiledRule or MappingRule)
      #
      # @param rule [CompiledRule, MappingRule] The rule
      # @param option_name [Symbol] The option name
      # @return [Object, nil] The option value
      def extract_option(rule, option_name)
        if rule.is_a?(CompiledRule)
          rule.option(option_name)
        elsif rule.is_a?(MappingRule)
          rule.public_send(option_name)
        end
      end

      def extract_attribute_name(rule)
        if rule.is_a?(CompiledRule)
          rule.attribute_name
        else
          rule.to
        end
      end

      def collection?(rule)
        if rule.is_a?(CompiledRule) || rule.is_a?(MappingRule)
          rule.collection?
        else
          false
        end
      end

      def derived_attribute?(context_obj, attr_name)
        RenderPolicy.derived_attribute_for?(context_obj, attr_name)
      end
    end
  end
end
