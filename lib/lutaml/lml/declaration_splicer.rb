# frozen_string_literal: true

module Lutaml
  module Lml
    # Declaration-level splicing shared by `include` (IncludeResolver) and
    # package `require` resolution (PackageResolver). Both resolve into a
    # flat declaration namespace: the same named class, enum, or data
    # type twice is a collision, never a silent override.
    module DeclarationSplicer
      DECLARATIONS = %i[
        classes data_types enums packages namespaces primitives
        associations diagrams groups serialization_mappings
        requires instances
      ].freeze

      module_function

      def splice!(target, source, label:, collision_template: nil,
                 error_class: ::Lutaml::Lml::Error)
        check_collisions(target, source, label, collision_template, error_class)
        DECLARATIONS.each do |collection|
          source_value = source.public_send(collection)
          next if source_value.nil?
          next if source_value.is_a?(::Array) && source_value.empty?

          if collection == :instances
            target.instances = source_value
            next
          end

          target_value = target.public_send(collection)
          target.public_send(:"#{collection}=", target_value.to_a + source_value.to_a)
        end
        target
      end

      def check_collisions(target, source, label, template, error_class)
        %i[classes data_types enums].each do |collection|
          existing = target.public_send(collection).to_a.filter_map(&:name)
          incoming = source.public_send(collection).to_a.filter_map(&:name)
          duplicate = existing & incoming
          next if duplicate.empty?

          message = template || "duplicate declaration %<name>s (from %<label>s); " \
                                "declarations resolve into a flat namespace"
          raise error_class,
                format(message, name: duplicate.first.inspect, label: label)
        end
      end
    end
  end
end
