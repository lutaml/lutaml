# frozen_string_literal: true

module Lutaml
  module Model
    # The Ractor Context architecture.
    #
    # Two kinds of state, two stores:
    #
    # * Global read-only content — derived from class definitions,
    #   computed once, never mutated afterwards — is published by the
    #   main context (RactorContext.publish, RactorContext.global) and
    #   shared with every Ractor. Workers only read it.
    # * Context — per-Ractor caches and parse/instance state — is kept
    #   in Ractor-local storage (RactorContext.local and friends) and is
    #   never shared unless that is explicitly useful and safe.
    #
    # A worker never modifies a class: Ruby 4.1 rejects class_eval and
    # define_method from a non-main Ractor on a main-created class
    # (lutaml/lutaml#1853). When a worker needs global content the main
    # context has not published yet, it computes the same content into
    # its own context instead of writing it to the class.
    module RactorContext
      module_function

      # The slot holding a worker's copies of global content the main
      # context had not published when the worker needed it.
      GLOBAL_CONTENT_SLOT = :__lutaml_ractor_global_content__

      # Whether this Ruby provides Ractor; engines without it (JRuby,
      # TruffleRuby) always run in the main context.
      def available?
        defined?(::Ractor) && ::Ractor.respond_to?(:current) &&
          ::Ractor.respond_to?(:main)
      end

      # Whether this is the main context: the only one allowed to
      # publish global content or to modify a class.
      def main?
        !available? || ::Ractor.current == ::Ractor.main
      end

      # ---- Global read-only content -----------------------------------

      # Publish a snapshot of `value` as global read-only content: a
      # copied, deeply frozen, Ractor-shareable structure that every
      # Ractor may read. The source stays mutable and owned by the main
      # context. Only the main context of a Ractor-capable Ruby
      # publishes; elsewhere the value is returned as is.
      def publish(value)
        return value unless available? && main?

        Lutaml::Model::RactorSupport.shareable_copy(value)
      end

      # Lazily published global content keyed on a class. `table` is the
      # owner's own accessor for the table it publishes on, so the
      # owner keeps its encapsulation. The main context memoizes into
      # that table; a worker, unable to write class state, keeps the
      # same content in its own context.
      def global(owner, table, key)
        if main?
          table.call[key] ||= yield
        else
          per_owner = local(GLOBAL_CONTENT_SLOT, {})
          (per_owner[owner] ||= {})[key] ||= yield
        end
      end

      # Whether `value` is already shareable global content.
      def published?(value)
        !available? || ::Ractor.shareable?(value)
      end

      # Run a class modification that produces global read-only content
      # (compiled seeds, register accessors, XML dispatch seeds). Ruby
      # permits it from a worker when nothing forbids it and refuses on
      # 4.1 when the main Ractor created the class (lutaml/lutaml#1853);
      # the refusal becomes the instruction to publish from the main
      # context instead of a raw Ractor::IsolationError.
      def compile_global_state!(klass, what)
        yield
      rescue StandardError => e
        raise unless defined?(::Ractor::IsolationError) &&
          e.is_a?(::Ractor::IsolationError)

        raise Lutaml::Model::Error,
              "#{what} for #{klass} is global read-only model state and " \
              "Ruby refused to compile it from a non-main Ractor (the " \
              "class already has instances in the main Ractor): publish " \
              "it from the main Ractor — instantiate or hydrate the " \
              "model once in main, or call publish_ractor_state!, before " \
              "spawning workers"
      end

      # ---- Context ------------------------------------------------------

      # Per-Ractor context for `slot`, seeded with `initial` when the
      # current Ractor has none. Context is Ractor-local: it is never
      # shared and never published onto a class.
      def local(slot, initial)
        (::Ractor.current[slot] ||= initial)
      end

      # The current Ractor's context for `slot`, without seeding.
      def local_read(slot)
        ::Ractor.current[slot]
      end

      # Store context in `slot` for the current Ractor only.
      def local_set(slot, value)
        ::Ractor.current[slot] = value
      end

      # Clear a mutable collection in `slot` for the current Ractor.
      def local_clear(slot)
        ::Ractor.current[slot]&.clear
        nil
      end
    end
  end
end
