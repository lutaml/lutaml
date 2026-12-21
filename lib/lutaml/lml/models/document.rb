# frozen_string_literal: true

require "lutaml/lml/positioned"

require "lutaml/lml/models/namespace"

module Lutaml
  module Lml
    # The parsed LML document model.
    class Document < Lutaml::Model::Serializable
      include Lutaml::Lml::Positioned

      # Non-serialized navigation index (definitions and uses).
      def symbols
        @symbols ||= SymbolIndex.new(self)
      end

      # Core attributes
      attribute :name, :string
      attribute :lml_version, :string
      attribute :title, :string
      attribute :caption, :string
      attribute :groups, "Lutaml::Lml::Group", collection: true, default: -> { [] }
      attribute :fidelity, "Lutaml::Lml::Fidelity"
      attribute :fontname, :string
      attribute :comments, :string, collection: true, default: -> { [] }

      attribute :classes, "Lutaml::Lml::UmlClass", collection: true, default: -> { [] }
      attribute :data_types, "Lutaml::Lml::DataType", collection: true, default: -> { [] }
      attribute :enums, "Lutaml::Lml::Enum", collection: true, default: -> { [] }
      attribute :packages, "Lutaml::Lml::Package", collection: true, default: -> { [] }
      attribute :namespaces, "Lutaml::Lml::Namespace", collection: true, default: -> { [] }
      # `models <Name> version "x.y.z"` headers: model name -> declared
      # version (issue #16, the co-release identity line).
      attribute :model_versions, :hash, default: -> { {} }
      attribute :serialization_mappings, "Lutaml::Lml::SerializationMapping", collection: true, default: -> { [] }
      attribute :primitives, "Lutaml::Lml::PrimitiveType", collection: true, default: -> { [] }
      attribute :associations, "Lutaml::Lml::Association", collection: true, default: -> { [] }
      attribute :diagrams, "Lutaml::Lml::Diagram", collection: true, default: -> { [] }

      # LML-specific. instance/instances/fidelity/show_filter/hide_filter
      # are deliberately default-less: nil means "absent".
      attribute :instance, "Lutaml::Lml::Instance"
      attribute :requires, :string, collection: true, default: -> { [] }
      # `include <path>` directives (lutaml/lutaml#1482): parsed by the
      # grammar, resolved against the declaring document by the
      # IncludeResolver — a declaration splice, not pre-parse line
      # magic. Consumed (cleared) at resolution.
      attribute :include_paths, :string, collection: true, default: -> { [] }
      attribute :instances, "Lutaml::Lml::InstanceCollection"

      # Repeated `instances` blocks accumulate (issue #17): instances,
      # imports, exports and collections concat; a duplicate collection
      # name is an error (same name is a mistake, distinct names intent).
      def instances=(collection)
        collection = Lutaml::Lml::InstanceCollection.new(**collection) if collection.is_a?(Hash)
        if @instances.nil? || (@instances.instances.empty? && @instances.imports.empty? &&
            @instances.exports.empty? && @instances.collections.empty?)
          @instances = collection
        else
          merge_instances(collection)
        end
      end

      def merge_instances(incoming)
        names = @instances.collections.map(&:name)
        incoming.collections.each do |collection|
          raise Lutaml::Lml::Error, "duplicate collection name '#{collection.name}'" if names.include?(collection.name)
        end
        @instances.instances.concat(incoming.instances)
        @instances.imports.concat(incoming.imports)
        @instances.exports.concat(incoming.exports)
        @instances.collections.concat(incoming.collections)
      end
      attribute :grammars, "Lutaml::Lml::GrammarDeclaration", collection: true, default: -> { [] }
      attribute :view_imports, "Lutaml::Lml::ViewImport", collection: true, default: -> { [] }
      attribute :show_filter, "Lutaml::Lml::ViewFilter"
      attribute :hide_filter, "Lutaml::Lml::ViewFilter"

      xml do
        element "document"
        namespace TransferXmlNamespace
        map_attribute "lml_version", to: :lml_version
        map_element "name", to: :name
        map_element "title", to: :title
        map_element "caption", to: :caption
        map_element "group", to: :groups
        map_element "fidelity", to: :fidelity
        map_element "fontname", to: :fontname
        map_element "comment", to: :comments, with: { from: :comments_from_xml }
        map_element "class", to: :classes
        map_element "data_type", to: :data_types
        map_element "enum", to: :enums
        map_element "package", to: :packages
        map_element "namespace", to: :namespaces
        map_element "model_versions", to: :model_versions, with: {
          to: :model_versions_to_xml, from: :model_versions_from_xml
        }
        map_element "serialization_mapping", to: :serialization_mappings
        map_element "primitive", to: :primitives
        map_element "association", to: :associations
        map_element "diagram", to: :diagrams
        map_element "instance", to: :instance
        map_element "require", to: :requires, with: { from: :requires_from_xml }
        map_element "include", to: :include_paths, with: { from: :include_paths_from_xml }
        map_element "instances", to: :instances
        map_element "grammar", to: :grammars
        map_element "view_import", to: :view_imports
        map_element "show_filter", to: :show_filter
        map_element "hide_filter", to: :hide_filter
      end

      # The default XML collection reader treats a lone empty element as
      # an empty collection. Each comment, require, or include element
      # represents one entry, even without text.
      def comments_from_xml(model, elements)
        model.comments = TransferXmlText.entries(elements)
      end

      def requires_from_xml(model, elements)
        model.requires = TransferXmlText.entries(elements)
      end

      def include_paths_from_xml(model, elements)
        model.include_paths = TransferXmlText.entries(elements)
      end

      # Model names are data: LML permits names that are not XML element names.
      def model_versions_to_xml(model, parent, doc)
        return if model.model_versions.nil? || model.model_versions.empty?

        container = doc.create_element("model_versions")
        container.namespace_class = TransferXmlNamespace
        model.model_versions.each do |name, version|
          entry = doc.create_element("version")
          entry.namespace_class = TransferXmlNamespace
          doc.add_attribute(entry, "name", name)
          doc.add_text(entry, version)
          doc.add_element(container, entry)
        end
        doc.add_element(parent, container)
      end

      def model_versions_from_xml(model, element)
        # An absent element reaches custom readers as the attribute default.
        return model.model_versions = element if element == {}

        entries = element.find_children_by_name("#{TransferXmlNamespace.uri}:version")
        model.model_versions = entries.to_h do |entry|
          [entry.find_attribute_value("name"), TransferXmlText.entries([entry]).first]
        end
      end

      # Prefer the LML prefix while allowing callers to request another form.
      def to_xml(options = {})
        super({ prefix: true }.merge(options))
      end

      class << self
        # The transfer entry points raise the framework's parse error
        # unchanged unless wrapped here (#1628): a malformed transfer
        # document must surface as an LML structured diagnostic that
        # names the format, with the underlying parser failure as the
        # cause and its line number when it reports one.
        %i[xml json yaml].each do |format|
          Lutaml::Model::RactorSupport.define_shareable_method(self, :"from_#{format}") do |input, options = {}|
            super(input, options)
          rescue ::Lutaml::Model::InvalidFormatError => e
            raise ParsingError.new(
              "invalid #{format} transfer: #{first_line(e.message)}",
              diagnostic: Diagnostic.build(
                "transfer/LML-T01",
                message: "the #{format} transfer could not be parsed: " \
                         "#{first_line(e.message)}#{reported_line(e.message)}",
              ),
            )
          end
        end

        def first_line(message)
          found = message.to_s.lines.find { |line| !line.strip.empty? }
          found.to_s.strip
        end

        def reported_line(message)
          line = message.to_s[/\bline (\d+)/i, 1]
          line ? " (line #{line})" : ""
        end
      end

      # All class-like entities on the document. Used by resolvers and
      # formatters that need to walk every classifiable type without
      # caring which collection holds it.
      def all_classes
        EntityTypes.all.flat_map { |type| public_send(type.entity_type) }
      end

      # Class-like entities that can own associations. Excludes enums
      # (which have no attributes/associations of their own).
      def classifiable_classes
        EntityTypes.classifiable.flat_map { |type| public_send(type.entity_type) }
      end
    end
  end
end
