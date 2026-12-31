# frozen_string_literal: true

module Lutaml
  module Contract
    # Shared component-schema builder for the OpenAPI 3.1 and AsyncAPI 3
    # contract bridges: the JSON Schema 2020-12 definitions with $ref
    # pointers rewritten to the components.schemas location.
    module Components
      module_function

      def build(classes, profile:, register: nil)
        schema = JsonSchema.build(classes, profile: profile, register: register)
        rewrite(schema.fetch("$defs"))
      end

      def rewrite(node)
        case node
        when ::Hash
          node.each_with_object({}) do |(key, value), out|
            out[key] = if key == "$ref" && value.is_a?(::String) &&
                value.start_with?("#/$defs/")
                         "#/components/schemas/#{value.delete_prefix('#/$defs/')}"
                       else
                         rewrite(value)
                       end
          end
        when ::Array then node.map { |item| rewrite(item) }
        else node
        end
      end
    end
  end
end
