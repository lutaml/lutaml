# frozen_string_literal: true

module Lutaml
  module Native
    # Compiles a model class's XML mapping into the XML wire plan graph
    # consumed by the lutaml-rs XML plan executor.
    #
    # The builder lowers the compiled Ruby XML plan
    # (`Lutaml::Xml::Leptris::PlanCompiler`) into the versioned XML row
    # vocabulary (`XmlRow`): attribute, scalar, collection, multi-spelling,
    # and nested model rows. The compiled plan's own eligibility gates decide
    # which models compile; shapes the native XML lane cannot preserve
    # exactly (namespaced or ordered plans, mixed content, raw, deferred,
    # polymorphic, custom-method, delegate, partition, wildcard, shared and
    # aliased rows, non-portable scalar types, construction hooks) refuse
    # with a named reason so the seam falls back to the Ruby lane by name.
    #
    # The returned `Result` carries the wire graph (plain Hash/Array/String
    # values) plus the Ruby-side metadata the seam uses for the small-model
    # size gate and fallback reporting. Nested plans are referenced by
    # identifier, never expanded inline.
    class XmlPlanBuilder
      PLAN_VERSION = 1
      FORMAT = :xml

      BUILTIN_TYPES = PlanBuilder::BUILTIN_TYPES

      # The default XML `value_map(:from)` policy: a rule whose from-map
      # differs maps missing/empty source values specially and stays with
      # the Ruby lane.
      DEFAULT_FROM_VALUE_MAP = {
        omitted: :nil,
        nil: :nil,
        empty: :empty,
      }.freeze

      Node = Struct.new(
        :plan_id, :model_id, :model_class, :register, :rows, :wire_rows,
        :root_name, :namespace, keyword_init: true
      )

      Row = Struct.new(
        :kind, :wire, :attribute, :rule, :attr, :builtin, :collection,
        :cdata, :ns, :child_plan_id, :child_class, keyword_init: true
      )

      Result = Struct.new(
        :graph, :root_plan_id, :root_node, :nodes, :model_id, :format,
        :register, :emission_compatible, :emission_reason,
        :hydration_compatible, :hydration_reason, :depth_guard,
        :wire_keys, keyword_init: true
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
        @plans_to_plan_id = {}.compare_by_identity
        @queue = []
        @failure = nil
        @emission_reason = nil
      end

      def build
        unless @format == FORMAT
          return BuildFailure.new("format #{@format.inspect} is not an XML format")
        end

        reason = construction_unsupported_reason(@model_class)
        return BuildFailure.new(reason) if reason

        mapping = @model_class.mappings_for(:xml, @register)
        return BuildFailure.new("model #{model_name(@model_class)} has no XML mapping") unless mapping

        mapping_reason = mapping_unsupported_reason(mapping)
        return BuildFailure.new(mapping_reason) if mapping_reason

        unless defined?(::Lutaml::Xml::Leptris::PlanCompiler) &&
            ::Lutaml::Xml::Leptris.plan_path_compatible?
          return BuildFailure.new("leptris XML plan compiler unavailable")
        end

        compiled = ::Lutaml::Xml::Leptris::PlanCompiler.compile(@model_class, @register)
        unless compiled
          return BuildFailure.new(
            "model #{model_name(@model_class)} is not eligible for the compiled XML plan lane",
          )
        end

        plan_reason = compiled_plan_unsupported_reason(compiled)
        return BuildFailure.new(plan_reason) if plan_reason

        model_id = model_id_for(@model_class)
        root_plan_id = plan_id_for(model_id, @register)
        enqueue(compiled, @model_class, @register, model_id, root_plan_id)

        until @queue.empty?
          entry = @queue.shift
          lower_node(*entry)
          return BuildFailure.new(@failure) if @failure
        end

        root_node = @nodes.fetch(root_plan_id)
        hydration_reason = @hydration_reason
        if hydration_reason.nil? && compiled[:declared_model]
          hydration_reason = "model #{model_name(@model_class)} delegates to " \
                             "declared model #{model_name(compiled[:declared_model])} " \
                             "(interpretive construction)"
        end
        graph = {
          plan_version: PLAN_VERSION,
          plans: @nodes.transform_values { |node| node_wire(node) },
        }
        Result.new(
          graph: graph,
          root_plan_id: root_plan_id,
          root_node: root_node,
          nodes: @nodes,
          model_id: model_id,
          format: FORMAT,
          register: @register,
          emission_compatible: @emission_reason.nil?,
          emission_reason: @emission_reason,
          hydration_compatible: hydration_reason.nil?,
          hydration_reason: hydration_reason,
          depth_guard: false,
          wire_keys: [],
        )
      end

      private

      def enqueue(compiled, model_class, register, model_id, plan_id)
        return plan_id if @plans_to_plan_id.key?(compiled)

        @plans_to_plan_id[compiled] = plan_id
        @queue << [compiled, model_class, register, model_id, plan_id]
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

      def label(rule)
        name = rule&.name
        name.is_a?(::Array) ? name.join("|") : name.to_s
      end

      # The same construction seam contract the key-value builder applies:
      # the native instantiator supports the standard allocate_for_walk
      # seeding and writer contract only.
      def construction_unsupported_reason(klass)
        return "model #{klass.inspect} is not a Serialize model class" unless serialize_class?(klass)

        if klass.constructs_through_initialize?
          return "model #{model_name(klass)} defines a custom initialize (construction hook)"
        end
        if klass.constructs_through_custom_new?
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

      def mapping_unsupported_reason(mapping)
        name = model_name(@model_class)
        return "model #{name} is type-only (no root element)" if mapping.root_element.nil?
        return "model #{name} uses root mappings" if mapping.root_mappings?
        return "model #{name} declares processing instruction mappings" unless
          mapping.processing_instruction_mappings.empty?
        return "model #{name} declares a wildcard element mapping" if mapping.any_element_rule
        return "model #{name} declares a map_all raw mapping" if mapping.raw_mapping

        nil
      end

      def compiled_plan_unsupported_reason(compiled)
        name = model_name(@model_class)
        tree = compiled[:tree]
        return "model #{name} compiles to a type-only plan" if compiled[:rootless]
        return "model #{name} is ordered or mixed content (native XML lane)" if compiled[:ordered]
        return "model #{name} declares namespaces (native XML lane)" if
          compiled[:namespaced] || tree[:ns] || tree[:namespace]
        return "model #{name} declares a wildcard attribute mapping" if
          compiled[:all_attributes_rule]
        return "model #{name} declares namespaced attribute rows (native XML lane)" if
          compiled[:ns_attr_names]
        return "model #{name} declares shared collection mappings" if
          compiled[:shared_collections]
        return "model #{name} declares contested element names" if
          compiled[:contested_names]

        nil
      end

      def value_map_from_default?(rule)
        rule.value_map(:from) == DEFAULT_FROM_VALUE_MAP
      end

      def transform_present?(rule, attr)
        rule_transform = rule.transform
        return true if rule_transform && !(rule_transform.respond_to?(:empty?) && rule_transform.empty?)

        attr_transform = attr.transform
        !attr_transform.nil? && !(attr_transform.respond_to?(:empty?) && attr_transform.empty?)
      end

      def emission_policy_reason(rule)
        return "custom serialization method" if rule.has_custom_method_for_serialization?
        return "render_nil policy" if rule.render_nil?
        return "render_empty policy" if rule.render_empty?
        return "render_default policy" if rule.render_default?
        return "hydrate-only mapping" unless rule.serialize?

        nil
      end

      def hydration_policy_reason(rule, attr)
        # Derived (method-backed) attributes are reader-computed and have no
        # writer: the Ruby hydrator skips their rows. The native XML row
        # vocabulary carries no derived marker, so such plans stay on the
        # Ruby lane by name rather than handing a decoy document value to
        # the constructor.
        return "derived attribute" if attr.derived?
        return "custom deserialization method" if rule.has_custom_method_for_deserialization?
        return "custom value_map policy" unless value_map_from_default?(rule)
        return "transform policy" if transform_present?(rule, attr)
        return "list or delimiter mapping" if rule.as_list || rule.delimiter

        nil
      end

      def ns_wire(form)
        case form
        when nil then nil
        when :unqualified then "unqualified"
        when :none then "none"
        when :any then "any"
        when :blank then :blank_form
        when ::Hash
          exact = form[:exact] || form[:uri]
          return :invalid_form if exact.nil?

          wire = { mode: "exact", uri: exact.to_s }
          prefix = form[:prefix]
          wire[:prefix] = prefix.to_s if prefix && !prefix.to_s.empty?
          wire
        else
          :invalid_form
        end
      end

      def resolve_ns(form, context)
        ns = ns_wire(form)
        return fail!("blank namespace form on #{context}") if ns == :blank_form
        return fail!("unsupported namespace form #{form.inspect} on #{context}") if ns == :invalid_form

        ns
      end

      def fail!(reason)
        @failure = reason
        nil
      end

      def builtin_for(type)
        return nil unless type.is_a?(Class)

        BUILTIN_TYPES.each do |klass, name|
          return name if type.equal?(klass)
        end
        nil
      end

      def lower_node(compiled, model_class, register, model_id, plan_id)
        return if @nodes.key?(plan_id)

        tree = compiled[:tree]
        wire_rows = []
        meta_rows = []
        lowered = lower_attribute_rows?(compiled, register, wire_rows, meta_rows)
        return if lowered == false

        lowered = lower_element_rows?(compiled, register, wire_rows, meta_rows)
        return if lowered == false

        duplicate = aliased_element_attribute(meta_rows)
        return fail!(duplicate) if duplicate

        @nodes[plan_id] = Node.new(
          plan_id: plan_id,
          model_id: model_id,
          model_class: model_class,
          register: register,
          rows: meta_rows,
          wire_rows: wire_rows,
          root_name: tree[:name]&.to_s,
          namespace: tree[:ns],
        )
      end

      def lower_attribute_rows?(compiled, register, wire_rows, meta_rows)
        tree = compiled[:tree]
        plan_attrs = tree[:attributes] || []
        attr_rows = compiled[:attr_rows] || []
        seen = {}
        plan_attrs.each_with_index do |entry, index|
          rule, attr, = attr_rows[index]
          unless attr
            fail!("attribute row #{entry[:name]} has no mapping rule")
            return false
          end
          return false if attribute_row_unsupported?(rule, attr, entry, seen)

          builtin = builtin_for(attr.type(register))
          unless builtin
            fail!("attribute #{attr.name} has a non-portable type #{attr.type(register).inspect}")
            return false
          end
          ns = resolve_ns(entry[:ns], "attribute #{entry[:name]}")
          return false if @failure

          wire = {
            kind: "attribute",
            attribute: attr.name.to_s,
            spelling: [entry[:name].to_s],
            type: builtin,
          }
          wire[:ns] = ns if ns
          wire_rows << wire
          meta_rows << Row.new(
            kind: :attribute,
            wire: entry[:name].to_s,
            attribute: attr.name.to_s,
            rule: rule,
            attr: attr,
            builtin: builtin,
            collection: false,
            cdata: false,
            ns: ns,
          )
        end
        true
      end

      def attribute_row_unsupported?(rule, attr, entry, seen)
        key = attr.name.to_s
        if seen.key?(key)
          fail!("aliased attribute rows for attribute #{key}")
          return true
        end
        seen[key] = true
        if rule.delegate
          fail!("delegate row on attribute #{entry[:name]}")
          return true
        end
        if attr.collection?
          fail!("collection attribute row #{entry[:name]}")
          return true
        end
        hydration = hydration_policy_reason(rule, attr)
        if hydration
          fail!("#{hydration} on attribute #{entry[:name]}")
          return true
        end
        @emission_reason ||= emission_policy_reason(rule)
        false
      end

      def lower_element_rows?(compiled, register, wire_rows, meta_rows)
        tree = compiled[:tree]
        rows = compiled[:rows] || []
        tree_rows = tree[:children] || []
        rows.each_with_index do |entry, index|
          tree_row = tree_rows[index]
          unless tree_row
            fail!("compiled row #{index} has no tree row")
            return false
          end
          rule, attr, kind, spelling, delegate_ref, child_type = entry
          unless rule && attr
            fail!("compiled row #{index} is missing its rule or attribute")
            return false
          end
          context = "rule #{label(rule)}"
          if delegate_ref
            fail!("delegate row on #{context}")
            return false
          end
          unless tree_row[:when].nil? || tree_row[:when].empty?
            fail!("when_attribute partition on #{context}")
            return false
          end
          hydration = hydration_policy_reason(rule, attr)
          if hydration
            fail!("#{hydration} on #{context}")
            return false
          end
          @emission_reason ||= emission_policy_reason(rule)
          ns_form = resolve_ns(tree_row[:ns], context)
          return false if @failure

          lowered = lower_element_row?(
            rule, attr, kind, spelling, child_type, tree_row, ns_form, register,
            wire_rows, meta_rows
          )
          return false if lowered == false
        end
        true
      end

      # rubocop:disable-next Metrics/ParameterLists -- mirrors the compiled row tuple
      def lower_element_row?(rule, attr, kind, spelling, child_type, tree_row,
                             ns_form, register, wire_rows, meta_rows)
        context = "rule #{label(rule)}"
        case kind
        when :scalar, :collection_native
          builtin = builtin_for(attr.type(register))
          unless builtin
            fail!("attribute #{attr.name} has a non-portable type #{attr.type(register).inspect}")
            return false
          end
          wire_kind = kind == :scalar ? "scalar" : "collection_native"
          field = {
            kind: wire_kind,
            attribute: attr.name.to_s,
            spelling: [tree_row[:name].to_s],
            type: builtin,
          }
          field[:collection] = true if kind == :collection_native
          field[:cdata] = true if rule.cdata
          field[:ns] = ns_form if ns_form
          wire_rows << field
          meta_rows << Row.new(
            kind: kind,
            wire: tree_row[:name].to_s,
            attribute: attr.name.to_s,
            rule: rule,
            attr: attr,
            builtin: builtin,
            collection: attr.collection?,
            cdata: rule.cdata,
            ns: ns_form,
          )
          true
        when :spelling
          builtin = builtin_for(attr.type(register))
          unless builtin
            fail!("attribute #{attr.name} has a non-portable type #{attr.type(register).inspect}")
            return false
          end
          field = {
            kind: "spelling",
            attribute: attr.name.to_s,
            spelling: [spelling.to_s],
            type: builtin,
          }
          field[:collection] = true if attr.collection?
          field[:cdata] = true if rule.cdata
          field[:ns] = ns_form if ns_form
          wire_rows << field
          meta_rows << Row.new(
            kind: :spelling,
            wire: spelling.to_s,
            attribute: attr.name.to_s,
            rule: rule,
            attr: attr,
            builtin: builtin,
            collection: attr.collection?,
            cdata: rule.cdata,
            ns: ns_form,
          )
          true
        when :nested
          lower_nested_row?(
            rule, attr, child_type, tree_row, ns_form, register, wire_rows,
            meta_rows, context
          )
        when :content, :content_deferred
          fail!("content row on #{context} (mixed content)")
          false
        when :raw
          fail!("raw row on #{context}")
          false
        when :custom_method
          fail!("custom method row on #{context}")
          false
        when :polymorphic
          fail!("polymorphic row on #{context}")
          false
        when :ordered_deferred
          fail!("ordered or deferred child row on #{context}")
          false
        when :child_deferred
          fail!("deferred child row on #{context}")
          false
        when :wildcard_any
          fail!("wildcard row on #{context}")
          false
        else
          fail!("unsupported XML row kind #{kind.inspect} on #{context}")
          false
        end
      end

      # rubocop:disable-next Metrics/ParameterLists -- mirrors the compiled row tuple
      def lower_nested_row?(rule, attr, child_type, tree_row, ns_form, register,
                            wire_rows, meta_rows, context)
        if tree_row[:plan].nil?
          fail!("deferred child row on #{context}")
          return false
        end
        unless serialize_class?(child_type)
          fail!("nested row on #{context} has a non-serializable child type")
          return false
        end
        construction = construction_unsupported_reason(child_type)
        if construction
          fail!(construction)
          return false
        end

        child_register = ::Lutaml::Model::Register.resolve_for_child(
          child_type, register
        )
        child_plan = ::Lutaml::Xml::Leptris::PlanCompiler.compile(
          child_type, child_register
        )
        unless child_plan
          fail!("child model #{model_name(child_type)} is not eligible for the compiled XML plan lane")
          return false
        end
        child_reason = compiled_plan_unsupported_reason(child_plan)
        if child_reason
          fail!(child_reason)
          return false
        end

        if child_plan[:declared_model]
          @hydration_reason ||= "child model #{model_name(child_type)} delegates " \
                                "to declared model " \
                                "#{model_name(child_plan[:declared_model])} " \
                                "(interpretive construction)"
        end

        child_model_id = model_id_for(child_type)
        child_plan_id = plan_id_for(child_model_id, child_register)
        enqueue(child_plan, child_type, child_register, child_model_id, child_plan_id)

        field = {
          kind: "nested",
          attribute: attr.name.to_s,
          spelling: [tree_row[:name].to_s],
          plan: child_plan_id,
        }
        field[:collection] = true if attr.collection?
        field[:ns] = ns_form if ns_form
        wire_rows << field
        meta_rows << Row.new(
          kind: :nested,
          wire: tree_row[:name].to_s,
          attribute: attr.name.to_s,
          rule: rule,
          attr: attr,
          builtin: nil,
          collection: attr.collection?,
          cdata: false,
          ns: ns_form,
          child_plan_id: child_plan_id,
          child_class: child_type,
        )
        true
      end

      def aliased_element_attribute(meta_rows)
        meta_rows.group_by(&:attribute).each do |attribute, rows|
          next if rows.size < 2
          next if rows.all? { |row| row.kind == :spelling }

          return "aliased element rows for attribute #{attribute}"
        end
        nil
      end

      def node_wire(node)
        wire = {
          plan_version: PLAN_VERSION,
          format: "xml",
          model: node.model_id,
          register: register_id(node.register),
          rows: node.wire_rows,
        }
        wire[:root] = node.root_name if node.root_name
        if node.namespace.is_a?(::Hash)
          uri = node.namespace[:exact] || node.namespace[:uri]
          if uri
            namespace = { uri: uri.to_s }
            prefix = node.namespace[:prefix]
            namespace[:prefix] = prefix.to_s if prefix && !prefix.to_s.empty?
            wire[:namespace] = namespace
          end
        end
        wire
      end
    end
  end
end
