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

      # Global read-only model content — the compiled state seeds, raw
      # readers, content scanners and register accessors — is CLASS-level
      # and therefore shared across Ractors: the main Ractor compiles it
      # and every worker reads the already-defined methods. A worker only
      # reaches the compile when nothing has been published yet; Ruby then
      # either allows it (a class no other Ractor instantiated) or refuses
      # to modify a class another Ractor created (Ractor::IsolationError on
      # Ruby 4.1) — the refusal is translated into the instruction, never
      # leaked raw.
      def compile_global_state!(klass, what)
        yield
      rescue Ractor::IsolationError
        raise Lutaml::Model::Error,
              "#{what} for #{klass} is global read-only model state and " \
              "Ruby refused to compile it from a non-main Ractor (the class " \
              "already has instances in the main Ractor): publish it from the " \
              "main Ractor — instantiate or hydrate the model once in main " \
              "before spawning workers"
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
