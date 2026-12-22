# frozen_string_literal: true

module Lutaml
  module Model
    # Helpers for defining methods and sharing configuration between Ractors.
    module RactorSupport
      module_function

      # Define a method whose defining Proc is shareable so the method can be
      # called from any Ractor.
      def define_shareable_method(target, name, &block)
        target.define_method(name, &Ractor.make_shareable(block))
      end

      # Define a singleton method whose defining Proc is shareable.
      def define_shareable_singleton_method(target, name, &block)
        target.define_singleton_method(name, &Ractor.make_shareable(block))
      end

      # Build a deeply frozen, Ractor-shareable copy of configuration state.
      def shareable_copy(value)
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
