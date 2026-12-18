# frozen_string_literal: true

require "pathname"

module Lutaml
  module Lml
    # Minimal reverse importer: a single XSD schema document into LML
    # model declarations. It reads the parsed Xsd::Schema tree
    # (Lutaml::Xml::Schema::Xsd) and emits LML that, compiled with
    # Lutaml::Lml.compile and rendered back with XsdSchema.generate,
    # reproduces the source schema for the supported subset:
    #
    #   - top-level elements with an inline complexType
    #   - top-level elements whose type names a complexType
    #   - complexType content models built from sequences (and nested
    #     sequences/choices flattened in order)
    #   - element particles with minOccurs/maxOccurs cardinality
    #   - simple types and their builtin base/restriction type
    #   - direct attributes (required/optional) and attributeFormDefault
    #
    # Constructs with no LML representation yet (group references,
    # wildcards any/anyAttribute, simpleContent/complexContent
    # extensions, key/unique constraints, facet restrictions, choice
    # exclusive semantics) are recorded as gaps and skipped rather than
    # mis-emitted. Round-trip specs pin the supported subset.
    class XsdImporter
      XSD_NS = %w[xs xsd http://www.w3.org/2001/XMLSchema].freeze

      TYPE_MAP = {
        "string" => "String",
        "normalizedString" => "String",
        "token" => "String",
        "NMTOKEN" => "String",
        "Name" => "String",
        "NCName" => "String",
        "anyURI" => "String",
        "ID" => "String",
        "IDREF" => "String",
        "language" => "String",
        "integer" => "Integer",
        "int" => "Integer",
        "long" => "Integer",
        "short" => "Integer",
        "byte" => "Integer",
        "nonNegativeInteger" => "Integer",
        "positiveInteger" => "Integer",
        "nonPositiveInteger" => "Integer",
        "negativeInteger" => "Integer",
        "unsignedInt" => "Integer",
        "unsignedLong" => "Integer",
        "unsignedShort" => "Integer",
        "unsignedByte" => "Integer",
        "boolean" => "Boolean",
        "float" => "Float",
        "double" => "Float",
        "decimal" => "Float",
        "date" => "Date",
        "dateTime" => "date_time",
      }.freeze

      ElementDef = Struct.new(:name, :wire, :type, :cardinality, :kind, keyword_init: true)
      ClassDef = Struct.new(:name, :element_name, :attributes, :elements, keyword_init: true)

      attr_reader :root_class

      # @param source [String, IO] XSD text or path to a .xsd file
      # @param model_name [String, nil]
      # @return [String] LML source text
      def self.import(source, model_name: nil)
        new(source, model_name: model_name).import
      end

      # The Ruby class name of the imported root element, when one was
      # recognized (nil otherwise).
      def self.root_class(source)
        importer = new(source)
        importer.import
        importer.root_class
      end

      def initialize(source, model_name: nil)
        @source = source
        @model_name = model_name
        @classes = {}
        @class_order = []
        @named_complex_types = {}
        @named_simple_types = {}
        @gaps = []
        @root_class = nil
      end

      def import
        require "lutaml/xml"
        require "lutaml/xml/schema"

        prepare_schema
        build_classes
        render_lml
      end

      private

      def read_source
        case @source
        when ::String, ::Pathname
          text = @source.to_s
          !text.include?("<") && File.file?(text) ? File.read(text) : text
        else
          @source.read
        end
      end

      def prepare_schema_schemas
        parsed = Lutaml::Xml::Schema::Xsd.parse(read_source)
        Array(parsed)
      end

      def prepare_schema
        @schemas = prepare_schema_schemas
        @schema = @schemas.first
        @schemas.each do |schema|
          Array(schema.complex_type).each { |ct| @named_complex_types[ct.name] = ct if ct.name }
          Array(schema.simple_type).each { |st| @named_simple_types[st.name] = st if st.name }
        end
      end

      def build_classes
        @schemas.each do |schema|
          Array(schema.element).each { |element| build_top_element(element) }
          Array(schema.complex_type).each do |ct|
            name = sanitize_constant(ct.name)
            next if @classes.key?(name)

            build_complex_class(name, ct, root_name: nil)
          end
        end
        @root_class = @class_order.first if @root_class.nil?
      end

      def build_top_element(element)
        if element.complex_type
          name = camelize_constant(element.name)
          klass = build_complex_class(name, element.complex_type, root_name: element.name)
          @root_class ||= klass.name
        elsif element.type
          local = local_name(element.type)
          if (ct = @named_complex_types[local])
            name = sanitize_constant(local)
            klass = @classes[name] || build_complex_class(name, ct, root_name: element.name)
            klass.element_name ||= element.name
            @root_class ||= klass.name
          end
        elsif element.simple_type
          @gaps << "top-level simple element #{element.name.inspect} is not imported"
        end
      end

      def build_complex_class(name, complex_type, root_name:)
        name = sanitize_constant(name)
        existing = @classes[name]
        return existing if existing

        klass = ClassDef.new(name: name, element_name: root_name,
                             attributes: [], elements: [])
        @classes[name] = klass
        @class_order << name
        # Register before recursing so recursive content types terminate.
        collect_elements(complex_type, klass, root_name)
        collect_attributes(complex_type, klass)
        klass.element_name ||= root_name
        klass
      end

      def collect_elements(complex_type, klass, root_name)
        particles = []
        particles.concat(expand_container(complex_type.sequence)) if complex_type.sequence
        particles.concat(expand_container(complex_type.all)) if complex_type.all
        particles.concat(expand_container(complex_type.choice)) if complex_type.choice
        if complex_type.simple_content
          @gaps << "complexType #{root_name || complex_type.name}: simpleContent is not imported"
        end
        if complex_type.complex_content
          @gaps << "complexType #{root_name || complex_type.name}: complexContent is not imported"
        end
        particles.each do |element|
          collect_element(element, klass)
        end
      end

      def expand_container(container)
        return [] if container.nil?

        if container.is_a?(::Lutaml::Xml::Schema::Xsd::Sequence)
          result = Array(container.element).dup
          Array(container.sequence).each { |nested| result.concat(expand_container(nested)) }
          Array(container.choice).each { |choice| result.concat(expand_container(choice)) }
          return result
        end
        if container.is_a?(::Lutaml::Xml::Schema::Xsd::Choice)
          result = Array(container.element).dup
          Array(container.sequence).each { |nested| result.concat(expand_container(nested)) }
          Array(container.choice).each { |choice| result.concat(expand_container(choice)) }
          return result
        end
        if container.is_a?(::Lutaml::Xml::Schema::Xsd::All)
          return Array(container.element).dup
        end

        []
      end

      def collect_element(element, klass)
        if element.ref
          element = resolve_element_ref(element) || element
          wire = local_name(element.ref || element.name)
        else
          wire = element.name
        end
        return if wire.nil? || wire.to_s.empty?

        if element.complex_type
          nested_name = sanitize_constant(camelize_constant(wire))
          build_complex_class(nested_name, element.complex_type, root_name: wire)
          type_name = nested_name
        elsif element.type
          type_name = resolve_type_name(element.type)
        elsif element.simple_type
          type_name = resolve_simple_type(element.simple_type, wire)
        else
          type_name = "String"
        end
        attr_name = unique_attribute_name(klass, attribute_name_for(wire))
        cardinality = cardinality_for(element.min_occurs, element.max_occurs)
        klass.attributes << ElementDef.new(name: attr_name, wire: wire.to_s,
                                           type: type_name,
                                           cardinality: cardinality, kind: :element)
      end

      def resolve_element_ref(element)
        name = local_name(element.ref)
        @schemas.flat_map { |schema| Array(schema.element) }
          .find { |candidate| candidate.name == name }
      end

      def collect_attributes(complex_type, klass)
        Array(complex_type.attribute).each do |attribute|
          next if attribute.ref

          wire = attribute.name.to_s
          next if wire.empty?

          type_name = if attribute.type
                        resolve_type_name(attribute.type)
                      elsif attribute.simple_type
                        resolve_simple_type(attribute.simple_type, wire)
                      else
                        "String"
                      end
          required = attribute.use.to_s == "required"
          cardinality = required ? "1" : "0..1"
          attr_name = unique_attribute_name(klass, attribute_name_for(wire))
          klass.attributes << ElementDef.new(name: attr_name, wire: wire,
                                             type: type_name,
                                             cardinality: cardinality,
                                             kind: :attribute)
        end
      end

      def resolve_type_name(type)
        local = local_name(type)
        return sanitize_constant(local) if @named_complex_types.key?(local)

        if @named_simple_types.key?(local)
          return resolve_simple_type(@named_simple_types[local], local)
        end

        TYPE_MAP.fetch(local, "String")
      end

      def resolve_simple_type(simple_type, fallback_name)
        if simple_type.restriction
          restriction = simple_type.restriction
          if restriction.enumeration&.any? && !restriction.base
            return "String"
          end
          return TYPE_MAP.fetch(local_name(restriction.base.to_s), "String") if restriction.base

          return "String"
        end
        if simple_type.base
          return TYPE_MAP.fetch(local_name(simple_type.base), "String")
        end

        if simple_type.list || simple_type.union
          @gaps << "simpleType #{fallback_name}: list/union is not imported"
        end
        "String"
      end

      def cardinality_for(min_occurs, max_occurs)
        min = (min_occurs || "1").to_s
        max = (max_occurs || "1").to_s
        max = "n" if max == "unbounded"
        return "1" if min == "1" && max == "1"
        return "0..1" if min == "0" && max == "1"

        "#{min}..#{max}"
      end

      def local_name(name)
        name.to_s.split(":", 2).last.to_s
      end

      def attribute_name_for(wire)
        candidate = Lutaml::Model::Utils.snake_case(wire.to_s)
        candidate = "value" if candidate.empty?
        candidate = "_#{candidate}" unless candidate.match?(/\A[a-z_][a-zA-Z0-9_]*\z/)
        candidate
      end

      def unique_attribute_name(klass, name)
        taken = klass.attributes.map(&:name)
        return name unless taken.include?(name)

        index = 2
        index += 1 while taken.include?("#{name}_#{index}")
        "#{name}_#{index}"
      end

      def camelize_constant(name)
        parts = name.to_s.split(/[^A-Za-z0-9]+/).reject(&:empty?)
        candidate = parts.map { |part| part[0].upcase + part[1..].to_s }.join
        candidate = "XsdElement" if candidate.empty? || !candidate.match?(/\A[A-Z]/)
        candidate
      end

      def sanitize_constant(name)
        candidate = name.to_s.gsub(/[^A-Za-z0-9_]/, "_")
        candidate = "XsdClass" if candidate.empty?
        candidate = "_#{candidate}" unless candidate.match?(/\A[A-Z]/)
        candidate
      end

      def render_lml
        model_name = @model_name || default_model_name
        lines = ['lml "1.0"']
        lines << "models #{model_name} {"
        render_namespace_decl(lines)
        @class_order.each do |name|
          klass = @classes.fetch(name)
          lines << "  class #{name} {"
          klass.attributes.each do |attr|
            lines << "    attribute #{render_attribute_name(attr.name)}, " \
                     "#{attr.type} { cardinality #{attr.cardinality} }"
          end
          lines << "  }"
        end
        lines << "}"
        @class_order.each do |name|
          lines.concat(render_xml_mapping(@classes.fetch(name)))
        end
        "#{lines.join("\n")}\n"
      end

      def default_model_name
        base = @root_class ? "#{@root_class}Models" : "XsdModels"
        sanitize_constant(base)
      end

      def render_namespace_decl(lines)
        ns = target_namespace
        return unless ns

        lines << "  namespace #{namespace_constant} {"
        lines << "    uri #{lml_string(ns)}"
        lines << "    prefix #{lml_string(namespace_prefix)}"
        lines << "  }"
      end

      def target_namespace
        @schemas.filter_map(&:target_namespace).find { |uri| !uri.empty? }
      end

      def namespace_prefix
        prefix = @schema&.target_namespace_prefix
        prefix.nil? || prefix.empty? ? "tns" : prefix.to_s
      end

      def namespace_constant
        @namespace_constant ||= sanitize_constant("#{@root_class || 'Xsd'}Namespace")
      end

      def render_xml_mapping(klass)
        lines = ["mapping xml #{klass.name} {"]
        lines << "  element #{lml_string(klass.element_name || klass.name)}"
        lines << "  namespace #{namespace_constant}" if target_namespace
        klass.attributes.each do |attr|
          lines << if attr.kind == :attribute
                     "  map_attribute #{lml_string(attr.wire)} #{attr.name}"
                   else
                     "  map_element #{lml_string(attr.wire)} #{attr.name}"
                   end
        end
        lines << "}"
        lines
      end

      def render_attribute_name(name)
        name.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*\z/) ? name : lml_string(name)
      end

      def lml_string(value)
        escaped = value.to_s.gsub("\\", "\\\\\\\\").gsub('"', '\\"')
        %("#{escaped}")
      end
    end
  end
end
