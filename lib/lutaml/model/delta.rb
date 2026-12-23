# frozen_string_literal: true

module Lutaml
  module Model
    # SOTA Rung 3 — incremental projection (delta put).
    #
    # The key-value compiled lanes (Hash, JSON, YAML, TOML) track which
    # attributes of an instance changed after a full render. A delta put
    # re-renders only the affected subtrees and splices them into the
    # previous emitted document tree, yielding a document value-identical
    # to a full emission of the same end state.
    #
    # Dirty tracking state lives in plain arrays and ivars on the model
    # instances themselves — no per-mutation WeakMap entry and no
    # per-mutation allocation beyond the small `[attribute, kind, index]`
    # entry pushed while an instance is armed (armed instances are those
    # that have been through a full render / delta baseline).
    #
    # Lanes outside the key-value compiled lanes opt out explicitly with
    # a named clause. Unsupported XML (and other) formats raise
    # {DeltaUnsupportedError} naming the clause; key-value models whose
    # mapping uses a shape that cannot be re-emitted subtree-by-subtree
    # fall back to a full emission and record the clause through
    # {opt_out!}. Neither path ever silently mis-emits a partial document.
    module Delta
      SUPPORTED_FORMATS = %i[hash json yaml toml].freeze

      # Explicit opt-out clauses naming the unsupported capability.
      FORMAT_OPT_OUT_CLAUSES = {
        xml: :xml_lane_not_compiled_for_delta,
        jsonl: :jsonl_stream_lane_not_compiled_for_delta,
        yamls: :yamls_stream_lane_not_compiled_for_delta,
        vformat: :vformat_lane_not_compiled_for_delta,
        jsonld: :rdf_lane_not_compiled_for_delta,
        turtle: :rdf_lane_not_compiled_for_delta,
      }.freeze

      DEFAULT_OPT_OUT_CLAUSE = :incremental_projection_unsupported

      ARMED_IVAR = :@__lutaml_delta_armed__
      DIRTY_IVAR = :@__lutaml_dirty__
      PARENT_IVAR = :@__lutaml_delta_parent__
      PARENT_ATTRIBUTE_IVAR = :@__lutaml_delta_parent_attribute__
      PARENT_INDEX_IVAR = :@__lutaml_delta_parent_index__
      EPOCH_IVAR = :@__lutaml_delta_epoch__
      EPOCH_SLOT = :__lutaml_delta_epoch__
      @shared_epoch = 0

      # A snapshot returned by `Model#delta_snapshot`; carries the
      # document emitted by the full render plus the format/options that
      # produced it so a delta put can render string formats identically.
      Snapshot = ::Struct.new(:document, :format, :options, keyword_init: true)

      # In-place mutation interception for model collection Arrays. The
      # array is extended in place (preserving its identity for callers
      # that keep a reference) and reports mutating calls to its owning
      # model. Only armed models bind their collections.
      module CollectionTracking
        def __lutaml_delta_bind_collection__(owner, attribute_name)
          @__lutaml_delta_collection_owner__ = owner
          @__lutaml_delta_collection_attribute__ = attribute_name
          self
        end

        def __lutaml_delta_collection_changed__
          owner = @__lutaml_delta_collection_owner__
          return self unless owner

          owner.__lutaml_delta_mark!(
            @__lutaml_delta_collection_attribute__, :value, nil
          )
          self
        end

        def <<(value)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def push(*values)
          result = super
          __lutaml_delta_collection_changed__
          result
        end
        alias append push

        def unshift(*values)
          result = super
          __lutaml_delta_collection_changed__
          result
        end
        alias prepend unshift

        def insert(index, *values)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def []=(*args)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def concat(*arrays)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def replace(other)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def clear
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def delete(value)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def delete_at(index)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def slice!(*args)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def delete_if(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def reject!(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def select!(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end
        alias filter! select!

        def keep_if(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def pop(*args)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def shift(*args)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def fill(*args, &block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def sort!(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def sort_by!(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def reverse!(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def rotate!(*args)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def shuffle!(*args, &block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def uniq!(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def compact!(*args)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def flatten!(*args)
          result = super
          __lutaml_delta_collection_changed__
          result
        end

        def map!(&block)
          result = super
          __lutaml_delta_collection_changed__
          result
        end
        alias collect! map!
      end

      class << self
        def supported_format?(format)
          SUPPORTED_FORMATS.include?(format.to_sym)
        end

        def opt_out_clause_for(format)
          format = format.to_sym
          FORMAT_OPT_OUT_CLAUSES.fetch(format) do
            :"#{format}_format_not_compiled_for_delta"
          end
        end

        # Record why an unsupported capability fell back / opted out.
        # Mirrors the opt-out histogram convention used by the XML plan
        # compiler; the count is cheap and only touched on fallback.
        def opt_out!(clause)
          return nil unless Lutaml::Model::RactorContext.main?

          opt_out_stats[clause] += 1
          nil
        end

        def opt_out_stats
          @opt_out_stats ||= ::Hash.new(0)
        end

        def reset_opt_out_stats!
          @opt_out_stats = ::Hash.new(0)
        end

        # Global baseline epoch. A delta baseline (the document a full
        # render produced) records this epoch; invalidating conversion
        # caches / compiled transforms advances it, so a stale previous
        # document can never be spliced against a changed mapping — the
        # delta put falls back to a full emission instead.
        def epoch
          if Lutaml::Model::RactorContext.main?
            @epoch ||= @shared_epoch
          else
            Lutaml::Model::RactorContext.local(EPOCH_SLOT, @shared_epoch)
          end
        end

        def invalidate!
          if Lutaml::Model::RactorContext.main?
            @epoch = epoch + 1
            @shared_epoch = @epoch
            reset_opt_out_stats!
          else
            Lutaml::Model::RactorContext.local_set(EPOCH_SLOT, epoch + 1)
          end
          nil
        end

        # Arm the instance and every reachable nested model for dirty
        # tracking, and wire parent links so a nested mutation propagates
        # to its owners. Explicit work stack: a deeply nested tree must not
        # bound arming by the VM stack. Idempotent for an already-armed
        # graph.
        def arm_graph(instance, seen = nil)
          return instance unless instance.is_a?(Lutaml::Model::Serialize)
          return instance if instance.frozen?

          seen ||= {}.compare_by_identity
          stack = [[instance, nil, nil, nil]]
          until stack.empty?
            value, owner, attribute, index = stack.pop
            case value
            when Lutaml::Model::Serialize
              next if value.frozen?

              value.__lutaml_delta_wire!(owner, attribute, index) if owner
              next if seen[value]

              seen[value] = true
              next if value.__lutaml_delta_armed?

              value.__lutaml_delta_arm_node!
              value.__lutaml_delta_each_stored_attribute! do |name, attr_value|
                push_armable(stack, name, attr_value, value, seen)
              end
            when ::Array
              next if value.frozen?

              bind_collection(value, owner, attribute)
              value.each_with_index do |item, item_index|
                next unless attachable?(item)

                stack << [item, owner, attribute, item_index]
              end
            when ::Hash
              value.each_value do |item|
                next unless attachable?(item)

                stack << [item, owner, attribute, nil]
              end
            end
          end
          instance
        end

        # Attach a stored attribute value to its owner: nested models get
        # parent links and arm their own graph; Arrays are bound to the
        # owner so in-place mutations mark the owning attribute dirty.
        # Explicit work stack (same depth-discipline as arm_graph).
        def attach_value(owner, attribute_name, value, index = nil,
                         seen = nil)
          return unless attachable?(value)

          seen ||= {}.compare_by_identity
          stack = [[value, owner, attribute_name, index]]
          until stack.empty?
            current, current_owner, current_attribute, current_index =
              stack.pop
            case current
            when Lutaml::Model::Serialize
              next if current.frozen?

              current.__lutaml_delta_wire!(
                current_owner, current_attribute, current_index
              )
              next if seen[current]

              seen[current] = true
              next if current.__lutaml_delta_armed?

              current.__lutaml_delta_arm_node!
              current.__lutaml_delta_each_stored_attribute! do |name, attr_value|
                push_armable(stack, name, attr_value, current, seen)
              end
            when ::Array
              next if current.frozen?

              bind_collection(current, current_owner, current_attribute)
              current.each_with_index do |item, item_index|
                next unless attachable?(item)

                stack << [
                  item, current_owner, current_attribute, item_index
                ]
              end
            when ::Hash
              current.each_value do |item|
                next unless attachable?(item)

                stack << [item, current_owner, current_attribute, nil]
              end
            end
          end
          nil
        end

        def push_armable(stack, attribute, value, owner, _seen)
          case value
          when Lutaml::Model::Serialize
            stack << [value, owner, attribute, nil]
          when ::Array
            stack << [value, owner, attribute, nil]
          when ::Hash
            stack << [value, owner, attribute, nil]
          end
          nil
        end

        def attachable?(value)
          value.is_a?(Lutaml::Model::Serialize) ||
            value.is_a?(::Array) || value.is_a?(::Hash)
        end

        def bind_collection(array, owner, attribute_name)
          return array unless array.is_a?(::Array)
          return array if array.frozen?

          unless array.is_a?(CollectionTracking)
            array.extend(CollectionTracking)
          end
          array.__lutaml_delta_bind_collection__(owner, attribute_name)
          array
        end

        # Clear dirty sets across the reachable graph. Called when a full
        # render establishes a new baseline. Explicit work stack.
        def clear_graph(instance, seen = nil)
          return unless instance.is_a?(Lutaml::Model::Serialize)

          seen ||= {}.compare_by_identity
          stack = [instance]
          until stack.empty?
            current = stack.pop
            case current
            when Lutaml::Model::Serialize
              next if seen[current]

              seen[current] = true
              current.__lutaml_delta_clear!
              current.__lutaml_delta_each_stored_attribute! do |_name, value|
                push_clearable(stack, value, seen)
              end
            when ::Array
              next if seen[current]

              seen[current] = true
              current.each { |item| push_clearable(stack, item, seen) }
            when ::Hash
              next if seen[current]

              seen[current] = true
              current.each_value { |item| push_clearable(stack, item, seen) }
            end
          end
          nil
        end

        def push_clearable(stack, value, seen)
          return unless attachable?(value)
          return if seen[value]

          stack << value
        end

        # Prepare a full render: arm the graph once and clear any
        # accumulated dirty entries (the render is a new baseline).
        def prepare_full_render(instance)
          return unless instance.is_a?(Lutaml::Model::Serialize)
          return if instance.frozen?

          arm_graph(instance) unless instance.__lutaml_delta_armed?
          clear_graph(instance) if instance.__lutaml_delta_dirty?
          instance.__lutaml_delta_mark_baseline_epoch!
          nil
        end

        # Finish a full render: clear dirty entries recorded during it
        # (e.g. lazy delegate materialization) and refresh the baseline
        # epoch; keep the graph armed for subsequent mutations.
        def finish_full_render(instance)
          return unless instance.is_a?(Lutaml::Model::Serialize)
          return if instance.frozen?
          return unless instance.__lutaml_delta_armed?

          instance.__lutaml_delta_mark_baseline_epoch!
          clear_graph(instance) if instance.__lutaml_delta_dirty?
          nil
        end

        # Propagate a mutation on a nested instance to its owners, marking
        # the owning attribute (and collection index) dirty so delta
        # emission reaches the changed subtree from the root.
        def propagate_from(instance)
          child = instance
          seen = nil
          loop do
            parent = child.__lutaml_delta_parent!
            break unless parent.is_a?(Lutaml::Model::Serialize)
            break unless parent.__lutaml_delta_armed?

            attribute = child.__lutaml_delta_parent_attribute!
            index = child.__lutaml_delta_parent_index!
            dirty = parent.__lutaml_delta_dirty_entries!
            dirty << if index.nil?
                       [attribute, :child, nil]
                     else
                       [attribute, :item, index]
                     end

            grandparent = parent.__lutaml_delta_parent!
            break unless grandparent.is_a?(Lutaml::Model::Serialize)

            seen ||= {}.compare_by_identity
            seen[parent] = true
            break if seen[grandparent]

            child = parent
          end
          nil
        end
      end
    end
  end
end
