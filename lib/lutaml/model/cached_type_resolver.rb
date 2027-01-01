# frozen_string_literal: true

module Lutaml
  module Model
    # CachedTypeResolver adds caching to any TypeResolver using the Decorator pattern.
    #
    # This is an INTERNAL class. Users should use Register and GlobalRegister.
    #
    # Responsibility: Add caching to type resolution
    #
    # This class:
    # - Decorates any TypeResolver-like object (duck typing)
    # - Uses a runtime-selected cache backend
    # - Centralized cache management - ONE place to clear ALL type caches
    #
    # @api private
    #
    # @example Basic usage
    #   resolver = CachedTypeResolver.new(delegate: TypeResolver)
    #   resolver.resolve(:string, context)  # First call - resolves and caches
    #   resolver.resolve(:string, context)  # Second call - returns cached
    #
    # @example Clearing caches
    #   resolver.clear_cache(:my_context)  # Clear cache for specific context
    #   resolver.clear_all_caches          # Clear all caches
    #
    class CachedTypeResolver
      RuntimeCompatibility.autoload_native(
        self,
        ConcurrentMapCache: "#{__dir__}/cached_type_resolver/concurrent_map_cache",
      )

      # @return [Object] The delegate resolver (typically TypeResolver)
      attr_reader :delegate

      # A negative resolution entry. Carries the name's registration epoch at
      # failure time so a later registration of the same name retries the
      # lookup instead of re-raising a stale failure.
      CachedFailure = Struct.new(:error, :epoch)

      def self.default_cache_backend
        ConcurrentMapCache.new
      end

      # Create a new CachedTypeResolver.
      #
      # The default backend is created lazily on first use so requiring
      # lutaml/model does not load concurrent-ruby at startup.
      #
      # @param delegate [Object] Any object responding to #resolve(name, context)
      # @param cache_backend [Object] Any object implementing the resolver cache
      #   interface used internally by CachedTypeResolver
      def initialize(delegate:, cache_backend: nil)
        @delegate = delegate
        @cache_backend = cache_backend
      end

      # @return [Object] The resolver cache backend
      def cache_backend
        @cache_backend ||= self.class.default_cache_backend
      end

      # Resolve a type name to a class, using cache if available.
      #
      # Cache backends synchronize storage, but compute outside exclusive cache
      # updates so recursive type resolution can populate related keys.
      #
      # Failures are cached too: an unresolvable name is looked up again and
      # again (e.g. the MathML element names the mml gem declares before the
      # models that register them), and rebuilding the UnknownTypeError —
      # with its sorted available type names — on every lookup is expensive.
      # A cached failure is retried when the name's registration epoch changes
      # (a type or model is registered under that name), and clear_cache /
      # clear_all_caches drop it like any other entry.
      #
      # @param name [Symbol, String, Class] The type name or class to resolve
      # @param context [TypeContext, nil] The resolution context
      # @return [Class] The resolved type class
      # @raise [UnknownTypeError] If type cannot be resolved
      def resolve(name, context, materialize: true)
        return @delegate.resolve(name, context, materialize: false) unless materialize

        key = type_cache_key(name, context)
        backend = cache_backend
        cached = backend.fetch_or_store(key) do
          compute_resolution(name, context)
        end
        if cached.is_a?(CachedFailure)
          raise cached.error if cached.epoch == registration_epoch(name)

          backend.delete(key)
          cached = backend.fetch_or_store(key) do
            compute_resolution(name, context)
          end
          raise cached.error if cached.is_a?(CachedFailure)
        end

        cached
      end

      # Check if a type can be resolved, using cache if available.
      #
      # @param name [Symbol, String, Class] The type name or class to check
      # @param context [TypeContext, nil] The resolution context
      # @return [Boolean] true if type can be resolved
      def resolvable?(name, context)
        resolve(name, context)
        true
      rescue UnknownTypeError
        false
      end

      # Try to resolve a type, returning nil if not found.
      #
      # @param name [Symbol, String, Class] The type name or class to resolve
      # @param context [TypeContext] The resolution context
      # @return [Class, nil] The resolved type class or nil
      def resolve_or_nil(name, context)
        resolve(name, context)
      rescue UnknownTypeError
        nil
      end

      # Clear the cache for a specific context.
      #
      # @param context_id [Symbol] The context ID to clear caches for
      # @return [void]
      def clear_cache(context_id)
        cache_backend.clear_context(context_id)
      end

      # Clear all caches.
      #
      # @return [void]
      def clear_all_caches
        cache_backend.clear
      end

      # Get cache statistics (useful for debugging/monitoring).
      #
      # @return [Hash] Cache statistics
      def cache_stats
        keys = cache_backend.keys

        {
          size: keys.size,
          keys: keys,
        }
      end

      private

      def compute_resolution(name, context)
        @delegate.resolve(name, context)
      rescue UnknownTypeError => e
        CachedFailure.new(e, registration_epoch(name))
      end

      def registration_epoch(name)
        return 0 if name.is_a?(Class)

        RegistrationEpoch.current(name)
      end

      # Composite cache key: `[context_id, name]` when a context is present,
      # otherwise the bare name (Symbol or Class). The bare form avoids one
      # Array allocation per resolution in the common single-register run;
      # it cannot collide with composite keys since Arrays and
      # Symbols/Classes never match as Hash keys. Keys belonging to the nil
      # context are therefore the non-Array ones (see the backends'
      # #clear_context).
      def type_cache_key(name, context)
        bare = name.is_a?(Class) ? name : name.to_sym
        cid = context_id_for(context)
        cid ? [cid, bare] : bare
      end

      # A nil context (e.g. a register ID that has no registered type
      # context) is a legitimate "no namespace" resolution; the cache
      # key just forgoes the namespace slot.
      def context_id_for(context)
        context&.id
      end
    end
  end
end
