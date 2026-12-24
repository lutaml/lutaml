# frozen_string_literal: true

module Lutaml
  module Model
    # Configuration module - single entry point for all configuration.
    #
    # Delegates adapter resolution to AdapterResolver and scoped overrides
    # to AdapterScope. Keeps the configure block API for backward compatibility.
    module Config
      extend self

      # Dynamic format discovery from FormatRegistry
      def available_formats
        FormatRegistry.formats
      end

      # Dynamic key-value format discovery from FormatRegistry
      def key_value_formats
        FormatRegistry.key_value_formats
      end

      # Ractor-local key under which each Ractor's Configuration lives.
      CONFIG_SLOT = :__lutaml_model_configuration__

      # Per-Ractor Configuration instance, minted on first use.
      #
      # A Configuration is mutable and cannot be shared between Ractors. The
      # main Ractor owns the active instance; a non-main Ractor creates its
      # own Configuration seeded from the shareable snapshot published by the
      # main Ractor.
      def instance
        Lutaml::Context.local_read(CONFIG_SLOT) ||
          Lutaml::Context.local_set(CONFIG_SLOT, new_instance)
      end

      # Shareable snapshot of the main Ractor's configuration settings.
      def shared_state
        @shared_state
      end

      # Republish the shareable snapshot after the main Ractor's
      # configuration changes.
      def refresh_shared_state!(configuration = nil)
        return unless Lutaml::Context.main?

        configuration ||= Lutaml::Context.local_read(CONFIG_SLOT)
        state = configuration ? configuration.snapshot_state : Configuration.new.snapshot_state
        @shared_state = Lutaml::Context.publish(state)
      end

      # Reset the CURRENT Ractor's configuration to the defaults.
      #
      # The main Ractor owns the global configuration: it drops its
      # instance and republishes the defaults, so workers spawned
      # afterwards seed from them. A worker cannot publish, so its reset
      # stays Context-local — its own instance is dropped and the next
      # read re-seeds from the published snapshot — and no module state
      # is written from there (lutaml/lutaml#1913).
      #
      # This is the Configuration-instance drop the legacy
      # `Lutaml::Model.reset_configuration!` performed (next read is a
      # default Configuration); it does not touch adapter pins, unlike
      # `Configuration#reset!`, which resets an instance in place.
      def reset!
        Lutaml::Context.runtime.delete(CONFIG_SLOT)
        refresh_shared_state!
        nil
      end

      # Block-scoped adapter override (thread-safe).
      #
      # Pushes adapter overrides onto a thread-local stack for the duration
      # of the block. Restores previous state on exit.
      #
      # @param overrides [Hash{Symbol => Symbol}] format => adapter type name
      # @yield block within which overrides are active
      # @return [Object] the block's return value
      #
      # @example Testing with a specific adapter
      #   Config.with_adapter(xml: :leptris) do
      #     MyClass.from_xml(xml)  # Uses leptris
      #   end
      #
      # @example Library stacking
      #   Config.with_adapter(xml: :nokogiri, toml: :tomlib) do
      #     MyModel.from_xml(data)
      #   end
      def with_adapter(**overrides, &block)
        AdapterScope.with(overrides, &block)
      end

      # Delegate configure to Configuration
      def configure
        yield instance
        self
      end

      # Get adapter class for a format using the full resolution chain.
      #
      # @param format [Symbol] the format name
      # @return [Class, nil] the adapter class or nil
      def adapter_for(format)
        AdapterResolver.adapter_for(format)
      end

      # Unset a format's adapter pin (#1224): the format returns to
      # the selection ladder — auto-detection (moxml's runtime
      # answer), then the metadata default. The supported way to undo
      # another gem's process-wide pin.
      def unset_adapter_type(format)
        AdapterResolver.unset_adapter_type(format)
      end

      # Store a pre-resolved adapter class for a format.
      #
      # @param format [Symbol] the format name
      # @param adapter [Class] the adapter class
      def set_adapter_for(format, adapter)
        AdapterResolver.set_adapter_class(format, adapter)
      end

      # Dynamic adapter type accessors for boot-time formats.
      # Additional formats (xml, etc.) get their accessors registered
      # via FormatRegistry.register which calls define_adapter_type_methods.
      AVAILABLE_FORMATS = %i[json jsonl yaml toml hash yamls].freeze
      KEY_VALUE_FORMATS = AVAILABLE_FORMATS

      AVAILABLE_FORMATS.each do |format|
        Lutaml::Context.define_shareable_method(self, :"#{format}_adapter") do
          AdapterResolver.adapter_for(format)
        end

        Lutaml::Context.define_shareable_method(self, :"#{format}_adapter=") do |adapter_klass|
          AdapterResolver.set_adapter_class(format, adapter_klass)
        end

        Lutaml::Context.define_shareable_method(self, :"#{format}_adapter_type=") do |type_name|
          AdapterResolver.set_adapter_type(format, type_name)
        end

        Lutaml::Context.define_shareable_method(self, :"#{format}_adapter_type") do
          AdapterResolver.configured_type(format)
        end

        # Unset this format's adapter pin, restoring auto-detection
        # (#1234)
        Lutaml::Context.define_shareable_method(self, :"unset_#{format}_adapter_type") do
          AdapterResolver.unset_adapter_type(format)
        end
      end

      # Store used by classes that declare `cache_conversions`.
      # Duck-typed: anything responding to #get(key) and #set(key, value).
      # Defaults to a memory-backed Lutaml::Store::BasicStore when
      # Lutaml::Store is loaded (built into lutaml since 0.12.23);
      # assign false to disable caching, or nil to return to
      # auto-detection.
      def conversion_cache
        instance.conversion_cache
      end

      def conversion_cache=(store)
        instance.conversion_cache = store
      end

      def mappings_class_for(format)
        instance.mappings_class_for(format)
      end

      def transformer_for(format)
        instance.transformer_for(format)
      end

      def default_register
        instance.default_register
      end

      def default_register=(value)
        instance.default_register = value
      end

      def default_context_id
        instance.default_context_id
      end

      def default_context_id=(value)
        instance.default_context_id = value
      end

      def native_kv_lane
        instance.native_kv_lane
      end

      def native_kv_lane=(value)
        instance.native_kv_lane = value
      end

      alias native_lane native_kv_lane
      alias native_lane= native_kv_lane=

      def native_strict
        instance.native_strict
      end

      def native_strict=(value)
        instance.native_strict = value
      end

      alias native_fallback_strict native_strict
      alias native_fallback_strict= native_strict=

      def native_kv_min_nodes
        instance.native_kv_min_nodes
      end

      def native_kv_min_nodes=(value)
        instance.native_kv_min_nodes = value
      end

      def native_kv_min_bytes
        instance.native_kv_min_bytes
      end

      def native_kv_min_bytes=(value)
        instance.native_kv_min_bytes = value
      end

      # Define dynamic adapter type accessor methods for a format.
      # Called by FormatRegistry.register when a new format is registered.
      #
      # Defines two pairs of methods:
      #   - #{format}_adapter / #{format}_adapter= — adapter class getter/setter
      #   - #{format}_adapter_type / #{format}_adapter_type= — type name getter/setter
      #
      # @param format [Symbol] the format name
      def define_adapter_type_methods(format)
        return if method_defined?(:"#{format}_adapter_type=")

        # Adapter class getter (returns Class)
        Lutaml::Context.define_shareable_method(self, :"#{format}_adapter") do
          AdapterResolver.adapter_for(format)
        end

        # Adapter class setter (accepts Class)
        Lutaml::Context.define_shareable_method(self, :"#{format}_adapter=") do |adapter_klass|
          AdapterResolver.set_adapter_class(format, adapter_klass)
        end

        # Adapter type name setter (accepts Symbol like :nokogiri)
        Lutaml::Context.define_shareable_method(self, :"#{format}_adapter_type=") do |type_name|
          AdapterResolver.set_adapter_type(format, type_name)
        end

        # Adapter type name getter (returns Symbol or nil)
        Lutaml::Context.define_shareable_method(self, :"#{format}_adapter_type") do
          AdapterResolver.configured_type(format)
        end

        # Unset the adapter pin (#1224): the format returns to the
        # selection ladder (explicit configuration > auto-detection >
        # the metadata default). The only supported way to undo
        # another gem's process-wide pin.
        Lutaml::Context.define_shareable_method(self, :"unset_#{format}_adapter_type") do
          AdapterResolver.unset_adapter_type(format)
        end
      end

      def to_class_name(str)
        str.to_s.split("_").map(&:capitalize).join
      end

      private

      def new_instance
        configuration = Configuration.new
        if !Lutaml::Context.main?
          configuration.restore_shared_state(shared_state)
        end
        configuration
      end

      @shared_state = Lutaml::Context.publish(
        Configuration.new.snapshot_state,
      )
    end
  end
end
