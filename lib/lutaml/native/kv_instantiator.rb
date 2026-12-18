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
    # Classes with custom construction hooks are refused by the plan
    # builder, so this instantiator only sees standard classes.
    class KvInstantiator
      class ShapeMismatch < StandardError; end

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
        raise ShapeMismatch, "hydrated node must be a Hash" unless hash.is_a?(::Hash)

        klass = node.model_class
        present = present_wires(raw_document)
        instance = klass.allocate_for_walk(instance_register)
        children = []
        applied = {}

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

          built = build_row_value(row, value, children, raw_document)
          instance.public_send(:"#{symbol}=", built)
        end

        apply_unmapped(node, instance, hash, raw_document, applied)

        children.each do |child|
          next if child.frozen?

          child.lutaml_parent = instance
          child.lutaml_root ||= instance.lutaml_root || instance
        end
        instance
      end

      private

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

      def build_row_value(row, value, children, raw_document)
        case row.kind
        when :scalar
          value
        when :model
          if value.nil?
            nil
          else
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
              items.each_with_index.map do |item, index|
                item.nil? ? nil : build_child(row, item, children, raw_items[index])
              end
            else
              build_child(row, value, children, raw_value)
            end
          end
        when :child_map
          if value.nil?
            nil
          else
            items = value.is_a?(::Array) ? value : [value]
            raw_map = wire_value(raw_document, row.wire)
            entries = raw_map.is_a?(::Hash) ? raw_map.to_a : []
            keys_only_active = row.keys_only && raw_map.is_a?(::Hash) &&
              raw_map.values.all?(::Hash)
            items.each_with_index.map do |item, index|
              next nil if item.nil?

              key, child_value = entries[index]
              raw_child = build_child_map_raw_document(
                row, key, child_value, keys_only_active
              )
              build_child(row, item, children, raw_child)
            end
          end
        else
          raise ShapeMismatch, "unknown row kind #{row.kind.inspect}"
        end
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

      def build_child(row, value, children, raw_document)
        raise ShapeMismatch, "model child must be a Hash" unless value.is_a?(::Hash)

        child_node = @entry.nodes.fetch(row.child_plan_id)
        register = row.child_instance_register || child_node.register
        child = instantiate(child_node, value, register, raw_document: raw_document)
        children << child
        child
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
