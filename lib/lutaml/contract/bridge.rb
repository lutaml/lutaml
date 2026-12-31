# frozen_string_literal: true

module Lutaml
  module Contract
    # Unified contract export dispatch (lutaml/lutaml#2105).
    module Bridge
      FORMATS = %w[json-schema mcp odcs openapi asyncapi].freeze
      FORMAT_ALIASES = {
        "jsonschema" => "json-schema",
        "json_schema" => "json-schema",
        "schema" => "json-schema",
        "json-schema-2020-12" => "json-schema",
        "openapi-3.1" => "openapi",
        "openapi31" => "openapi",
        "openapi3.1" => "openapi",
        "asyncapi-3" => "asyncapi",
        "asyncapi3" => "asyncapi",
        "asyncapi-3.0" => "asyncapi",
      }.freeze

      module_function

      # Export +roots+ in the named contract format.
      #
      # @return [Hash] the contract document (MCP is always a tools/list
      #   document: { "tools" => [...] })
      def export(roots, format:, **options)
        case normalize_format(format)
        when "json-schema" then JsonSchema.export(roots, **options)
        when "mcp" then Mcp.list(roots, **options)
        when "odcs" then Odcs.export(roots, **options)
        when "openapi" then Openapi.export(roots, **options)
        when "asyncapi" then Asyncapi.export(roots, **options)
        end
      end

      def normalize_format(format)
        key = format.to_s.tr("_", "-").downcase
        resolved = FORMAT_ALIASES.fetch(key, key)
        return resolved if FORMATS.include?(resolved)

        raise UnsupportedError.new(
          :unknown_format,
          "unknown contract format #{format.inspect}; expected one of: " \
          "#{FORMATS.join(', ')}",
        )
      end
    end
  end
end
