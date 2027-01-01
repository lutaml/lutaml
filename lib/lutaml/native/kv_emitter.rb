# frozen_string_literal: true

module Lutaml
  module Native
    # Projects a model instance into the attribute-keyed Hash the native
    # executor's `emit_kv` consumes, then converts the emitted wire Hash
    # back into the Ruby wire value types the Ruby serializer produces
    # (Integer/Float/Symbol/temporal values, format-specific spellings),
    # applying the key-value lane's nested-model empty-pruning rules.
    #
    # Both directions traverse with explicit heap stacks so model trees up
    # to `Lutaml::Native::MAX_NATIVE_DEPTH` levels do not consume Ruby VM
    # stack frames.
    class KvEmitter
      class Unrepresentable < StandardError; end
      class ShapeMismatch < StandardError; end

      DROP = Object.new.freeze

      BuildPending = ::Struct.new(
        :attribute, :collection, :child_node_id, :children, :position,
        :results, keyword_init: true
      )
      BuildFrame = ::Struct.new(
        :node, :instance, :depth, :anchor_id, :rows, :row_index, :result,
        :processed, :pending, keyword_init: true
      )
      ConvertRequest = ::Struct.new(
        :kind, :node, :wire_hash, :row, :value, keyword_init: true
      )
      ConvertNodeFrame = ::Struct.new(
        :node, :wire_entries, :row_by_wire, :index, :result, :pending_wire,
        keyword_init: true
      )
      ConvertRowFrame = ::Struct.new(:row, :value, :state, keyword_init: true)

      def self.attribute_hash(entry, instance, format:)
        new(entry, format).build_root(entry.root_node, instance)
      end

      def self.convert_wire(entry, wire_hash, format:)
        raise ShapeMismatch, "emitted wire value must be a Hash" unless wire_hash.is_a?(::Hash)

        new(entry, format).convert_root(wire_hash)
      end

      def self.merge_complements(entry, wire_hash, instance, format:)
        new(entry, format).merge_node_complements(entry.root_node, instance, wire_hash)
      end

      def initialize(entry, format)
        @entry = entry
        @format = format
      end

      # ---- Ruby instance -> attribute-keyed Hash -------------------------

      def build_root(node, instance)
        active = {}
        stack = [build_frame(node, instance, 0, active)]
        result = nil
        until stack.empty?
          frame = stack.last
          request = build_step(frame)
          if request == :done
            apply_unmapped_input(
              frame.node, frame.instance, frame.result, frame.processed
            )
            active.delete(frame.anchor_id)
            stack.pop
            result = frame.result
            receive_built_child(stack.last, result) if stack.last
          else
            child_node, child_instance, child_depth = request
            stack << build_frame(child_node, child_instance, child_depth, active)
          end
        end
        result
      end

      def convert_root(wire_hash)
        # A root mapping row's keyed entries ARE the document root; the
        # emitted wire has no row wire key to look up.
        root_row = @entry.root_node.rows.find do |row|
          row.kind == :child_map && row.root
        end
        stack = [if root_row
                   convert_row_frame(root_row, wire_hash)
                 else
                   convert_node_frame(@entry.root_node, wire_hash)
                 end]
        result = nil
        until stack.empty?
          frame = stack.last
          request = if frame.is_a?(ConvertNodeFrame)
                      convert_node_step(frame)
                    else
                      convert_row_step(frame)
                    end
          if request == :done
            stack.pop
            result = frame_result(frame)
            receive_converted(stack.last, result) if stack.last
          else
            stack << if request.kind == :node
                       convert_node_frame(request.node, request.wire_hash)
                     else
                       convert_row_frame(request.row, request.value)
                     end
          end
        end
        result
      end

      private

      def merge_node_complements(root_node, root_instance, root_target)
        stack = [[root_node, root_instance, root_target]]
        until stack.empty?
          node, instance, target = stack.pop
          next unless target.is_a?(::Hash)
          next unless instance.is_a?(node.model_class)

          ::Lutaml::KeyValue::ComplementSupport.merge_into(instance, target, nil)
          node.rows.each do |row|
            next unless row.kind == :model

            push_model_complements(stack, row, instance, target)
          end
        end
        root_target
      end

      def push_model_complements(stack, row, instance, target)
        value = instance.public_send(row.attribute)
        return if value.nil?

        child_node = @entry.nodes.fetch(row.child_plan_id)
        wire_value = target[row.wire]
        if row.collection
          instances = value.is_a?(::Array) ? value.compact : [value]
          return unless wire_value.is_a?(::Array) &&
            wire_value.length == instances.length

          instances.each_with_index do |child, index|
            stack << [child_node, child, wire_value[index]]
          end
        elsif wire_value.is_a?(::Hash)
          stack << [child_node, value, wire_value]
        end
      end

      public :merge_node_complements

      # ---- Attribute building --------------------------------------------

      def build_frame(node, instance, depth, active)
        unless instance.instance_of?(node.model_class)
          raise Unrepresentable,
                "instance is a #{instance.class}, the plan serializes #{node.model_class}"
        end
        if depth > Lutaml::Native::MAX_NATIVE_DEPTH
          raise Unrepresentable,
                "model nesting exceeds the native safe depth #{Lutaml::Native::MAX_NATIVE_DEPTH}"
        end

        anchor_id = instance.object_id
        if active[anchor_id]
          raise ::Lutaml::Model::CyclicModelError.new(node.model_class)
        end

        active[anchor_id] = true
        BuildFrame.new(
          node: node, instance: instance, depth: depth, anchor_id: anchor_id,
          rows: node.rows, row_index: 0, result: {}, processed: {}, pending: nil
        )
      end

      def build_step(frame)
        loop do
          while frame.pending
            pending = frame.pending
            if pending.position < pending.children.length
              child = pending.children[pending.position]
              child_node = @entry.nodes.fetch(pending.child_node_id)
              return [child_node, child, frame.depth + 1]
            end

            frame.result[pending.attribute] = if pending.collection
                                                pending.results
                                              else
                                                pending.results.first
                                              end
            frame.pending = nil
          end

          while frame.row_index < frame.rows.length
            row = frame.rows[frame.row_index]
            frame.row_index += 1
            next if row.kind == :unmapped
            next unless row.rule.serialize?

            attribute = row.attribute.to_sym
            next if frame.processed.key?(attribute)

            frame.processed[attribute] = true
            value = frame.instance.public_send(attribute)
            render = row.rule.render?(value, frame.instance)
            unless render
              if row.render_nil == "omit"
                frame.result[attribute] = nil
                next
              end

              raise Unrepresentable,
                    "skipped attribute #{row.attribute} carries render_nil #{row.render_nil}"
            end

            case row.kind
            when :scalar
              frame.result[attribute] = scalar_attribute_value(frame.node, row, value)
            when :model
              if value.nil?
                frame.result[attribute] = nil
                next
              end

              if row.collection
                items = value.is_a?(::Array) ? value : [value]
                items = items.compact
                children = items.map { |item| require_child_instance(row, item) }
                frame.pending = BuildPending.new(
                  attribute: attribute, collection: true,
                  child_node_id: row.child_plan_id, children: children,
                  position: 0, results: []
                )
              else
                child = require_child_instance(row, value)
                frame.pending = BuildPending.new(
                  attribute: attribute, collection: false,
                  child_node_id: row.child_plan_id, children: [child],
                  position: 0, results: []
                )
              end
              break
            when :child_map
              if value.nil?
                frame.result[attribute] = nil
                next
              end

              items = value.is_a?(::Array) ? value : [value]
              items = items.compact
              children = items.map { |item| require_child_instance(row, item) }
              frame.pending = BuildPending.new(
                attribute: attribute, collection: true,
                child_node_id: row.child_plan_id, children: children,
                position: 0, results: []
              )
              break
            else
              raise Unrepresentable, "unknown row kind #{row.kind.inspect}"
            end
          end

          return :done if frame.pending.nil? && frame.row_index >= frame.rows.length
        end
      end

      def receive_built_child(frame, result)
        pending = frame.pending
        pending.results << result
        pending.position += 1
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
        stack = [value]
        until stack.empty?
          current = stack.pop
          case current
          when nil, true, false, ::String, ::Integer
            next
          when ::Float
            return false unless current.finite?
          when ::Array
            stack.concat(current)
          when ::Hash
            current.each do |key, item|
              return false unless key.is_a?(::String)

              stack << item
            end
          else
            return false
          end
        end
        true
      end

      # ---- Emitted wire Hash -> Ruby wire Hash ---------------------------

      def convert_node_frame(node, wire_hash)
        row_by_wire = {}
        node.rows.each do |row|
          next if row.kind == :unmapped

          row_by_wire[row.wire] = row
        end
        ConvertNodeFrame.new(
          node: node, wire_entries: wire_hash.to_a, row_by_wire: row_by_wire,
          index: 0, result: {}, pending_wire: nil
        )
      end

      def convert_row_frame(row, value)
        phase = case row.kind
                when :model then :model_init
                when :child_map then :child_map_init
                else raise ShapeMismatch, "unknown row kind #{row.kind.inspect}"
                end
        ConvertRowFrame.new(row: row, value: value, state: { phase: phase })
      end

      def convert_node_step(frame)
        while frame.index < frame.wire_entries.length
          wire, value = frame.wire_entries[frame.index]
          row = frame.row_by_wire[wire]
          if row.nil?
            frame.result[wire] = value
            frame.index += 1
            next
          end

          case row.kind
          when :scalar
            frame.result[wire] = convert_scalar(row, value)
            frame.index += 1
          when :model, :child_map
            frame.pending_wire = wire
            return ConvertRequest.new(kind: :row, row: row, value: value)
          else
            raise ShapeMismatch, "unknown row kind #{row.kind.inspect}"
          end
        end
        :done
      end

      def convert_row_step(frame)
        case frame.row.kind
        when :model
          convert_model_step(frame)
        when :child_map
          convert_child_map_step(frame)
        else
          raise ShapeMismatch, "unknown row kind #{frame.row.kind.inspect}"
        end
      end

      def frame_result(frame)
        if frame.is_a?(ConvertNodeFrame)
          frame.result
        else
          frame.state[:result]
        end
      end

      def receive_converted(frame, result)
        if frame.is_a?(ConvertNodeFrame)
          wire = frame.pending_wire
          frame.pending_wire = nil
          frame.result[wire] = result unless result.equal?(DROP)
          frame.index += 1
        else
          frame.state[:received] = result
        end
      end

      def finish_row(frame, value)
        frame.state[:result] = value
        :done
      end

      def convert_model_step(frame)
        row = frame.row
        value = frame.value
        state = frame.state

        case state[:phase]
        when :model_init
          return finish_row(frame, nil) if value.nil?

          child_node = @entry.nodes.fetch(row.child_plan_id)
          if row.collection
            raise ShapeMismatch, "collection model emitted #{value.class}" unless value.is_a?(::Array)

            state[:phase] = :model_collection
            state[:child_node] = child_node
            state[:items] = value
            state[:index] = 0
            state[:out] = []
            convert_model_step(frame)
          elsif value.is_a?(::Hash)
            state[:phase] = :model_singular_wait
            state[:child_node] = child_node
            ConvertRequest.new(kind: :node, node: child_node, wire_hash: value)
          elsif value == ""
            finish_row(frame, "")
          else
            raise ShapeMismatch, "singular model emitted #{value.inspect}"
          end
        when :model_singular_wait
          received = state.delete(:received)
          finish_row(frame, received.empty? ? DROP : received)
        when :model_collection_wait
          received = state.delete(:received)
          state[:out] << received unless received.empty?
          state[:index] += 1
          state[:phase] = :model_collection
          convert_model_step(frame)
        when :model_collection
          items = state[:items]
          while state[:index] < items.length
            item = items[state[:index]]
            if item.nil?
              state[:index] += 1
              next
            end
            raise ShapeMismatch, "model collection item is #{item.class}" unless item.is_a?(::Hash)

            state[:phase] = :model_collection_wait
            return ConvertRequest.new(
              kind: :node, node: state[:child_node], wire_hash: item,
            )
          end
          finish_row(frame, state[:out])
        else
          raise ShapeMismatch, "unknown model phase #{state[:phase].inspect}"
        end
      end

      def convert_child_map_step(frame)
        state = frame.state
        if state[:phase] == :child_map_init
          return finish_row(frame, nil) if frame.value.nil?

          initialize_child_map_state(frame.row, frame.value, state)
        end

        case state[:phase]
        when :keys_only_entry, :keys_only_wait
          child_map_keys_only_step(frame)
        when :value_entry, :value_wait
          child_map_value_step(frame)
        when :path_entry, :path_wait
          child_map_path_step(frame)
        else
          raise ShapeMismatch, "unknown child_map phase #{state[:phase].inspect}"
        end
      end

      def initialize_child_map_state(row, value, state)
        unless value.is_a?(::Hash)
          raise ShapeMismatch, "child_map emitted #{value.class}, expected Hash"
        end

        child_node = @entry.nodes.fetch(row.child_plan_id)
        child_row_by_wire = {}
        child_row_by_attribute = {}
        child_node.rows.each do |child_row|
          next if child_row.kind == :unmapped

          child_row_by_wire[child_row.wire] = child_row
          child_row_by_attribute[child_row.attribute] = child_row
        end
        state[:child_node] = child_node
        state[:child_row_by_wire] = child_row_by_wire
        state[:child_row_by_attribute] = child_row_by_attribute
        state[:entries] = value.to_a
        state[:entry_index] = 0
        state[:result] = {}
        if row.keys_only
          skipped = {}
          row.child_mappings.each_key { |attr_name| skipped[attr_name] = true }
          row.child_mappings.each do |attr_name, path|
            skipped[attr_name] = true if (row.paths[attr_name] || path) == "key"
          end
          state[:skipped] = skipped
          state[:attributes] = child_node.model_class.attributes(child_node.register)
          state[:phase] = :keys_only_entry
        else
          setup_child_map_paths(row, state)
          state[:phase] = state[:value_row] ? :value_entry : :path_entry
        end
      end

      def child_map_keys_only_step(frame)
        state = frame.state
        if state[:phase] == :keys_only_wait
          converted = state.delete(:received)
          unless converted.equal?(DROP) || converted.nil?
            state[:item_hash][state[:wait_wire]] = converted
          end
          state[:phase] = :keys_only_entry
        end

        entries = state[:entries]
        while state[:entry_index] < entries.length
          unless state[:key_started]
            key, entry = entries[state[:entry_index]]
            if entry.nil?
              state[:entry_index] += 1
              next
            end
            unless entry.is_a?(::Hash)
              raise ShapeMismatch, "keys_only child_map entry is #{entry.class}"
            end

            state[:key] = key
            state[:entry] = entry
            state[:item_hash] = {}
            state[:attr_names] = state[:attributes].keys.map(&:to_s)
            state[:attr_index] = 0
            state[:key_started] = true
          end

          item_hash = state[:item_hash]
          attrs = state[:attr_names]
          while state[:attr_index] < attrs.length
            attr_name = attrs[state[:attr_index]]
            state[:attr_index] += 1
            next if state[:skipped][attr_name]

            child_row = state[:child_row_by_attribute][attr_name]
            unless child_row
              raise Unrepresentable,
                    "keys_only child attribute #{attr_name} is not in the plan"
            end
            next unless state[:entry].key?(child_row.wire)

            kind, outcome = child_conversion(
              child_row, state[:entry][child_row.wire]
            )
            if kind == :request
              state[:phase] = :keys_only_wait
              state[:wait_wire] = child_row.wire
              return outcome
            end
            next if outcome.equal?(DROP) || outcome.nil?

            item_hash[child_row.wire] = outcome
          end
          state[:result][state[:key]] = item_hash unless item_hash.empty?
          state[:key_started] = false
          state[:entry_index] += 1
        end
        finish_row(frame, state[:result])
      end

      def child_map_value_step(frame)
        state = frame.state
        if state[:phase] == :value_wait
          converted = state.delete(:received)
          unless converted.equal?(DROP) || converted.nil?
            state[:result][state[:key]] = converted
          end
          state[:entry_started] = false
          state[:entry_index] += 1
          state[:phase] = :value_entry
        end

        entries = state[:entries]
        while state[:entry_index] < entries.length
          unless state[:entry_started]
            key, entry = entries[state[:entry_index]]
            if entry.nil?
              state[:entry_index] += 1
              next
            end
            state[:key] = key
            state[:entry] = entry
            state[:entry_started] = true
          end

          kind, outcome = child_conversion(state[:value_row], state[:entry])
          if kind == :request
            state[:phase] = :value_wait
            return outcome
          end
          unless outcome.equal?(DROP) || outcome.nil?
            state[:result][state[:key]] = outcome
          end
          state[:entry_started] = false
          state[:entry_index] += 1
        end
        finish_row(frame, state[:result])
      end

      def child_map_path_step(frame)
        state = frame.state
        if state[:phase] == :path_wait
          converted = state.delete(:received)
          unless converted.equal?(DROP) || converted.nil?
            insert_path(state[:item_hash], state[:wait_path], converted)
          end
          state[:path_index] += 1
          state[:phase] = :path_entry
        end

        entries = state[:entries]
        while state[:entry_index] < entries.length
          unless state[:entry_started]
            key, entry = entries[state[:entry_index]]
            if entry.nil?
              state[:entry_index] += 1
              next
            end
            unless entry.is_a?(::Hash)
              raise ShapeMismatch, "child_map entry is #{entry.class}, expected Hash"
            end

            state[:key] = key
            state[:entry] = entry
            state[:item_hash] = {}
            state[:path_index] = 0
            state[:entry_started] = true
          end

          path_entries = state[:path_entries]
          while state[:path_index] < path_entries.length
            _attr_name, path, child_row = path_entries[state[:path_index]]
            raw_leaf = dig_path(state[:entry], path)
            if raw_leaf.nil?
              state[:path_index] += 1
              next
            end

            kind, outcome = child_conversion(child_row, raw_leaf)
            if kind == :request
              state[:phase] = :path_wait
              state[:wait_path] = path
              return outcome
            end
            unless outcome.equal?(DROP) || outcome.nil?
              insert_path(state[:item_hash], path, outcome)
            end
            state[:path_index] += 1
          end
          state[:result][state[:key]] = state[:item_hash] unless state[:item_hash].empty?
          state[:entry_started] = false
          state[:entry_index] += 1
        end
        finish_row(frame, state[:result])
      end

      def setup_child_map_paths(row, state)
        value_row = nil
        path_entries = []
        row.child_mappings.each do |attr_name, path|
          wire = row.wire_names[attr_name] || attr_name
          effective = row.paths[attr_name] || path
          child_row = state[:child_row_by_wire][wire]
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
        state[:value_row] = value_row
        state[:path_entries] = path_entries
      end

      def child_conversion(child_row, value)
        return [:value, nil] if value.nil?

        case child_row.kind
        when :scalar
          [:value, convert_scalar(child_row, value)]
        when :model, :child_map
          [:request, ConvertRequest.new(kind: :row, row: child_row, value: value)]
        else
          [:value, value]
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
    end
  end
end
