# frozen_string_literal: true

module Lutaml
  module Model
    # Helpers for defining methods and sharing configuration between Ractors.
    module RactorSupport
      module_function

      # Whether this Ruby provides the Ractor API (MRI >= 3.0; non-MRI
      # engines skip the native extension and need no Ractor isolation).
      def available?
        defined?(::Ractor) && ::Ractor.respond_to?(:current) &&
          ::Ractor.respond_to?(:main)
      end

      # Whether the current execution context is the main Ractor (or a
      # non-Ractor engine, which behaves as a single main context).
      def main?
        !available? || ::Ractor.current == ::Ractor.main
      end

      # Define a method whose defining Proc is shareable so the method can be
      # called from any Ractor.
      def define_shareable_method(target, name, &block)
        shareable = available? ? ::Ractor.make_shareable(block) : block
        target.define_method(name, &shareable)
      end

      # Define a singleton method whose defining Proc is shareable.
      def define_shareable_singleton_method(target, name, &block)
        shareable = available? ? ::Ractor.make_shareable(block) : block
        target.define_singleton_method(name, &shareable)
      end

      # Build a deeply frozen, Ractor-shareable copy of configuration state.
      def shareable_copy(value)
        return value unless available?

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
                   Ractor.shareable?(value) ? value : Ractor.make_shareable(value)
                 else
                   unless Ractor.shareable?(value)
                     raise TypeError, "cannot share #{value.class}"
                   end

                   value
                 end
        Ractor.make_shareable(copied)
      end
    end
  end
end
