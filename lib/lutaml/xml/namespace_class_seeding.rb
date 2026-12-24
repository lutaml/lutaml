# frozen_string_literal: true

module Lutaml
  module Xml
    # The main context's named namespace classes, published for every
    # Ractor (lutaml/lutaml#1917).
    #
    # A named XmlNamespace class is global read-only content: a mapping
    # registers it at class-definition time, and a Class object is
    # Ractor-shareable. The registry holding it is not — its hashes and
    # its Mutex are mutable Context state — so it is per Ractor, and a
    # worker's own registry used to start empty: the registry API lost the
    # main-defined classes, and with them named identity (an anonymous
    # duplicate could be minted for a URI the main context already named).
    #
    # The main registry publishes a frozen `{uri => class}` snapshot
    # whenever it gains a named class; a worker's registry merges the
    # snapshot into itself through the registry's own public API, which is
    # the only write a worker may make — its own registry, never a class.
    module NamespaceClassSnapshot
      # Context entry naming the snapshot a Ractor's registry already
      # merged, so the merge runs once per snapshot.
      SEEDED_SLOT = :__lutaml_xml_namespace_class_snapshot_seeded__

      class << self
        # The published `{uri => class}` snapshot: global read-only
        # content every Ractor may read, nil until the main registry
        # registers a named namespace class.
        def published
          @published
        end

        # Add `ns_class` to the published snapshot. Main context only: a
        # worker never publishes, and never registers a class the main
        # context did not (it merges what the main context published).
        def record(ns_class)
          return unless Lutaml::Context.main?

          uri = ns_class.uri
          return unless uri

          current = @published || {}
          return if current[uri].equal?(ns_class)

          @published = Lutaml::Context.publish(current.merge(uri => ns_class))
        end

        # Merge the published snapshot into `registry`: a worker's own
        # registry starts empty, so it takes the named classes the main
        # context registered (#1917). Idempotent, and a no-op in the main
        # context, whose registry is the source of the snapshot.
        def seed!(registry)
          snapshot = @published
          return registry if snapshot.nil? || snapshot.empty?
          return registry if Lutaml::Context.main?
          return registry if Lutaml::Context.local_read(SEEDED_SLOT).equal?(snapshot)

          snapshot.each_value { |ns_class| registry.register_named(ns_class) }
          Lutaml::Context.local_set(SEEDED_SLOT, snapshot)
          registry
        end
      end
    end

    # The hooks that keep the snapshot and the per-Ractor registries in
    # step. They extend the registry from outside its file: the registry
    # stays the owner of its own tables, and the publication is a
    # cross-Ractor concern of the Context architecture, not of the
    # registry's keying.
    module NamespaceClassRegistryRecording
      # A registry that gains a named class republishes the snapshot. Only
      # the main context publishes (NamespaceClassSnapshot.record), so the
      # registrations of a worker's own registry stay in that registry.
      def register_named(ns_class)
        registered = super
        NamespaceClassSnapshot.record(registered)
        registered
      end
    end

    module NamespaceClassRegistrySeeding
      # The per-Ractor registry, seeded with what the main context
      # published before it is handed out.
      def instance
        NamespaceClassSnapshot.seed!(super)
      end
    end

    NamespaceClassRegistry.prepend(NamespaceClassRegistryRecording)
    NamespaceClassRegistry.singleton_class.prepend(NamespaceClassRegistrySeeding)
  end
end
