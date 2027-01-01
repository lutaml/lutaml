# frozen_string_literal: true

module Lutaml
  module Rdf
    # Portable `{attribute}` subject template shared by the Ruby RDF
    # transforms and the LML v2 `mappings.rdf` wire: a placeholder names a
    # model attribute and interpolates the value's Ruby `to_s`.
    module SubjectTemplate
      module_function

      # Yields [:literal, text] and [:attribute, name] segments in order.
      # Braces are not escapable; malformed templates raise Rdf::Error.
      def each_segment(template)
        return enum_for(:each_segment, template) unless block_given?

        rest = template
        loop do
          open = rest.index("{")
          close = rest.index("}")
          if open.nil? && close.nil?
            yield [:literal, rest] unless rest.empty?
            return
          end
          if close && (open.nil? || close < open)
            raise Lutaml::Rdf::Error,
                  "subject template #{template.inspect} has an unmatched '}'"
          end
          yield [:literal, rest[0, open]] unless open.zero?
          after = rest[(open + 1)..]
          close = after.index("}")
          unless close
            raise Lutaml::Rdf::Error,
                  "subject template #{template.inspect} has an unclosed placeholder"
          end
          attribute = after[0, close]
          if attribute.empty? || attribute.include?("{") || attribute.include?("}")
            raise Lutaml::Rdf::Error,
                  "subject template #{template.inspect} has a malformed placeholder"
          end
          yield [:attribute, attribute]
          rest = after[(close + 1)..]
        end
      end

      def placeholders(template)
        each_segment(template).filter_map do |kind, value|
          value if kind == :attribute
        end
      end

      def resolve(template, instance)
        each_segment(template).map do |kind, value|
          kind == :literal ? value : subject_attribute(instance, value).to_s
        end.join
      end

      def subject_attribute(instance, attribute)
        if instance.is_a?(Lutaml::Model::Serializable) &&
            !instance.class.attributes.key?(attribute.to_sym)
          raise Lutaml::Rdf::Error,
                "subject template attribute #{attribute.inspect} is missing"
        end
        instance.public_send(attribute)
      end
    end
  end
end
