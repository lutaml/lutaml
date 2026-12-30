# frozen_string_literal: true

module Lutaml
  module KeyValue
    class Transformation
      # Emission over an explicit frame stack — the mirror of the
      # hydration's group build (#1297): a nested model's container is
      # inserted into the parent at its rule's position (key order is the
      # rule order, since the container is filled by reference), a frame
      # is pushed for the child, and the frame fills it when it runs.
      # Emission depth is then bound by the heap, not the VM stack
      # (#1303). The plain nested-model rows ride the stack — a present
      # model instance, or a non-empty Array of them on a collection
      # rule, on a rule with no custom method, delegate, value
      # transformer, raw, root or child mapping; every other shape keeps
      # the recursive path, which owns its render policies, value maps
      # and coercions.
      module EmissionStack
        # One model under emission: its transformation, the instance, the
        # output hash being filled (inserted into its parent already),
        # the rule scan, and — while a collection row's items are being
        # requested — the row, its items, the cursor and the array. One
        # frame per nesting level, reused across siblings.
        EmissionFrame = ::Struct.new(
          :transformation, :instance, :target, :options,
          :index, :handled_groups, :extras_done,
          :items, :item_rule, :item_cursor, :item_target,
          :child_transformation, :child_instance, :child_target,
          :child_options, :resolve_kind, :resolve_target,
          :resolve_key, :resolve_container
        ) do
          def start(transformation, instance, target, options)
            self.transformation = transformation
            self.instance = instance
            self.target = target
            self.options = options
            self.index = 0
            self.handled_groups = nil
            self.extras_done = false
            self.items = nil
            self.item_rule = nil
            self.item_cursor = 0
            self.item_target = nil
            self.child_transformation = nil
            self.child_instance = nil
            self.child_target = nil
            self.child_options = nil
            self.resolve_kind = nil
            self.resolve_target = nil
            self.resolve_key = nil
            self.resolve_container = nil
            self
          end

          def clear_references
            self.transformation = nil
            self.instance = nil
            self.target = nil
            self.options = nil
            self.handled_groups = nil
            self.items = nil
            self.item_rule = nil
            self.item_target = nil
            self.child_transformation = nil
            self.child_instance = nil
            self.child_target = nil
            self.child_options = nil
            self.resolve_target = nil
            self.resolve_key = nil
            self.resolve_container = nil
            self
          end
        end

        # Per-fiber pools for the emission frame stack: one frame per
        # nesting level reused across sibling models and across calls,
        # so a render allocates only its output hashes.
        FRAME_POOL = :lutaml_kv_emission_frame_pool
        FRAMES_POOL = :lutaml_kv_emission_frames_pool
        # Up to this depth the active path is scanned for a repeated
        # instance (no allocation); deeper trees switch to an
        # identity-keyed path table, so a 20,000-level chain stays
        # linear.
        CYCLE_SCAN_DEPTH = 16

        # Drives the stack for the outermost call. A frame's step returns
        # :child with a request set for the frame it needs next; anything
        # else completes the frame, whose filled target then joins its
        # parent. The instances on the active path are tracked by
        # identity: one reached from itself has no finite wire form, and
        # is refused by name — the recursive emission overflowed the VM
        # stack on it, and a stack would have walked it forever.
        def transform(model_instance, options = {})
          if model_instance.is_a?(Lutaml::Model::Serialize)
            Lutaml::Model::Delta.prepare_full_render(model_instance)
          end

          context = Lutaml::Context.current
          frames_pool = context.stack(FRAMES_POOL)
          frame_pool = context.stack(FRAME_POOL)
          frames = frames_pool.pop || []
          path = nil
          frame = (frame_pool.pop || EmissionFrame.new)
            .start(self, model_instance, {}, options)
          frames << frame
          begin
            loop do
              if frame.transformation.emission_step(frame) == :child
                child_instance = frame.child_instance
                if path
                  if path.key?(child_instance)
                    raise Lutaml::Model::CyclicModelError.new(child_instance.class)
                  end

                  path[child_instance] = true
                elsif frames.any? { |f| f.instance.equal?(child_instance) }
                  raise Lutaml::Model::CyclicModelError.new(child_instance.class)
                elsif frames.size >= CYCLE_SCAN_DEPTH
                  path = {}.compare_by_identity
                  frames.each { |f| path[f.instance] = true }
                  path[child_instance] = true
                end

                child = (frame_pool.pop || EmissionFrame.new).start(
                  frame.child_transformation,
                  child_instance,
                  frame.child_target,
                  frame.child_options,
                )
                frame.child_transformation = nil
                frame.child_instance = nil
                frame.child_target = nil
                frame.child_options = nil
                frames << child
                frame = child
                next
              end

              finished = frame.target
              frames.pop
              path&.delete(frame.instance)
              frame.clear_references
              frame_pool << frame
              return finished if frames.empty?

              frame = frames.last
              frame.transformation.emission_resolve(frame, finished)
            end
          ensure
            frames.each { |f| frame_pool << f.clear_references }
            frames.clear
            frames_pool << frames
          end
        end

        # The step and the resolve run on the frame's own transformation,
        # as the group build steps each frame through its own transform:
        # the rule scan, the partition groups and the unmapped target are
        # that transformation's. The rest of the stack is private.

        private

        # Advances a frame by one rule, or by one item of the collection
        # row it is requesting: :child with the request set, or :done once
        # its rules and unmapped extras are complete.
        def emission_step(frame)
          return :child if frame.items && emission_next_item?(frame)

          metas = emission_rule_metas
          options = frame.options
          only = options[:only]
          except = options[:except]
          i = frame.index
          while i < metas.length
            meta = metas[i]
            i += 1
            rule = meta[0]
            if only || except
              name = meta[1]
              next if except&.include?(name)
              next if only && !only.include?(name)
            end

            if (group = meta[3])
              next if frame.handled_groups&.include?(group)

              (frame.handled_groups ||= []) << group
              apply_partition_group(frame.target, group, frame.instance,
                                    options)
              next
            end

            if meta[2]
              value = frame.instance.public_send(rule.attribute_name)
              case emission_request_nested(frame, rule, value)
              when :child
                frame.index = i
                return :child
              when :items
                frame.index = i
                return :child if emission_next_item?(frame)
              else
                apply_rule(frame.target, rule, frame.instance, options, value)
              end
            else
              apply_rule(frame.target, rule, frame.instance, options)
            end
          end
          frame.index = i
          emission_extras(frame)
          :done
        end

        # The stack's request for a nested-model row, nil for a shape the
        # recursive path owns. The value is already read by emission_step.
        def emission_request_nested(frame, rule, value)
          if rule.collection?
            emission_request_collection(frame, rule, value)
          else
            emission_request_singular(frame, rule, value)
          end
        end

        # A singular nested model: its hash goes in at the rule's position
        # and a child frame fills it.
        def emission_request_singular(frame, rule, value)
          return nil unless value.is_a?(Lutaml::Model::Serializable)
          return nil if check_skip_logic?(value, rule, frame.instance)

          child = emission_child_transformation(rule, value)
          return nil unless child

          container = {}
          frame.target[rule.serialized_name] = container
          frame.child_transformation = child
          frame.child_instance = value
          frame.child_target = container
          frame.child_options = frame.options
          frame.resolve_kind = :key
          frame.resolve_target = frame.target
          frame.resolve_key = rule.serialized_name
          frame.resolve_container = container
          :child
        end

        # A collection of nested models: the array goes in at the rule's
        # position and one frame per item appends its hash. Anything but
        # a non-empty Array of instances the declared type accepts returns
        # nil: nil and empty collections carry value maps, and odd items
        # coercions, that the recursive path owns.
        def emission_request_collection(frame, rule, value)
          return nil unless value.is_a?(::Array) && !value.empty?

          expected = rule.attribute_type.model || rule.attribute_type
          return nil unless value.all?(expected)

          frame.items = value
          frame.item_rule = rule
          frame.item_cursor = 0
          frame.item_target = frame.target[rule.serialized_name] = []
          :items
        end

        # Whether the row requested another item frame; false once the row
        # is complete (its array stays as emitted, empty or not — the
        # recursive path's own shape).
        def emission_next_item?(frame)
          if frame.item_cursor >= frame.items.length
            frame.items = nil
            frame.item_rule = nil
            frame.item_target = nil
            return false
          end

          item = frame.items[frame.item_cursor]
          frame.item_cursor += 1
          container = {}
          frame.item_target << container
          child = emission_child_transformation(frame.item_rule, item)
          frame.child_transformation = child
          frame.child_instance = item
          frame.child_target = container
          frame.child_options = frame.options
          frame.resolve_kind = :item
          frame.resolve_target = frame.item_target
          frame.resolve_key = nil
          frame.resolve_container = container
          true
        end

        # A finished child joins its parent: an empty serialization is
        # omitted, as the recursive path's `empty? ? nil : hash` did — the
        # key goes, or the array item does.
        def emission_resolve(frame, _finished)
          kind = frame.resolve_kind
          return unless kind

          target = frame.resolve_target
          key = frame.resolve_key
          container = frame.resolve_container
          frame.resolve_kind = nil
          frame.resolve_target = nil
          frame.resolve_key = nil
          frame.resolve_container = nil

          if kind == :item
            target.pop if container.empty?
          elsif container.empty?
            target.delete(key)
          end
        end

        # The unmapped catch-all and the complement residue merge once
        # per model, after its rules; mapped keys win.
        def emission_extras(frame)
          return if frame.extras_done

          frame.extras_done = true
          if @unmapped_attribute
            extras = frame.instance.public_send(@unmapped_attribute)
            extras.each { |key, value| frame.target[key] ||= value } if extras.is_a?(::Hash)
          end
          ::Lutaml::KeyValue::ComplementSupport.merge_into(
            frame.instance, frame.target, frame.options[:complement]
          )
        end

        # Whether the rule is a plain nested-model row: the shape whose
        # recursive emission is exactly "insert the child's container,
        # fill it". Memoized per rule (the hash is pre-declared: the
        # transformation freezes after compile).
        def emission_nested_rule?(rule)
          @lutaml_emission_rules.fetch(rule) do
            type = rule.attribute_type
            @lutaml_emission_rules[rule] =
              !rule.has_custom_methods? &&
              rule.delegate_option.nil? &&
              rule.mapping_type_option != :raw &&
              rule.root_mappings_option.nil? &&
              rule.value_transformer.nil? &&
              !Lutaml::Model::Type::Union.rule?(rule) &&
              type.is_a?(Class) && type < Lutaml::Model::Serializable &&
              (!rule.collection? ||
                (rule.collection_info || {})[:child_mappings].nil?)
          end
        end

        # The transformation that emits this instance: its own class's
        # under polymorphism, else the declared type's cached one. An
        # instance the declared type does not accept outright (coercion,
        # type substitution) returns nil — the recursive path owns those.
        # A transformation for this transformation's own model class is
        # this one when it was built from the class's own mapping: a
        # self-referencing tree emits through a single transformation
        # instead of one per level (a mapping override keeps the
        # recursive path's own child).
        def emission_child_transformation(rule, value)
          declared = rule.attribute_type
          expected = declared.model || declared
          return nil unless value.is_a?(expected)

          type = value.class != declared && (value.class < declared) ? value.class : declared
          return self if type.equal?(model_class) && @lutaml_own_mapping

          if type.equal?(declared) && rule.child_transformation
            rule.child_transformation
          else
            transformation_for_type(type)
          end
        end

        public :emission_step, :emission_resolve
      end
    end
  end
end
