# frozen_string_literal: true

module Lutaml
  module Model
    module Serialize
      # Per-instance dirty-set tracking for incremental projection
      # (editing rung 3). The compiled writers already route every value
      # write through {Builder#record_mutation} /
      # {Builder#record_mutation_collection}; these methods extend that
      # entry point with a plain `Array` of `[attribute, kind, index]`
      # entries, armed by a full render (or an explicit delta snapshot).
      #
      # No tracking state is allocated for an instance that has never
      # been through a full render — the batch parse/serialize paths pay
      # only one nil ivar check per writer call.
      module DeltaTracking
        EMPTY_DELTA_ENTRIES = [].freeze

        # Whether this instance has been armed for dirty tracking.
        def __lutaml_delta_armed?
          @__lutaml_delta_armed__ == true
        end

        # Arm a single instance node: allocate the dirty array once.
        # Nested graph arming/wiring is performed by
        # Lutaml::Model::Delta.arm_graph.
        def __lutaml_delta_arm_node!
          return self if @__lutaml_delta_armed__

          @__lutaml_delta_armed__ = true
          @__lutaml_dirty__ = []
          self
        end

        def __lutaml_delta_dirty_entries!
          @__lutaml_dirty__ || EMPTY_DELTA_ENTRIES
        end

        def __lutaml_delta_dirty?
          dirty = @__lutaml_dirty__
          !dirty.nil? && !dirty.empty?
        end

        def __lutaml_delta_mark_baseline_epoch!
          @__lutaml_delta_epoch__ = Lutaml::Model::Delta.epoch
          self
        end

        def __lutaml_delta_baseline_epoch_fresh?
          @__lutaml_delta_epoch__ == Lutaml::Model::Delta.epoch
        end

        # Public read accessors for the dirty set.
        def lutaml_dirty?
          __lutaml_delta_dirty?
        end
        alias dirty? lutaml_dirty?

        def lutaml_dirty_entries
          __lutaml_delta_dirty_entries!
        end
        alias dirty_entries lutaml_dirty_entries
        alias dirty_set lutaml_dirty_entries

        def dirty_attributes
          __lutaml_delta_dirty_entries!.map { |entry| entry[0] }.uniq
        end
        alias lutaml_dirty_attributes dirty_attributes

        def clear_lutaml_dirty!
          @__lutaml_dirty__&.clear
          self
        end
        alias clear_dirty! clear_lutaml_dirty!

        # Internal clear used by a full render baseline.
        def __lutaml_delta_clear!
          @__lutaml_dirty__&.clear
          nil
        end

        # Wire this instance to its owning model so a mutation here
        # propagates up to the owner's affected attribute/index.
        def __lutaml_delta_wire!(parent, attribute_name, index)
          @__lutaml_delta_parent__ = parent
          @__lutaml_delta_parent_attribute__ = attribute_name
          @__lutaml_delta_parent_index__ = index
          self
        end

        def __lutaml_delta_parent!
          @__lutaml_delta_parent__
        end

        def __lutaml_delta_parent_attribute!
          @__lutaml_delta_parent_attribute__
        end

        def __lutaml_delta_parent_index!
          @__lutaml_delta_parent_index__
        end

        # Record one change entry. Entry kinds:
        #   :value — the attribute value itself changed (write, replacement,
        #            collection structural mutation, or default-hash write)
        #   :child — a singular nested model owned by the attribute changed
        #   :item  — a collection item at `index` changed
        def __lutaml_delta_mark!(attribute_name, kind = :value, index = nil)
          dirty = @__lutaml_dirty__
          return nil unless dirty

          dirty << [attribute_name, kind, index]
          Lutaml::Model::Delta.propagate_from(self)
          nil
        end

        # Called by the generated writers (through
        # Builder#record_mutation / #record_mutation_collection) once
        # armed. The stored value is attached so a replacement subtree is
        # ready for later nested mutations.
        def __lutaml_delta_record_mutation!(attribute_name, fallback = nil)
          __lutaml_delta_mark!(attribute_name, :value, nil)
          stored = __lutaml_delta_read_stored!(attribute_name)
          if stored.nil?
            stored = fallback
          end
          if Lutaml::Model::Delta.attachable?(stored)
            Lutaml::Model::Delta.attach_value(
              self, attribute_name, stored, nil, nil
            )
          end
          nil
        end

        # Called when a mutable default object (TrackingDefaultHash or a
        # default nested model) was mutated in place (#1272): the owner's
        # attribute is dirty as a value change.
        def __lutaml_delta_mark_default_mutation!(attribute_name)
          __lutaml_delta_mark!(attribute_name, :value, nil)
        end

        def __lutaml_delta_mark_default_hash!(attribute_name)
          __lutaml_delta_mark!(attribute_name, :value, nil)
        end

        # Yield every attribute that currently holds stored state, using
        # the compiled raw readers so no lazy collection is materialized
        # while the graph is armed or cleared. The reader plan is
        # precomputed per (class, register) — resolving the reader name
        # per attribute per armed instance allocated a fresh string and
        # symbol.
        def __lutaml_delta_each_stored_attribute!
          plan = self.class.delta_arming_read_plan(lutaml_register)
          return unless plan

          uninitialized = Lutaml::Model::UninitializedClass.instance
          lazy_empty = Lutaml::Model::Serialize::LAZY_EMPTY_COLLECTION
          readers, exotic = plan
          readers.each do |name, reader|
            value = public_send(reader)
            next if value.nil?
            next if value.equal?(uninitialized)
            next if value.equal?(lazy_empty)

            yield name, value
          end
          exotic.each do |name|
            value = public_send(name)
            next if value.nil?
            next if value.equal?(uninitialized)
            next if value.equal?(lazy_empty)

            yield name, value
          end
        end

        # Use the compiled raw reader when one exists (plain identifier
        # names), so arming never materializes a lazy collection; exotic
        # names fall back to the public reader. The reader map is the
        # class's precomputed delta arming plan.
        def __lutaml_delta_read_stored!(attribute_name)
          plan = self.class.delta_arming_read_plan(lutaml_register)
          readers = plan && plan[0]
          reader = readers && (
            readers[attribute_name] ||
            if attribute_name.is_a?(::Symbol)
              readers[attribute_name.to_s]
            else
              readers[attribute_name.to_sym]
            end
          )
          return public_send(reader) if reader

          public_send(attribute_name)
        end

        # Instance-level delta put delegating to the class API.
        def delta_put(previous_document, format: :hash, **options)
          self.class.delta_put(
            previous_document, self, format: format, **options
          )
        end

        def delta_snapshot(format: :hash, **options)
          self.class.delta_snapshot(self, format: format, **options)
        end
      end

      # Class-level incremental projection API. Included into
      # Serialize::ClassMethods so every model class answers
      # `Model.delta_put(previous_document, instance, format: ...)`.
      module DeltaProjection
        # Whether the format lane implements delta put (the key-value
        # compiled lanes: Hash, JSON, YAML, TOML).
        def delta_supported?(format = :hash)
          Lutaml::Model::Delta.supported_format?(format)
        end

        # The named opt-out clause for a format lane that does not
        # implement incremental projection.
        def delta_opt_out_clause(format = :hash)
          Lutaml::Model::Delta.opt_out_clause_for(format)
        end

        # Capture a full render as a delta snapshot.
        def delta_snapshot(instance, format: :hash, **options)
          snapshot_options = options.dup
          document = to(format, instance, options.dup)
          Lutaml::Model::Delta::Snapshot.new(
            document: document,
            format: format,
            options: snapshot_options,
          )
        end

        # Emit a delta document for `instance` relative to a previous
        # full emission. `previous_document` may be:
        #
        #   * a Hash (the emitted key-value document tree),
        #   * a String (the previous serialized JSON/YAML/TOML output),
        #   * a {Lutaml::Model::Delta::Snapshot} from `delta_snapshot`,
        #   * nil (falls back to a full render).
        #
        # Returns the same shape as the input: a Hash for a Hash input
        # and a String for a String input. The returned document is
        # value-identical to a full emission of the instance's current
        # state; unchanged subtrees are shared from the previous document
        # rather than re-emitted.
        #
        # Formats outside the key-value compiled lanes (notably XML) opt
        # out explicitly and raise {DeltaUnsupportedError} naming the
        # capability clause; they never silently return a partial splice.
        def delta_put(previous_document, instance, format: :hash, **options)
          format = format.to_sym

          if previous_document.is_a?(Lutaml::Model::Delta::Snapshot)
            snapshot = previous_document
            format = snapshot.format.to_sym if snapshot.format
            previous_document = snapshot.document
            options = (snapshot.options || {}).merge(options)
          end

          unless Lutaml::Model::Delta.supported_format?(format)
            clause = Lutaml::Model::Delta.opt_out_clause_for(format)
            Lutaml::Model::Delta.opt_out!(clause)
            raise Lutaml::Model::DeltaUnsupportedError.new(format, clause)
          end

          unless instance.is_a?(self)
            raise Lutaml::Model::IncorrectModelError,
                  "delta_put instance is a '#{instance.class}' but should " \
                  "be a '#{self}'"
          end

          options = options.dup
          resolve_serialization_mapping_option(format, options)
          register = extract_register_id(
            options[:register] || instance.lutaml_register,
          )
          options[:register] = register
          pre_serialize_hook(format, register)
          ensure_child_imports_resolved!(register)

          return to(format, instance, options) if previous_document.nil?

          was_string = previous_document.is_a?(::String)
          parse_adapter = nil
          tree = if was_string
                   parse_options = options.dup
                   adapter_override = parse_options.delete(:adapter)
                   parse_adapter = resolve_adapter(format, adapter_override)
                   if parse_adapter.nil?
                     raise Lutaml::Model::FormatAdapterNotSpecifiedError.new(
                       format,
                     )
                   end
                   parse_adapter.parse(previous_document, parse_options)
                 else
                   previous_document
                 end

          unless tree.is_a?(::Hash)
            return was_string ? to(format, instance, options) : as(format, instance, options)
          end

          transformation = transformation_for(
            format, register, mapping: options[:mappings]
          )
          unless transformation.is_a?(Lutaml::KeyValue::Transformation)
            clause = :transformation_not_compiled_for_delta
            Lutaml::Model::Delta.opt_out!(clause)
            raise Lutaml::Model::DeltaUnsupportedError.new(format, clause)
          end

          if instance.__lutaml_delta_armed? &&
              !instance.__lutaml_delta_baseline_epoch_fresh?
            Lutaml::Model::Delta.opt_out!(:delta_baseline_invalidated)
            if was_string
              return to(format, instance, options)
            end

            Lutaml::Model::Delta.prepare_full_render(instance)
            full = transformation.transform(instance, options)
            Lutaml::Model::Delta.finish_full_render(instance)
            return full
          end

          updated = transformation.emit_delta(tree, instance, options)

          if was_string
            return previous_document if updated.equal?(tree)

            render_delta_tree(
              format, updated, instance, options, parse_adapter
            )
          else
            updated
          end
        end

        private

        # Re-serialize a spliced document tree through the same adapter
        # path a full `to_<format>` uses, so string parity holds.
        def render_delta_tree(format, tree, instance, options, parse_adapter)
          render_options = options.dup
          adapter_override = render_options.delete(:adapter)
          render_options[:_adapter_override] = true if adapter_override
          adapter = if adapter_override
                      resolve_adapter(format, adapter_override)
                    elsif parse_adapter
                      parse_adapter
                    else
                      resolve_adapter(format, nil)
                    end
          raise Lutaml::Model::FormatAdapterNotSpecifiedError.new(format) if adapter.nil?

          render_options = prepare_to_options(
            format, instance, render_options
          )
          document = adapter.new(tree, register: render_options[:register])
          document.public_send(:"to_#{format}", render_options)
        end
      end
    end
  end
end
