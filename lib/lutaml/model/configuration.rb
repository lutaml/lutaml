# frozen_string_literal: true

module Lutaml
  module Model
    # Single source of truth for Lutaml::Model configuration.
    #
    # Adapter methods delegate to AdapterResolver. This class retains
    # the configure block API, register, and non-adapter settings.
    #
    # @example Basic configuration
    #   Lutaml::Model::Configuration.configure do |config|
    #     config.xml_adapter = :nokogiri
    #     config.json_adapter = :standard
    #   end
    #
    class Configuration
      attr_reader :default_register
      # Whole-document native materialization for plan-compilable XML
      # models (Leptris::XML::Descriptor walk), on by default. Turn it
      # off to run every XML parse on the interpretive lane.
      attr_reader :xml_plan_fast_path
      # Ordered/mixed-content models on the plan path, on by default.
      # The per-node ordered hydration is faster than the interpretive
      # lane on time; its allocations sit above the downstream budget
      # gates (niso pnas ratio 1.25), so a change to this lane is
      # measured against those gates before it ships.
      attr_reader :xml_plan_ordered_path
      # #909: when false, XML deserialization skips the per-instance
      # element_order/attribute_order summaries — read-only consumers of
      # large documents never serialize back and should not pay for
      # hundreds of thousands of pinned order records.
      attr_reader :element_order_tracking
      # Key-value native lane preference (Config-centralized; no environment
      # variables): :auto (native when the bundled native extension is
      # loaded and compatible), :native (require native; strict raises when
      # unavailable), or :ruby (explicit pure-Ruby A/B lane).
      attr_reader :native_kv_lane
      # Strict fallback containment: turns a native-lane fallback (engine
      # error or an unsupported plan shape) into a raised
      # Lutaml::Native::FallbackError. Off by default; CI/test suites opt in.
      attr_reader :native_strict
      # Minimum document complexity for the native KV lane in :auto mode.
      # Small documents stay on the Ruby lane (the fixed seam cost exceeds
      # the native savings there); `:native` and strict mode bypass the gate.
      attr_reader :native_kv_min_nodes
      # Minimum raw JSON source size (bytes) for the native raw-JSON
      # hydration fast path in :auto mode.
      attr_reader :native_kv_min_bytes

      def xml_plan_fast_path=(value)
        @xml_plan_fast_path = value
        notify_shared_state_change
        value
      end

      def xml_plan_ordered_path=(value)
        @xml_plan_ordered_path = value
        notify_shared_state_change
        value
      end

      def element_order_tracking=(value)
        @element_order_tracking = value
        notify_shared_state_change
        value
      end

      def native_strict=(value)
        @native_strict = value
        notify_shared_state_change
        value
      end

      def native_kv_min_nodes=(value)
        @native_kv_min_nodes = value
        notify_shared_state_change
        value
      end

      def native_kv_min_bytes=(value)
        @native_kv_min_bytes = value
        notify_shared_state_change
        value
      end

      alias native_lane native_kv_lane
      alias native_fallback_strict native_strict
      alias native_fallback_strict= native_strict=

      def native_kv_lane=(value)
        @native_kv_lane = case value
                          when :auto, "auto" then :auto
                          when :native, "native", true then :native
                          when :ruby, "ruby", :pure_ruby, "pure_ruby", false then :ruby
                          else
                            raise ArgumentError,
                                  "Unknown native_kv_lane: #{value.inspect}. " \
                                  "Expected :auto, :native, or :ruby."
                          end
        notify_shared_state_change
        @native_kv_lane
      end

      alias native_lane= native_kv_lane=

      def conversion_cache=(store)
        @conversion_cache = store
        Lutaml::Model::Delta.invalidate!
        notify_shared_state_change
        store
      end

      def initialize
        @default_register = :default
        @conversion_cache = nil
        @configured = false
        @xml_plan_fast_path = true
        # On by default since the engine fix: leptris#1743 (the
        # exponential flatten on diamond-shared plan graphs) shipped in
        # 1.9.366.2's identity-memo flatten_plan — the ISO_13849 corpus
        # that hung for 28+ CPU-min now parses in ~8s warm. The floor
        # bump (MIN_LEPTRIS_VERSION = 1.9.366.2) keeps consumers on
        # memo-less engines off this lane.
        @xml_plan_ordered_path = true
        @element_order_tracking = true
        @native_kv_lane = :auto
        @native_strict = false
        @native_kv_min_nodes = 16
        @native_kv_min_bytes = 512
      end

      def configure
        yield self if block_given?
        @configured = true
        notify_shared_state_change
        self
      end

      # Store consulted by classes that declare `cache_conversions`.
      # Defaults to a memory-backed Lutaml::Store::BasicStore when the
      # lutaml-store gem is loaded (the application opts in by adding it
      # to its Gemfile and requiring "lutaml/store"). Assign any object
      # responding to #get/#set to override, false to disable caching
      # entirely, or nil to return to auto-detection.
      def conversion_cache
        return if @conversion_cache == false

        @conversion_cache ||= default_conversion_cache
      end

      def configured?
        @configured
      end

      # Dynamic accessor for adapter types — delegates to AdapterResolver
      def adapter_for(format)
        AdapterResolver.configured_type(format)
      end

      # Dynamic setter for adapter types — delegates to AdapterResolver
      def set_adapter(format, adapter_type)
        AdapterResolver.set_adapter_type(format, adapter_type)
      end

      # Get adapter class for a format
      def get_adapter(format)
        AdapterResolver.adapter_for(format)
      end

      def default_register=(value)
        @default_register = case value
                            when Symbol then value
                            when Lutaml::Model::Register then value.id
                            else
                              raise ArgumentError,
                                    "Unknown register: #{value.inspect}. " \
                                    "Expected a Symbol or a Lutaml::Model::Register instance."
                            end
        notify_shared_state_change
        @default_register
      end

      alias default_context_id default_register
      alias default_context_id= default_register=

      # Reset configuration to defaults
      def reset!
        @default_register = :default
        @conversion_cache = nil
        @configured = false
        @native_kv_lane = :auto
        @native_strict = false
        @native_kv_min_nodes = 16
        @native_kv_min_bytes = 512
        AdapterResolver.reset!
        AdapterScope.reset!
        Lutaml::Model::Delta.invalidate!
        notify_shared_state_change
      end

      # Shareable representation of this Configuration's settings.
      def snapshot_state
        {
          default_register: @default_register,
          conversion_cache: (@conversion_cache if !Lutaml::Model::RactorSupport.available? ||
            Ractor.shareable?(@conversion_cache)),
          configured: @configured,
          xml_plan_fast_path: @xml_plan_fast_path,
          xml_plan_ordered_path: @xml_plan_ordered_path,
          element_order_tracking: @element_order_tracking,
          native_kv_lane: @native_kv_lane,
          native_strict: @native_strict,
          native_kv_min_nodes: @native_kv_min_nodes,
          native_kv_min_bytes: @native_kv_min_bytes,
        }.freeze
      end

      # Seed a per-Ractor Configuration from the main Ractor's snapshot.
      def restore_shared_state(state)
        return self unless state

        @default_register = state[:default_register]
        @conversion_cache = state[:conversion_cache] if state.key?(:conversion_cache)
        @configured = state[:configured]
        @xml_plan_fast_path = state[:xml_plan_fast_path]
        @xml_plan_ordered_path = state[:xml_plan_ordered_path]
        @element_order_tracking = state[:element_order_tracking]
        @native_kv_lane = state[:native_kv_lane]
        @native_strict = state[:native_strict]
        @native_kv_min_nodes = state[:native_kv_min_nodes]
        @native_kv_min_bytes = state[:native_kv_min_bytes]
        self
      end

      def to_h
        {
          default_register: @default_register,
          configured: @configured,
        }
      end

      def mappings_class_for(format)
        Lutaml::Model::FormatRegistry.mappings_class_for(format)
      end

      def transformer_for(format)
        Lutaml::Model::FormatRegistry.transformer_for(format)
      end

      # Adapter accessors are defined dynamically by FormatRegistry.register
      # via define_method. These forward to AdapterResolver.
      # The generic set_adapter/get_adapter handle any format.

      private

      def notify_shared_state_change
        Lutaml::Model::Config.refresh_shared_state!(self)
      end

      def default_conversion_cache
        return unless defined?(::Lutaml::Store::BasicStore)

        ::Lutaml::Store::BasicStore.new(adapter: { type: :memory })
      end
    end
  end
end
