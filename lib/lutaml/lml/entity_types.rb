# frozen_string_literal: true

module Lutaml
  module Lml
    # Single source of truth for entity types held on a Document. Each
    # entity model declares self.entity_type (the Document collection
    # name); consumers iterate this registry instead of hardcoding the
    # type list in four places.
    module EntityTypes
      # The Ractor's own copy of a table, for a worker that reaches the
      # registry before the main context published it.
      ALL_SLOT = :__lutaml_lml_entity_types_all__
      BY_SYMBOL_SLOT = :__lutaml_lml_entity_types_by_symbol__

      # Registry built lazily (method, not load-time constant): the entity
      # model classes load later in the boot, and eager evaluation would
      # reference them before they are defined.
      #
      # Both tables are global read-only content: the main context builds
      # them once and publishes them frozen (a Class is Ractor-shareable),
      # so every Ractor reads the same table. A worker that needs one
      # before the main context published it builds the same table into its
      # own Context, once per Ractor — it cannot write the module
      # (lutaml/lutaml#1910).
      def self.all
        published = @all
        return published if published

        return worker_table(ALL_SLOT) { build_all } unless Lutaml::Context.main?

        @all = Lutaml::Context.publish(build_all)
      end

      def self.by_symbol
        published = @by_symbol
        return published if published

        return worker_table(BY_SYMBOL_SLOT) { build_by_symbol } unless Lutaml::Context.main?

        @by_symbol = Lutaml::Context.publish(build_by_symbol)
      end

      def self.symbols
        by_symbol.keys
      end

      # Entities that can own attributes/associations (excludes enums).
      def self.classifiable
        all.select(&:classifiable?)
      end

      def self.build_all
        [UmlClass, Enum, DataType, PrimitiveType].freeze
      end

      def self.build_by_symbol
        all.to_h { |klass| [klass.entity_type, klass] }.freeze
      end

      # This Ractor's own copy of a table, memoized in the Runtime.
      def self.worker_table(slot, &build)
        Lutaml::Context.runtime.fetch(slot, &build)
      end
      private_class_method :worker_table
    end
  end
end
