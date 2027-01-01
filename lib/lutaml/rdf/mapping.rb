# frozen_string_literal: true

module Lutaml
  module Rdf
    class Mapping < Lutaml::Model::Mapping
      attr_reader :namespace_set, :rdf_subject, :rdf_type, :rdf_predicates,
                  :rdf_members

      def initialize
        super
        @namespace_set = Lutaml::Rdf::NamespaceSet.new
        @rdf_subject = nil
        @rdf_type = []
        @rdf_predicates = []
        @rdf_members = []
      end

      def namespace(*namespace_classes)
        @namespace_set = Lutaml::Rdf::NamespaceSet.new(*namespace_classes)
      end

      # Declares how a resource's subject URI is built. A block runs against
      # the instance (host-only code); a String template interpolates
      # `{attribute}` placeholders and is the portable form carried by the
      # LML v2 `mappings.rdf` wire.
      def subject(template = nil, &block)
        if template && block
          raise ArgumentError,
                "subject accepts either a template string or a block, not both"
        end
        if block
          @rdf_subject = Proc.new(&block)
        elsif template
          unless template.is_a?(::String)
            raise ArgumentError,
                  "subject template must be a String or a block"
          end
          @rdf_subject = template.dup.freeze
        end
      end

      def type(value)
        @rdf_type = Array(value)
      end

      def types(*values)
        @rdf_type = values.flatten
      end

      def has_types_or_predicates?
        @rdf_type.any? || @rdf_predicates.any?
      end

      def predicate(name, namespace:, to:, lang_tagged: false,
                    uri_reference: false)
        @rdf_predicates << Lutaml::Rdf::MappingRule.new(
          name,
          namespace: namespace,
          to: to,
          lang_tagged: lang_tagged,
          uri_reference: uri_reference,
        )
      end

      def members(attr_name, predicate_name: nil, namespace: nil, link: nil)
        @rdf_members << Lutaml::Rdf::MemberRule.new(
          attr_name,
          predicate_name: predicate_name,
          namespace: namespace,
          link: link,
        )
      end

      def mappings(_register_id = nil)
        @rdf_predicates
      end

      def finalize(_mapper_class); end

      def finalized?
        true
      end

      def map_element(name, to:)
        raise Lutaml::Model::IncorrectMappingArgumentsError,
              "RDF mappings use `predicate` instead of `map_element`. " \
              "Use `predicate :#{name}, namespace: MyNs, to: :#{to}` inside `rdf do`."
      end

      def deep_dup
        dup
      end

      def initialize_copy(source)
        super
        @rdf_subject = source.rdf_subject.dup if source.rdf_subject.is_a?(::String)
        @rdf_type = source.rdf_type.dup
        @rdf_predicates = source.rdf_predicates.dup
        @rdf_members = source.rdf_members.dup
      end
    end
  end
end
