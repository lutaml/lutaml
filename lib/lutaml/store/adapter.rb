# frozen_string_literal: true

module Lutaml
  module Store
    module Adapter
      autoload :Base, "lutaml/store/adapter/base"
      autoload :Memory, "lutaml/store/adapter/memory"
      autoload :FileSystem, "lutaml/store/adapter/filesystem"
      autoload :Sqlite, "lutaml/store/adapter/sqlite"
      autoload :MirrorAware, "lutaml/store/adapter/mirror_aware"

      @registry = {
        memory: "Memory",
        filesystem: "FileSystem",
        sqlite: "Sqlite",
      }

      def self.resolve(type, options = {})
        entry = registry[type.to_sym]
        raise ConfigurationError, "Unknown adapter type: #{type}" unless entry

        const_get(entry).new(options)
      end

      def self.register(type, adapter_class)
        @registry[type.to_sym] = adapter_class.name
        publish_registry_snapshot!
      end

      # Class instance variables are not readable from non-main Ractors
      # unless shareable: the main context publishes a frozen snapshot of
      # the registry and a worker reads that.
      def self.registry
        return @registry if lutaml_context_main?

        @__lutaml_ractor_registry_snapshot__ || {}
      end

      def self.publish_registry_snapshot!
        return unless lutaml_context_main?
        return unless defined?(::Ractor) && ::Ractor.respond_to?(:make_shareable)

        @__lutaml_ractor_registry_snapshot__ =
          ::Ractor.make_shareable(@registry.dup)
      rescue StandardError
        nil
      end

      def self.lutaml_context_main?
        !defined?(Lutaml::Context) ||
          !Lutaml::Context.respond_to?(:main?) || Lutaml::Context.main?
      end

      publish_registry_snapshot!
    end
  end
end
