# frozen_string_literal: true

module Lutaml
  # The explicit operating Context for the whole LutaML gem.
  #
  # The Context architecture splits Ractor-visible state in two:
  #
  # * **Global read-only content** — derived from class definitions or
  #   declarations, computed once, frozen and shared — is published by
  #   the main context (Context.publish, Context.global) and read by
  #   every Ractor. Workers only read it.
  # * **Context information** — the per-Ractor Runtime (caches and
  #   derived data, one Runtime object per Ractor in a single
  #   Ractor-local slot; Context.local and friends) and the per-fiber
  #   dynamic scopes (recursion/cycle-guard stacks, pools, flags and
  #   context selectors) — lives here, is never shared unless that is
  #   explicitly useful and safe, and is never published onto a class.
  #
  # Context.current is the only dynamic scope in the library: the
  # innermost Context.with binding, else the fiber's ambient Context
  # over the Ractor's Runtime. The former ad-hoc Thread.current[...]
  # slots are Context scopes, and the former Ractor.current[...] slots
  # are Context::Runtime entries.
  #
  # A worker never modifies a class: Ruby 4.1 rejects class_eval and
  # define_method from a non-main Ractor on a main-created class
  # (lutaml/lutaml#1853). When a worker needs global content the main
  # context has not published yet, it computes the same content into its
  # own context instead of writing it to the class.
  class Context
    # Whether this Ruby provides Ractor; engines without it (JRuby,
    # TruffleRuby) always run in the main context. Fixed for the
    # process, so answered once.
    RACTOR_AVAILABLE = defined?(::Ractor) && ::Ractor.respond_to?(:current) &&
      ::Ractor.respond_to?(:main)
    private_constant :RACTOR_AVAILABLE

    # The state that belongs to one Ractor: lazily filled caches and
    # derived data. It is never shared between Ractors; a worker builds
    # its own from the declarations it reads (class definitions,
    # published snapshots).
    class Runtime
      def initialize
        @values = {}
      end

      # The runtime value for `key`, initialized with the block when
      # absent (nil/false re-initialize, the former `||=` contract).
      def fetch(key)
        @values[key] || (@values[key] = yield)
      end

      # The runtime value for `key`, without seeding.
      def read(key)
        @values[key]
      end

      # Store a runtime value for `key`.
      def write(key, value)
        @values[key] = value
      end

      # Drop the runtime value for `key`.
      def delete(key)
        @values.delete(key)
        nil
      end

      # Drop every runtime value.
      def clear!
        @values.clear
        nil
      end
    end

    SCOPE_KEY = :__lutaml_model_context_scope__
    RUNTIME_KEY = :__lutaml_model_context_runtime__

    # The slot holding a worker's copies of global content the main
    # context had not published when the worker needed it.
    GLOBAL_CONTENT_SLOT = :__lutaml_ractor_global_content__

    class << self
      # ---- Context ownership -------------------------------------------

      # The Context in effect in this fiber: the innermost Context.with
      # binding, else the fiber's ambient Context over the Ractor's
      # Runtime.
      def current
        Thread.current[SCOPE_KEY] ||= new(runtime)
      end

      # Bind `context` for the duration of a block (fiber-local).
      def with(context)
        previous = Thread.current[SCOPE_KEY]
        Thread.current[SCOPE_KEY] = context
        yield context
      ensure
        Thread.current[SCOPE_KEY] = previous
      end

      # The per-Ractor Runtime: one Runtime object per Ractor, held in a
      # single Ractor-local slot. Engines without Ractor keep one per
      # thread.
      def runtime
        if RACTOR_AVAILABLE
          ::Ractor.current[RUNTIME_KEY] ||= Runtime.new
        else
          Thread.current[RUNTIME_KEY] ||= Runtime.new
        end
      end

      # Drop the runtime of the current Ractor (testing reset).
      def reset_runtime!
        runtime.clear!
      end

      # ---- Environment ---------------------------------------------------

      # Whether this Ruby provides Ractor; engines without it (JRuby,
      # TruffleRuby) always run in the main context.
      def available?
        RACTOR_AVAILABLE
      end

      # Whether this is the main context: the only one allowed to
      # publish global content or to modify a class. The predicate is on
      # the per-instance hot path (ivar/attribute-table caches, seeds and
      # register resolution); Ruby 3.4+ answers it directly with
      # `Ractor.main?` — the `Ractor.current == Ractor.main` comparison
      # it replaces measured ~1.7x slower.
      if defined?(::Ractor) && ::Ractor.respond_to?(:main?)
        def main?
          ::Ractor.main?
        end
      else
        def main?
          !RACTOR_AVAILABLE || ::Ractor.current == ::Ractor.main
        end
      end

      # ---- Global read-only content -----------------------------------

      # Publish a snapshot of `value` as global read-only content: a
      # copied, deeply frozen, Ractor-shareable structure that every
      # Ractor may read. The source stays mutable and owned by the main
      # context. Only the main context of a Ractor-capable Ruby
      # publishes; elsewhere the value is returned as is.
      def publish(value)
        return value unless available? && main?

        shareable_copy(value)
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

      # ---- Context entries (per Ractor) --------------------------------

      # Per-Ractor context for `slot`, seeded with `initial` when the
      # current Ractor has none. Context is Ractor-local: it is never
      # shared and never published onto a class. With a block, the
      # default is built only on a miss: `Context.local(slot) { {} }`
      # keeps a hot lookup from allocating the default it will discard.
      def local(slot, initial = nil)
        runtime.fetch(slot) { block_given? ? yield : initial }
      end

      # The current Ractor's context for `slot`, without seeding.
      def local_read(slot)
        runtime.read(slot)
      end

      # Store context in `slot` for the current Ractor only.
      def local_set(slot, value)
        runtime.write(slot, value)
      end

      # Clear a mutable collection in `slot` for the current Ractor.
      def local_clear(slot)
        runtime.read(slot)&.clear
        nil
      end

      # ---- Sharing mechanics -------------------------------------------
      #
      # The primitives every Context publication and shareable method
      # definition is built on.

      # Define a method whose defining Proc is shareable so the method
      # can be called from any Ractor.
      def define_shareable_method(target, name, &block)
        shareable = available? ? ::Ractor.make_shareable(block) : block
        target.define_method(name, &shareable)
      end

      # Define a singleton method whose defining Proc is shareable.
      def define_shareable_singleton_method(target, name, &block)
        shareable = available? ? ::Ractor.make_shareable(block) : block
        target.define_singleton_method(name, &shareable)
      end

      # Build a deeply frozen, Ractor-shareable copy of configuration
      # state.
      def shareable_copy(value)
        return value unless available?
        return value if ::Ractor.shareable?(value)

        copied = case value
                 when ::Hash
                   value.each_with_object({}) do |(key, item), hash|
                     hash[shareable_copy(key)] = shareable_copy(item)
                   end
                 when ::Array
                   value.map { |item| shareable_copy(item) }
                 when ::String
                   value.frozen? ? value : value.dup.freeze
                 when ::Time
                   value.dup.freeze
                 when ::Proc
                   ::Ractor.shareable?(value) ? value : ::Ractor.make_shareable(value)
                 else
                   unless ::Ractor.shareable?(value)
                     raise TypeError, "cannot share #{value.class}"
                   end

                   value
                 end
        ::Ractor.make_shareable(copied)
      end
    end

    attr_reader :runtime

    def initialize(runtime = self.class.runtime)
      @runtime = runtime
      @scope = {}
    end

    # ---- Dynamic per-fiber scopes -------------------------------------
    #
    # Named, explicit and scoped to the Context: the former
    # Thread.current[...] slots. A Context created with Context.with
    # carries its own scopes, so a scope cannot leak outside the block.

    # The list for `key` (a recursion stack, a pool), created empty on
    # first use.
    def stack(key)
      @scope[key] ||= []
    end

    # The list for `key` when one exists, without creating it.
    def stack_read(key)
      @scope[key]
    end

    # Drop the list for `key` (reset the scope).
    def stack_clear(key)
      @scope.delete(key)
      nil
    end

    # The scoped value for `key`, or nil.
    def read(key)
      @scope[key]
    end

    # Store a scoped value for `key`.
    def write(key, value)
      @scope[key] = value
    end

    # The scoped value for `key`, initialized with the block when absent
    # (nil/false re-initialize, the former `||=` contract).
    def fetch(key)
      @scope[key] || (@scope[key] = yield)
    end

    # Drop the scoped value for `key`.
    def delete(key)
      @scope.delete(key)
      nil
    end
  end
end
