# frozen_string_literal: true

module Lutaml
  module Model
    module Schema
      autoload :BaseSchema, "#{__dir__}/schema/base_schema"
      autoload :ClassLoader, "#{__dir__}/schema/class_loader"
      autoload :CompiledOutput, "#{__dir__}/schema/compiled_output"
      autoload :FileWriter, "#{__dir__}/schema/file_writer"
      autoload :ModuleNesting, "#{__dir__}/schema/module_nesting"
      autoload :NamespaceNaming, "#{__dir__}/schema/namespace_naming"
      autoload :RegistryGenerator, "#{__dir__}/schema/registry_generator"
      autoload :Templates, "#{__dir__}/schema/templates"
      autoload :SharedMethods, "#{__dir__}/schema/shared_methods"
      autoload :Helpers, "#{__dir__}/schema/helpers"
      autoload :JsonSchema, "#{__dir__}/schema/json_schema"
      autoload :YamlSchema, "#{__dir__}/schema/yaml_schema"
      Lutaml::Model::RuntimeCompatibility.autoload_native(
        self,
        {
          XmlCompiler: "#{__dir__}/schema/xml_compiler",
          RngCompiler: "#{__dir__}/schema/rng_compiler",
          RncCompiler: "#{__dir__}/schema/rnc_compiler",
        },
      )
      autoload :Generator, "#{__dir__}/schema/generator"
      autoload :Renderer, "#{__dir__}/schema/renderer"
      autoload :Decorators, "#{__dir__}/schema/decorators"
      autoload :Definitions, "#{__dir__}/schema/definitions"
      autoload :Renderers, "#{__dir__}/schema/renderers"

      # Registry for format-specific schema methods.
      # Format plugins register their schema methods at load time.
      @registered_methods = {}

      # Register a schema method dynamically.
      # Format plugins call this to add their schema generation/parsing methods.
      #
      # @param name [Symbol] The method name (e.g., :to_xsd, :from_xml)
      # @param block [Proc] The implementation
      def self.register_method(name, &block)
        @registered_methods[name] = block
        publish_registered_methods
        Lutaml::Context.define_shareable_singleton_method(self, name, &block)
      rescue ArgumentError, TypeError
        define_singleton_method(name, &block)
      rescue StandardError => e
        # Engines without Ractor (JRuby) leave the constant undefined:
        # only a real IsolationError takes the fallback there.
        raise unless defined?(Ractor::IsolationError) &&
          e.is_a?(Ractor::IsolationError)

        define_singleton_method(name, &block)
      end

      # Check if a schema method is registered.
      #
      # @param name [Symbol] The method name
      # @return [Boolean]
      def self.method_registered?(name)
        published = @registered_method_names
        return published.key?(name) if published

        # No published key set: nothing has registered a method yet, and
        # the registry itself stays on the main context (its blocks are
        # not shareable) — a worker has nothing to find.
        Lutaml::Context.main? && @registered_methods.key?(name)
      end

      # The registered names are global read-only content: every
      # registration republishes the frozen key set, so a worker answers the
      # introspection query by reading it (lutaml/lutaml#1912) instead of
      # reaching into the registry. The blocks themselves stay on the main
      # context; the singleton methods they define are already shareable,
      # and those are what a worker calls.
      def self.publish_registered_methods
        @registered_method_names = Lutaml::Context.publish(
          @registered_methods.keys.to_h { |name| [name, true] },
        )
      end
      private_class_method :publish_registered_methods

      def self.to_json(klass, options = {})
        # The generator signatures are keyword-only; splat so callers may
        # pass an options hash positionally (#866).
        JsonSchema.generate(klass, **options)
      end

      def self.to_yaml(klass, options = {})
        YamlSchema.generate(klass, **options)
      end

      # XML-specific methods (to_xsd, to_relaxng, from_xml) are registered
      # by Lutaml::Xml at load time via register_method.
      # If called before the XML format is loaded, raise a helpful error.
      def self.to_xsd(_klass, _options = {})
        raise "XSD schema generation requires the XML format; " \
              "require \"lutaml/xml\" first."
      end

      def self.to_relaxng(_klass, _options = {})
        raise "RELAX NG schema generation requires the XML format; " \
              "require \"lutaml/xml\" first."
      end

      def self.from_xml(_xml, _options = {})
        raise "XML schema compilation requires the XML format; " \
              "require \"lutaml/xml\" first."
      end

      def self.target_namespace(_xml)
        raise "XML schema target namespace resolution requires the XML format; " \
              "require \"lutaml/xml\" first."
      end

      def self.from_relaxng(_rng, _options = {})
        raise "RELAX NG schema compilation requires the XML format; " \
              "require \"lutaml/xml\" first."
      end

      def self.from_rnc(_rnc, _options = {})
        raise "RNC schema compilation requires the XML format; " \
              "require \"lutaml/xml\" first."
      end
    end
  end
end
