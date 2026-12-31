# frozen_string_literal: true

require "date"
require "json"
require "yaml"

module Lutaml
  module Contract
    # Imports JSON Schema 2020-12, OpenAPI 3.1 components, AsyncAPI 3
    # components, MCP tool definitions and ODCS v3.2 contracts into an LML
    # model (lutaml/lutaml#2105). Unsupported constructs are refused with
    # a named reason; constructs with no faithful LML representation are
    # listed in the ConversionReport rather than silently dropped.
    module Importer
      FORMATS = %i[json_schema openapi asyncapi mcp odcs].freeze
      FORMAT_ALIASES = {
        "json-schema" => :json_schema,
        "json_schema" => :json_schema,
        "jsonschema" => :json_schema,
        "schema" => :json_schema,
        "openapi" => :openapi,
        "openapi-3.1" => :openapi,
        "asyncapi" => :asyncapi,
        "asyncapi-3" => :asyncapi,
        "mcp" => :mcp,
        "odcs" => :odcs,
      }.freeze

      module_function

      # @param source [String, Hash] JSON/YAML text or parsed data
      # @return [Lutaml::Contract::ImportResult]
      def import(source, format: nil, name: nil, root: nil)
        doc = parse_source(source)
        kind = format.nil? ? detect_format(doc) : normalize_format(format)
        extracted = Extractor.new(doc, format: kind, name: name, root: root).extract
        lml = LmlEmitter.new(extracted).render
        ImportResult.new(
          format: kind,
          lml: lml,
          report: extracted["report"],
          identity: extracted["identity"],
          models: extracted["models"].keys,
          root_names: extracted["roots"],
        )
      end

      def parse_source(source)
        case source
        when ::Hash
          deep_stringify(source)
        when ::String
          parse_text(source)
        else
          raise ArgumentError,
                "expected a contract document String or Hash; got #{source.class}"
        end
      end

      def parse_text(text)
        stripped = text.lstrip
        if stripped.start_with?("{", "[")
          JSON.parse(text)
        else
          YAML.safe_load(text, permitted_classes: [Date, Time], aliases: false)
        end
      rescue JSON::ParserError, Psych::Exception => e
        raise UnsupportedError.new(:invalid_document,
                                   "source is not JSON or YAML (#{e.message})")
      end

      def detect_format(doc)
        return :openapi if doc.key?("openapi")
        return :asyncapi if doc.key?("asyncapi")
        return :mcp if mcp_document?(doc)
        return :odcs if doc["kind"] == "DataContract" ||
          (doc["apiVersion"].is_a?(::String) && doc["schema"].is_a?(::Array))
        return :json_schema if doc.key?("$schema") || doc.key?("$defs") ||
          doc.key?("definitions") || doc.key?("properties") ||
          doc["type"] == "object"

        raise UnsupportedError.new(
          :unknown_format,
          "cannot detect a contract format; pass format: one of " \
          "#{FORMATS.join(', ')}",
        )
      end

      def mcp_document?(doc)
        (doc["tools"].is_a?(::Array) && doc["tools"].all? { |tool| tool.is_a?(::Hash) && tool.key?("inputSchema") }) ||
          (doc.key?("name") && doc.key?("inputSchema"))
      end

      def normalize_format(format)
        key = format.to_s.tr("_", "-").downcase
        resolved = FORMAT_ALIASES[key]
        return resolved if resolved

        raise UnsupportedError.new(
          :unknown_format,
          "unknown import format #{format.inspect}; expected one of: " \
          "#{FORMATS.join(', ')}",
        )
      end

      def deep_stringify(value)
        case value
        when ::Hash
          value.each_with_object({}) { |(key, item), out| out[key.to_s] = deep_stringify(item) }
        when ::Array then value.map { |item| deep_stringify(item) }
        else value
        end
      end

      # Neutral model records produced by extraction.
      Model = Struct.new(:name, :source_name, :description, :properties,
                         keyword_init: true)
      Property = Struct.new(
        :name, :source_name, :type, :ref, :collection, :required, :default,
        :pattern, :min_items, :max_items, :description, :nullable,
        keyword_init: true
      ) do
        def collection?
          collection == true
        end
      end

      BUILTIN_TYPES = %w[
        string token uri email hostname ip boolean integer decimal float
        rational date time date_time time_without_date duration qname
        base64_binary hex_binary symbol hash email_address ip_v4_address
        ip_v6_address uuid reference uri_reference date_with_timezone
        date_time_with_timezone day_time_duration year_month_duration
        positive_integer non_negative_integer g_year g_year_month g_month
        g_month_day g_day idrefs nmtokens
      ].freeze

      # Extracts the neutral model graph from one contract format.
      class Extractor
        def initialize(doc, format:, name: nil, root: nil)
          @doc = doc
          @format = format
          @name = name
          @root_option = root
          @models = {}
          @used_names = {}
          @name_map = {}
          @report = ConversionReport.new
          @roots = []
          @identity = nil
        end

        def extract
          case @format
          when :json_schema then extract_json_schema
          when :openapi, :asyncapi then extract_components
          when :mcp then extract_mcp
          when :odcs then extract_odcs
          else
            raise UnsupportedError.new(:unknown_format,
                                       "cannot import #{@format.inspect}")
          end
          {
            "models" => @models,
            "roots" => @roots,
            "identity" => @identity,
            "report" => @report,
          }
        end

        private

        # --- JSON Schema 2020-12 ----------------------------------------

        def extract_json_schema
          check_dialect!
          @identity = @doc["x-lutaml-contract"]
          @report.add_preserved("contract identity") if @identity
          defs = @doc["$defs"] || @doc["definitions"]
          unless defs.is_a?(::Hash) && !defs.empty?
            extract_single_root_schema
            return
          end

          register_defs(defs.keys, defs)
          @roots = resolve_roots(defs.keys, @doc["$ref"])
          record_preserved("description", "required", "types", "collection bounds")
        end

        def extract_single_root_schema
          unless @doc["type"] == "object" || @doc["properties"].is_a?(::Hash)
            raise UnsupportedError.new(:invalid_document,
                                       "JSON Schema has no $defs and is not an object schema")
          end

          model_name = allocate_model_name(@name || @root_option || "Root")
          register_definition(model_name, model_name, @doc)
          @roots = [model_name]
        end

        def check_dialect!
          dialect = @doc["$schema"]
          return if dialect.nil? || dialect.to_s.include?("2020-12")

          raise UnsupportedError.new(
            :unsupported_dialect,
            "only JSON Schema 2020-12 is supported; got #{dialect.inspect}",
          )
        end

        def register_defs(raw_names, source_defs)
          @name_map = allocate_names(raw_names)
          @name_map.each do |raw, class_name|
            register_definition(raw, class_name, source_defs[raw])
          end
        end

        def allocate_names(raw_names)
          raw_names.to_h { |raw| [raw, allocate_model_name(raw)] }
        end

        def resolve_roots(raw_names, root_ref)
          if @root_option
            return [resolve_root_option(raw_names)]
          end

          if root_ref.is_a?(::String)
            name = ref_local_name(root_ref)
            return [@name_map[name]] if @name_map.key?(name)

            raise UnsupportedError.new(:dangling_reference,
                                       "root reference #{root_ref.inspect} does not resolve")
          end
          return [@name_map[raw_names.first]] if raw_names.size == 1

          []
        end

        def resolve_root_option(raw_names)
          name = @root_option.to_s
          return @name_map[name] if @name_map.key?(name)

          match = raw_names.find { |raw| raw.split(/[^A-Za-z0-9]+/).last == name }
          return @name_map[match] if match

          raise UnsupportedError.new(:unknown_root,
                                     "root #{@root_option.inspect} not among: #{raw_names.join(', ')}")
        end

        def record_preserved(*entries)
          entries.each { |entry| @report.add_preserved(entry) }
        end

        # --- OpenAPI 3.1 / AsyncAPI 3 components -----------------------

        def extract_components
          schemas = @doc.dig("components", "schemas")
          unless schemas.is_a?(::Hash) && !schemas.empty?
            raise UnsupportedError.new(:invalid_document,
                                       "document has no components.schemas")
          end

          @identity = @doc["x-lutaml-contract"]
          @report.add_preserved("contract identity") if @identity
          @report.add_preserved("component schema names")
          defs = schemas.each_with_object({}) do |(name, schema), out|
            out[name] = rewrite_component_refs(schema)
          end
          register_defs(defs.keys, defs)
          @roots = resolve_roots(defs.keys, nil)
          record_preserved("description", "required", "types", "collection bounds")
        end

        def rewrite_component_refs(node)
          case node
          when ::Hash
            node.each_with_object({}) do |(key, value), out|
              out[key] = if key == "$ref" && value.is_a?(::String)
                           value
                         else
                           rewrite_component_refs(value)
                         end
            end
          when ::Array then node.map { |item| rewrite_component_refs(item) }
          else node
          end
        end

        # --- MCP ----------------------------------------------------------

        def extract_mcp
          tools = @doc.key?("tools") ? @doc["tools"] : [@doc]
          unless tools.is_a?(::Array) && !tools.empty?
            raise UnsupportedError.new(:invalid_document,
                                       "MCP document has no tools")
          end

          @report.add_preserved("tool name, description and _meta identity")
          roots = []
          tools.each do |tool|
            next unless tool.is_a?(::Hash)

            tool_name = tool["name"].to_s
            @identity ||= tool.dig("_meta", "x-lutaml-contract")
            input = extract_mcp_schema(tool["inputSchema"], "#{tool_name}_input", tool_name, "input")
            roots << input if input
            output = extract_mcp_schema(tool["outputSchema"], "#{tool_name}_output", tool_name, "output")
            roots << output if output
          end
          @roots = roots.uniq
        end

        def extract_mcp_schema(schema, hint, tool_name, role)
          return nil unless schema.is_a?(::Hash)

          @identity ||= schema["x-lutaml-contract"]
          @name_map = {}
          defs = schema["$defs"].is_a?(::Hash) ? schema["$defs"] : {}
          raw_names = defs.keys
          @name_map = allocate_names(raw_names)
          @name_map.each do |raw, class_name|
            register_definition(raw, class_name, defs[raw])
          end
          root_ref = schema["$ref"]
          if root_ref.is_a?(::String)
            name = ref_local_name(root_ref)
            return @name_map[name] if @name_map.key?(name)

            raise UnsupportedError.new(:dangling_reference,
                                       "#{tool_name} #{role}Schema $ref #{root_ref.inspect} does not resolve")
          end
          return @name_map[raw_names.first] if raw_names.size == 1
          return nil unless schema["properties"].is_a?(::Hash)

          name = allocate_model_name(hint)
          register_definition(name, name, schema)
          name
        end

        # --- ODCS v3.2 ----------------------------------------------------

        def extract_odcs
          @identity = odcs_identity
          @report.add_preserved("contract identity") if @identity
          entries = @doc["schema"]
          unless entries.is_a?(::Array) && !entries.empty?
            raise UnsupportedError.new(:invalid_document, "ODCS contract has no schema entries")
          end

          named_entries = entries.grep(::Hash)
          @name_map = allocate_names(named_entries.map { |entry| entry["name"].to_s })
          @roots = []
          named_entries.each do |entry|
            raw = entry["name"].to_s
            class_name = @name_map[raw]
            register_odcs_object(entry, raw, class_name)
            @roots << class_name
          end
          record_preserved("schema names", "descriptions", "logical types",
                           "requiredness", "collection bounds")
          @report.add_lossy("$", "mapping", "ODCS has no XML mappings or namespaces to import") if entries.any?
        end

        def odcs_identity
          props = Array(@doc["customProperties"])
          entry = props.find do |prop|
            prop.is_a?(::Hash) && prop["property"] == Odcs::IDENTITY_PROPERTY
          end
          entry && entry["value"]
        end

        def register_odcs_object(entry, raw_name, class_name)
          model = Model.new(name: class_name, source_name: raw_name,
                            description: entry["description"], properties: {})
          @models[class_name] = model
          Array(entry["properties"]).each do |prop|
            next unless prop.is_a?(::Hash)

            name = allocate_attr_name(model, prop["name"].to_s)
            descriptor = odcs_property(prop, name, model, raw_name)
            descriptor.required = prop["required"] == true
            model.properties[descriptor.name] = descriptor
          end
          model
        end

        def odcs_property(prop, attr_name, owner, owner_raw)
          description = prop["description"]
          lutaml_type = custom_property_value(prop, Odcs::TYPE_PROPERTY)
          if prop["logicalType"] == "array"
            return odcs_array_property(prop, attr_name, owner, owner_raw, description, lutaml_type)
          end

          if prop["logicalType"] == "object" || prop["properties"].is_a?(::Array)
            unless prop["properties"].is_a?(::Array)
              raise UnsupportedError.new(
                :untyped_object,
                "ODCS object property #{prop['name']} has no properties",
              )
            end
            nested_raw = nested_raw_name(lutaml_type, "#{owner_raw}_#{prop['name']}")
            nested_class = allocate_model_name(nested_raw)
            register_odcs_object(prop.merge("name" => nested_raw), nested_raw, nested_class)
            return Property.new(name: attr_name, source_name: prop["name"].to_s,
                                type: :ref, ref: nested_class, description: description)
          end
          if prop["logicalType"] == "map" || prop.key?("map")
            raise UnsupportedError.new(:map_type,
                                       "ODCS map property #{prop['name']} has no LML map type")
          end

          build_odcs_scalar(prop, attr_name, description, lutaml_type,
                            "#{owner_raw}.#{prop['name']}")
        end

        def odcs_array_property(prop, attr_name, _owner, owner_raw, description, lutaml_type)
          items = prop["items"]
          unless items.is_a?(::Hash)
            raise UnsupportedError.new(:array_without_items,
                                       "ODCS array property #{prop['name']} has no items")
          end
          if items["logicalType"] == "array"
            raise UnsupportedError.new(:nested_array,
                                       "ODCS array property #{prop['name']} nests arrays")
          end
          descriptor = if items["logicalType"] == "object" || items["properties"].is_a?(::Array)
                         unless items["properties"].is_a?(::Array)
                           raise UnsupportedError.new(:untyped_object,
                                                      "ODCS array item object has no properties")
                         end
                         nested_raw = "#{owner_raw}_#{prop['name']}"
                         nested_class = allocate_model_name(nested_raw)
                         register_odcs_object(items.merge("name" => nested_raw), nested_raw, nested_class)
                         Property.new(name: attr_name, source_name: prop["name"].to_s,
                                      type: :ref, ref: nested_class, description: description)
                       else
                         build_odcs_scalar(items.merge("description" => description),
                                           attr_name, description, lutaml_type,
                                           "#{owner_raw}.#{prop['name']}")
                       end
          descriptor.collection = true
          options = prop["logicalTypeOptions"]
          if options.is_a?(::Hash)
            descriptor.min_items = options["minItems"] if options["minItems"].is_a?(::Integer)
            descriptor.max_items = options["maxItems"] if options["maxItems"].is_a?(::Integer)
          end
          descriptor
        end

        def build_odcs_scalar(prop, attr_name, description, lutaml_type, path)
          logical = prop["logicalType"].to_s
          type = odcs_logical_type(logical, lutaml_type, prop)
          if lutaml_type == "decimal" && logical == "number"
            @report.add_lossy(
              path, "numeric",
              "ODCS number with lutamlType decimal is imported as Float; " \
              "LML has no decimal attribute type"
            )
          end
          descriptor = Property.new(
            name: attr_name, source_name: prop["name"].to_s, type: type,
            description: description, pattern: odcs_pattern(prop)
          )
          if prop["enum"].is_a?(::Array)
            report_enum(odcs_enum_values(prop), path)
          end
          options = prop["logicalTypeOptions"]
          if options.is_a?(::Hash)
            record_odcs_options(prop, options)
          end
          descriptor
        end

        def odcs_logical_type(logical, _lutaml_type, prop)
          case logical
          when "integer" then :integer
          when "number" then :float
          when "boolean" then :boolean
          when "date" then :date
          when "time" then :time
          when "timestamp" then :date_time
          when "string", "" then :string
          else
            raise UnsupportedError.new(:unsupported_type,
                                       "ODCS logicalType #{logical.inspect} on #{prop['name']} has no LML type")
          end
        end

        def odcs_pattern(prop)
          options = prop["logicalTypeOptions"]
          options.is_a?(::Hash) ? options["pattern"] : nil
        end

        def odcs_enum_values(prop)
          Array(prop["enum"]).map do |entry|
            entry.is_a?(::Hash) ? entry["value"] : entry
          end
        end

        def record_odcs_options(prop, options)
          %w[minLength maxLength format minimum maximum exclusiveMinimum
             exclusiveMaximum].each do |key|
            next unless options.key?(key)

            @report.add_lossy(
              prop["name"].to_s, "constraint",
              "ODCS logicalTypeOptions.#{key} (#{options[key].inspect}) has " \
              "no LML attribute representation"
            )
          end
        end

        def nested_raw_name(lutaml_type, fallback)
          return fallback unless lutaml_type.is_a?(::String)
          return fallback if BUILTIN_TYPES.include?(lutaml_type.downcase)

          short = lutaml_type.split("::").reject(&:empty?).last
          short&.match?(/\A[A-Z]/) ? short : fallback
        end

        def custom_property_value(prop, property_name)
          entry = Array(prop["customProperties"]).find do |item|
            item.is_a?(::Hash) && item["property"] == property_name
          end
          entry && entry["value"]
        end

        # --- shared definition/property extraction ----------------------

        def register_definition(raw_name, class_name, node)
          return @models[class_name] if @models.key?(class_name)
          unless node.is_a?(::Hash)
            raise UnsupportedError.new(:invalid_document,
                                       "definition #{raw_name.inspect} is not an object")
          end
          check_composition!(node, raw_name)
          model = Model.new(name: class_name, source_name: raw_name,
                            description: node["description"] || node["title"],
                            properties: {})
          @models[class_name] = model
          required = Array(node["required"]).map(&:to_s)
          node["properties"].to_h.each do |raw_prop, prop_node|
            attr_name = allocate_attr_name(model, raw_prop.to_s)
            descriptor = extract_property(raw_prop.to_s, attr_name, prop_node, raw_name)
            descriptor.required = required.include?(raw_prop.to_s)
            if descriptor.required && descriptor.nullable
              @report.add_lossy(
                "#{class_name}.#{attr_name}", "nullability",
                "required nullable property is imported as a required LML attribute"
              )
            end
            model.properties[descriptor.name] = descriptor
          end
          report_additional_properties(node, raw_name)
          model
        end

        def report_additional_properties(node, raw_name)
          value = node["additionalProperties"]
          return if value.nil? || value == true

          if value == false
            @report.add_lossy(
              raw_name, "closure",
              "additionalProperties: false cannot be enforced by an LML model"
            )
          else
            raise UnsupportedError.new(
              :map_type,
              "#{raw_name} declares typed additionalProperties; LML has no map type",
            )
          end
        end

        def check_composition!(node, path)
          %w[allOf oneOf anyOf].each do |key|
            next unless node.key?(key)

            branches = node[key]
            if key == "allOf" && branches.is_a?(::Array) && branches.size == 1
              next
            end

            raise UnsupportedError.new(
              :composition,
              "#{path} uses #{key}; only a single-branch allOf is imported",
              location: path,
            )
          end
        end

        def extract_property(raw_prop, attr_name, node, owner_raw)
          unless node.is_a?(::Hash)
            raise UnsupportedError.new(:invalid_property,
                                       "property #{raw_prop} is not an object",
                                       location: "#{owner_raw}.#{raw_prop}")
          end
          path = "#{owner_raw}.#{raw_prop}"
          description = node["description"] || node["title"]
          node = unwrap_composition!(node, path, description)
          return ref_property(attr_name, raw_prop, node, description, path) if node.key?("$ref")

          type_token, nullable = type_of(node, path)
          descriptor = property_by_type(attr_name, raw_prop, node, type_token,
                                        owner_raw, path, description)
          descriptor.nullable = nullable || node["anyOf"].is_a?(::Array)
          apply_property_constraints(descriptor, node, path)
          descriptor
        end

        def unwrap_composition!(node, path, description)
          branches = node["anyOf"] || node["oneOf"]
          if branches.is_a?(::Array)
            non_null = branches.reject { |branch| branch == { "type" => "null" } }
            if non_null.size == 1
              inner = non_null.first
              unless inner.is_a?(::Hash)
                raise UnsupportedError.new(:composition, "#{path} branch is not a schema", location: path)
              end

              merged = inner.merge("description" => inner["description"] || description).compact
              return unwrap_composition!(merged, path, description)
            end
            raise UnsupportedError.new(
              :union_type,
              "#{path} has #{non_null.size} alternative schemas; LML has no union attribute type",
              location: path,
            )
          end
          if node["allOf"].is_a?(::Array) && node["allOf"].size == 1
            inner = node["allOf"].first
            unless inner.is_a?(::Hash)
              raise UnsupportedError.new(:composition, "#{path} allOf branch is not a schema", location: path)
            end

            merged = inner.merge("description" => inner["description"] || description).compact
            return unwrap_composition!(merged, path, description)
          end
          node
        end

        def ref_property(attr_name, raw_prop, node, description, path)
          name = ref_local_name(node["$ref"])
          unless @name_map.key?(name)
            raise UnsupportedError.new(
              :dangling_reference,
              "#{path} references #{node['$ref'].inspect}, which is not a local definition",
              location: path,
            )
          end
          Property.new(name: attr_name, source_name: raw_prop, type: :ref,
                       ref: @name_map[name], description: description)
        end

        def ref_local_name(ref)
          text = ref.to_s
          if text.start_with?("#/$defs/")
            text.delete_prefix("#/$defs/")
          elsif text.start_with?("#/components/schemas/")
            text.delete_prefix("#/components/schemas/")
          else
            raise UnsupportedError.new(
              :external_ref,
              "only local $defs and components.schemas references are supported; got #{ref.inspect}",
            )
          end
        end

        def type_of(node, path)
          raw = node["type"]
          false
          if raw.is_a?(::Array)
            tokens = raw.map(&:to_s)
            nullable = tokens.include?("null")
            tokens -= ["null"]
            if tokens.size != 1
              raise UnsupportedError.new(
                :union_type,
                "#{path} declares types #{raw.inspect}; LML has one declared type per attribute",
                location: path,
              )
            end
            [tokens.first, nullable]
          elsif raw.is_a?(::String)
            [raw, false]
          elsif node.key?("const")
            [infer_type(node["const"], path), false]
          elsif node["enum"].is_a?(::Array)
            [infer_enum_type(node["enum"], path), false]
          elsif node["properties"].is_a?(::Hash)
            ["object", false]
          else
            raise UnsupportedError.new(:unsupported_type,
                                       "#{path} declares no JSON Schema type",
                                       location: path)
          end
        end

        def infer_enum_type(values, path)
          non_null = values.compact
          types = non_null.map { |value| json_value_type(value) }.uniq
          if types.size != 1
            raise UnsupportedError.new(:mixed_enum,
                                       "#{path} enum mixes JSON types #{types.inspect}",
                                       location: path)
          end
          types.first
        end

        def infer_type(value, path)
          type = json_value_type(value)
          raise UnsupportedError.new(:unsupported_type, "#{path} const has no type", location: path) if type.nil?

          type
        end

        def json_value_type(value)
          case value
          when ::String then "string"
          when ::Integer then "integer"
          when ::Float then "number"
          when true, false then "boolean"
          when ::Hash then "object"
          when ::Array then "array"
          end
        end

        def property_by_type(attr_name, raw_prop, node, type_token, owner_raw,
                             path, description)
          case type_token
          when "string" then string_property(attr_name, raw_prop, node, path, description)
          when "integer"
            Property.new(name: attr_name, source_name: raw_prop, type: :integer, description: description)
          when "number"
            Property.new(name: attr_name, source_name: raw_prop, type: :float, description: description)
          when "boolean"
            Property.new(name: attr_name, source_name: raw_prop, type: :boolean, description: description)
          when "object"
            nested_object_property(attr_name, raw_prop, node, owner_raw, path, description)
          when "array"
            array_property(attr_name, raw_prop, node, owner_raw, path, description)
          else
            raise UnsupportedError.new(
              :unsupported_type,
              "#{path} type #{type_token.inspect} has no LML representation",
              location: path,
            )
          end
        end

        def string_property(attr_name, raw_prop, node, path, description)
          format = node["format"]
          type = case format
                 when "date" then :date
                 when "time" then :time
                 when "date-time" then :date_time
                 else :string
                 end
          if format && type == :string
            @report.add_lossy(path, "format",
                              "string format #{format.inspect} has no LML type; kept as String")
          elsif format
            @report.add_lossy(
              path, "format",
              "string format #{format.inspect} mapped to an LML temporal type; " \
              "JSON Schema re-export does not carry the format keyword"
            )
          end
          Property.new(name: attr_name, source_name: raw_prop, type: type,
                       description: description)
        end

        def nested_object_property(attr_name, raw_prop, node, owner_raw, path, description)
          if node["additionalProperties"].is_a?(::Hash)
            raise UnsupportedError.new(
              :map_type,
              "#{path} declares typed additionalProperties; LML has no map type",
              location: path,
            )
          end
          unless node["properties"].is_a?(::Hash) && !node["properties"].empty?
            raise UnsupportedError.new(
              :untyped_object,
              "#{path} is an object without declared properties; LML has no free-form object type",
              location: path,
            )
          end
          nested_raw = "#{owner_raw}_#{raw_prop}"
          nested_class = allocate_model_name(nested_raw)
          @report.add_preserved("inline nested object #{path} became model #{nested_class}")
          register_definition(nested_raw, nested_class, node)
          Property.new(name: attr_name, source_name: raw_prop, type: :ref,
                       ref: nested_class, description: description)
        end

        def array_property(attr_name, raw_prop, node, owner_raw, path, description)
          items = node["items"]
          unless items.is_a?(::Hash)
            raise UnsupportedError.new(:array_without_items,
                                       "#{path} is an array without items",
                                       location: path)
          end
          item_type = items["type"]
          if item_type == "array" || (item_type.is_a?(::Array) && item_type.include?("array"))
            raise UnsupportedError.new(:nested_array,
                                       "#{path} nests arrays; LML has one collection level",
                                       location: path)
          end
          item_desc = extract_property("#{raw_prop}_item", attr_name, items, owner_raw)
          descriptor = Property.new(
            name: attr_name, source_name: raw_prop, type: item_desc.type,
            ref: item_desc.ref, collection: true, description: description,
            pattern: item_desc.pattern
          )
          if node["uniqueItems"] == true
            @report.add_lossy(path, "constraint", "uniqueItems: true has no LML collection representation")
          end
          if node["minItems"].is_a?(::Integer)
            descriptor.min_items = node["minItems"]
          elsif node.key?("minItems")
            @report.add_lossy(path, "constraint", "non-integer minItems cannot be represented as a cardinality")
          end
          if node["maxItems"].is_a?(::Integer)
            descriptor.max_items = node["maxItems"]
          elsif node.key?("maxItems")
            @report.add_lossy(path, "constraint", "non-integer maxItems cannot be represented as a cardinality")
          end
          descriptor
        end

        def apply_property_constraints(descriptor, node, path)
          report_unsupported_constraints(node, path)
          descriptor.pattern ||= node["pattern"] if node["pattern"].is_a?(::String)
          if node["enum"].is_a?(::Array)
            report_enum(node["enum"], path)
          elsif node.key?("const")
            report_enum([node["const"]], path)
          end
          apply_default(descriptor, node, path)
          descriptor
        end

        # LML `values { ... }` compiles a scalar attribute into an enum
        # model with no JSON scalar mapping; the scalar attribute is kept
        # and the allowed set is reported.
        def report_enum(values, path)
          normalized = normalize_enum(values, path)
          @report.add_lossy(
            path, "enum",
            "enum values #{normalized.inspect} have no scalar LML attribute " \
            "representation; imported as a scalar attribute"
          )
        end

        def report_unsupported_constraints(node, path)
          %w[minLength maxLength minimum maximum exclusiveMinimum
             exclusiveMaximum multipleOf].each do |key|
            next unless node.key?(key)

            @report.add_lossy(
              path, "constraint",
              "JSON Schema #{key} (#{node[key].inspect}) has no LML attribute representation"
            )
          end
        end

        def normalize_enum(values, path)
          non_null = values.compact
          kinds = non_null.map { |value| json_value_type(value) }.uniq
          if kinds.size > 1
            @report.add_lossy(path, "enum",
                               "mixed-type enum values are coerced to strings")
          end
          non_null.map { |value| encode_enum_value(value) }
        end

        def encode_enum_value(value)
          case value
          when ::String then value
          else value.to_s
          end
        end

        def apply_default(descriptor, node, path)
          return unless node.key?("default")

          value = node["default"]
          if value.is_a?(::String)
            descriptor.default = value
          else
            @report.add_lossy(
              path, "default",
              "non-string default #{value.inspect} is not emitted as an LML default"
            )
          end
        end

        # --- names ------------------------------------------------------

        def allocate_model_name(raw)
          sanitized = sanitize_class_name(raw)
          if @used_names.key?(sanitized)
            candidate = sanitized
            index = 2
            while @used_names.key?(candidate)
              candidate = "#{sanitized}#{index}"
              index += 1
            end
            @report.add_lossy(
              raw.to_s, "name",
              "model name #{raw.inspect} collided; renamed to #{candidate}"
            )
            sanitized = candidate
          elsif sanitized != raw.to_s
            @report.add_lossy(
              raw.to_s, "name",
              "model name #{raw.inspect} sanitized to #{sanitized}"
            )
          end
          @used_names[sanitized] = true
          sanitized
        end

        def sanitize_class_name(raw)
          parts = raw.to_s.split(/[^A-Za-z0-9]+/).reject(&:empty?)
          name = parts.map { |part| part[0].upcase + part[1..] }.join
          name = "Model#{name}" if name.empty? || name.match?(/\A[0-9]/)
          name
        end

        def allocate_attr_name(model, raw)
          base = raw.gsub(/[^A-Za-z0-9_]/, "_")
          base = "_#{base}" if base.empty? || base.match?(/\A[0-9]/)
          base = base.downcase unless base == base.downcase
          name = base
          index = 2
          while model.properties.key?(name.to_sym) || used_attr_names(model).include?(name)
            name = "#{base}#{index}"
            index += 1
          end
          if name != raw
            @report.add_lossy(
              "#{model.name}.#{raw}", "name",
              "property name #{raw.inspect} sanitized to #{name}"
            )
          end
          used_attr_names(model) << name
          name
        end

        def used_attr_names(model)
          @attr_names ||= {}.compare_by_identity
          @attr_names[model] ||= []
        end
      end

      # Emits LML model source text from the neutral model graph.
      class LmlEmitter
        TYPE_TOKENS = {
          string: "String", integer: "Integer", float: "Float",
          boolean: "Boolean", date: "Date", time: "Time",
          date_time: "DateTime"
        }.freeze
        def initialize(extracted)
          @models = extracted["models"]
          @report = extracted["report"]
        end

        def render
          lines = ["models ContractModels {"]
          @models.each_value do |model|
            emit_model(lines, model)
          end
          lines << "}"
          "#{lines.join("\n")}\n"
        end

        private

        def emit_model(lines, model)
          lines << "  class #{model.name} {"
          lines << "    definition { #{definition_text(model.description, model.name)} }" if model.description
          model.properties.each_value do |prop|
            emit_property(lines, prop, model)
          end
          lines << "  }"
        end

        def emit_property(lines, prop, model)
          lines << "    attribute #{prop.name} {"
          lines << "      type #{type_token(prop)}"
          if prop.collection?
            lines << "      cardinality #{collection_cardinality(prop)}"
          elsif prop.required
            lines << "      cardinality 1"
          end
          lines << "      pattern /#{escape_pattern(prop.pattern)}/" if prop.pattern
          lines << "      default #{JSON.generate(prop.default)}" unless prop.default.nil?
          lines << "      definition { #{definition_text(prop.description, "#{model.name}.#{prop.name}")} }" if prop.description
          lines << "    }"
        end

        def type_token(prop)
          return prop.ref if prop.type == :ref

          TYPE_TOKENS.fetch(prop.type) do
            raise UnsupportedError.new(:unsupported_type,
                                       "no LML type token for #{prop.type.inspect}")
          end
        end

        def collection_cardinality(prop)
          min = prop.required ? [prop.min_items.to_i, 1].max : prop.min_items.to_i
          if prop.max_items.nil?
            "#{min}..n"
          elsif prop.max_items < min
            @report.add_lossy(
              prop.name.to_s, "constraint",
              "maxItems #{prop.max_items} is below the required minimum #{min}; " \
              "cardinality uses #{min}..#{prop.max_items}"
            )
            "#{min}..#{prop.max_items}"
          else
            "#{min}..#{prop.max_items}"
          end
        end

        def escape_pattern(pattern)
          pattern.to_s.gsub("/", "\\/")
        end

        def definition_text(text, path)
          collapsed = text.to_s.gsub(/\s+/, " ").strip
          if collapsed.include?("}") || collapsed.include?("{")
            collapsed = collapsed.tr("{}", "()")
            @report.add_lossy(path, "description",
                              "description braces replaced to keep the LML block parseable")
          end
          collapsed
        end
      end
    end
  end
end
