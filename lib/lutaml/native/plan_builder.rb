# frozen_string_literal: true

module Lutaml
  module Native
    # Compiles a model class's key-value mapping/attribute metadata into
    # the wire plan graph consumed by the lutaml-rs executor.
    #
    # The builder rides the existing compiled key-value row plan
    # (`Lutaml::KeyValue::Transform.kv_group_plan`) so the eligibility
    # gates are exactly the Ruby compiled lane's gates, then adds the
    # native-lane requirements: portable builtin scalar types, supported
    # construction seams, and complete nested plan graphs.
    #
    # The returned `Result` carries the wire graph (plain Hash/Array/
    # String values) plus the Ruby-side metadata the instantiator and
    # emitter need (node/row tables). Nested plans are referenced by
    # identifier, never expanded inline, so recursive model graphs
    # compile as finite graphs.
    class PlanBuilder
      PLAN_VERSION = 1
      KV_FORMATS = %i[json yaml toml hash].freeze
      # Streaming plan formats. A JSONL/YAMLS plan compiles its rows from
      # the model's JSON/YAML mapping unless the model declares a dedicated
      # `jsonl` / `yamls` mapping (lutaml/lutaml#2138).
      STREAM_FORMATS = %i[jsonl yamls].freeze
      # Plan-level target that captures record keys outside the mapping for
      # streaming plans. The extension hands these keys to the Ruby model
      # complement seam during hydration and merges them back on emission
      # (lutaml/lutaml#2138). Keep in sync with STREAM_UNMAPPED_TARGET in
      # ext/lutaml_rs_native/src/stream_api.rs.
      STREAM_UNMAPPED_TARGET = "__lutaml_native_stream_complement__"
      PLAN_REF_KINDS = %i[model child_map].freeze

      # Ruby value types that map to a portable builtin identifier the
      # Rust executor casts. Only exact classes are accepted: a custom
      # `Type::Value` subclass owns its cast in Ruby and refuses.
      BUILTIN_TYPES = {
        ::Lutaml::Model::Type::String => "string",
        ::Lutaml::Model::Type::Integer => "integer",
        ::Lutaml::Model::Type::PositiveInteger => "positive_integer",
        ::Lutaml::Model::Type::NonNegativeInteger => "non_negative_integer",
        ::Lutaml::Model::Type::Float => "float",
        ::Lutaml::Model::Type::Boolean => "boolean",
        ::Lutaml::Model::Type::Symbol => "symbol",
        ::Lutaml::Model::Type::Date => "date",
        ::Lutaml::Model::Type::DateTime => "date_time",
        ::Lutaml::Model::Type::Time => "time",
        ::Lutaml::Model::Type::TimeWithoutDate => "time_without_date",
        ::Lutaml::Model::Type::Hash => "hash",
      }.freeze

      # Scalar builtins the native emission lane can round-trip without
      # Ruby format-specific scalar shaping beyond the seam's own
      # conversion table.
      EMITTABLE_BUILTINS = %w[
        string integer positive_integer non_negative_integer float
        boolean symbol date date_time time time_without_date hash
      ].freeze

      # render_empty policies the Rust plan can express: omitted (the
      # seam drops the attribute) and empty (the Rust emit keeps it).
      EMITTABLE_RENDER_EMPTY = %i[omitted empty].freeze
      EMITTABLE_RENDER_NIL = %i[omitted nil empty].freeze

      # Encoded default failure sentinel (distinct from a nil default).
      UNREPRESENTABLE = Object.new.freeze

      Node = Struct.new(
        :plan_id, :model_id, :model_class, :register, :rows, :unmapped,
        :wire_rows, keyword_init: true
      )

      Row = Struct.new(
        :kind, :wire, :attribute, :rule, :attr, :type_class, :builtin,
        :collection, :render_nil, :render_empty, :absent_action,
        :default, :empty_collection_default, :child_class,
        :child_plan_id, :child_instance_register, :child_register,
        :child_mappings, :wire_names, :paths, :keys_only, :attr_type,
        :root, :polymorphic_plan_ids, :polymorphic_child_plan_ids,
        keyword_init: true
      )

      # A compiled polymorphic row: the plan-wire `polymorphic_map`, the
      # referenced case plan ids (recursion guard), and the concrete class
      # -> plan id table the Ruby seam uses to follow a runtime child
      # through its case plan (size gate).
      PolymorphicWire = ::Struct.new(:wire, :class_plan_ids, :plan_ids,
                                     keyword_init: true)

      Result = Struct.new(
        :graph, :root_plan_id, :root_node, :nodes, :model_id, :format,
        :register, :root_instance_register, :emission_compatible,
        :emission_reason, :depth_guard, :wire_keys, :requires_fused,
        keyword_init: true
      )

      BuildFailure = ::Struct.new(:reason)

      def self.build(model_class, format, register)
        new(model_class, format, register).build
      end

      def initialize(model_class, format, register)
        @model_class = model_class
        @format = format.to_sym
        @register = register
        @nodes = {}
        @rows_to_plan_id = {}.compare_by_identity
        @queue = []
        @failure = nil
        @requires_fused = false
      end

      def build
        unless KV_FORMATS.include?(@format) || STREAM_FORMATS.include?(@format)
          return BuildFailure.new("format #{@format.inspect} is not a key-value format")
        end

        reason = construction_unsupported_reason(@model_class)
        return BuildFailure.new(reason) if reason

        rows = Lutaml::KeyValue::Transform.kv_group_plan(@model_class, @format, @register)
        unless rows
          reason = polymorphic_ineligibility_reason
          return BuildFailure.new(
            reason || "model #{model_name(@model_class)} is not eligible for the compiled key-value lane",
          )
        end

        model_id = model_id_for(@model_class)
        root_plan_id = plan_id_for(model_id, @register)
        enqueue(rows, @model_class, @register, model_id, root_plan_id)

        until @queue.empty?
          entry = @queue.shift
          build_node(*entry)
          return BuildFailure.new(@failure) if @failure
        end

        root_node = @nodes.fetch(root_plan_id)
        graph = {
          plan_version: PLAN_VERSION,
          plans: @nodes.transform_values { |node| node_wire(node) },
        }
        emission_compatible, emission_reason = emission_verdict
        wire_keys = @nodes.each_value.flat_map do |node|
          node.wire_rows.filter_map { |row| row[:wire] }
        end.map { |key| -key.to_s }.uniq.freeze
        Result.new(
          graph: graph,
          root_plan_id: root_plan_id,
          root_node: root_node,
          nodes: @nodes,
          model_id: model_id,
          format: @format,
          register: @register,
          root_instance_register: Lutaml::Model::Register.resolve_for_child(@model_class, @register),
          emission_compatible: emission_compatible,
          emission_reason: emission_reason,
          depth_guard: depth_guard_needed?,
          wire_keys: wire_keys,
          requires_fused: @requires_fused,
        )
      end

      private

      def enqueue(rows, model_class, register, model_id, plan_id)
        return plan_id if @rows_to_plan_id.key?(rows)

        @rows_to_plan_id[rows] = plan_id
        @queue << [rows, model_class, register, model_id, plan_id]
        plan_id
      end

      def serialize_class?(klass)
        klass.is_a?(Class) && klass.include?(::Lutaml::Model::Serialize)
      end

      def model_name(klass)
        klass.name || "anonymous:#{klass.object_id}"
      end

      def model_id_for(klass)
        model_name(klass)
      end

      def register_id(register)
        return nil if register.nil?
        return register.id.to_s if register.is_a?(::Lutaml::Model::Register)

        register.to_s
      end

      def plan_id_for(model_id, register)
        rid = register_id(register)
        rid ? "#{model_id}@#{rid}" : model_id
      end

      # Construction seams the native instantiator supports:
      # `allocate_for_walk` runs a class's custom `initialize` against the
      # compiled walk seed with `lutaml_register` (the same path the
      # interpretive and compiled Ruby lanes start from), so a custom
      # initializer is supported. A class overriding `self.new`,
      # `allocate_for_walk`, or `init_walk_state` keeps the Ruby lane.
      def construction_unsupported_reason(klass)
        return "model #{klass.inspect} is not a Serialize model class" unless serialize_class?(klass)

        if klass.method(:new).owner != ::Class
          return "model #{model_name(klass)} defines a custom self.new (construction hook)"
        end
        unless klass.method(:allocate_for_walk).owner == ::Lutaml::Model::Serialize::Initialization
          return "model #{model_name(klass)} overrides allocate_for_walk (construction hook)"
        end
        unless klass.instance_method(:init_walk_state).owner == ::Lutaml::Model::Serialize
          return "model #{model_name(klass)} overrides init_walk_state (construction hook)"
        end

        nil
      end

      def build_node(rows, model_class, register, model_id, plan_id)
        if @nodes.key?(plan_id)
          return
        end

        rows = stream_rows_with_unmapped(rows)
        meta_rows = []
        unmapped = nil
        wire_rows = []

        rows.each do |row|
          case row[2]
          when :unmapped
            target = row[3].to_s
            claimed = row[4].keys.map(&:to_s)
            unmapped = { target: target, claimed: claimed }
            next
          when :scalar
            built = build_scalar_row(row, register)
            return if @failure

            meta_rows << built[:meta]
            wire_rows << built[:wire]
          when :model
            built = build_model_row(row, register, model_id)
            return if @failure

            meta_rows << built[:meta]
            wire_rows << built[:wire]
          when :child_map, :root_map
            built = build_child_map_row(row, register, model_id)
            return if @failure

            meta_rows << built[:meta]
            wire_rows << built[:wire]
          else
            @failure = "unsupported key-value row kind #{row[2].inspect}"
            return
          end
        end

        @nodes[plan_id] = Node.new(
          plan_id: plan_id,
          model_id: model_id,
          model_class: model_class,
          register: register,
          rows: meta_rows,
          unmapped: unmapped,
          wire_rows: wire_rows,
        )
      end

      # Streaming plans capture unclaimed record keys in a synthetic
      # unmapped row so Ruby model hydration and emission can preserve the
      # complement (`Lutaml::Model::Complement`) for models that do not
      # declare `map_unmapped`.
      def stream_rows_with_unmapped(rows)
        return rows unless STREAM_FORMATS.include?(@format)
        return rows if rows.any? { |row| row[2] == :unmapped }

        claimed = {}
        rows.each do |row|
          rule = row[0]
          next unless rule

          Array(rule.name).each do |name|
            claimed[name.to_s] = true if name
          end
        end
        rows + [[nil, nil, :unmapped, STREAM_UNMAPPED_TARGET, claimed,
                 nil, nil, nil]]
      end

      def node_wire(node)
        rows = node.wire_rows
        {
          plan_version: PLAN_VERSION,
          format: @format.to_s,
          model: node.model_id,
          register: register_id(node.register),
          rows: rows,
          unmapped: if node.unmapped
                      {
                        target: node.unmapped[:target],
                        claimed: node.unmapped[:claimed],
                      }
                    end,
        }
      end

      def build_scalar_row(row, register)
        rule = row[0]
        attr = row[1]
        absent_action = row[7] || :set
        type = attr.type(register)
        builtin = builtin_for(type)
        unless builtin
          @failure = "attribute #{attr.name} has a non-portable type #{type.inspect}"
          return
        end

        render_nil = render_nil_for(rule)
        render_empty = render_empty_for(rule)
        collection = attr.collection?
        default_encoded = UNREPRESENTABLE
        empty_collection_default = false

        if absent_action == :set
          if attr.lazy_collection_default? && collection
            empty_collection_default = true
          elsif attr.default_kind == :static
            default_encoded = encode_default(attr, builtin, collection)
            if default_encoded.equal?(UNREPRESENTABLE)
              absent_action = :walk
            end
          elsif attr.default_kind != :none
            # Proc / delegate defaults evaluate against the instance; the
            # interpretive walk owns them. Absent keys fall back per-parse.
            absent_action = :walk
          end
        end

        wire = {
          kind: "scalar",
          wire: rule.name.to_s,
          attribute: attr.name.to_s,
          type: builtin,
          collection: collection,
          absent_action: absent_action.to_s,
        }
        unless default_encoded.equal?(UNREPRESENTABLE) || default_encoded.nil?
          wire[:default] = default_encoded
        end
        wire[:empty_collection_default] = true if empty_collection_default
        wire[:render_nil] = render_nil unless render_nil == "omit"
        wire[:render_empty] = render_empty.to_s unless render_empty == :omitted
        wire[:render_default] = true if rule.render_default?

        meta = Row.new(
          kind: :scalar,
          wire: wire[:wire],
          attribute: wire[:attribute],
          rule: rule,
          attr: attr,
          type_class: type,
          builtin: builtin,
          collection: collection,
          render_nil: render_nil,
          render_empty: render_empty,
          absent_action: absent_action,
          default: wire[:default],
          empty_collection_default: empty_collection_default,
        )
        { wire: wire, meta: meta }
      end

      def build_model_row(row, register, _model_id)
        rule = row[0]
        attr = row[1]
        child_type = row[3]
        child_rows = row[4]
        child_register = row[5] || register
        poly = row[6]

        reason = construction_unsupported_reason(child_type)
        if reason
          @failure = reason
          return
        end

        child_model_id = model_id_for(child_type)
        child_plan_id = plan_id_for(child_model_id, child_register)
        enqueue(child_rows, child_type, child_register, child_model_id, child_plan_id)
        polymorphic_wire = build_polymorphic_wire(
          poly, attr, child_type, register, child_register, child_plan_id
        )
        return if @failure

        absent_action = row[7] || :set
        collection = attr.collection?
        empty_collection_default = false
        if absent_action == :set
          if attr.lazy_collection_default? && collection
            empty_collection_default = true
          elsif attr.default_kind != :none
            absent_action = :walk
          end
        end

        render_nil = render_nil_for(rule)
        render_empty = render_empty_for(rule)
        wire = {
          kind: "model",
          wire: rule.name.to_s,
          attribute: attr.name.to_s,
          plan: child_plan_id,
          collection: collection,
          absent_action: absent_action.to_s,
        }
        child_register_id = register_id(child_register)
        wire[:child_register] = child_register_id if child_register_id
        wire[:empty_collection_default] = true if empty_collection_default
        wire[:render_nil] = render_nil unless render_nil == "omit"
        wire[:render_empty] = render_empty.to_s unless render_empty == :omitted
        wire[:render_default] = true if rule.render_default?
        wire[:polymorphic_map] = polymorphic_wire.wire if polymorphic_wire

        meta = Row.new(
          kind: :model,
          wire: wire[:wire],
          attribute: wire[:attribute],
          rule: rule,
          attr: attr,
          type_class: child_type,
          collection: collection,
          render_nil: render_nil,
          render_empty: render_empty,
          absent_action: absent_action,
          empty_collection_default: empty_collection_default,
          child_class: child_type,
          child_plan_id: child_plan_id,
          child_instance_register: child_register,
          child_register: child_register,
          polymorphic_plan_ids: polymorphic_wire&.plan_ids,
          polymorphic_child_plan_ids: polymorphic_wire&.class_plan_ids,
        )
        { wire: wire, meta: meta }
      end

      # Compile the polymorphic dispatch carried by a model row into the
      # plan-wire `polymorphic_map`. Value-level rule configs
      # (`polymorphic: { attribute:, class_map: }`) name a discriminator
      # that is a field of each child object and fall back to the declared
      # plan when the value is missing or unmapped, matching
      # Attribute#resolve_polymorphic_class; class-level `polymorphic_map:`
      # rules keep their strict missing/unknown behavior. Concrete case
      # plans are enqueued alongside the declared plan; the fused native
      # lane resolves the discriminator per document.
      def build_polymorphic_wire(poly, attr, child_type, context_register,
                                 child_register, child_plan_id)
        return nil if poly.nil?
        return nil if poly.is_a?(::Hash) && poly.empty?

        value_level =
          poly.is_a?(::Lutaml::KeyValue::Transform::ValuePolymorphic)
        config = polymorphic_config(poly)
        unless config
          @failure = "attribute #{attr.name} carries an unsupported polymorphic_mapping form"
          return nil
        end
        discriminator, class_map, fallback_to_declared = config
        if discriminator.nil? || class_map.nil? || class_map.empty?
          @failure = "attribute #{attr.name} carries an unsupported polymorphic_mapping form"
          return nil
        end

        cases = {}
        case_plan_ids = {}.compare_by_identity
        case_plan_ids[child_type] = child_plan_id
        class_map.each do |key, target|
          case_key = key.to_s
          klass = if value_level
                    resolve_value_polymorphic_class(
                      attr, target, context_register
                    )
                  else
                    resolve_polymorphic_class(target)
                  end
          if klass.nil?
            @failure = "polymorphic case #{target.inspect} for attribute #{attr.name} cannot be resolved"
            return nil
          end
          plan_id = if klass.equal?(child_type)
                      child_plan_id
                    else
                      concrete_polymorphic_plan_id(
                        klass, attr,
                        value_level ? context_register : child_register
                      )
                    end
          return nil if @failure

          if cases.key?(case_key) && cases[case_key] != plan_id
            @failure = "polymorphic class_map key #{key.inspect} for attribute #{attr.name} resolves to conflicting classes"
            return nil
          end
          cases[case_key] = plan_id
          case_plan_ids[klass] = plan_id
        end

        @requires_fused = true
        wire = { discriminator: discriminator, cases: cases }
        wire[:fallthrough] = child_plan_id if fallback_to_declared
        PolymorphicWire.new(
          wire: wire,
          class_plan_ids: case_plan_ids.freeze,
          plan_ids: cases.values.uniq.freeze,
        )
      end

      def concrete_polymorphic_plan_id(klass, attr, child_register)
        reason = construction_unsupported_reason(klass)
        if reason
          @failure = reason
          return nil
        end
        klass_register = Lutaml::Model::Register.resolve_for_child(
          klass, child_register
        )
        klass_rows = Lutaml::KeyValue::Transform.kv_group_plan(
          klass, @format, klass_register
        )
        unless klass_rows
          @failure = "polymorphic case #{model_name(klass)} for attribute #{attr.name} is not eligible for the compiled key-value lane"
          return nil
        end
        klass_model_id = model_id_for(klass)
        klass_plan_id = plan_id_for(klass_model_id, klass_register)
        enqueue(klass_rows, klass, klass_register, klass_model_id, klass_plan_id)
        klass_plan_id
      end

      # Name the first unsupported polymorphic declaration when the group
      # plan refuses the model, so array forms, a missing class_map, a
      # model-typed polymorphic list with scalar members, or a
      # model-typed polymorphic_class attribute without a map report a
      # specific reason instead of the generic ineligibility verdict. The
      # scan follows model-typed attributes into nested classes so a root
      # model refused by a descendant's polymorphic shape names the chain.
      def polymorphic_ineligibility_reason
        seen = {}.compare_by_identity
        polymorphic_ineligibility_reason_for(@model_class, @register, seen)
      end

      def polymorphic_ineligibility_reason_for(model_class, register, seen)
        return nil if seen[model_class]

        seen[model_class] = true
        mapping = model_class.mappings_for(
          Lutaml::KeyValue::Transform.kv_mapping_format(model_class, @format),
          register,
        )
        return nil unless mapping

        attrs = model_class.attributes(register)
        rules = mapping.mappings(register)
        child_types = []
        rules.each do |rule|
          raw = rule.polymorphic
          present = !(raw.nil? || raw.equal?(false) ||
            (raw.is_a?(::Hash) && raw.empty?) ||
            (raw.is_a?(::Array) && raw.empty?))
          config = if present
                     Lutaml::KeyValue::Transform
                       .kv_value_polymorphic_config(rule)
                   end
          if config.equal?(Lutaml::KeyValue::Transform::UNSUPPORTED_POLYMORPHIC)
            return "attribute #{rule.to} carries an unsupported polymorphic " \
                   "form (expected { attribute:, class_map: })"
          end

          attr = attrs[rule.to]
          type = attr&.type(register)
          model_type = attr && type.is_a?(Class) &&
            type.include?(::Lutaml::Model::Serialize)
          scalar_list = model_type &&
            Lutaml::KeyValue::Transform.kv_scalar_polymorphic_member?(
              attr, register
            )
          if scalar_list
            return "attribute #{rule.to} declares a polymorphic list with " \
                   "scalar members, which the native KV lane cannot represent"
          end
          child_types << [rule.to, type] if model_type
          if config && !model_type
            return "attribute #{rule.to} carries a polymorphic map on a " \
                   "non-model type"
          end

          next unless attr&.polymorphic?

          next if type.is_a?(Class) &&
            type < ::Lutaml::Model::Type::Value

          if config.nil?
            return "attribute #{rule.to} is marked polymorphic_class but " \
                   "its rule carries no polymorphic class map"
          end
        end

        child_types.each do |wire, type|
          child_register = Lutaml::Model::Register.resolve_for_child(
            type, register
          )
          reason = polymorphic_ineligibility_reason_for(
            type, child_register, seen
          )
          if reason
            return "attribute #{wire} (type #{model_name(type)}): #{reason}"
          end
        end
        nil
      end

      def polymorphic_config(poly)
        case poly
        when ::Lutaml::KeyValue::Transform::ValuePolymorphic
          [poly.discriminator.to_s, poly.class_map, true]
        when ::Lutaml::Model::MappingRule
          map = poly.polymorphic_map
          return nil unless map.is_a?(::Hash) && !map.empty?

          [poly.name.to_s, map, false]
        when ::Hash
          map = poly[:polymorphic_map] || poly["polymorphic_map"]
          discriminator = poly[:discriminator] || poly["discriminator"] ||
            poly[:name] || poly["name"]
          return nil unless map.is_a?(::Hash) && !map.empty?

          [discriminator&.to_s, map, false]
        end
      end

      def resolve_polymorphic_class(target)
        return target if target.is_a?(Class)

        Object.const_get(target.to_s)
      rescue NameError
        nil
      end

      def resolve_value_polymorphic_class(attr, target, register)
        return target if target.is_a?(Class)

        Lutaml::KeyValue::Transform.kv_resolve_value_polymorphic_class(
          attr, target, register
        )
      rescue NameError, Lutaml::Model::UnknownTypeError
        nil
      end

      def build_child_map_row(row, register, _model_id)
        rule = row[0]
        attr = row[1]
        child_plan = row[3]
        child_class = child_plan.attr_type
        reason = construction_unsupported_reason(child_class)
        if reason
          @failure = reason
          return
        end

        child_rows = Lutaml::KeyValue::Transform.kv_group_plan(child_class, @format, register)
        unless child_rows
          @failure = "child-map type #{model_name(child_class)} is not eligible for the compiled key-value lane"
          return
        end
        child_model_id = model_id_for(child_class)
        child_plan_id = plan_id_for(child_model_id, register)
        enqueue(child_rows, child_class, register, child_model_id, child_plan_id)

        absent_action = row[7] || :set
        if absent_action == :set &&
            (attr.lazy_collection_default? || (attr.default_kind != :none))
          # The child_map row carries no empty_collection_default slot and
          # its Rust default is skip; explicit/implicit defaults need the
          # interpretive absent path.
          absent_action = :walk
        end

        child_mappings = normalize_child_map_paths(child_plan.child_mappings)
        wire_names = stringify_hash(child_plan.wire_names)
        paths = normalize_child_map_paths(child_plan.paths)
        keys_only = child_plan.keys_only
        root = row[2] == :root_map
        render_nil = render_nil_for(rule)
        render_empty = render_empty_for(rule)

        wire = {
          kind: "child_map",
          wire: rule.name.to_s,
          attribute: attr.name.to_s,
          child_mappings: child_mappings,
          wire_names: wire_names,
          paths: paths,
          keys_only: keys_only,
          attr_type: model_id_for(child_class),
          plan: child_plan_id,
          collection: true,
          absent_action: absent_action.to_s,
        }
        wire[:root] = true if root
        wire[:render_nil] = render_nil unless render_nil == "omit"
        wire[:render_empty] = render_empty.to_s unless render_empty == :omitted

        meta = Row.new(
          kind: :child_map,
          wire: wire[:wire],
          attribute: wire[:attribute],
          rule: rule,
          attr: attr,
          type_class: child_class,
          collection: true,
          render_nil: render_nil,
          render_empty: render_empty,
          absent_action: absent_action,
          child_class: child_class,
          child_plan_id: child_plan_id,
          child_instance_register: Lutaml::Model::Register.resolve_for_child(
            child_class, Lutaml::Model::Config.default_register
          ),
          child_mappings: child_mappings,
          wire_names: wire_names,
          paths: paths,
          keys_only: keys_only,
          attr_type: wire[:attr_type],
          root: root,
        )
        { wire: wire, meta: meta }
      end

      def builtin_for(type)
        return nil unless type.is_a?(Class)

        BUILTIN_TYPES.each do |klass, name|
          return name if type.equal?(klass)
        end
        nil
      end

      def render_nil_for(rule)
        to_map = rule.value_map(:to) || {}
        case to_map[:nil]
        when nil, :omitted then "omit"
        when :nil then "as_nil"
        when :empty then "as_empty"
        when :blank then "as_blank"
        else "omit"
        end
      end

      def render_empty_for(rule)
        to_map = rule.value_map(:to) || {}
        to_map[:empty] || :omitted
      end

      def normalize_child_map_paths(map)
        result = {}
        map.each do |name, path|
          result[name.to_s] = normalize_child_map_path(path)
        end
        result
      end

      def normalize_child_map_path(path)
        case path
        when :key then "key"
        when :value then "value"
        else Array(path).map(&:to_s)
        end
      end

      def stringify_hash(hash)
        result = {}
        hash.each { |key, value| result[key.to_s] = value.to_s }
        result
      end

      def encode_default(attr, builtin, collection)
        raw = attr.default_value(@register, nil)
        return nil if raw.nil? || ::Lutaml::Model::Utils.uninitialized?(raw)

        if collection
          return UNREPRESENTABLE unless raw.is_a?(::Array)

          encoded = raw.map { |item| encode_scalar_default(item, builtin) }
          return UNREPRESENTABLE if encoded.any? { |item| item.equal?(UNREPRESENTABLE) }

          return encoded
        end

        encode_scalar_default(raw, builtin)
      end

      def encode_scalar_default(raw, builtin)
        return nil if raw.nil?

        case builtin
        when "string"
          return UNREPRESENTABLE if raw.is_a?(::Hash) || raw.is_a?(::Array)

          raw.to_s
        when "integer", "positive_integer", "non_negative_integer"
          case raw
          when ::Integer then raw
          when ::String
            return UNREPRESENTABLE unless raw.match?(/\A-?(?:0|[1-9]\d*)\z/)

            raw.to_i
          else
            UNREPRESENTABLE
          end
          
        when "float"
          return UNREPRESENTABLE unless raw.is_a?(::Numeric)

          float = raw.to_f
          return UNREPRESENTABLE unless float.finite?

          float
        when "boolean"
          return raw if [true, false].include?(raw)

          cast = ::Lutaml::Model::Type::Boolean.cast(raw)
          return cast if [true, false].include?(cast)

          UNREPRESENTABLE
        when "symbol"
          text = raw.to_s
          stripped = text.match(/\A:(.+):\z/)
          text = stripped[1] if stripped
          return UNREPRESENTABLE if text.empty?

          text
        when "date", "date_time", "time", "time_without_date"
          if raw.is_a?(::String)
            raw
          elsif raw.is_a?(::Date) || raw.is_a?(::Time)
            raw.iso8601
          else
            UNREPRESENTABLE
          end
        when "hash"
          return UNREPRESENTABLE unless neutral_safe?(raw)

          raw
        else
          UNREPRESENTABLE
        end
      end

      def neutral_safe?(value)
        case value
        when nil, true, false, ::String, ::Integer then true
        when ::Float then value.finite?
        when ::Array then value.all? { |item| neutral_safe?(item) }
        when ::Hash
          value.all? { |key, item| key.is_a?(::String) && neutral_safe?(item) }
        else
          false
        end
      end

      # ------------------------------------------------------------------
      # Emission compatibility
      # ------------------------------------------------------------------

      def emission_verdict
        @nodes.each_value do |node|
          by_attribute = {}
          node.rows.each do |row|
            reason = row_emission_reason(row)
            return [false, reason] if reason

            next if row.kind == :unmapped

            signature = [
              row.render_nil, row.render_empty, row.rule.serialize?,
              row.rule.render_default?, row.kind
            ]
            if (existing = by_attribute[row.attribute]) && existing != signature
              return [false, "attribute #{row.attribute} has alias rows with differing serialization policies"]
            end

            by_attribute[row.attribute] = signature

            if row.kind == :child_map
              reason = child_map_emission_reason(row)
              return [false, reason] if reason
            end
          end
        end
        [true, nil]
      end

      def child_map_emission_reason(row)
        child_node = @nodes[row.child_plan_id]
        return "child_map #{row.wire} references a missing child plan" unless child_node

        attr_names = child_node.model_class.attributes(child_node.register)
          .keys.map(&:to_s)
        row_attrs = child_node.rows.map(&:attribute)
        unless (attr_names - row_attrs).empty?
          return "child_map #{row.wire} child type #{model_name(child_node.model_class)} has unmapped attributes"
        end

        # A root mapping already ignores child attributes outside the
        # mapped paths: the keyed entry carries only what each mapping
        # path names (or, for keys-only, the child's remaining emitted
        # object entries), exactly as the Ruby writer does.
        if !row.keys_only && !row.root &&
            !(attr_names - row.child_mappings.keys).empty?
          return "child_map #{row.wire} leaves child attributes outside its child_mappings"
        end

        nil
      end

      def row_emission_reason(row)
        rule = row.rule
        if rule.has_custom_method_for_serialization?
          return "rule #{row.wire} uses a custom serialization method"
        end
        unless EMITTABLE_RENDER_EMPTY.include?(row.render_empty)
          return "rule #{row.wire} uses render_empty #{row.render_empty.inspect}"
        end

        to_map = rule.value_map(:to) || {}
        unless (to_map.keys - %i[omitted nil empty]).empty?
          return "rule #{row.wire} uses a non-default value_map"
        end

        case row.kind
        when :scalar
          unless EMITTABLE_BUILTINS.include?(row.builtin)
            return "attribute #{row.attribute} uses scalar type #{row.builtin.inspect}"
          end
          unless EMITTABLE_RENDER_NIL.include?(normalize_render_nil_symbol(row.render_nil))
            return "rule #{row.wire} uses render_nil #{row.render_nil.inspect}"
          end
        when :model
          unless EMITTABLE_RENDER_NIL.include?(normalize_render_nil_symbol(row.render_nil))
            return "rule #{row.wire} uses render_nil #{row.render_nil.inspect}"
          end
        when :child_map
          unless EMITTABLE_RENDER_NIL.include?(normalize_render_nil_symbol(row.render_nil))
            return "rule #{row.wire} uses render_nil #{row.render_nil.inspect}"
          end
        end
        nil
      end

      # A recursive plan graph (or a raw hash-typed scalar) can carry a
      # document deeper than the binding's Ruby-value conversion can
      # recurse safely; the seam checks such documents' depth and falls
      # back to the Ruby frame-stack lanes instead of crashing.
      def depth_guard_needed?
        @nodes.each_value do |node|
          node.rows.each do |row|
            return true if row.kind == :scalar && row.builtin == "hash"
          end
        end
        state = {}
        @nodes.each_key do |id|
          return true if plan_cycle?(id, state)
        end
        false
      end

      def plan_cycle?(id, state)
        return false if state[id] == :done
        return true if state[id] == :visiting

        state[id] = :visiting
        @nodes[id]&.rows&.each do |row|
          next unless PLAN_REF_KINDS.include?(row.kind)

          child_id = row.child_plan_id
          return true if plan_cycle?(child_id, state)

          row.polymorphic_plan_ids&.each do |case_id|
            return true if plan_cycle?(case_id, state)
          end
        end
        state[id] = :done
        false
      end

      def normalize_render_nil_symbol(value)
        case value
        when "omit" then :omitted
        when "as_nil" then :nil
        when "as_empty" then :empty
        when "as_blank" then :blank
        else :omitted
        end
      end
    end
  end
end
