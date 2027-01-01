# frozen_string_literal: true

module Lutaml
  module Native
    # Rebuilds Ruby model instances from the attribute-keyed Hash the
    # native executor's `hydrate_kv` returns, mirroring the Ruby compiled
    # key-value group lane's construction seam:
    #
    #   * `allocate_for_walk` seeds constructor-equivalent state,
    #   * writers cast assigned values and clear using-default marks,
    #   * absent keys follow the compiled absent action's writer-skip rule
    #     (a nil derived value leaves an untouched seed untouched),
    #   * nested models are built bottom-up from their plan node and the
    #     original document slice,
    #   * children are linked to their parent/root (except frozen ones),
    #   * unmapped extras are merged from the original document keys.
    #
    # Classes overriding `self.new`, `allocate_for_walk`, or
    # `init_walk_state` are refused by the plan builder; a class with its
    # own `initialize` is constructed through the seeded `allocate_for_walk`
    # path above, the same seam the Ruby lanes use.
    #
    # The traversal uses explicit heap stacks so documents up to
    # `Lutaml::Native::MAX_NATIVE_DEPTH` levels do not consume Ruby VM
    # stack frames.
    class KvInstantiator
      class ShapeMismatch < StandardError; end

      Request = ::Struct.new(:node, :input_hash, :register, :raw_document, keyword_init: true)
      Op = ::Struct.new(:kind, :symbol, :value, :items, :collection, keyword_init: true)
      Pending = ::Struct.new(:op, :position, :results, keyword_init: true)
      Frame = ::Struct.new(
        :node, :input_hash, :instance, :children, :applied, :ops, :op_index,
        :pending, :raw_document, keyword_init: true
      )

      def self.instantiate(entry, hydrated, format:, document: nil)
        new(entry, format).instantiate(
          entry.root_node, hydrated, entry.root_instance_register,
          raw_document: document
        )
      end

      def initialize(entry, format)
        @entry = entry
        @format = format
      end

      def instantiate(node, hash, instance_register, raw_document: nil)
        stack = [build_frame(node, hash, instance_register, raw_document)]
        result = nil
        until stack.empty?
          frame = stack.last
          request = next_step(frame)
          if request == :done
            stack.pop
            result = finalize_frame(frame)
            receive_child(stack.last, result) if stack.last
          else
            stack << build_frame(
              request.node, request.input_hash, request.register,
              request.raw_document
            )
          end
        end
        result
      end

      private

      def build_frame(node, hash, instance_register, raw_document)
        raise ShapeMismatch, "hydrated node must be a Hash" unless hash.is_a?(::Hash)

        klass = node.model_class
        present = present_wires(raw_document)
        instance = klass.allocate_for_walk(instance_register)
        applied = {}
        ops = []

        node.rows.each do |row|
          next if row.kind == :unmapped

          attribute = row.attribute
          symbol = attribute.to_sym
          next unless hash.key?(symbol)
          next if applied[symbol]

          value = hash[symbol]
          applied[symbol] = true
          if row.kind == :scalar && row.builtin == "hash" &&
              wire_present?(raw_document, row.wire)
            # Hash-typed values keep their original Ruby key objects; the
            # neutral conversion stringifies symbol keys, so take the
            # document's original value and let the writer cast it.
            value = wire_value(raw_document, row.wire)
          end
          if !(present.nil? || present[row.wire]) &&
              value.nil? && !instance.using_default?(symbol)
            # Ruby's absent `:set` path skips the writer when the seed's
            # using-default mark was already cleared; writing nil here would
            # only add mutation-flag/setter side effects the Ruby lane does
            # not have.
            next
          end

          build_ops(row, symbol, value, raw_document).each { |op| ops << op }
        end

        Frame.new(
          node: node, input_hash: hash, instance: instance, children: [],
          applied: applied, ops: ops, op_index: 0, pending: nil,
          raw_document: raw_document
        )
      end

      def build_ops(row, symbol, value, raw_document)
        case row.kind
        when :scalar
          [Op.new(kind: :assign, symbol: symbol, value: value)]
        when :model
          build_model_ops(row, symbol, value, raw_document)
        when :child_map
          build_child_map_ops(row, symbol, value, raw_document)
        else
          raise ShapeMismatch, "unknown row kind #{row.kind.inspect}"
        end
      end

      def build_model_ops(row, symbol, value, raw_document)
        return [Op.new(kind: :assign, symbol: symbol, value: nil)] if value.nil?

        raw_value = wire_value(raw_document, row.wire)
        if row.collection
          items = value.is_a?(::Array) ? value : [value]
          raw_items = if raw_value.is_a?(::Array)
                        raw_value
                      elsif raw_value.nil?
                        []
                      else
                        [raw_value]
                      end
          requests = items.each_with_index.map do |item, index|
            item.nil? ? nil : child_request(row, item, raw_items[index])
          end
          [Op.new(kind: :children, symbol: symbol, items: requests, collection: true)]
        else
          [Op.new(
            kind: :children, symbol: symbol,
            items: [child_request(row, value, raw_value)], collection: false
          )]
        end
      end

      def build_child_map_ops(row, symbol, value, raw_document)
        return [Op.new(kind: :assign, symbol: symbol, value: nil)] if value.nil?

        items = value.is_a?(::Array) ? value : [value]
        # A root mapping row reads the whole document as its keyed map.
        raw_map = if row.root
                    raw_document
                  else
                    wire_value(raw_document, row.wire)
                  end
        entries = raw_map.is_a?(::Hash) ? raw_map.to_a : []
        keys_only_active = row.keys_only && raw_map.is_a?(::Hash) &&
          raw_map.values.all?(::Hash)
        requests = items.each_with_index.map do |item, index|
          next nil if item.nil?

          key, child_value = entries[index]
          raw_child = build_child_map_raw_document(
            row, key, child_value, keys_only_active
          )
          child_request(row, item, raw_child)
        end
        [Op.new(kind: :children, symbol: symbol, items: requests, collection: true)]
      end

      def child_request(row, value, raw_document)
        raise ShapeMismatch, "model child must be a Hash" unless value.is_a?(::Hash)

        child_node = @entry.nodes.fetch(row.child_plan_id)
        register = row.child_instance_register || child_node.register
        Request.new(
          node: child_node, input_hash: value, register: register,
          raw_document: raw_document
        )
      end

      def next_step(frame)
        while frame.op_index < frame.ops.length
          op = frame.ops[frame.op_index]
          if op.kind == :assign
            frame.instance.public_send(:"#{op.symbol}=", op.value)
            frame.op_index += 1
            next
          end

          frame.pending ||= Pending.new(op: op, position: 0, results: [])
          pending = frame.pending
          if pending.position < op.items.length
            item = op.items[pending.position]
            if item.nil?
              pending.results << nil
              pending.position += 1
              next
            end
            return item
          end

          value = if op.collection
                    pending.results
                  else
                    pending.results.first
                  end
          frame.instance.public_send(:"#{op.symbol}=", value)
          frame.pending = nil
          frame.op_index += 1
        end
        :done
      end

      def receive_child(frame, child)
        frame.children << child
        frame.pending.results << child
        frame.pending.position += 1
      end

      def finalize_frame(frame)
        apply_unmapped(
          frame.node, frame.instance, frame.input_hash, frame.raw_document,
          frame.applied
        )
        attach_complement(frame)
        frame.children.each do |child|
          next if child.frozen?

          child.lutaml_parent = frame.instance
          child.lutaml_root ||= frame.instance.lutaml_root || frame.instance
        end
        frame.instance
      end

      def attach_complement(frame)
        return if frame.node.unmapped
        return unless frame.raw_document.is_a?(::Hash)
        return unless frame.instance.is_a?(::Lutaml::Model::Complementable)

        claimed = {}
        frame.node.rows.each do |row|
          next if row.kind == :unmapped

          claimed[row.wire.to_s] = true if row.wire
          names = row.rule.name
          Array(names).each { |name| claimed[name.to_s] = true }
        end
        ::Lutaml::KeyValue::ComplementSupport.assign_unknown_fields(
          frame.instance, frame.raw_document, claimed, @format
        )
      end

      def present_wires(raw_document)
        return nil unless raw_document.is_a?(::Hash)

        present = {}
        raw_document.each_key { |key| present[key.to_s] = true }
        present
      end

      def wire_value(document, wire)
        return nil unless document.is_a?(::Hash)
        return document[wire] if document.key?(wire)

        symbol = wire.to_sym
        document.key?(symbol) ? document[symbol] : nil
      end

      def wire_present?(document, wire)
        return false unless document.is_a?(::Hash)
        return true if document.key?(wire)

        document.key?(wire.to_sym)
      end

      def build_child_map_raw_document(row, key, child_value, keys_only_active)
        doc = {}
        row.child_mappings.each_key do |attr_name|
          wire = row.wire_names[attr_name] || attr_name
          path = row.paths[attr_name] || row.child_mappings[attr_name]
          doc[wire] = extract_child_path(path, key, child_value)
        end
        if keys_only_active && child_value.is_a?(::Hash)
          child_value.each { |child_key, value| doc[child_key] = value }
        end
        doc
      end

      def extract_child_path(path, key, value)
        return key if path == "key"
        return value if path == "value"

        parts = path.is_a?(::Array) ? path : [path.to_s]
        parts.reduce(value) do |current, part|
          return nil unless current.is_a?(::Hash)

          wire_value(current, part)
        end
      end

      def apply_unmapped(node, instance, hash, raw_document, applied)
        unmapped = node.unmapped
        return unless unmapped

        target = unmapped[:target]
        symbol = target.to_sym

        if raw_document.is_a?(::Hash)
          claimed = {}
          unmapped[:claimed].each { |key| claimed[key] = true }
          extras = nil
          raw_document.each do |key, value|
            next if claimed[key.to_s]

            (extras ||= {})[key] = value
          end
          return unless extras

          existing = instance.public_send(symbol)
          merged = existing.is_a?(::Hash) ? existing.merge(extras) : extras
          instance.public_send(:"#{symbol}=", merged)
          return
        end

        return if applied[symbol]
        return unless hash.key?(symbol)

        instance.public_send(:"#{symbol}=", hash[symbol])
      end
    end
  end
end
