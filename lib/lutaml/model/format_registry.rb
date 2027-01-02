# frozen_string_literal: true

module Lutaml
  module Model
    # Registry for serialization formats and their associated components.
    #
    # Manages the registration of formats (xml, json, yaml, etc.) and their
    # mapping classes, transformers, and adapter metadata. Adapter loading
    # and resolution is delegated to AdapterResolver.
    #
    class FormatRegistry
      STATE_SLOT = :__lutaml_format_registry_state__
      RESOLVED_SLOT = :__lutaml_format_registry_resolved__
      @shared_formats = Lutaml::Context.publish({})
      @attribute_warn_names = []
      @shared_attribute_warn_names = Lutaml::Context.publish([].freeze)

      # A shareable lazy reference to a format component class by fully
      # qualified constant name. Format entry files register their
      # mapping, transformer, adapter and loader classes through this so
      # requiring lutaml/model defines the format DSL without resolving
      # (and loading) every format implementation. Accessors resolve on
      # first use; frozen and self-contained so the published snapshot
      # carries it to worker Ractors unchanged.
      class LazyConstant
        attr_reader :name

        def initialize(name)
          @name = name.to_s.freeze
          freeze
        end

        def call
          Object.const_get(@name)
        end
      end

      def self.lazy_constant(name)
        LazyConstant.new(name)
      end

      # Attribute names that warn when overridden. Kept here (not on
      # Attribute) so format registration does not load the whole
      # Attribute module at require time; Attribute seeds its list from
      # these names on first load and later additions are forwarded.
      def self.add_attribute_warn_name(name)
        sym = name.to_sym
        list = (@attribute_warn_names ||= [])
        unless list.include?(sym)
          list << sym
          @shared_attribute_warn_names = Lutaml::Context.publish(list.dup)
        end
        if Lutaml::Context.main? &&
            Lutaml::Model.const_defined?(:Attribute, false) &&
            Lutaml::Model.autoload?(:Attribute).nil?
          attr_list = ::Lutaml::Model::Attribute.format_specific_warn_names
          attr_list.push(sym) unless attr_list.include?(sym)
        end
        sym
      end

      def self.add_attribute_warn_names(*names)
        names.each { |name| add_attribute_warn_name(name) }
      end

      def self.attribute_warn_names
        @shared_attribute_warn_names || [].freeze
      end

      class << self
        # Register a new format with its associated components.
        #
        # @param format [Symbol] the format name (e.g., :xml, :json)
        # @param mapping_class [Class] the mapping class for this format
        # @param adapter_class [Class, nil] the adapter class (nil for selectable formats)
        # @param transformer [Class] the transformer class for serialization
        # @param adapter_loader [Module, nil] optional module with load_adapter_file and class_for
        # @param castable_type [Class, nil] the castable type class
        # @param key_value [Boolean] whether this is a key-value format
        # @param error_types [Array<String, Class>] error types for this format
        # @param adapter_options [Hash, nil] { available: [...], default: :name }
        # @param lml_export [Boolean] whether LML exports project this format
        #   (a format the v2 contract cannot express yet — a grammar lens —
        #   declares false)
        def register(format, mapping_class:, adapter_class:, transformer:,
                     adapter_loader: nil, castable_type: nil, key_value: nil,
                     rdf: nil, error_types: nil, adapter_options: nil,
                     stream_methods: false, lml_export: true)
          ensure_main_ractor_registration!(format)
          validate_registration!(format, mapping_class, transformer)

          registered_formats[format] = {
            mapping_class: mapping_class,
            transformer: transformer,
            adapter_class: adapter_class,
            adapter_loader: adapter_loader,
            castable_type: castable_type,
            key_value: key_value,
            rdf: rdf,
            error_types: error_types,
            adapter_options: adapter_options,
            lml_export: lml_export,
            registered_at: Time.now,
          }
          publish_formats!

          # Register type methods on model classes
          ::Lutaml::Model::Type::Value.register_format_to_from_methods(format)
          ::Lutaml::Model::Serialize.register_format_mapping_method(format)
          ::Lutaml::Model::Serialize.register_from_format_method(format)
          ::Lutaml::Model::Serialize.register_to_format_method(format)
          ::Lutaml::Model::Serialize.register_stream_methods(format) if stream_methods

          ::Lutaml::Model::FormatRegistry.add_attribute_warn_name(:"to_#{format}")

          # Register adapter metadata with AdapterResolver
          if adapter_options
            # Selectable adapters — have multiple options (xml, toml, json, yaml, hash)
            AdapterResolver.register_metadata(format, adapter_options)
          elsif adapter_class
            # Fixed adapter (jsonl, yamls) — register as sole available adapter
            adapter_name = derive_adapter_name(adapter_class)
            AdapterResolver.register_fixed(format, adapter_class, adapter_name)
          end

          # Define adapter type accessor methods on Config module
          ::Lutaml::Model::Config.define_adapter_type_methods(format)

          # Define adapter accessor methods on Configuration class
          define_configuration_adapter_methods(format, adapter_options)

          registered_formats[format]
        end

        def unregister(format)
          registered_formats.delete(format)
          publish_formats!
        end

        def registered?(format)
          registered_formats.key?(format)
        end

        # Whether LML exports project this format. Wire and derived
        # formats are projected; a format the v2 contract cannot express
        # yet registers with lml_export: false, so binding one never
        # changes another model's export.
        def lml_export?(format)
          entry = registered_formats[format]
          entry.nil? || entry.fetch(:lml_export, true)
        end

        def mappings_class_for(format)
          resolved_entry(format, :mapping_class)
        end

        def transformer_for(format)
          resolved_entry(format, :transformer)
        end

        def adapter_class_for(format)
          resolved_entry(format, :adapter_class)
        end

        def adapter_loader_for(format)
          resolved_entry(format, :adapter_loader)
        end

        def adapter_options_for(format)
          registered_formats.dig(format, :adapter_options)
        end

        def castable_type_for(format)
          resolved_entry(format, :castable_type)
        end

        def formats
          registered_formats.keys
        end

        def key_value_formats
          registered_formats.select { |_, info| info[:key_value] }.keys
        end

        def key_value?(format)
          registered_formats.dig(format, :key_value) == true
        end

        def rdf_formats
          registered_formats.select { |_, info| info[:rdf] }.keys
        end

        def rdf?(format)
          registered_formats.dig(format, :rdf) == true
        end

        def error_types_for(format)
          registered_formats.dig(format, :error_types)
        end

        def all_error_types
          registered_formats.values.filter_map do |info|
            info[:error_types]
          end.flatten.compact
        end

        def info(format)
          entry = registered_formats[format]
          return nil unless entry

          entry.each_with_object({}) do |(key, value), resolved|
            resolved[key] = value.is_a?(LazyConstant) ? value.call : value
          end
        end

        def all
          registered_formats.dup
        end

        def reset!
          Lutaml::Context.local_set(STATE_SLOT, {})
          publish_formats!
          nil
        end

        private

        # Resolve a component entry from the per-Ractor format map. A
        # lazy entry resolves once into a per-Ractor cache; the
        # published entries stay frozen and shareable so every Ractor
        # resolves from its own constant table.
        def resolved_entry(format, key)
          entry = registered_formats[format]
          return nil unless entry

          value = entry[key]
          return value unless value.is_a?(LazyConstant)

          cache = Lutaml::Context.local(RESOLVED_SLOT) { {} }
          per_format = (cache[format] ||= {})
          return per_format[key] if per_format.key?(key)

          per_format[key] = value.call
        end

        def registered_formats
          Lutaml::Context.local(STATE_SLOT) { @shared_formats.dup }
        end

        def publish_formats!
          return unless Lutaml::Context.main?

          @shared_formats = Lutaml::Context.publish(registered_formats)
        end

        def define_configuration_adapter_methods(format, adapter_options)
          cfg = ::Lutaml::Model::Configuration
          return if cfg.method_defined?(:"#{format}_adapter=")

          adapter_options&.dig(:default)

          # Adapter class getter on Configuration instance
          Lutaml::Context.define_shareable_method(cfg, :"#{format}_adapter") do
            AdapterResolver.adapter_for(format)
          end

          # Adapter type name setter on Configuration instance
          Lutaml::Context.define_shareable_method(cfg, :"#{format}_adapter=") do |adapter_type|
            set_adapter(format, adapter_type)
          end

          # Aliased _type methods
          cfg.class_eval do
            alias_method :"#{format}_adapter_type=", :"#{format}_adapter="
          end
          cfg.class_eval do
            alias_method :"#{format}_adapter_type", :"#{format}_adapter"
          end
        end

        # Derive a symbol adapter name from an adapter class or lazy
        # class reference.
        #
        # @param adapter_class [Class, LazyConstant] e.g., Lutaml::Json::Adapter::StandardAdapter
        # @return [Symbol] e.g., :standard
        def derive_adapter_name(adapter_class)
          name = adapter_class.name
          return :standard unless name

          # Extract the adapter type from class name: "...::StandardAdapter" → :standard
          short = name.split("::").last
          short = short.delete_suffix("Adapter")
          short.downcase.to_sym
        end

        # Refuse a registration from a non-main Ractor with the
        # instruction instead of Ruby's raw refusal. Registration defines
        # methods on the main-created Type::Value and Serialize classes
        # and appends to shared metadata, which a worker may not touch:
        # Ruby 4.1 answers Ractor::IsolationError and 4.0.7 FrozenError
        # (lutaml/lutaml#1916). Every entry into the registry — a format
        # plugin, a grammar lens bind — is setup-time, main-only work; a
        # worker reads the published registry and uses what main bound.
        def ensure_main_ractor_registration!(format)
          return if Lutaml::Context.main?

          raise Lutaml::Model::Error,
                "registering the :#{format} format is main-Ractor setup: a " \
                "non-main Ractor cannot register a format (registration " \
                "defines methods on main-created classes). Bind or register " \
                "the format in the main Ractor — before spawning workers — " \
                "and use the registered format from the workers"
        end

        def validate_registration!(format, mapping_class, transformer)
          unless format.is_a?(Symbol)
            raise ArgumentError,
                  "Format must be a Symbol, got #{format.class}: #{format.inspect}"
          end

          if format.to_s.empty?
            raise ArgumentError, "Format cannot be empty"
          end

          unless mapping_class.is_a?(Class) || mapping_class.is_a?(LazyConstant)
            raise ArgumentError,
                  "mapping_class must be a Class, got #{mapping_class.class}"
          end

          unless transformer.is_a?(Class) || transformer.is_a?(LazyConstant)
            raise ArgumentError,
                  "transformer must be a Class, got #{transformer.class}"
          end

          if registered?(format)
            Lutaml::Model::Diagnostics.warn(
              code: "LUTAML_REGISTRATION_WARNING",
              message: "[Lutaml::Model] WARNING: Re-registering format :#{format}. " \
                       "This may cause unexpected behavior.",
            )
          end
        end
      end
    end
  end
end
