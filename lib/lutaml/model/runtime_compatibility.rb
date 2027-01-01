# frozen_string_literal: true

module Lutaml
  module Model
    module RuntimeCompatibility
      def self.windows?
        defined?(Gem) &&
          Gem.win_platform?
      end

      def self.autoload_native(namespace, constant_paths)
        constant_paths.each do |constant_name, path|
          namespace.autoload(constant_name, path)
        end
      end

      def self.require_native(*paths)
        return if defined?(Ractor) && !Lutaml::Context.main?

        paths.each { |path| require path }
      end

      # A Concurrent::Map that loads concurrent-ruby only when first used.
      # Cache constants stay class constants (shared across base and
      # subclass calls) without paying concurrent-ruby's require cost when
      # lutaml/model is loaded.
      class LazyConcurrentMap
        INIT_MUTEX = Mutex.new

        def [](key)
          map[key]
        end

        def []=(key, value)
          map[key] = value
        end

        def put_if_absent(key, value)
          map.put_if_absent(key, value)
        end

        def compute_if_absent(key, &block)
          map.compute_if_absent(key, &block)
        end

        def key?(key)
          map.key?(key)
        end

        def delete(key)
          map.delete(key)
        end

        def clear
          map.clear
        end

        def keys
          map.keys
        end

        private

        def map
          return @map if @map

          INIT_MUTEX.synchronize do
            @map ||= begin
              Lutaml::Model::RuntimeCompatibility.require_native("concurrent")
              Concurrent::Map.new
            end
          end
        end
      end

      def self.define_native_aliases(namespace, constant_targets)
        constant_targets.each do |constant_name, target_name|
          namespace.const_set(constant_name, constantize(target_name))
        end
      end

      def self.safe_constantize(name)
        parts = constant_parts(name)
        return nil if parts.empty?
        return nil unless Object.const_defined?(parts.first)

        parts.inject(Object) do |mod, part|
          if defined?(Ractor) && !Lutaml::Context.main? &&
              mod.autoload?(part)
            return nil
          end

          mod.const_get(part)
        end
      rescue NameError
        nil
      end

      def self.constantize(name)
        constant_parts(name).inject(Object) do |mod, part|
          mod.const_get(part, false)
        end
      end
      private_class_method :constantize

      def self.constant_parts(name)
        name.to_s.split("::").reject(&:empty?)
      end
      private_class_method :constant_parts
    end
  end
end
