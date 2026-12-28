# frozen_string_literal: true

module Lutaml
  module Xml
    # Registry for XmlNamespace classes to ensure identity and prevent
    # configuration loss during planning phase.
    #
    # Problem: Anonymous XmlNamespace classes were being recreated multiple
    # times, losing their configuration (e.g., element_form_default changes
    # from :qualified to :unqualified).
    #
    # Solution: Single registry ensures ONE Class object per unique
    # configuration, preserving namespace semantics throughout serialization.
    class NamespaceClassRegistry
      # Per-Ractor instance slot: the registry holds mutable hashes behind
      # a Mutex, so a non-main Ractor gets its own instance.
      INSTANCE_SLOT = :__lutaml_xml_namespace_class_registry__

      # The shareable `{uri => class}` snapshot of the named namespace
      # classes the main context registered. A worker cannot read the main
      # registry — those hashes are mutable and Ractor-local — so the main
      # context publishes this snapshot and every worker merges it into its
      # own registry (lutaml/lutaml#1917). Without it a worker answers nil
      # for a namespace class main defined, and recreates anonymous
      # duplicates of it.
      @shared_named_classes = Lutaml::Context.publish(
        generation: 0, classes: {},
      )
      @snapshot_generation = 0

      class << self
        # Get singleton instance (per Ractor)
        def instance
          registry = Lutaml::Context.local(INSTANCE_SLOT, new)
          registry.merge_main_snapshot! unless Lutaml::Context.main?
          registry
        end

        # The published snapshot of the main context's named classes, as
        # global read-only content every Ractor may read.
        def shared_named_classes
          @shared_named_classes
        end

        # Publish `classes` ({uri => class}) as the snapshot workers merge.
        # Main context only: a worker never publishes, it merges.
        def publish_named_classes!(classes)
          return unless Lutaml::Context.main?

          @snapshot_generation += 1
          @shared_named_classes = Lutaml::Context.publish(
            generation: @snapshot_generation, classes: classes,
          )
        end
      end

      def initialize
        @classes = {}
        @named_classes = {}
        @mutex = Mutex.new
        @merged_generation = 0
      end

      # Get or create anonymous namespace class with specific configuration.
      # Returns same Class object for identical configurations.
      #
      # @param uri [String, nil] Namespace URI
      # @param prefix [String, nil] Default prefix
      # @param element_form_default [Symbol] :qualified or :unqualified
      # @param attribute_form_default [Symbol] :qualified or :unqualified
      # @param element_form_default_set [Boolean] whether element_form_default was explicitly set
      # @return [Class] XmlNamespace subclass
      def get_or_create(uri: nil, prefix: nil,
                     element_form_default: :qualified,
                     attribute_form_default: :unqualified,
                     element_form_default_set: true)
        key = build_key(uri, prefix, element_form_default,
                        attribute_form_default,
                        element_form_default_set: element_form_default_set)

        @mutex.synchronize do
          # First check if a named class with this exact configuration exists
          # This ensures backward compatibility: string and class syntax produce same result
          return @named_classes[key] if @named_classes.key?(key)

          # Otherwise get or create anonymous class
          @classes[key] ||= create_anonymous_class(
            uri, prefix, element_form_default, attribute_form_default
          )
        end
      end

      # Register a named (user-defined) namespace class.
      # Ensures the class is properly configured and prevents duplicates.
      #
      # @param ns_class [Class] XmlNamespace subclass
      # @return [Class] The registered class
      # @raise [ArgumentError] if class is invalid
      def register_named(ns_class)
        validate_namespace_class!(ns_class)

        key = build_key_from_class(ns_class)

        registered = @mutex.synchronize do
          @named_classes[key] ||= ns_class
        end
        publish_named_snapshot!
        registered
      end

      # Find namespace class by URI or alias URI
      #
      # @param uri [String] URI that may be canonical or an alias
      # @return [Class, nil] The XmlNamespace class whose canonical URI or aliases match
      def find_by_uri_or_alias(uri)
        @mutex.synchronize do
          # Check named classes first
          @named_classes.each_value.find do |ns_class|
            ns_class.uri == uri || ns_class.is_alias?(uri)
          end || @classes.each_value.find do |ns_class|
            ns_class.uri == uri || ns_class.is_alias?(uri)
          end
        end
      end

      # Clear registry (for testing only)
      # @api private
      def clear!
        @mutex.synchronize do
          @classes.clear
          @named_classes.clear
        end
        publish_named_snapshot!
        nil
      end

      # Merge the main context's published `{uri => class}` snapshot into
      # this registry. The main context is the snapshot's source and merges
      # nothing; a worker merges each generation once, so a class main
      # registered later is picked up on the worker's next lookup. Keys are
      # rebuilt from the class, so the merged entry answers lookups by
      # canonical URI and by alias exactly as the main registry does.
      # @api private
      def merge_main_snapshot!
        return if Lutaml::Context.main?

        snapshot = self.class.shared_named_classes
        return if snapshot.nil? || snapshot[:generation] == @merged_generation

        @mutex.synchronize do
          snapshot[:classes].each_value do |ns_class|
            @named_classes[build_key_from_class(ns_class)] ||= ns_class
          end
        end
        @merged_generation = snapshot[:generation]
        nil
      end

      private

      # Republish the named classes as the shareable snapshot. A no-op
      # outside the main context, where the snapshot is published.
      def publish_named_snapshot!
        return unless Lutaml::Context.main?

        classes = @mutex.synchronize do
          @named_classes.each_value.to_h { |ns_class| [ns_class.uri, ns_class] }
        end
        self.class.publish_named_classes!(classes)
      end

      # Build unique key for namespace configuration
      def build_key(uri, prefix, element_form, attribute_form,
element_form_default_set: true)
        [
          uri || "nil",
          prefix || "nil",
          element_form_default_set.to_s,
          element_form.to_s,
          attribute_form.to_s,
        ].join("|")
      end

      # Build key from existing namespace class
      def build_key_from_class(ns_class)
        build_key(
          ns_class.uri,
          ns_class.prefix_default,
          ns_class.element_form_default,
          ns_class.attribute_form_default,
          element_form_default_set: ns_class.element_form_default_set?,
        )
      end

      # Create anonymous XmlNamespace subclass with configuration
      def create_anonymous_class(uri, prefix, element_form, attribute_form)
        Class.new(Lutaml::Xml::Namespace) do
          self.uri uri if uri
          prefix_default prefix if prefix
          element_form_default element_form
          attribute_form_default attribute_form
        end
      end

      # Validate namespace class is proper subclass
      # Accepts both Lutaml::Xml::Namespace and Lutaml::Model::Xml::Namespace for compatibility
      def validate_namespace_class!(ns_class)
        is_valid = ns_class.is_a?(Class) && (
          (defined?(::Lutaml::Xml::Namespace) && ns_class < ::Lutaml::Xml::Namespace) ||
          (defined?(::Lutaml::Model::Xml::Namespace) && ns_class < ::Lutaml::Model::Xml::Namespace)
        )
        unless is_valid
          raise ArgumentError,
                "Expected XmlNamespace subclass, got #{ns_class.class}"
        end
      end
    end
  end
end
