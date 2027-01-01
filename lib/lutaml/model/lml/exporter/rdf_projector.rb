# frozen_string_literal: true

module Lutaml
  module Model
    module Lml
      class Exporter
        # Projects one Ruby `Lutaml::Rdf::Mapping` into the portable
        # `mappings.rdf` declaration shared by JSON-LD, YAML-LD and Turtle.
        # Ruby `rdf do ... end` fans one DSL block out to every registered RDF
        # format, so the resolved formats must agree on a single declaration.
        # Executable Procs have no portable form and are refused by name;
        # a `{attribute}` subject template and a string member link project.
        class RdfProjector
          VERSION = 1
          PREFIX = /\A[A-Za-z_][A-Za-z0-9_.:-]*\z/

          def initialize(klass, register)
            @klass = klass
            @register = register
            @attribute_names = klass.attributes(register).keys.map(&:to_s)
          end

          # @param formats [Array<Symbol>] resolved RDF format keys
          # @return [Hash] the neutral mappings.rdf declaration
          def project(formats)
            declarations = formats.map do |format|
              [format, project_mapping(@klass.mappings_for(format, @register))]
            end
            first = declarations.first.last
            differing = declarations.drop(1).find { |_, declaration| declaration != first }
            return first unless differing

            reject(:unsupported_mapping,
                   "RDF formats #{declarations.map(&:first).join(', ')} declare different " \
                   "mappings; LML v2 carries one mappings.rdf declaration")
          end

          private

          def project_mapping(mapping)
            unless defined?(Lutaml::Rdf::Mapping) && mapping.is_a?(Lutaml::Rdf::Mapping)
              reject(:unsupported_mapping, "RDF mapping #{mapping.class} has no portable form")
            end

            declaration = {
              "version" => VERSION,
              "namespaces" => namespaces(mapping),
            }
            subject = subject_field(mapping)
            declaration["subject"] = subject if subject
            types = type_field(mapping)
            declaration["types"] = types if types
            predicates = predicate_fields(mapping)
            declaration["predicates"] = predicates if predicates
            members = member_fields(mapping)
            declaration["members"] = members if members
            declaration
          end

          def namespaces(mapping)
            mapping.namespace_set.map do |namespace|
              prefix = namespace.prefix
              uri = namespace.uri
              unless prefix.is_a?(::String) && PREFIX.match?(prefix)
                reject(:unsupported_mapping,
                       "RDF namespace prefix #{prefix.inspect} is not a portable identifier")
              end
              if uri.nil? || uri.to_s.empty?
                reject(:unsupported_mapping,
                       "RDF namespace #{prefix.inspect} has no URI")
              end
              { "prefix" => prefix, "uri" => uri.to_s }
            end
          end

          def subject_field(mapping)
            subject = mapping.rdf_subject
            return nil if subject.nil?

            if subject.is_a?(::Proc)
              reject(:unsupported_mapping,
                     "RDF subject block has no portable form; declare a {attribute} template string")
            end
            unless subject.is_a?(::String)
              reject(:unsupported_mapping,
                     "RDF subject #{subject.class} is not a portable template string")
            end
            template_placeholders(subject).each do |name|
              next if @attribute_names.include?(name)

              reject(:dangling_reference,
                     "subject template names unknown attribute #{name.inspect}")
            end
            { "template" => subject }
          end

          def template_placeholders(template)
            Lutaml::Rdf::SubjectTemplate.placeholders(template)
          rescue Lutaml::Rdf::Error => e
            reject(:unsupported_mapping, e.message)
          end

          def type_field(mapping)
            types = mapping.rdf_type
            return nil if types.empty?

            types.map do |value|
              unless value.is_a?(::String) || value.is_a?(::Symbol)
                reject(:unsupported_mapping,
                       "RDF type #{value.inspect} must be a string")
              end
              text = value.to_s
              reject(:unsupported_mapping, "RDF type must not be empty") if text.empty?
              text
            end
          end

          def predicate_fields(mapping)
            rules = mapping.rdf_predicates
            return nil if rules.empty?

            rules.map do |rule|
              attribute = rule.to.to_s
              unless @attribute_names.include?(attribute)
                reject(:dangling_reference,
                       "predicate #{rule.predicate_name}: `to` #{attribute.inspect} is not an attribute of the model")
              end
              field = {
                "predicate" => rule.predicate_name,
                "to" => attribute,
                "kind" => rule.kind.to_s,
              }
              field.merge!(namespace_reference(rule.namespace, mapping.namespace_set))
              field
            end
          end

          def member_fields(mapping)
            rules = mapping.rdf_members
            return nil if rules.empty?

            rules.map do |rule|
              attribute = rule.attr_name.to_s
              unless @attribute_names.include?(attribute)
                reject(:dangling_reference,
                       "member #{attribute.inspect} is not an attribute of the model")
              end
              field = { "attr" => attribute }
              if rule.predicate_name
                link = { "predicate" => rule.predicate_name.to_s }
                link.merge!(namespace_reference(rule.namespace, mapping.namespace_set))
                field["link"] = link
              elsif rule.link.is_a?(::String)
                reject(:unsupported_mapping, "RDF member link must not be empty") if rule.link.empty?
                field["link"] = rule.link
              elsif rule.link.is_a?(::Proc)
                reject(:unsupported_mapping,
                       "RDF member link block for #{attribute.inspect} has no portable form; " \
                       "use a string predicate")
              elsif !rule.link.nil?
                reject(:unsupported_mapping,
                       "RDF member link #{rule.link.class} for #{attribute.inspect} is not portable")
              end
              field
            end
          end

          def namespace_reference(namespace_class, namespace_set)
            unless namespace_class.is_a?(Class) && namespace_class < Lutaml::Rdf::Namespace
              reject(:unsupported_mapping, "namespace must be a Rdf::Namespace subclass")
            end
            uri = namespace_class.uri
            if uri.nil? || uri.to_s.empty?
              reject(:unsupported_mapping,
                     "RDF namespace #{namespace_class.name} has no URI")
            end
            prefix = namespace_class.prefix
            declared = prefix && namespace_set[prefix]
            if declared && declared.uri == uri
              { "namespace" => prefix }
            else
              { "namespace_uri" => uri.to_s }
            end
          end

          def reject(reason, detail)
            raise RejectedError.new(reason, @klass, detail)
          end
        end
      end
    end
  end
end
