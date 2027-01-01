# frozen_string_literal: true

module Lutaml
  module Model
    # TypeRegistry is a pure data store for type mappings.
    #
    # This is an INTERNAL class. Users should use Register and GlobalRegister.
    #
    # Responsibility: Store and retrieve type mappings (Symbol => Class)
    #
    # This class has NO knowledge of:
    # - Type resolution logic (see TypeResolver)
    # - Type substitution (see TypeSubstitution)
    # - Fallback chains (see TypeContext)
    # - Caching (see CachedTypeResolver)
    #
    # @api private
    #
    # @example Basic usage
    #   registry = TypeRegistry.new
    #   registry.register(:string, Lutaml::Model::Type::String)
    #   registry.lookup(:string) #=> Lutaml::Model::Type::String
    #   registry.registered?(:string) #=> true
    #
    # @example Iterating over registered types
    #   registry.names #=> [:string, :integer, :boolean]
    #
    class TypeRegistry
      # Raw registry entries: values may be Proc/LazyClass references
      # until first lookup. Internal consumers that need shareable
      # entries (the Ractor snapshot) read this; callers that need the
      # resolved name => class map use #types.
      def raw_types
        @types
      end

      # Shareable lazy reference to a built-in type class by fully
      # qualified constant name. Built-in types register through this
      # instead of resolving every class at definition time, so a
      # process loads only the type files it actually uses. Frozen and
      # self-contained, so the main Ractor's snapshot can carry it to
      # worker Ractors unchanged; #call resolves the constant on first
      # lookup.
      class LazyClass
        attr_reader :name

        def initialize(name)
          @name = name.to_s.freeze
          freeze
        end

        def call
          Object.const_get(@name)
        end
      end

      # Initialize a new empty TypeRegistry
      def initialize
        @types = {}
      end

      # Register a type class with a given name.
      # Accepts a Class for eager registration, a Proc for lazy
      # registration, or a LazyClass reference for a built-in type.
      #
      # @param name [Symbol, String] The name to register the type under
      # @param klass [Class, Proc, LazyClass] The type class, or a lazy reference
      # @return [Class, Proc, LazyClass] The registered value
      #
      # @example Eager registration
      #   registry.register(:custom_text, MyCustomText)
      #
      # @example Lazy registration with Proc
      #   autoload :Divergence, "mml/v3/vector_calculus"
      #   registry.register(:divergence, -> { Mml::V3::Divergence })
      def register(name, klass)
        @types[name.to_sym] = klass
        RegistrationEpoch.bump!(name)
        if defined?(Lutaml::Model::GlobalContext) &&
            Lutaml::Model::GlobalContext.respond_to?(:publish_snapshot!)
          Lutaml::Model::GlobalContext.publish_snapshot!
        end
        klass
      end

      # Resolved name => class map, backed by the registry's own hash:
      # lazy references are resolved in place first so callers inspecting
      # the registry (built-in name lookups, schema exporters, namespace
      # type selection) always see real classes, and callers mutating the
      # returned map (MML's definition-time placeholders) update the
      # registry as before.
      def types
        @types.each_key do |name|
          value = @types[name]
          lookup(name) if value.is_a?(Proc) || value.is_a?(LazyClass)
        end
        @types
      end

      # Look up a type class by name. If the type was registered as a Proc
      # or LazyClass (lazy registration), it is called and the result is
      # cached in place.
      #
      # @param name [Symbol, String] The name of the type to look up
      # @return [Class, nil] The type class, or nil if not found
      #
      # @example
      #   registry.lookup(:string) #=> Lutaml::Model::Type::String
      #   registry.lookup(:unknown) #=> nil
      def lookup(name)
        key = name.to_sym
        value = @types[key]

        if value.is_a?(Proc) || value.is_a?(LazyClass)
          resolved = value.call
          @types[key] = resolved
          resolved
        else
          value
        end
      end

      # Check if a type is registered
      #
      # @param name [Symbol, String] The name of the type to check
      # @return [Boolean] true if the type is registered, false otherwise
      #
      # @example
      #   registry.registered?(:string) #=> true
      #   registry.registered?(:unknown) #=> false
      def registered?(name)
        @types.key?(name.to_sym)
      end

      # Get all registered type names
      #
      # @return [Array<Symbol>] List of all registered type names
      #
      # @example
      #   registry.names #=> [:string, :integer, :boolean]
      def names
        @types.keys
      end

      # Clear all registered types
      #
      # This is primarily useful for testing to ensure isolation.
      #
      # @return [Hash] Empty hash
      #
      # @example
      #   registry.clear #=> {}
      def clear
        @types.clear
        @types
      end

      # Check if the registry is empty
      #
      # @return [Boolean] true if no types are registered
      def empty?
        @types.empty?
      end

      # Get the number of registered types
      #
      # @return [Integer] Number of registered types
      def size
        @types.size
      end

      # Iterate over all registered types
      #
      # @yield [Symbol, Class] Yields name and class for each registered type
      # @return [Enumerator] If no block given
      #
      # @example
      #   registry.each { |name, klass| puts "#{name}: #{klass}" }
      def each(&block)
        types.each(&block)
      end

      # Create a copy of this registry
      #
      # @return [TypeRegistry] A new registry with the same types
      def dup
        new_registry = self.class.new
        @types.each do |name, klass|
          new_registry.register(name, klass)
        end
        new_registry
      end

      # Merge another registry into this one
      #
      # @param other [TypeRegistry] Another registry to merge
      # @return [TypeRegistry] self for chaining
      def merge!(other)
        other.raw_types.each do |name, klass|
          register(name, klass) unless registered?(name)
        end
        self
      end

      # Create a new registry by merging this one with another
      #
      # @param other [TypeRegistry] Another registry to merge
      # @return [TypeRegistry] A new merged registry
      def merge(other)
        dup.merge!(other)
      end
    end
  end
end
