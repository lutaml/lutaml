# frozen_string_literal: true

module Lutaml
  module Contract
    # MCP (Model Context Protocol) tool definitions generated from LutaML
    # models: inputSchema and outputSchema are JSON Schema 2020-12
    # documents carrying the contract identity, and the tool entry carries
    # the same identity in its _meta extension field.
    module Mcp
      TOOL_NAME = /\A[a-zA-Z0-9_-]{1,128}\z/

      module_function

      # One tool definition.
      #
      # @param input [Class] the input model root
      # @param output [Class, nil] the output model root; outputSchema is
      #   emitted only when an output model is declared
      # @param name [String, nil] tool name (defaults to snake_case of the
      #   input model's short name)
      # @param description [String, nil]
      def tool(input, output: nil, name: nil, description: nil, title: nil,
               profile: :permissive, encoding: :ruby_native, register: nil)
        input_class = single_root(input, "input")
        output_class = output.nil? ? nil : single_root(output, "output")
        prof = Profile.fetch(profile, encoding)
        roots = [input_class, output_class].compact.uniq
        identity = Identity.build(roots, profile: prof, register: register)
        build_tool(input_class, output_class, identity, prof, name, description, title, register)
      end

      def build_tool(input_class, output_class, identity, profile, name, description, title, register)
        tool_name = name.nil? ? default_name(input_class) : name.to_s
        unless TOOL_NAME.match?(tool_name)
          raise ArgumentError,
                "invalid MCP tool name #{tool_name.inspect}; expected " \
                "#{TOOL_NAME.source}"
        end

        entry = {
          "name" => tool_name,
          "description" => description || input_class.desc || "LutaML contract for #{input_class.name}",
          "inputSchema" => JsonSchema.build([input_class], profile: profile,
                                                           identity: identity,
                                                           title: title,
                                                           register: register),
          "_meta" => { "x-lutaml-contract" => identity.to_annotation },
        }
        entry["title"] = title if title
        if output_class
          entry["outputSchema"] = JsonSchema.build([output_class], profile: profile,
                                                                   identity: identity,
                                                                   register: register)
        end
        entry
      end

      def single_root(value, role)
        roots = Source.roots(value)
        return roots.first if roots.size == 1

        raise ArgumentError,
              "MCP #{role}Schema requires one root model; got #{roots.size}"
      end

      def default_name(klass)
        klass.name.split("::").last
          .gsub(/([a-z0-9])([A-Z])/, '\1_\2')
          .gsub(/[^a-zA-Z0-9_-]/, "_")
          .downcase
      end

      # A tools/list response document: { "tools" => [...] }.
      #
      # Each root model becomes one tool; +output+ may name a shared
      # output model only when a single input root is given.
      def list(roots, output: nil, **options)
        classes = Source.roots(roots, root: options[:root])
        if output && classes.size != 1
          raise ArgumentError,
                "MCP output model requires a single input root; got #{classes.size}"
        end

        tools = classes.map do |klass|
          tool(klass, output: output, **options.except(:root))
        end
        { "tools" => tools }
      end
    end
  end
end
