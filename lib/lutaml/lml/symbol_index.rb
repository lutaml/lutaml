# frozen_string_literal: true

module Lutaml
  module Lml
    # A flat, positioned index of the document's symbols and the
    # references that name them. Backs navigation, hover, rename, and
    # completion in tooling, and is available as Document#symbols.
    #
    # Definitions live in +entries+; references (type names, mapping
    # targets and fields, namespace references, ...) live in
    # +references+. Positions come from the parser's non-serialized
    # SourcePosition metadata.
    class SymbolIndex
      Entry = Struct.new(:name, :kind, :container, :position, :detail, :record,
                         keyword_init: true)

      Reference = Struct.new(:name, :position, :record, :field, :container,
                             keyword_init: true)

      # LSP SymbolKind values.
      KINDS = {
        package: 4, class: 5, method: 6, field: 8, enum: 10,
        namespace: 3, mapping: 13, instance: 19, enum_member: 22,
        data_type: 23,
      }.freeze

      NON_ENTITY_KINDS = %i[field method enum_member mapping].freeze

      attr_reader :entries, :references

      def initialize(document)
        @entries = []
        @references = []
        return unless document

        walk_document(document)
      end

      def definitions(name)
        direct = named_entries(name)
        return direct unless direct.empty?

        segments = qualified_segments(name)
        return [] if segments.empty?

        segments.reverse.flat_map { |segment| named_entries(segment) }.uniq
      end

      def references_for(name)
        direct = @references.select { |reference| reference.name.to_s == name.to_s }
        return direct unless direct.empty?

        segments = qualified_segments(name)
        return [] if segments.empty?

        segments.reverse.flat_map do |segment|
          @references.select { |reference| reference.name.to_s == segment }
        end.uniq
      end

      # Backwards-compatible reference accessor (definition-shaped).
      def uses(name)
        references_for(name).map do |reference|
          Entry.new(name: reference.name, kind: :reference,
                    position: reference.position, record: reference.record,
                    container: reference.container)
        end
      end

      def attribute_entries
        @entries.select { |entry| entry.kind == :field }
      end

      def entity_entries
        @entries.reject { |entry| NON_ENTITY_KINDS.include?(entry.kind) }
      end

      def mapping_entries
        @entries.select { |entry| entry.kind == :mapping }
      end

      def names
        @entries.filter_map(&:name).uniq
      end

      private

      def named_entries(name)
        @entries.select do |entry|
          entry.name.to_s == name.to_s && entry.kind != :mapping
        end
      end

      def qualified_segments(name)
        name.to_s.split(/::|\./).reject(&:empty?)
      end

      def walk_document(document)
        Array(document.namespaces).each { |namespace| walk_namespace(namespace, nil) }
        Array(document.serialization_mappings).each do |mapping|
          walk_serialization_mapping(mapping)
        end
        walk_members(document, nil)
        walk_instance(document.instance, nil) if document.instance
        walk_collection(document.instances) if document.instances
      end

      def walk_members(owner, container)
        Array(owner.classes).each { |klass| walk_class(klass, container) }
        Array(owner.enums).each { |enum| walk_enum(enum, container) }
        Array(owner.data_types).each { |type| walk_data_type(type, container) }
        Array(owner.packages).each { |package| walk_package(package, container) }
      end

      def walk_namespace(namespace, container)
        name = namespace.name.to_s
        add(name, :namespace, container, namespace.source_position,
            namespace_detail(namespace), namespace)
      end

      def walk_package(package, container)
        name = package.name.to_s
        add(name, :package, container, package.source_position, nil, package)
        walk_members(package, name)
      end

      def walk_class(klass, container)
        name = klass.name.to_s
        add(name, :class, container, klass.source_position, parent_detail(klass), klass)
        add_parent_reference(klass, name)
        Array(klass.attributes).each do |attribute|
          add(attribute.name, :field, name, attribute.source_position,
              attribute_detail(attribute), attribute)
          add_attribute_type_reference(attribute, name)
        end
        Array(klass.operations).each do |operation|
          add(operation.name, :method, name, operation.source_position,
              operation_detail(operation), operation)
          add_reference_from(operation, :return_type, operation.return_type, name)
        end
        Array(klass.serialization_mappings).each do |mapping|
          walk_serialization_mapping(mapping, name)
        end
        Array(klass.data_types).each { |type| walk_data_type(type, name) }
      end

      def walk_enum(enum, container)
        name = enum.name.to_s
        add(name, :enum, container, enum.source_position, nil, enum)
        Array(enum.attributes).each do |member|
          add(member.name, :enum_member, name, member.source_position,
              enum_member_detail(member), member)
        end
        Array(enum.member_fields).each do |field|
          add(field.name, :field, name, field.source_position,
              field.type.to_s, field)
        end
      end

      def walk_data_type(type, container)
        name = type.name.to_s
        add(name, :data_type, container, type.source_position, nil, type)
        add_parent_reference(type, name)
        Array(type.attributes).each do |attribute|
          add(attribute.name, :field, name, attribute.source_position,
              attribute_detail(attribute), attribute)
          add_attribute_type_reference(attribute, name)
        end
        Array(type.serialization_mappings).each do |mapping|
          walk_serialization_mapping(mapping, name)
        end
      end

      def walk_collection(collection)
        return unless collection.is_a?(InstanceCollection)

        name = collection.name.to_s
        add(name, :package, nil, collection.source_position, "instances", collection)
        Array(collection.instances).each { |instance| walk_instance(instance, name) }
      end

      def walk_instance(instance, container)
        name = instance_label(instance)
        add(name, :instance, container, instance.source_position, name, instance)
        walk_instance_type_references(instance, container)
        Array(instance.attributes).each do |attribute|
          next if attribute.name.to_s.empty?

          add(attribute.name, :field, name, attribute.source_position,
              attribute_value_detail(attribute), attribute)
          Array(attribute.instances).each { |nested| walk_instance(nested, name) }
        end
        walk_instance(instance.instance, name) if instance.instance
      end

      def walk_instance_type_references(instance, container)
        add_reference_from(instance, :instance_type, instance.type, container)
        add_reference_from(instance, :isa, instance.isa, container)
        add_reference_from(instance, :parent, instance.parent, container)
      end

      def walk_serialization_mapping(mapping, owner_name = nil)
        target = mapping.target.to_s
        target = owner_name.to_s if target.empty?
        format = mapping.format.to_s
        label = [format, target].reject(&:empty?).join(" ")
        container = label.empty? ? "mapping" : "mapping #{format}".strip
        add(
          label.empty? ? "mapping" : label, :mapping,
          container, mapping.source_position,
          mapping_note(mapping), mapping,
        )
        add_reference(mapping.target, mapping.source_position,
                      mapping, :target, target)
        add_reference_at(mapping, :namespace_ref, mapping.namespace_ref, mapping,
                         :namespace_ref, target)
        Array(mapping.rules).each do |rule|
          add_mapping_rule_references(rule, target)
        end
      end

      def add_mapping_rule_references(rule, container)
        field = rule_field_position(rule)
        add_reference(rule.field, field, rule, :field, container) if field
      end

      def rule_field_position(rule)
        rule.reference_position(:field) || rule.reference_position(:to) ||
          rule.reference_position(:wire)
      end

      def add_attribute_type_reference(attribute, container)
        type = attribute.type.to_s
        return if type.empty?

        position = attribute.reference_position(:type)
        return unless position

        add_reference_spans(type, position, attribute, :type, container)
      end

      def add_parent_reference(definition, container)
        parent = definition.is_a?(UmlClass) ? definition.parent_class : nil
        add_reference_from(definition, :parent_class, parent, container)
        type = definition.type
        add_reference_from(definition, :type, type, container) if parent.to_s.empty?
      end

      def add_reference_from(record, key, name, container)
        return if name.to_s.empty?

        position = record.reference_position(key)
        add_reference(name, position, record, key, container) if position
      end

      def add_reference_at(record, key, name, owner, field, container)
        return if name.to_s.empty?

        position = record.reference_position(key) || owner.reference_position(key)
        add_reference(name, position, record, field, container) if position
      end

      # A qualified type reference `A::B` names B at the tail; index both
      # the whole span and the trailing segment so rename edits only B.
      def add_reference_spans(type, position, record, field, container)
        add_reference(type, position, record, field, container)
        segments = qualified_segments(type)
        return if segments.length <= 1

        tail = segments.last
        offset = type.length - tail.length
        shifted = SourcePosition.new(
          line: position.line,
          column: position.column + offset,
          offset: position.offset && (position.offset + offset),
          length: tail.length,
        )
        add_reference(tail, shifted, record, field, container)
      end

      def add_reference(name, position, record, field, container)
        return if name.to_s.empty? || position.nil?

        @references << Reference.new(
          name: name.to_s, position: position, record: record,
          field: field, container: container,
        )
      end

      def add(name, kind, container, position, detail, record)
        return if name.to_s.empty? || position.nil?

        @entries << Entry.new(
          name: name.to_s, kind: kind, container: container,
          position: position, detail: detail, record: record,
        )
      end

      def namespace_detail(namespace)
        parts = []
        parts << "uri #{namespace.uri}" unless namespace.uri.to_s.empty?
        parts << "prefix #{namespace.prefix}" unless namespace.prefix.to_s.empty?
        parts.empty? ? nil : parts.join(", ")
      end

      def mapping_note(mapping)
        format = mapping.format.to_s
        target = mapping.target.to_s
        "mapping #{format} -> #{target}".strip
      end

      def parent_detail(klass)
        klass.parent_class.to_s.empty? ? nil : "< #{klass.parent_class}"
      end

      def attribute_detail(attribute)
        detail = attribute.type.to_s.dup
        cardinality = attribute.cardinality
        if cardinality
          max = cardinality.max.to_s
          detail << " [#{cardinality.min}#{"..#{max}" unless max.empty?}]"
        end
        detail.empty? ? nil : detail
      end

      def operation_detail(operation)
        params = Array(operation.owned_parameter)
          .map { |param| "#{param.name}: #{param.type}" }.join(", ")
        detail = "(#{params})"
        detail += " : #{operation.return_type}" if operation.return_type.to_s != ""
        detail
      end

      def enum_member_detail(member)
        description = Array(member.attributes).find { |a| a.name == "description" }
        description&.type&.to_s
      end

      def attribute_value_detail(attribute)
        value = attribute.value
        value = value.value if value.is_a?(LiteralValue)
        value.nil? ? attribute.type.to_s : value.to_s
      end

      def instance_label(instance)
        type = instance.type.to_s
        name = instance.name.to_s
        return name unless name.empty?
        return type unless type.empty?

        "instance"
      end
    end
  end
end
