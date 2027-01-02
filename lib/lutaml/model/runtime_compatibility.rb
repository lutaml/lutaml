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

      # Thread-safe process-level memo map used by the main Ractor's
      # caches. Replaces concurrent-ruby's Concurrent::Map so the first
      # cache access never loads concurrent-ruby: its require was the
      # single largest cost of a cold process's first parse or
      # serialize (dozens of files and thousands of allocations), paid
      # before any plan compiled.
      #
      # On MRI the GVL makes a single Hash read or write atomic, so the
      # hit path is a plain Hash lookup with no lock and writes take a
      # Mutex. Engines without a GVL (JRuby, TruffleRuby) synchronize
      # every access.
      #
      # `put_if_absent` is idempotent-write safe and returns the stored
      # value (the existing entry, or the inserted one): concurrent
      # builders of the same key all receive the first published object.
      class ThreadSafeMap
        LOCK_FREE_READS = RUBY_ENGINE == "ruby"
        private_constant :LOCK_FREE_READS

        def initialize
          @mutex = Mutex.new
          @hash = {}
        end

        def [](key)
          if LOCK_FREE_READS
            @hash[key]
          else
            @mutex.synchronize { @hash[key] }
          end
        end

        def []=(key, value)
          @mutex.synchronize { @hash[key] = value }
        end

        def put_if_absent(key, value)
          @mutex.synchronize do
            if @hash.key?(key)
              @hash[key]
            else
              @hash[key] = value
            end
          end
        end

        def compute_if_absent(key, &block)
          if LOCK_FREE_READS
            return @hash[key] if @hash.key?(key)
          else
            found, existing = @mutex.synchronize do
              [@hash.key?(key), @hash[key]]
            end
            return existing if found
          end
          computed = yield
          @mutex.synchronize do
            if @hash.key?(key)
              @hash[key]
            else
              @hash[key] = computed
            end
          end
        end

        def key?(key)
          if LOCK_FREE_READS
            @hash.key?(key)
          else
            @mutex.synchronize { @hash.key?(key) }
          end
        end

        def delete(key)
          @mutex.synchronize { @hash.delete(key) }
        end

        def clear
          @mutex.synchronize { @hash.clear }
        end

        def keys
          @mutex.synchronize { @hash.keys }
        end

        def each_key(&block)
          keys.each(&block)
          self
        end
      end

      # Compatibility name for the cache constants and call sites that
      # were written against the lazy Concurrent::Map wrapper.
      LazyConcurrentMap = ThreadSafeMap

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
