# frozen_string_literal: true

module Lutaml
  # Ruby-side seam to the bundled native extension.
  #
  # The extension is bundled in the lutaml gem: when loading it succeeds
  # and the loaded extension reports the KV lanes at or above
  # `MIN_NATIVE_VERSION`, eligible key-value models ride the native plan
  # executor. The pure-Ruby compiled/walk lanes remain the permanent
  # correctness reference and are selectable through
  # `Lutaml::Model::Config.native_kv_lane`.
  #
  # No environment variables control lane selection.
  module Native
    # Capability floor for the KV plan lanes (`register_plan`,
    # `hydrate_kv`, `emit_kv`).
    MIN_NATIVE_VERSION = "0.1.0"

    # Plan wire version this seam emits (matches the extension crate).
    PLAN_VERSION = 1

    # Companion contract version for shared helpers and capability atoms.
    CONTRACT_VERSION = 1

    # Sentinel returned by the seam when the Ruby lane should run.
    NOT_HANDLED = Object.new.freeze

    # Cap the Ruby-side plan cache; when exceeded, drop entries and
    # re-register lazily (the extension registry is cleared in lockstep).
    MAX_PLAN_CACHE_ENTRIES = 512

    # Maximum document/model nesting the native lane hands to the
    # extension: the binding's Ruby-value conversion recurses per level,
    # and the Ruby lanes own unbounded depth on their explicit frame
    # stacks. Documents deeper than this fall back to the Ruby lane.
    MAX_NATIVE_DEPTH = 20_000

    # Raised by strict mode when the native lane would fall back to Ruby.
    fallback_base = if const_defined?(:Error, false)
                      const_get(:Error, false)
                    else
                      ::StandardError
                    end
    class FallbackError < fallback_base; end

    PlanEntry = ::Struct.new(:handle, :result, :fusible, :emit_fusible,
                             :wire_keys, :scratch, keyword_init: true)
    PlanFailure = ::Struct.new(:kind, :reason, keyword_init: true)

    autoload :PlanBuilder, "#{__dir__}/native/plan_builder"
    autoload :XmlPlanBuilder, "#{__dir__}/native/xml_plan_builder"
    autoload :KvInstantiator, "#{__dir__}/native/kv_instantiator"
    autoload :KvEmitter, "#{__dir__}/native/kv_emitter"
    autoload :LmlSeam, "#{__dir__}/native/lml_seam"
    autoload :StreamSeam, "#{__dir__}/native/stream_seam"
    autoload :StreamReport, "#{__dir__}/native/stream_report"

    KV_FORMATS = %i[json yaml toml hash].freeze
    XML_FORMATS = %i[xml].freeze

    class << self
      include LmlSeam
      include StreamSeam

      # --- Capability probe ------------------------------------------------

      # True when the native extension is loaded, implements the KV
      # hydrate/emit lanes, and satisfies the version floor.
      def plan_path_compatible?
        return false unless Lutaml::Context.main?
        return @plan_path_compatible if defined?(@plan_path_compatible)

        @plan_path_compatible = probe_compatibility
      end

      # Whether the extension module was successfully loaded.
      def extension_loaded?
        ensure_extension_loaded!
        @extension_loaded ? true : false
      end

      # True when the loaded extension advertises the XML plan capability
      # and exposes its hydration and emission entries.
      def xml_plan_compatible?
        return false unless Lutaml::Context.main?
        return @xml_plan_compatible if defined?(@xml_plan_compatible)

        @xml_plan_compatible = plan_path_compatible? &&
          capability?(:xml_plan) &&
          extension_singleton_methods.include?(:hydrate_xml) &&
          extension_singleton_methods.include?(:emit_xml)
      end

      def extension_version
        return nil unless extension_loaded?
        return nil unless extension_singleton_methods.include?(:version)

        version
      end

      # The exception that prevented the bundled native extension from
      # loading, or nil when it loaded correctly. Explains a broken native
      # install rather than treating it as an absent extension.
      def extension_load_error
        ensure_extension_loaded!
        @extension_load_error
      end

      def native_capabilities
        return [] unless extension_loaded?
        return [] unless extension_singleton_methods.include?(:capabilities)

        capabilities
      end

      # Version of the companion-gem contract exposed by this seam.
      def contract_version
        CONTRACT_VERSION
      end

      # Whether the loaded engine advertises a named capability atom.
      def capability?(name)
        native_capabilities.include?(name.to_sym)
      end

      # --- Plan compilation and registration cache ------------------------

      # Returns a PlanEntry (handle + Ruby metadata) or a PlanFailure.
      def plan_for(model_class, format, register)
        ensure_extension_loaded!
        generation = Lutaml::Model::GlobalContext.context_generation
        sync_generation!(generation)
        if @plan_last_entry && @plan_last_generation == generation &&
            @plan_last_model.equal?(model_class) &&
            @plan_last_format == format &&
            @plan_last_register == register
          return @plan_last_entry
        end

        key = [model_class, format, register, generation]
        if plan_entries.size >= MAX_PLAN_CACHE_ENTRIES &&
            !plan_entries.key?(key)
          clear_cached_plans!
        end
        entry = plan_entries[key]
        unless entry
          xml = xml_format?(format)
          built = build_plan(model_class, format, register)
          entry = if built.is_a?(PlanBuilder::BuildFailure) ||
              built.is_a?(XmlPlanBuilder::BuildFailure)
                    PlanFailure.new(kind: :ineligible, reason: built.reason)
                  elsif !xml && built.requires_fused &&
                      (!fused_kv_lane? || !fusible_plan?(built))
                    PlanFailure.new(
                      kind: :ineligible,
                      reason: "polymorphic_mapping plans require the fused native KV lane",
                    )
                  else
                    begin
                      if (existing = (@plan_model_ids || {})[built.model_id]) &&
                          !existing.equal?(model_class)
                        clear_cached_plans!
                      end
                      handle = register_plan(
                        built.model_id,
                        format.to_s,
                        register_string(register),
                        generation,
                        built.graph,
                      )
                      (@plan_model_ids ||= {})[built.model_id] = model_class
                      PlanEntry.new(
                        handle: handle,
                        result: built,
                        fusible: !xml && fusible_plan?(built),
                        emit_fusible: !xml && fusible_plan?(built),
                        wire_keys: built.wire_keys,
                        scratch: [],
                      )
                    rescue StandardError => e
                      PlanFailure.new(
                        kind: :engine,
                        reason: "plan registration failed: #{e.class}: #{e.message}",
                      )
                    end
                  end
          plan_entries[key] = entry
        end

        @plan_last_generation = generation
        @plan_last_model = model_class
        @plan_last_format = format
        @plan_last_register = register
        @plan_last_entry = entry
        entry
      end

      # Drop every cached Ruby plan entry and clear the extension's plan
      # registry. Called by GlobalContext.clear_caches and whenever the
      # context generation changes.
      #
      # Main Ractor state (lutaml/lutaml#1915): the plan lane is gated
      # off in a worker (`native_lane_ractor_available?`), so a worker
      # never compiles a plan and holds nothing to drop — and neither
      # this module's ivars nor the extension's registry may be written
      # from there. A worker's call is therefore a no-op rather than a
      # Ractor::IsolationError; the main Ractor keeps ownership of the
      # invalidation.
      def clear_cached_plans!
        return unless Lutaml::Context.main?

        @plan_entries = {}
        @plan_model_ids = {}
        @plan_last_entry = nil
        @small_emit_gate_cache = nil
        @warned_fallbacks = nil
        @warned_lml_fallbacks = nil
        if @extension_loaded && extension_singleton_methods.include?(:clear_plans)
          begin
            clear_plans
          rescue StandardError
            nil
          end
        end
        nil
      end

      alias invalidate_cache! clear_cached_plans!

      # --- Hydration entry -------------------------------------------------

      # Hydrate `data` for `model_class` through the native plan lane.
      # Returns the model instance, or NOT_HANDLED when the Ruby lane
      # should run (unavailable/ineligible/fallback).
      def hydrate_model(model_class, register, data, format, options,
mapping_override: nil)
        return NOT_HANDLED unless native_lane_ractor_available?

        lane = configured_lane
        return NOT_HANDLED if lane == :ruby

        unless plan_path_compatible?
          raise_unavailable! if configured_strict?
          return NOT_HANDLED
        end

        return NOT_HANDLED unless mapping_override.nil?
        return NOT_HANDLED if options.key?(:mappings)
        return NOT_HANDLED unless KV_FORMATS.include?(format.to_sym)
        return NOT_HANDLED unless data.is_a?(::Hash)
        return NOT_HANDLED if runtime_value_map_override?(options)
        return NOT_HANDLED unless serialize_model_class?(model_class)

        plan = plan_for(model_class, format.to_sym, register)
        if plan.is_a?(PlanFailure)
          return ineligible_fallback(
            model_class, format, plan
          )
        end

        entry = plan.result
        if plan.fusible && fused_kv_lane?
          return NOT_HANDLED if small_hydrate_document?(data)

          begin
            return hydrate_kv(plan.handle, data, model_class)
          rescue StandardError => e
            return engine_fallback(model_class, format, e)
          end
        end

        if entry.depth_guard && document_too_deep?(data)
          return ineligible_fallback(
            model_class,
            format,
            PlanFailure.new(
              kind: :ineligible,
              reason: "document nesting exceeds the native safe depth #{MAX_NATIVE_DEPTH}",
            ),
          )
        end

        begin
          hydrated = hydrate_kv(plan.handle, data)
          # Without a model class the extension returns its typed ModelValue
          # wrapper; the Ruby-side instantiator consumes the legacy
          # attribute-keyed Hash (nested models as Hashes), which
          # ModelValue#to_h yields (lutaml#1983).
          if const_defined?(:ModelValue, false) &&
              hydrated.is_a?(ModelValue)
            hydrated = hydrated.to_h
          end
          KvInstantiator.instantiate(
            entry, hydrated, format: format.to_sym, document: data
          )
        rescue StandardError => e
          engine_fallback(model_class, format, e)
        end
      end

      # Hydrate a raw JSON document through the fused native path without
      # the Ruby adapter materializing an intermediate Hash. Returns the
      # model instance or NOT_HANDLED when the standard path should run.
      def hydrate_json_source(model_class, register, data, options = {})
        return NOT_HANDLED unless native_lane_ractor_available?

        lane = configured_lane
        return NOT_HANDLED if lane == :ruby
        return NOT_HANDLED unless data.is_a?(::String)

        if lane == :auto && !Lutaml::Model::Config.native_strict
          limit = Lutaml::Model::Config.native_kv_min_bytes
          return NOT_HANDLED if limit&.positive? && data.bytesize < limit
        end

        unless plan_path_compatible?
          raise_unavailable! if configured_strict?
          return NOT_HANDLED
        end

        return NOT_HANDLED unless options.is_a?(::Hash)
        return NOT_HANDLED if options.key?(:mappings) || options.key?(:mapping)
        return NOT_HANDLED if options.key?(:adapter) ||
          options.key?(:_adapter_override)
        return NOT_HANDLED if runtime_value_map_override?(options)
        return NOT_HANDLED unless serialize_model_class?(model_class)

        plan = plan_for(model_class, :json, register)
        if plan.is_a?(PlanFailure)
          return ineligible_fallback(model_class, :json, plan)
        end

        return NOT_HANDLED unless plan.fusible && fused_kv_lane?

        begin
          hydrate_kv(plan.handle, data, model_class)
        rescue StandardError => e
          engine_fallback(model_class, :json, e)
        end
      end

      # --- Emission entry --------------------------------------------------

      # Emit `instance` to its wire Hash through the native plan lane.
      # Returns the wire Hash, or NOT_HANDLED when the Ruby lane should run.
      def emit_model(model_class, register, instance, format, options,
mapping_override: nil)
        return NOT_HANDLED unless native_lane_ractor_available?

        lane = configured_lane
        return NOT_HANDLED if lane == :ruby

        if lane == :auto && mapping_override.nil? &&
            options.is_a?(::Hash) &&
            (options.empty? || (options.size == 1 && options.key?(:register))) &&
            !Lutaml::Model::Config.native_strict
          limit = Lutaml::Model::Config.native_kv_min_nodes
          cached = @small_emit_gate_cache
          if cached && cached[0].equal?(instance) &&
              cached[1].equal?(model_class) && cached[2] == limit && cached[3]
            return NOT_HANDLED
          end
        end

        unless plan_path_compatible?
          raise_unavailable! if configured_strict?
          return NOT_HANDLED
        end

        return NOT_HANDLED unless mapping_override.nil?
        return NOT_HANDLED unless options.is_a?(::Hash)
        return NOT_HANDLED if unsupported_emit_options?(options)
        return NOT_HANDLED unless KV_FORMATS.include?(format.to_sym)
        return NOT_HANDLED unless serialize_model_class?(model_class)
        return NOT_HANDLED unless instance.instance_of?(model_class)

        plan = plan_for(model_class, format.to_sym, register)
        if plan.is_a?(PlanFailure)
          return ineligible_fallback(model_class, format, plan)
        end

        entry = plan.result
        unless entry.emission_compatible
          return ineligible_fallback(
            model_class,
            format,
            PlanFailure.new(kind: :ineligible,
                            reason: entry.emission_reason || "plan is not emission-compatible"),
          )
        end

        if plan.emit_fusible && fused_kv_lane?
          return NOT_HANDLED if small_emit_model?(entry, instance, model_class)

          begin
            explicit = if options[:complement].is_a?(::Lutaml::Model::Complement)
                         options[:complement].unknown_fields
                       end
            converted = if explicit
                          emit_model_wire(
                            plan.handle, instance, format.to_sym, explicit,
                            plan.wire_keys, plan.scratch
                          )
                        else
                          emit_model_wire(
                            plan.handle, instance, format.to_sym, nil,
                            plan.wire_keys, plan.scratch
                          )
                        end
          rescue StandardError => e
            return engine_fallback(model_class, format, e)
          end
          return converted
        end

        begin
          attributes = KvEmitter.attribute_hash(entry, instance, format: format.to_sym)
        rescue KvEmitter::Unrepresentable, KvEmitter::ShapeMismatch => e
          return ineligible_fallback(
            model_class,
            format,
            PlanFailure.new(kind: :ineligible, reason: e.message),
          )
        end

        begin
          emitted = emit_kv(plan.handle, attributes)
        rescue StandardError => e
          return engine_fallback(model_class, format, e)
        end

        begin
          converted = KvEmitter.convert_wire(entry, emitted, format: format.to_sym)
          KvEmitter.merge_complements(
            entry, converted, instance, format: format.to_sym
          )
          if options[:complement].is_a?(::Lutaml::Model::Complement)
            ::Lutaml::KeyValue::ComplementSupport.merge_into(
              instance, converted, options[:complement]
            )
          end
          converted
        rescue KvEmitter::Unrepresentable, KvEmitter::ShapeMismatch => e
          ineligible_fallback(
            model_class,
            format,
            PlanFailure.new(kind: :ineligible, reason: e.message),
          )
        rescue StandardError => e
          engine_fallback(model_class, format, e)
        end
      end

      # Emit a model instance straight to JSON text through the fused native
      # path, bypassing both the intermediate Ruby wire Hash and the Ruby
      # JSON adapter. Returns NOT_HANDLED when the standard path should run.
      def emit_json_source(model_class, register, instance, options = {})
        return NOT_HANDLED unless native_lane_ractor_available?

        lane = configured_lane
        return NOT_HANDLED if lane == :ruby

        if lane == :auto && options.is_a?(::Hash) &&
            (options.empty? || (options.size == 1 && options.key?(:register))) &&
            !Lutaml::Model::Config.native_strict
          limit = Lutaml::Model::Config.native_kv_min_nodes
          cached = @small_emit_gate_cache
          if cached && cached[0].equal?(instance) &&
              cached[1].equal?(model_class) && cached[2] == limit && cached[3]
            return NOT_HANDLED
          end
        end

        unless plan_path_compatible?
          raise_unavailable! if configured_strict?
          return NOT_HANDLED
        end

        return NOT_HANDLED unless options.is_a?(::Hash)

        unless options.empty?
          return NOT_HANDLED if unsupported_emit_options?(options)
          return NOT_HANDLED unless options.size == 1 && options.key?(:register)
        end
        return NOT_HANDLED unless serialize_model_class?(model_class)
        return NOT_HANDLED unless instance.instance_of?(model_class)

        plan = plan_for(model_class, :json, register)
        if plan.is_a?(PlanFailure)
          return ineligible_fallback(model_class, :json, plan)
        end

        entry = plan.result
        unless entry.emission_compatible
          return ineligible_fallback(
            model_class,
            :json,
            PlanFailure.new(
              kind: :ineligible,
              reason: entry.emission_reason || "plan is not emission-compatible",
            ),
          )
        end
        return NOT_HANDLED unless plan.emit_fusible && fused_kv_lane?
        return NOT_HANDLED if small_emit_model?(entry, instance, model_class)

        begin
          emit_model_json(plan.handle, instance, :json)
        rescue StandardError => e
          engine_fallback(model_class, :json, e)
        end
      end

      # --- XML lane entries ------------------------------------------------

      # Hydrate an XML source string through the native XML plan lane.
      # Returns the model instance, or NOT_HANDLED when the Ruby/leptris
      # lane should run (unavailable/ineligible/size gate/fallback).
      def hydrate_xml_source(model_class, register, data, options = {})
        return NOT_HANDLED unless native_lane_ractor_available?(:xml)

        lane = configured_lane
        return NOT_HANDLED if lane == :ruby

        if lane == :auto && !configured_strict? && data.is_a?(::String)
          limit = Lutaml::Model::Config.native_kv_min_bytes
          return NOT_HANDLED if limit&.positive? && data.bytesize < limit
        end

        unless xml_plan_compatible?
          raise_unavailable!(:xml) if configured_strict?
          return NOT_HANDLED
        end

        return NOT_HANDLED unless data.is_a?(::String) || data.is_a?(::Hash)
        return NOT_HANDLED unless options.is_a?(::Hash)
        return NOT_HANDLED if xml_source_unsupported_options?(options)
        return NOT_HANDLED unless serialize_model_class?(model_class)

        plan = plan_for(model_class, :xml, register)
        if plan.is_a?(PlanFailure)
          return ineligible_fallback(model_class, :xml, plan)
        end

        entry = plan.result
        unless entry.hydration_compatible
          return ineligible_fallback(
            model_class,
            :xml,
            PlanFailure.new(
              kind: :ineligible,
              reason: entry.hydration_reason || "plan is not hydration-compatible",
            ),
          )
        end

        begin
          hydrate_xml(plan.handle, data, model_class)
        rescue StandardError => e
          engine_fallback(model_class, :xml, e)
        end
      end

      # Emit a model instance to XML text through the native XML plan lane.
      # Returns the rendered XML String, or NOT_HANDLED when the
      # Ruby/leptris lane should run.
      def emit_xml_source(model_class, register, instance, options = {})
        return NOT_HANDLED unless native_lane_ractor_available?(:xml)

        lane = configured_lane
        return NOT_HANDLED if lane == :ruby

        unless xml_plan_compatible?
          raise_unavailable!(:xml) if configured_strict?
          return NOT_HANDLED
        end

        return NOT_HANDLED unless options.is_a?(::Hash)
        return NOT_HANDLED unless xml_emit_options_supported?(options)
        return NOT_HANDLED unless serialize_model_class?(model_class)
        return NOT_HANDLED unless instance.instance_of?(model_class)
        return NOT_HANDLED if xml_emit_metadata_present?(instance)

        plan = plan_for(model_class, :xml, register)
        if plan.is_a?(PlanFailure)
          return ineligible_fallback(model_class, :xml, plan)
        end

        entry = plan.result
        unless entry.emission_compatible
          return ineligible_fallback(
            model_class,
            :xml,
            PlanFailure.new(
              kind: :ineligible,
              reason: entry.emission_reason || "plan is not emission-compatible",
            ),
          )
        end

        if lane == :auto && !configured_strict? &&
            small_xml_emit_model?(entry, instance)
          return NOT_HANDLED
        end

        begin
          emit_xml(plan.handle, instance)
        rescue StandardError => e
          engine_fallback(model_class, :xml, e)
        end
      end

      # --- Failure handling ------------------------------------------------

      # Structured warning for an engine-level fallback (non-strict mode).
      # Warns once per (model, format, reason): an expected fallback repeats
      # on every call and must not flood stderr (lutaml#1983).
      def warn_fallback(model_class, format, reason)
        warned = (@warned_fallbacks ||= {})
        key = [model_class, format.to_s, reason]
        return if warned.key?(key)

        warned.clear if warned.size >= MAX_PLAN_CACHE_ENTRIES
        warned[key] = true
        lane_label = xml_format?(format) ? "XML" : "KV"
        Lutaml::Model::Diagnostics.warn(
          code: "LUTAML_NATIVE_FALLBACK",
          message:
            "[Lutaml::Model] native #{lane_label} fallback for #{model_label(model_class)} " \
            "(#{format}); falling back to the Ruby lane: #{reason}",
        )
      end

      private

      def build_plan(model_class, format, register)
        if xml_format?(format)
          XmlPlanBuilder.build(model_class, format, register)
        else
          PlanBuilder.build(model_class, format, register)
        end
      end

      def xml_format?(format)
        format.to_s == "xml"
      end

      def xml_source_unsupported_options?(options)
        options.key?(:adapter) || options.key?(:_adapter_override) ||
          options.key?(:only) || options.key?(:except) ||
          options.key?(:mappings) || options.key?(:mapping) ||
          options.key?(:register)
      end

      def xml_emit_options_supported?(options)
        return false if options[:pretty]
        return true if options.empty?

        options.keys == [:pretty]
      end

      def xml_emit_metadata_present?(instance)
        return true if instance.xml_declaration
        return true if instance.doctype
        return true if instance.import_declaration_plan

        location = instance.raw_schema_location
        return true if location && !location.empty?

        order = instance.element_order
        !order.nil? && !order.empty? && !order.frozen?
      end

      # Small-model gate for the XML emission lane: mirrors the KV
      # `native_kv_min_nodes` gate by counting model nodes and nested items.
      # A nested value whose runtime class differs from the plan's declared
      # child class (cross-class dispatch) is serialized through its own
      # mapping by the Ruby plan serializer; the native plan walk is keyed
      # by the declared class, so hand the model to that lane rather than
      # reading declared rows off the runtime object.
      def small_xml_emit_model?(entry, instance)
        limit = Lutaml::Model::Config.native_kv_min_nodes
        return false unless limit&.positive?

        count = 0
        stack = [[entry.root_node, instance]]
        until stack.empty?
          node, object = stack.pop
          return true unless object.instance_of?(node.model_class)

          count += 1
          return false if count >= limit

          node.rows.each do |row|
            value = object.public_send(row.attribute)
            next if value.nil?

            items = value.is_a?(::Array) ? value : nil
            if row.kind == :nested
              child_node = entry.nodes.fetch(row.child_plan_id)
              if items
                count += items.length
                return false if count >= limit

                items.each do |child|
                  next if child.nil?

                  return true unless child.instance_of?(child_node.model_class)

                  stack << [child_node, child]
                end
              else
                return true unless value.instance_of?(child_node.model_class)

                stack << [child_node, value]
              end
            elsif items
              count += items.length
              return false if count >= limit
            end
          end
        end
        true
      end

      def extension_singleton_methods
        singleton_class.instance_methods(false)
      end

      def ensure_extension_loaded!
        return if defined?(@extension_checked) && @extension_checked

        @extension_checked = true
        begin
          require_relative "native_extension"
        rescue LoadError, StandardError => e
          @extension_load_error = e
          @extension_loaded = false
          return
        end
        methods = extension_singleton_methods
        @extension_loaded = methods.include?(:register_plan) &&
          methods.include?(:hydrate_kv) &&
          methods.include?(:emit_kv)
        unless @extension_loaded
          @extension_load_error = ::RuntimeError.new(
            "lutaml native extension is missing required KV methods",
          )
        end
        rebase_fallback_error! if @extension_loaded
      end

      def rebase_fallback_error!
        return unless const_defined?(:Error, false)

        base = const_get(:Error, false)
        return if base >= FallbackError

        remove_const(:FallbackError)
        const_set(:FallbackError, ::Class.new(base))
      end

      def probe_compatibility
        ensure_extension_loaded!
        return false unless @extension_loaded

        methods = extension_singleton_methods
        return false unless methods.include?(:capabilities) && methods.include?(:version)

        capability_names = capabilities
        return false unless capability_names.is_a?(::Array)
        return false unless capability_names.include?(:kv_hydrate) &&
          capability_names.include?(:kv_emit)

        version_string = version
        return false unless version_string.is_a?(::String)

        ::Gem::Version.new(version_string) >=
          ::Gem::Version.new(MIN_NATIVE_VERSION)
      rescue StandardError
        false
      end

      def configured_lane
        Lutaml::Model::Config.native_kv_lane
      end

      def configured_strict?
        Lutaml::Model::Config.native_strict
      end

      # Whether the native lane may run in this Ractor. Strict `:native`
      # mode raises in a worker instead of silently degrading to the
      # pure-Ruby lane.
      def native_lane_ractor_available?(lane = :kv)
        return true if Lutaml::Context.main?

        if configured_strict? && configured_lane == :native
          lane_label = lane == :xml ? "XML" : "KV"
          raise FallbackError,
                "native #{lane_label} lane runs only in the main Ractor"
        end

        false
      end

      def fused_kv_lane?
        return @fused_kv_lane if defined?(@fused_kv_lane)

        @fused_kv_lane = plan_path_compatible? &&
          capability?(:kv_fused) &&
          extension_singleton_methods.include?(:emit_model_wire) &&
          extension_singleton_methods.include?(:emit_model_json)
      end

      # Hydration fusibility: the fused host-object walk does not implement
      # child_map rows, which stay on the Ruby-side KvInstantiator. Emission
      # follows the same rule: the plan wire carries render_nil, render_empty
      # and render_default (lutaml#1993).
      def fusible_plan?(built)
        built.nodes.each_value.all? do |node|
          root_row = node.rows.find do |row|
            row.kind == :child_map && row.root
          end
          # A root child-map plan is fused only when the keyed map is
          # the whole document and the host converter owns the entry
          # shapes. Nested or mixed root maps stay on the walk.
          if root_row && (
            !node.equal?(built.root_node) ||
              node.rows.size != 1 || !node.unmapped.nil?
          )
            next false
          end

          node.rows.none? do |row|
            row.kind == :child_map && !row.root
          end
        end
      end

      def size_gate_active?
        configured_lane == :auto && !configured_strict?
      end

      def small_hydrate_source?(data)
        return false unless size_gate_active?

        limit = Lutaml::Model::Config.native_kv_min_bytes
        limit&.positive? && data.bytesize < limit
      end

      def small_hydrate_document?(data)
        return false unless size_gate_active?

        limit = Lutaml::Model::Config.native_kv_min_nodes
        return false unless limit&.positive?

        count = 0
        stack = [data]
        until stack.empty?
          node = stack.pop
          if node.is_a?(::Hash)
            count += node.size
            return false if count >= limit

            node.each_value do |child|
              stack << child if child.is_a?(::Hash) || child.is_a?(::Array)
            end
          elsif node.is_a?(::Array)
            count += 1
            return false if count >= limit

            node.each do |child|
              stack << child if child.is_a?(::Hash) || child.is_a?(::Array)
            end
          end
        end
        true
      end

      def small_emit_model?(entry, instance, model_class = instance.class)
        return false unless size_gate_active?

        limit = Lutaml::Model::Config.native_kv_min_nodes
        return false unless limit&.positive?

        cache_key = instance
        cached = @small_emit_gate_cache
        if cached && cached[0].equal?(cache_key) && cached[1].equal?(model_class) &&
            cached[2] == limit
          return cached[3]
        end

        count = 0
        stack = [[entry.root_node, instance]]
        until stack.empty?
          node, object = stack.pop
          count += 1
          if count >= limit
            @small_emit_gate_cache = [cache_key, model_class, limit, false]
            return false
          end

          node.rows.each do |row|
            root_map = row.kind == :child_map && row.root
            next unless row.kind == :model || root_map

            value = object.public_send(row.attribute)
            next if value.nil?

            if row.kind == :model && row.polymorphic_child_plan_ids
              if row.collection
                items = value.is_a?(::Array) ? value : [value]
                count += items.length
                if count >= limit
                  @small_emit_gate_cache = [cache_key, model_class, limit, false]
                  return false
                end
              else
                items = [value]
              end
              items.each do |child|
                next if child.nil?

                child_plan_id =
                  row.polymorphic_child_plan_ids[child.class] ||
                  row.child_plan_id
                stack << [entry.nodes.fetch(child_plan_id), child]
              end
              next
            end

            child_node = entry.nodes.fetch(row.child_plan_id)
            items = if row.collection || root_map
                      value.is_a?(::Array) ? value : [value]
                    end
            if items
              count += items.length
              if count >= limit
                @small_emit_gate_cache = [cache_key, model_class, limit, false]
                return false
              end

              items.each do |child|
                stack << [child_node, child] unless child.nil?
              end
            else
              stack << [child_node, value]
            end
          end
        end
        @small_emit_gate_cache = [cache_key, model_class, limit, true]
        true
      end

      def serialize_model_class?(model_class)
        model_class.is_a?(::Class) &&
          model_class.include?(::Lutaml::Model::Serialize)
      end

      def document_too_deep?(value)
        stack = [[value, 0]]
        seen = {}
        until stack.empty?
          node, depth = stack.pop
          next unless node.is_a?(::Hash) || node.is_a?(::Array)
          return true if depth > MAX_NATIVE_DEPTH

          object_id = node.object_id
          next if seen[object_id]

          seen[object_id] = true
          if node.is_a?(::Hash)
            node.each_value do |child|
              stack << [child, depth + 1] if child.is_a?(::Hash) || child.is_a?(::Array)
            end
          else
            node.each do |child|
              stack << [child, depth + 1] if child.is_a?(::Hash) || child.is_a?(::Array)
            end
          end
        end
        false
      end

      def runtime_value_map_override?(options)
        !!(options[:nil] || options[:empty] || options[:omitted])
      end

      def unsupported_emit_options?(options)
        options.key?(:only) || options.key?(:except) || options.key?(:mappings) ||
          options.key?(:mapping)
      end

      def register_string(register)
        return nil if register.nil?
        return register.id.to_s if register.is_a?(::Lutaml::Model::Register)

        register.to_s
      end

      def plan_entries
        @plan_entries ||= {}
      end

      def sync_generation!(generation)
        return if @plan_generation == generation

        clear_cached_plans!
        @plan_generation = generation
      end

      def model_label(model_class)
        if model_class.is_a?(::Class)
          model_class.name || model_class.inspect
        else
          model_class.inspect
        end
      end

      def ineligible_fallback(model_class, format, failure)
        if failure.kind == :engine
          return engine_fallback(model_class, format, failure.reason)
        end

        if configured_strict?
          lane_label = xml_format?(format) ? "XML" : "KV"
          raise FallbackError,
                "native #{lane_label} plan unavailable for #{model_label(model_class)} " \
                "(#{format}): #{failure.reason}"
        end
        NOT_HANDLED
      end

      def engine_fallback(model_class, format, error_or_reason)
        if error_or_reason.is_a?(::StandardError) &&
            defined?(UnsupportedPlanShapeError) &&
            error_or_reason.is_a?(UnsupportedPlanShapeError)
          return ineligible_fallback(
            model_class,
            format,
            PlanFailure.new(kind: :ineligible,
                            reason: error_or_reason.message),
          )
        end

        reason = if error_or_reason.is_a?(::StandardError)
                   "#{error_or_reason.class}: #{error_or_reason.message}"
                 else
                   error_or_reason.to_s
                 end

        if configured_strict?
          lane_label = xml_format?(format) ? "XML" : "KV"
          raise FallbackError,
                "native #{lane_label} fallback for #{model_label(model_class)} (#{format}): #{reason}"
        end

        warn_fallback(model_class, format, reason)
        NOT_HANDLED
      end

      def raise_unavailable!(lane = :kv)
        if lane == :xml
          raise FallbackError,
                "native XML lane requested but the native extension is " \
                "unavailable or does not advertise the :xml_plan capability"
        end

        raise FallbackError,
              "native KV lane requested but the native extension is " \
              "unavailable or below MIN_NATIVE_VERSION #{MIN_NATIVE_VERSION}"
      end
    end
  end

  # Bootstrap constant for the seam file when the extension pre-defined
  # `Lutaml::Native`; the module itself is the canonical namespace.
  module NativeSeam
  end
end
