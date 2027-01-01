# frozen_string_literal: true

module Lutaml
  module Model
    class CachedTypeResolver
      # Concurrent::Map-backed cache optimized for native Ruby runtimes.
      #
      # The value block runs outside an atomic compute section so nested type
      # resolution can re-enter the cache. Under concurrent misses, more than
      # one thread may compute; the first stored value wins.
      class ConcurrentMapCache
        # Main Ractor: thread-safe Concurrent::Map. Worker Ractor: plain
        # Hash owned by the Context-local resolver (never shared across
        # Ractors), so workers never load or touch concurrent-ruby.
        def initialize(store: nil)
          @store = store || default_store
        end

        def fetch_or_store(cache_key)
          return @store[cache_key] if @store.key?(cache_key)

          value = yield
          if @store.is_a?(::Hash)
            @store[cache_key] = value unless @store.key?(cache_key)
          else
            @store.put_if_absent(cache_key, value)
          end
          @store[cache_key]
        end

        def key?(cache_key)
          @store.key?(cache_key)
        end

        def delete(cache_key)
          @store.delete(cache_key)
        end

        def clear_context(context_id)
          @store.each_key do |key|
            # Non-Array keys are the bare, nil-context form (see
            # CachedTypeResolver#type_cache_key).
            @store.delete(key) if (key.is_a?(Array) ? key[0] : nil) == context_id
          end
        end

        def clear
          @store.clear
        end

        def keys
          @store.keys
        end

        private

        def default_store
          return {} unless Lutaml::Context.main?

          Lutaml::Model::RuntimeCompatibility.require_native("concurrent")
          Concurrent::Map.new
        end
      end
    end
  end
end
