# frozen_string_literal: true

module Lutaml
  module KeyValue
    class Transformation
      # Incremental projection (editing rung 3) for the key-value compiled
      # lane. Given a previous emitted document tree (Hash) and a model
      # instance carrying a dirty set, re-emit only the affected subtrees
      # and splice them into the previous document, preserving the full
      # emission's key order and values.
      #
      # Shapes the incremental splicer cannot reproduce exactly (custom
      # methods, raw mappings, delegates, root/keyed collections,
      # when_attribute partitions, the unmapped catch-all) fall back to a
      # full emission with an explicit opt-out clause recorded through
      # Lutaml::Model::Delta.opt_out!.
      #
      # Nested dirty subtrees are emitted over an explicit frame stack
      # (the same depth discipline as the full-emission frame stack), so
      # delta put on a deeply nested document does not grow the VM stack.
      module DeltaEmission
        EMPTY_DELTA_OPTIONS = {}.freeze

        # One transformation's delta work: the model instance, its
        # previous emitted tree, the ordered key plan, the result being
        # filled, and the pending nested child/item work.
        DeltaFrame = ::Struct.new(
          :transformation, :instance, :previous, :options, :dirty,
          :rules_by_key, :key_order, :dirty_keys, :result,
          :key_index, :state, :pending_key, :pending_rule, :pending_info,
          :pending_steps, :pending_position, :pending_values,
          :pending_array, :pending_failed,
          :link_kind, :link_key, :link_index
        )

        def delta_supported?
          true
        end

        def delta_opt_out_clause
          nil
        end

        # Build the next document from `previous_document` by
        # re-emitting only the dirty attributes' subtrees.
        #
        # @param previous_document [Hash] the previous emitted tree
        # @param model_instance [Lutaml::Model::Serialize] the mutated model
        # @param options [Hash] serialization options
        # @return [Hash] the spliced document tree
        def emit_delta(previous_document, model_instance, options = {})
          options = EMPTY_DELTA_OPTIONS if options.nil?
          return transform(model_instance, options) unless
            previous_document.is_a?(::Hash)
          return transform(model_instance, options) unless
            model_instance.is_a?(Lutaml::Model::Serialize)
          return transform(model_instance, options) unless
            model_instance.__lutaml_delta_armed?

          entries = model_instance.__lutaml_delta_dirty_entries!
          return previous_document if entries.empty?

          dirty = delta_normalize_dirty(entries)
          return previous_document if dirty.empty?

          clause = delta_model_opt_out_clause
          if clause
            Lutaml::Model::Delta.opt_out!(clause)
            return transform(model_instance, options)
          end

          root = delta_build_frame(
            model_instance, previous_document, options, dirty,
            nil, nil, nil
          )
          delta_run_frames(root)
        end

        protected

        # Open a child frame on the child's own transformation. Checks the
        # child's own opt-out shape and dirty state; returns either an
        # immediate full rendering or a frame to run on the engine stack.
        def delta_open_child_frame(instance, previous, options, link_kind,
                                   link_key, link_index)
          unless instance.is_a?(Lutaml::Model::Serialize) &&
              instance.__lutaml_delta_armed?
            return [:immediate, transform(instance, options)]
          end

          dirty = delta_normalize_dirty(
            instance.__lutaml_delta_dirty_entries!,
          )
          if dirty.empty?
            return [:immediate, transform(instance, options)]
          end

          clause = delta_model_opt_out_clause
          if clause
            Lutaml::Model::Delta.opt_out!(clause)
            return [:immediate, transform(instance, options)]
          end

          frame = delta_build_frame(
            instance, previous, options, dirty,
            link_kind, link_key, link_index
          )
          [:frame, frame]
        end

        # Advance one frame until it needs a nested child frame or
        # completes.
        def delta_advance_frame(frame)
          loop do
            action = delta_advance_collection_state(frame)
            return action if action

            break if frame.key_index >= frame.key_order.length

            key = frame.key_order[frame.key_index]
            if frame.dirty_keys[key]
              action = delta_advance_dirty_key(frame, key)
              return action if action
            else
              frame.result[key] = frame.previous[key] if
                frame.previous.key?(key)
              frame.key_index += 1
            end
          end
          [:done]
        end

        # Receive a completed child frame's result into the parent frame.
        def delta_deliver_child(frame, link_kind, key, index, child_result)
          case link_kind
          when :singular
            if child_result.is_a?(::Hash) && !child_result.empty?
              frame.result[key] = child_result
            end
            delta_clear_pending(frame)
            frame.key_index += 1
          when :item
            if child_result.is_a?(::Hash) && !child_result.empty?
              frame.pending_values[index] = child_result
            else
              frame.pending_failed = true
            end
          end
          nil
        end

        private

        def delta_run_frames(root)
          stack = [root]
          loop do
            frame = stack.last
            action = frame.transformation.delta_advance_frame(frame)
            case action[0]
            when :child
              delta_handle_child_action(frame, action, stack)
            when :done
              stack.pop
              finished = frame.result
              return finished if stack.empty?

              parent = stack.last
              parent.transformation.delta_deliver_child(
                parent, frame.link_kind, frame.link_key,
                frame.link_index, finished
              )
            end
          end
        end

        def delta_handle_child_action(frame, action, stack)
          _, child_transformation, child_instance, child_previous, options,
            link_kind, link_key, link_index = action
          opened = child_transformation.delta_open_child_frame(
            child_instance, child_previous, options,
            link_kind, link_key, link_index
          )
          if opened[0] == :immediate
            frame.transformation.delta_deliver_child(
              frame, link_kind, link_key, link_index, opened[1]
            )
          else
            stack << opened[1]
          end
          nil
        end

        def delta_build_frame(instance, previous, options, dirty,
                              link_kind, link_key, link_index)
          rules_by_key, key_order = delta_rules_by_key(options)
          dirty_keys = delta_dirty_keys(dirty, rules_by_key, key_order)
          DeltaFrame.new(
            self, instance, previous, options, dirty,
            rules_by_key, key_order, dirty_keys, {},
            0, nil, nil, nil, nil,
            nil, 0, nil, nil, false,
            link_kind, link_key, link_index
          )
        end

        # Handle the pending collection-item child steps. Returns a child
        # action when another item frame is needed, nil when this key's
        # state advanced (or there is no pending collection state).
        def delta_advance_collection_state(frame)
          return nil unless frame.state == :items

          if frame.pending_failed
            present, value = delta_emit_full_key(
              frame.pending_key, [frame.pending_rule],
              frame.instance, frame.options
            )
            frame.result[frame.pending_key] = value if present
            delta_clear_pending(frame)
            frame.key_index += 1
            return nil
          end

          if frame.pending_position < frame.pending_steps.length
            index, child_transformation, item, previous_item =
              frame.pending_steps[frame.pending_position]
            frame.pending_position += 1
            return [
              :child, child_transformation, item, previous_item,
              frame.options, :item, frame.pending_key, index
            ]
          end

          updated = frame.pending_array
          frame.pending_values.each { |index, value| updated[index] = value }
          frame.result[frame.pending_key] = updated
          delta_clear_pending(frame)
          frame.key_index += 1
          nil
        end

        def delta_clear_pending(frame)
          frame.state = nil
          frame.pending_key = nil
          frame.pending_rule = nil
          frame.pending_info = nil
          frame.pending_steps = nil
          frame.pending_position = 0
          frame.pending_values = nil
          frame.pending_array = nil
          frame.pending_failed = false
        end

        # Advance one dirty key. Returns a child action when a nested
        # frame must run, nil when the key is finished (or its collection
        # item state was set up for the next loop iteration).
        def delta_advance_dirty_key(frame, key)
          rules = frame.rules_by_key[key]
          infos = rules.filter_map { |rule| frame.dirty[rule.attribute_name] }
          deep = rules.length == 1 && infos.length == 1 &&
            !infos.first[:value]
          if deep
            rule = rules.first
            info = infos.first
            if !rule.collection? && info[:child] && !info[:items]
              decision = delta_deep_singular_decision(
                key, rule, frame.instance, frame.previous, frame.options
              )
              if decision[0] == :child
                frame.state = :singular
                frame.pending_key = key
                frame.pending_rule = rule
                frame.pending_info = info
                _, child_transformation, child_instance, child_previous =
                  decision
                return [
                  :child, child_transformation, child_instance,
                  child_previous, frame.options, :singular, key, nil
                ]
              end
            elsif rule.collection? && info[:items] && !info[:child]
              decision = delta_deep_collection_decision(
                rule, info, frame.instance, frame.previous
              )
              if decision[0] == :steps
                frame.state = :items
                frame.pending_key = key
                frame.pending_rule = rule
                frame.pending_info = info
                frame.pending_steps = decision[1]
                frame.pending_position = 0
                frame.pending_values = {}
                frame.pending_array = decision[2]
                frame.pending_failed = false
                return nil
              end
            end
          end

          present, value = delta_emit_full_key(
            key, rules, frame.instance, frame.options
          )
          frame.result[key] = value if present
          frame.key_index += 1
          nil
        end

        def delta_model_opt_out_clause
          return :unmapped_attribute if @unmapped_attribute
          if @partitioned_rules && !@partitioned_rules.empty?
            return :when_attribute_partition
          end

          compiled_rules.each do |rule|
            clause = delta_rule_opt_out_clause(rule)
            return clause if clause
          end
          nil
        end

        def delta_rule_opt_out_clause(rule)
          return :custom_method if rule.has_custom_methods?
          if rule.serialized_name.nil? ||
              rule.option(:mapping_type) == :raw
            return :raw_mapping
          end
          return :delegate if rule.option(:delegate)
          return :root_mappings if rule.option(:root_mappings)

          pairs = rule.option(:when_attribute)
          return :when_attribute if pairs && !pairs.empty?

          if rule.collection? &&
              (rule.collection_info || {})[:child_mappings]
            return :keyed_collection
          end

          nil
        end

        def delta_normalize_dirty(entries)
          dirty = {}
          entries.each do |entry|
            next unless entry.is_a?(::Array) && entry.length >= 2

            attribute, kind, index = entry
            info = (dirty[attribute] ||= {
              value: false, child: false, items: nil
            })
            case kind
            when :value
              info[:value] = true
            when :child
              info[:child] = true
            when :item
              if index.is_a?(::Integer)
                (info[:items] ||= {})[index] = true
              else
                info[:value] = true
              end
            else
              info[:value] = true
            end
          end
          dirty.each_value do |info|
            next unless info[:value]

            info[:child] = false
            info[:items] = nil
          end
          dirty
        end

        def delta_rules_by_key(options)
          rules_by_key = {}
          key_order = []
          compiled_rules.each do |rule|
            next unless valid_mapping?(rule, options)

            key = rule.serialized_name
            bucket = rules_by_key[key]
            unless bucket
              bucket = []
              rules_by_key[key] = bucket
              key_order << key
            end
            bucket << rule
          end
          [rules_by_key, key_order]
        end

        def delta_dirty_keys(dirty, rules_by_key, key_order)
          dirty_keys = {}
          key_order.each do |key|
            rules = rules_by_key[key]
            if rules.any? { |rule| dirty.key?(rule.attribute_name) }
              dirty_keys[key] = true
            end
          end
          dirty_keys
        end

        def delta_emit_full_key(key, rules, model_instance, options)
          temp = {}
          rules.each { |rule| apply_rule(temp, rule, model_instance, options) }
          if temp.key?(key)
            [true, temp[key]]
          else
            [false, nil]
          end
        end

        def delta_deep_singular_decision(key, rule, model_instance,
                                         previous_document, _options)
          return [:full] if rule.value_transformer
          return [:full] if union_rule?(rule)

          previous_child = previous_document[key]
          return [:full] unless previous_child.is_a?(::Hash)

          value = model_instance.public_send(rule.attribute_name)
          return [:full] unless value.is_a?(Lutaml::Model::Serialize)
          return [:full] unless value.__lutaml_delta_armed?
          return [:full] unless value.__lutaml_delta_dirty?

          child_transformation = delta_child_transformation(rule, value)
          return [:full] unless
            child_transformation.is_a?(Lutaml::KeyValue::Transformation)

          [:child, child_transformation, value, previous_child]
        end

        def delta_deep_collection_decision(rule, info, model_instance,
                                           previous_document)
          return [:full] if rule.value_transformer
          return [:full] if union_rule?(rule)

          declared = rule.attribute_type
          expected = if declared.is_a?(Class) &&
              declared.include?(Lutaml::Model::Serialize) && declared.model
                       declared.model
                     else
                       declared
                     end
          return [:full] unless expected.is_a?(Class) &&
            expected.include?(Lutaml::Model::Serialize)

          previous_array = previous_document[rule.serialized_name]
          return [:full] unless previous_array.is_a?(::Array)

          current_value = model_instance.public_send(rule.attribute_name)
          return [:full] unless current_value.is_a?(::Array)
          return [:full] unless
            current_value.length == previous_array.length

          steps = []
          info[:items].keys.sort.each do |index|
            return [:full] unless index.is_a?(::Integer) &&
              index >= 0 && index < current_value.length

            item = current_value[index]
            previous_item = previous_array[index]
            return [:full] unless item.is_a?(Lutaml::Model::Serialize)
            return [:full] unless item.__lutaml_delta_armed?
            return [:full] unless item.__lutaml_delta_dirty?
            return [:full] unless previous_item.is_a?(::Hash)

            child_transformation = delta_child_transformation(rule, item)
            return [:full] unless
              child_transformation.is_a?(Lutaml::KeyValue::Transformation)

            steps << [index, child_transformation, item, previous_item]
          end
          return [:full] if steps.empty?

          [:steps, steps, previous_array.dup]
        end

        def delta_child_transformation(rule, value)
          declared = rule.attribute_type
          expected = if declared.is_a?(Class) &&
              declared.include?(Lutaml::Model::Serialize) && declared.model
                       declared.model
                     else
                       declared
                     end

          if rule.child_transformation &&
              expected.is_a?(Class) && value.instance_of?(expected)
            return rule.child_transformation
          end

          type = value.class
          return nil unless type.is_a?(Class) &&
            type.include?(Lutaml::Model::Serialize)

          transformation_for_type(type)
        end
      end
    end
  end
end
