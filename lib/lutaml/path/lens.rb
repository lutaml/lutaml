# frozen_string_literal: true

module Lutaml
  module Path
    # One resolved address: the value, its parent container, and the key
    # (attribute symbol, hash key, or array index) under which it lives.
    # A missing slot marks a terminal write target that does not exist
    # yet (a new hash key or an array append position).
    class LensSlot
      attr_reader :parent, :key, :value, :element_type

      def initialize(parent:, key:, value:, element_type: nil, exists: true)
        @parent = parent
        @key = key
        @value = value
        @element_type = element_type
        @exists = exists
        freeze
      end

      def exists?
        @exists
      end

      def missing?
        !@exists
      end
    end

    # Container reads and writes shared by the lens resolver and mutator.
    module LensAccess
      module_function

      def model_instance?(node)
        defined?(::Lutaml::Model::Serializable) &&
          node.is_a?(::Lutaml::Model::Serializable)
      end

      def serializable_type?(type)
        defined?(::Lutaml::Model::Serializable) &&
          type.is_a?(::Class) &&
          type <= ::Lutaml::Model::Serializable
      end

      def find_attribute(node, name)
        node.class.attributes.each_key.find { |attr| attr.to_s == name }
      end

      def infer_hash_key(hash, name)
        keys = hash.keys
        if !keys.empty? && keys.all?(::Symbol)
          name.to_sym
        elsif !keys.empty? && keys.all?(::Integer) && name.match?(/\A-?\d+\z/)
          name.to_i
        else
          name
        end
      end

      def model_slot(node, attr)
        metadata = node.class.attributes[attr]
        LensSlot.new(
          parent: node, key: attr, value: node.public_send(attr),
          element_type: collection_element_type(metadata)
        )
      end

      def collection_element_type(metadata)
        return nil unless metadata.collection?

        type = metadata.type
        serializable_type?(type) ? type : nil
      end

      def cast_for_slot(slot, value)
        type = slot.element_type
        return value unless value.is_a?(::Hash) && serializable_type?(type)

        type.from_hash(value)
      end

      def write(slot, value, path)
        return write_missing(slot, value, path) if slot.missing?

        assign(slot, value, path)
        value
      end

      def assign(slot, value, path)
        parent = slot.parent
        return parent[slot.key] = value if parent.is_a?(::Hash)
        return parent[slot.key] = cast_for_slot(slot, value) if parent.is_a?(::Array)
        return assign_model(slot, value, path) if model_instance?(parent)

        raise WriteError, "cannot write path #{path}: unsupported container"
      end

      def assign_model(slot, value, _path)
        slot.parent.public_send(:"#{slot.key}=", value)
      end

      def write_missing(slot, value, path)
        parent = slot.parent
        return parent[slot.key] = value if parent.is_a?(::Hash)
        return parent << cast_for_slot(slot, value) if parent.is_a?(::Array)

        raise WriteError, "cannot write path #{path}: unsupported container"
      end

      def remove(slot, path)
        parent = slot.parent
        return hash_delete(parent, slot.key, path) if parent.is_a?(::Hash)
        return parent.delete_at(slot.key) if parent.is_a?(::Array)
        return remove_model_attribute(parent, slot.key) if model_instance?(parent)

        raise WriteError, "cannot delete path #{path}: unsupported container"
      end

      def hash_delete(hash, key, path)
        unless hash.key?(key)
          raise MissingPathError,
                "path #{path} does not resolve to an existing node"
        end

        hash.delete(key)
      end

      def remove_model_attribute(model, attr)
        previous = model.public_send(attr)
        model.public_send(:"#{attr}=", nil)
        previous
      end

      def checked_insert_index(at, collection, path)
        return at if valid_insert_index?(at, collection)

        raise WriteError,
              "path #{path} insert index #{at.inspect} out of bounds " \
              "(0..#{collection.length})"
      end

      def valid_insert_index?(at, collection)
        at.is_a?(::Integer) && at >= 0 && at <= collection.length
      end
    end

    # Shallow merge helpers for hash and model targets.
    module LensMerge
      module_function

      def merge_into(current, value, path)
        if current.is_a?(::Hash) && value.is_a?(::Hash)
          merge_hash(current, value)
        elsif LensAccess.model_instance?(current)
          merge_model(current, value, path)
        else
          raise WriteError,
                "cannot merge #{value.class} into #{current.class} at path #{path}"
        end
      end

      def merge_hash(hash, value)
        value.each_pair do |key, item|
          target = hash.key?(key) ? key : matching_hash_key(hash, key)
          hash[target || LensAccess.infer_hash_key(hash, key.to_s)] = item
        end
      end

      def matching_hash_key(hash, key)
        hash.keys.find { |existing| existing.to_s == key.to_s }
      end

      def merge_model(model, value, path)
        merge_pairs(model, value, path).each_pair do |name, item|
          attr = LensAccess.find_attribute(model, name.to_s)
          raise WriteError, "unknown attribute #{name} on #{model.class}" unless attr

          model.public_send(:"#{attr}=", item)
        end
      end

      def merge_pairs(model, value, path)
        return value if value.is_a?(::Hash)
        return model_attribute_pairs(value) if LensAccess.model_instance?(value) && model.instance_of?(value.class)

        raise WriteError,
              "cannot merge #{value.class} into #{model.class} at path #{path}"
      end

      def model_attribute_pairs(model)
        model.class.attributes.each_key.to_h do |attr|
          [attr, model.public_send(attr)]
        end
      end
    end

    # Array and descendant slot enumeration for lens resolution.
    module LensCollections
      private

      def array_element_slots(slot)
        array = slot.value
        array.each_with_index.map do |value, index|
          LensSlot.new(parent: array, key: index, value: value,
                       element_type: slot.element_type)
        end
      end

      def array_index_slot(slot, index)
        array = slot.value
        return nil if index.negative? || index >= array.length

        LensSlot.new(parent: array, key: index, value: array[index],
                     element_type: slot.element_type)
      end

      def descendant_slots(slots)
        seen = {}.compare_by_identity
        result = []
        slots.each { |slot| collect_descendants(slot, seen, result) }
        result
      end

      def collect_descendants(slot, seen, result)
        child_slots(slot).each do |child|
          value = child.value
          next if value.nil?

          unless seen[value]
            seen[value] = true
            result << child
          end
          collect_descendants(child, seen, result)
        end
      end

      def child_slots(slot)
        node = slot.value
        return array_element_slots(slot) if node.is_a?(::Array)
        return hash_child_slots(node) if node.is_a?(::Hash)
        return model_child_slots(node) if LensAccess.model_instance?(node)

        []
      end

      def hash_child_slots(hash)
        hash.filter_map do |key, value|
          LensSlot.new(parent: hash, key: key, value: value)
        end
      end

      def model_child_slots(node)
        node.class.attributes.each_key.map do |attr|
          LensAccess.model_slot(node, attr)
        end
      end
    end

    # Step matching over slots: names, patterns, conditions, and wildcards.
    module LensMatching
      private

      def match_step(slot, step)
        return match_collection_step(slot, step) if slot.value.is_a?(::Array)

        matched = named_slots(slot, step.segment)
        step.condition? ? filter_after_condition(matched, step.condition) : matched
      end

      def match_collection_step(slot, step)
        return index_step_matches(slot, step) if concrete_index_step?(step)

        array_element_slots(slot).flat_map do |element|
          match_step(element, step)
        end
      end

      def index_step_matches(slot, step)
        target = array_index_slot(slot, step.name.to_i)
        return [] unless target

        return [] if step.condition? && !ConditionEvaluator.evaluate(step.condition, target.value)

        [target]
      end

      def concrete_index_step?(step)
        !step.pattern? && step.name.match?(/\A\d+\z/)
      end

      def named_slots(slot, segment)
        node = slot.value
        return hash_slots(node, segment) if node.is_a?(::Hash)
        return model_slots(node, segment) if LensAccess.model_instance?(node)

        []
      end

      def hash_slots(hash, segment)
        hash.filter_map do |key, value|
          next unless segment.match?(key.to_s)

          LensSlot.new(parent: hash, key: key, value: value)
        end
      end

      def model_slots(node, segment)
        node.class.attributes.each_key.filter_map do |attr|
          next unless segment.match?(attr.to_s)

          LensAccess.model_slot(node, attr)
        end
      end

      def filter_after_condition(slots, condition)
        candidates = slots.flat_map do |slot|
          if slot.value.is_a?(::Array)
            array_element_slots(slot)
          else
            [slot]
          end
        end
        filter_slots(candidates, condition)
      end

      def filter_slots(slots, condition)
        slots.select do |slot|
          ConditionEvaluator.evaluate(condition, slot.value)
        end
      end
    end

    # Concrete path navigation, including terminal creation targets.
    module LensConcrete
      private

      def concrete_target(root)
        current = [root_slot(root)]
        steps.each_with_index do |step, index|
          current = concrete_next(current, step, index == steps.length - 1)
        end
        ensure_single(current)
      end

      def concrete_next(current, step, allow_missing)
        next_slots = current.flat_map do |slot|
          concrete_step_matches(slot, step, allow_missing: allow_missing)
        end
        if next_slots.empty?
          raise MissingPathError,
                "path #{self} does not resolve to an existing address"
        end
        next_slots
      end

      def concrete_step_matches(slot, step, allow_missing:)
        node = slot.value
        if node.is_a?(::Array)
          concrete_array_matches(slot, step, allow_missing: allow_missing)
        elsif node.is_a?(::Hash)
          concrete_hash_matches(node, step, allow_missing: allow_missing)
        elsif LensAccess.model_instance?(node)
          concrete_model_matches(node, step)
        else
          []
        end
      end

      def concrete_model_matches(node, step)
        attr = LensAccess.find_attribute(node, step.name)
        attr ? [LensAccess.model_slot(node, attr)] : []
      end

      def concrete_array_matches(slot, step, allow_missing:)
        return concrete_array_index(slot, step, allow_missing) if step.name.match?(/\A\d+\z/)

        array_element_slots(slot).flat_map do |element|
          concrete_step_matches(element, step, allow_missing: allow_missing)
        end
      end

      def concrete_array_index(slot, step, allow_missing)
        array = slot.value
        index = step.name.to_i
        existing = array_index_slot(slot, index)
        return [existing] if existing
        return missing_append_slot(slot, index) if allow_missing && index == array.length

        []
      end

      def missing_append_slot(slot, index)
        [LensSlot.new(parent: slot.value, key: index, value: nil,
                      element_type: slot.element_type, exists: false)]
      end

      def concrete_hash_matches(hash, step, allow_missing:)
        keys = hash.keys.select { |key| key.to_s == step.name }
        return hash_key_slots(hash, keys) unless keys.empty?
        return [] unless allow_missing

        key = LensAccess.infer_hash_key(hash, step.name)
        [LensSlot.new(parent: hash, key: key, value: nil, exists: false)]
      end

      def hash_key_slots(hash, keys)
        keys.map do |key|
          LensSlot.new(parent: hash, key: key, value: hash[key])
        end
      end
    end

    # Resolves compiled lens steps against a root object, producing slots.
    class LensMatcher
      include LensCollections
      include LensMatching
      include LensConcrete

      def initialize(steps)
        @steps = steps
        freeze
      end

      def locate(root)
        slots = resolve_slots([root_slot(root)])
        return nil if slots.empty?

        ensure_single(slots)
      end

      def locate_for_write(root)
        return locate_dynamic_for_write(root) if dynamic_steps?

        concrete_target(root)
      end

      def locate_existing(root)
        slot = locate(root)
        if slot.nil? || slot.missing?
          raise MissingPathError,
                "path #{self} does not resolve to an existing node"
        end
        slot
      end

      private

      attr_reader :steps

      def root_slot(root)
        LensSlot.new(parent: nil, key: nil, value: root)
      end

      def locate_dynamic_for_write(root)
        slot = locate(root)
        if slot.nil?
          raise MissingPathError,
                "path #{self} does not resolve to an existing node"
        end

        slot
      end

      def dynamic_steps?
        steps.any? do |step|
          step.condition? || step.pattern? || step.deep_wildcard?
        end
      end

      def resolve_slots(slots)
        steps.reduce(slots) { |current, step| apply_step(current, step) }
      end

      def apply_step(slots, step)
        if step.deep_wildcard?
          matched = descendant_slots(slots)
          step.condition? ? filter_slots(matched, step.condition) : matched
        else
          slots.flat_map { |slot| match_step(slot, step) }
        end
      end

      def ensure_single(slots)
        return slots.first if slots.size <= 1

        raise AmbiguousPathError,
              "path #{self} is ambiguous: matches #{slots.size} nodes; " \
              "a view requires a single address"
      end

      def to_s
        steps.join(".")
      end
    end

    # A compiled, addressable path. Compilation happens once; the frozen
    # Lens is reusable against any root whose structure matches the path.
    #
    # A Lens resolves a path to at most one addressable slot — the value
    # plus its parent container and key — and supports get/put/delete and
    # collection insertion at that address. Paths with filters, patterns,
    # or deep wildcards are resolved dynamically and must match exactly one
    # node; ambiguous matches raise AmbiguousPathError. Writes through a
    # concrete path may create a missing final hash key or append at an
    # array's end, but never auto-vivify missing intermediate containers.
    class Lens
      attr_reader :steps

      def self.compile(path)
        return path if path.is_a?(self)

        parsed = normalize(path)
        new(parsed_steps(parsed), parsed.to_s)
      end

      def self.normalize(path)
        case path
        when InstancePath, ElementPath
          path
        when ::String
          Path.parse_instance(path)
        else
          raise ArgumentError,
                "path must be a String or parsed path, got #{path.class}"
        end
      end

      def self.parsed_steps(parsed)
        if parsed.is_a?(InstancePath)
          parsed.steps
        else
          parsed.segments.map { |segment| Step.new(segment) }
        end
      end

      def initialize(steps, text)
        @steps = Array(steps).freeze
        @text = text
        @matcher = LensMatcher.new(@steps)
        freeze
      end

      def to_s
        @text
      end

      def ==(other)
        other.instance_of?(self.class) && steps == other.steps
      end
      alias eql? ==

      def hash
        [self.class, steps].hash
      end

      def inspect
        "#<#{self.class} #{self}>"
      end

      # Returns a new Lens addressing `other` relative to this lens.
      def join(other)
        other = self.class.compile(other)
        self.class.new(steps + other.steps, "#{self}.#{other}")
      end

      # Reads the value at the path. Returns nil when the path matches no
      # node; raises AmbiguousPathError when it matches more than one.
      def get(root)
        slot = @matcher.locate(root)
        slot&.value
      end

      # Replaces the value at the path, creating a missing final hash key
      # or appending at an array's end. Returns the written value.
      def put(root, value)
        slot = @matcher.locate_for_write(root)
        LensAccess.write(slot, value, to_s)
        value
      end

      # Removes the addressed value (hash key, array element, or model
      # attribute set to nil). Returns the removed value.
      def delete(root)
        slot = @matcher.locate_existing(root)
        LensAccess.remove(slot, to_s)
      end

      # Inserts `value` into the collection addressed by the path. With
      # `at: nil` the value is appended; with `at: n` it is inserted at
      # index n. Returns the lens.
      def insert(root, value, at: nil)
        slot = @matcher.locate_existing(root)
        collection = slot.value
        raise WriteError, "path #{self} does not address a collection" unless collection.is_a?(::Array)

        insert_into(collection, LensAccess.cast_for_slot(slot, value), at)
        self
      end

      # Appends `value` to the collection addressed by the path.
      def append(root, value)
        insert(root, value)
      end

      # Shallow-merges `value` into the hash or model addressed by the
      # path. Returns the lens.
      def merge(root, value)
        slot = @matcher.locate_existing(root)
        LensMerge.merge_into(slot.value, value, self)
        self
      end

      private

      def insert_into(collection, value, at)
        if at.nil?
          collection << value
        else
          index = LensAccess.checked_insert_index(at, collection, to_s)
          collection.insert(index, value)
        end
      end
    end
  end
end
