# frozen_string_literal: true

module Lutaml
  # Ruby-side seam to the optional lutaml-rs native extension.
  #
  # The extension is auto-detected: when `require "lutaml_rs"` succeeds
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

    PlanEntry = ::Struct.new(:handle, :result, keyword_init: true)
    PlanFailure = ::Struct.new(:kind, :reason, keyword_init: true)

    autoload :PlanBuilder, "#{__dir__}/native/plan_builder"
    autoload :KvInstantiator, "#{__dir__}/native/kv_instantiator"
    autoload :KvEmitter, "#{__dir__}/native/kv_emitter"

    KV_FORMATS = %i[json yaml toml hash].freeze

    class << self
      # --- Capability probe ------------------------------------------------

      # True when the native extension is loaded, implements the KV
      # hydrate/emit lanes, and satisfies the version floor.
      def plan_path_compatible?
        return @plan_path_compatible if defined?(@plan_path_compatible)

        @plan_path_compatible = probe_compatibility
      end

      # Whether the extension module was successfully loaded.
      def extension_loaded?
        ensure_extension_loaded!
        @extension_loaded ? true : false
      end

      def extension_version
        return nil unless extension_loaded?
        return nil unless extension_singleton_methods.include?(:version)

        version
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
        generation = Lutaml::Model::GlobalContext.context_generation
        sync_generation!(generation)

        key = [model_class, format, register, generation]
        cached = plan_entries[key]
        return cached if cached

        built = PlanBuilder.build(model_class, format, register)
        if built.is_a?(PlanBuilder::BuildFailure)
          return plan_entries[key] = PlanFailure.new(
            kind: :ineligible, reason: built.reason,
          )
        end

        begin
          handle = register_plan(
            built.model_id,
            format.to_s,
            register_string(register),
            generation,
            built.graph,
          )
        rescue StandardError => e
          failure = PlanFailure.new(
            kind: :engine,
            reason: "plan registration failed: #{e.class}: #{e.message}",
          )
          plan_entries[key] = failure
          return failure
        end

        plan_entries[key] = PlanEntry.new(handle: handle, result: built)
      end

      # Drop every cached Ruby plan entry and clear the extension's plan
      # registry. Called by GlobalContext.clear_caches and whenever the
      # context generation changes.
      def clear_cached_plans!
        @plan_entries = {}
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
          KvInstantiator.instantiate(
            entry, hydrated, format: format.to_sym, document: data
          )
        rescue StandardError => e
          engine_fallback(model_class, format, e)
        end
      end

      # --- Emission entry --------------------------------------------------

      # Emit `instance` to its wire Hash through the native plan lane.
      # Returns the wire Hash, or NOT_HANDLED when the Ruby lane should run.
      def emit_model(model_class, register, instance, format, options,
mapping_override: nil)
        lane = configured_lane
        return NOT_HANDLED if lane == :ruby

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

      # --- Failure handling ------------------------------------------------

      # Structured warning for an engine-level fallback (non-strict mode).
      def warn_fallback(model_class, format, reason)
        Kernel.warn(
          "[Lutaml::Model] native KV fallback for #{model_label(model_class)} " \
          "(#{format}); falling back to the Ruby lane: #{reason}",
        )
      end

      private

      def extension_singleton_methods
        singleton_class.instance_methods(false)
      end

      def ensure_extension_loaded!
        return if defined?(@extension_checked) && @extension_checked

        @extension_checked = true
        begin
          require "lutaml_rs"
        rescue LoadError, StandardError
          @extension_loaded = false
          return
        end
        methods = extension_singleton_methods
        @extension_loaded = methods.include?(:register_plan) &&
          methods.include?(:hydrate_kv) &&
          methods.include?(:emit_kv)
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
          raise FallbackError,
                "native KV plan unavailable for #{model_label(model_class)} " \
                "(#{format}): #{failure.reason}"
        end
        NOT_HANDLED
      end

      def engine_fallback(model_class, format, error_or_reason)
        reason = if error_or_reason.is_a?(::StandardError)
                   "#{error_or_reason.class}: #{error_or_reason.message}"
                 else
                   error_or_reason.to_s
                 end

        if configured_strict?
          raise FallbackError,
                "native KV fallback for #{model_label(model_class)} (#{format}): #{reason}"
        end

        warn_fallback(model_class, format, reason)
        NOT_HANDLED
      end

      def raise_unavailable!
        raise FallbackError,
              "native KV lane requested but the lutaml-rs extension is " \
              "unavailable or below MIN_NATIVE_VERSION #{MIN_NATIVE_VERSION}"
      end
    end
  end

  # Bootstrap constant for the seam file when the extension pre-defined
  # `Lutaml::Native`; the module itself is the canonical namespace.
  module NativeSeam
  end
end
