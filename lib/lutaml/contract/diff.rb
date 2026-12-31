# frozen_string_literal: true

require "json"
require "yaml"

module Lutaml
  module Contract
    # Contract diff that separates breaking from non-breaking changes
    # between two versions of a model contract (lutaml/lutaml#2105).
    #
    # Inputs may be model classes (projected to JSON Schema 2020-12), JSON
    # Schema documents, OpenAPI 3.1 / AsyncAPI 3 component documents, MCP
    # tools/list documents, or ODCS v3.2 contracts, as Hash or JSON/YAML
    # text.
    module Diff
      class Result
        attr_reader :entries

        def initialize(entries)
          @entries = entries.freeze
          freeze
        end

        def breaking?
          @entries.any? { |entry| entry["breaking"] }
        end

        def breaking_entries
          @entries.select { |entry| entry["breaking"] }
        end

        def to_h
          {
            "breaking" => breaking?,
            "summary" => {
              "breaking" => breaking_entries.size,
              "non_breaking" => @entries.size - breaking_entries.size,
            },
            "changes" => @entries,
          }
        end

        def to_json(*)
          JSON.generate(to_h)
        end
      end

      ROLE_FIELDS = %w[inputSchema outputSchema].freeze

      module_function

      def compare(old_version, new_version, profile: :permissive,
                  encoding: :ruby_native)
        old_doc = normalize(old_version, profile, encoding)
        new_doc = normalize(new_version, profile, encoding)
        changes = []
        compare_roots(old_doc, new_doc, changes)
        old_defs = old_doc["defs"]
        new_defs = new_doc["defs"]
        (old_defs.keys - new_defs.keys).sort.each do |name|
          changes << change(true, "definition_removed", name,
                            "definition #{name} was removed")
        end
        (new_defs.keys - old_defs.keys).sort.each do |name|
          changes << change(false, "definition_added", name,
                            "definition #{name} was added")
        end
        (old_defs.keys & new_defs.keys).sort.each do |name|
          compare_definition(name, old_defs[name], new_defs[name], changes)
        end
        Result.new(changes.sort_by { |entry| [entry["path"], entry["change"]] })
      end

      def compare_roots(old_doc, new_doc, changes)
        old_root = old_doc["root"]
        new_root = new_doc["root"]
        return if old_root.nil? && new_root.nil?
        return if old_root == new_root

        changes << change(true, "root_changed", "$root",
                          "schema root changed from #{old_root.inspect} to " \
                          "#{new_root.inspect}")
      end

      def compare_definition(name, old_def, new_def, changes)
        compare_closure(name, old_def, new_def, changes)
        old_props = old_def["properties"]
        new_props = new_def["properties"]
        old_required = Array(old_def["required"])
        new_required = Array(new_def["required"])
        (old_props.keys - new_props.keys).sort.each do |prop|
          changes << change(true, "property_removed", "#{name}.#{prop}",
                            "property #{prop} was removed from #{name}")
        end
        (new_props.keys - old_props.keys).sort.each do |prop|
          required = new_required.include?(prop)
          kind = required ? "required_property_added" : "property_added"
          changes << change(required, kind, "#{name}.#{prop}",
                            "property #{prop} was added to #{name}" \
                            "#{' as required' if required}")
        end
        (old_props.keys & new_props.keys).sort.each do |prop|
          compare_property(
            "#{name}.#{prop}", old_props[prop], new_props[prop],
            old_required.include?(prop), new_required.include?(prop), changes
          )
        end
      end

      def compare_closure(name, old_def, new_def, changes)
        old_closed = old_def["additionalProperties"] == false
        new_closed = new_def["additionalProperties"] == false
        return if old_closed == new_closed

        changes << if new_closed
                     change(true, "additional_properties_closed", name,
                                       "#{name} now rejects undeclared properties")
                   else
                     change(false, "additional_properties_opened", name,
                                       "#{name} now accepts undeclared properties")
                   end
      end

      def compare_property(path, old_prop, new_prop, old_required,
                           new_required, changes)
        compare_types(path, old_prop, new_prop, changes)
        if !old_required && new_required
          changes << change(true, "required_added", path,
                            "#{path} became required")
        elsif old_required && !new_required
          changes << change(false, "required_removed", path,
                            "#{path} became optional")
        end
        compare_enum(path, old_prop, new_prop, changes)
        compare_bounds(path, old_prop, new_prop, changes)
        compare_pattern(path, old_prop, new_prop, changes)
      end

      def compare_types(path, old_prop, new_prop, changes)
        old_types, old_null = type_shape(old_prop)
        new_types, new_null = type_shape(new_prop)
        removed = old_types - new_types
        added = new_types - old_types
        if removed.any?
          changes << change(true, "type_changed", path,
                            "#{path} type changed from #{old_types.join('|')} " \
                            "to #{new_types.join('|')}")
        elsif added.any?
          changes << change(false, "type_widened", path,
                            "#{path} accepts additional type(s): #{added.join(', ')}")
        end
        if old_null && !new_null
          changes << change(true, "nullability_removed", path,
                            "#{path} no longer accepts null")
        elsif !old_null && new_null
          changes << change(false, "nullability_added", path,
                            "#{path} now accepts null")
        end
      end

      def type_shape(prop)
        if prop.key?("$ref")
          return [["ref:#{ref_name(prop['$ref'])}"], false]
        end

        null = false
        tokens = []
        raw_type = prop["type"]
        raw_type = [raw_type] unless raw_type.is_a?(::Array)
        raw_type.compact.each do |token|
          if token == "null"
            null = true
          else
            tokens << token
          end
        end
        branches = prop["anyOf"] || prop["oneOf"]
        if branches.is_a?(::Array) && tokens.empty?
          branches.each do |branch|
            if branch == { "type" => "null" }
              null = true
            elsif branch.key?("$ref")
              tokens << "ref:#{ref_name(branch['$ref'])}"
            elsif branch["type"].is_a?(::String)
              branch["type"] == "null" ? null = true : tokens << branch["type"]
            end
          end
        end
        [tokens.uniq, null]
      end

      def ref_name(ref)
        ref.to_s.rpartition("/").last
      end

      def compare_enum(path, old_prop, new_prop, changes)
        old_enum = old_prop["enum"]
        new_enum = new_prop["enum"]
        return if old_enum == new_enum

        if old_enum.nil?
          changes << change(true, "enum_added", path,
                            "#{path} gained an enumeration restriction")
        elsif new_enum.nil?
          changes << change(false, "enum_removed", path,
                            "#{path} no longer restricts values")
        else
          removed = old_enum - new_enum
          added = new_enum - old_enum
          if removed.any?
            changes << change(true, "enum_narrowed", path,
                              "#{path} removed allowed value(s): #{removed.inspect}")
          end
          if added.any?
            changes << change(false, "enum_widened", path,
                              "#{path} added allowed value(s): #{added.inspect}")
          end
        end
      end

      MINIMUM_KEYS = %w[minimum exclusiveMinimum minLength minItems minProperties].freeze
      MAXIMUM_KEYS = %w[maximum exclusiveMaximum maxLength maxItems maxProperties].freeze

      def compare_bounds(path, old_prop, new_prop, changes)
        MINIMUM_KEYS.each do |key|
          compare_minimum(path, key, old_prop[key], new_prop[key], changes)
        end
        MAXIMUM_KEYS.each do |key|
          compare_maximum(path, key, old_prop[key], new_prop[key], changes)
        end
      end

      def compare_minimum(path, key, old_value, new_value, changes)
        return if old_value == new_value

        changes << if new_value.nil?
                     change(false, "#{key}_removed", path,
                                       "#{path} no longer constrains #{key}")
                   elsif old_value.nil?
                     change(true, "#{key}_added", path,
                                       "#{path} gained #{key}: #{new_value}")
                   elsif new_value > old_value
                     change(true, "#{key}_tightened", path,
                                       "#{path} #{key} increased from #{old_value} to #{new_value}")
                   else
                     change(false, "#{key}_loosened", path,
                                       "#{path} #{key} decreased from #{old_value} to #{new_value}")
                   end
      end

      def compare_maximum(path, key, old_value, new_value, changes)
        return if old_value == new_value

        changes << if new_value.nil?
                     change(false, "#{key}_removed", path,
                                       "#{path} no longer constrains #{key}")
                   elsif old_value.nil?
                     change(true, "#{key}_added", path,
                                       "#{path} gained #{key}: #{new_value}")
                   elsif new_value < old_value
                     change(true, "#{key}_tightened", path,
                                       "#{path} #{key} decreased from #{old_value} to #{new_value}")
                   else
                     change(false, "#{key}_loosened", path,
                                       "#{path} #{key} increased from #{old_value} to #{new_value}")
                   end
      end

      def compare_pattern(path, old_prop, new_prop, changes)
        old_pattern = old_prop["pattern"]
        new_pattern = new_prop["pattern"]
        return if old_pattern == new_pattern

        changes << if new_pattern.nil?
                     change(false, "pattern_removed", path,
                                       "#{path} no longer constrains the pattern")
                   else
                     change(true, "pattern_changed", path,
                                       "#{path} pattern changed from #{old_pattern.inspect} " \
                                       "to #{new_pattern.inspect}")
                   end
      end

      def change(breaking, kind, path, detail)
        {
          "breaking" => breaking,
          "change" => kind,
          "path" => path,
          "detail" => detail,
        }
      end

      # --- normalization ------------------------------------------------

      def normalize(source, profile, encoding)
        doc = case source
              when ::Class, ::Array
                JsonSchema.export(source, profile: profile, encoding: encoding)
              when ::Hash
                deep_stringify(source)
              when ::String
                parse_document(source)
              else
                raise ArgumentError,
                      "expected model classes or a contract document; got #{source.class}"
              end
        extract(doc)
      end

      def parse_document(text)
        stripped = text.lstrip
        if stripped.start_with?("{", "[")
          JSON.parse(text)
        else
          YAML.safe_load(text, permitted_classes: [Date, Time], aliases: false)
        end
      rescue JSON::ParserError, Psych::Exception => e
        raise UnsupportedError.new(:invalid_document,
                                   "contract document is not JSON or YAML (#{e.message})")
      end

      def extract(doc)
        if doc.key?("components") && doc["components"].is_a?(::Hash) &&
            doc.dig("components", "schemas").is_a?(::Hash)
          extract_defs(doc.dig("components", "schemas"), nil)
        elsif doc.key?("tools") && doc["tools"].is_a?(::Array)
          extract_tools(doc["tools"])
        elsif odcs_document?(doc)
          extract_odcs(doc)
        else
          extract_defs(doc["$defs"] || doc["definitions"] || {}, doc["$ref"])
        end
      end

      def extract_defs(defs, root_ref)
        root = root_ref.is_a?(::String) ? root_ref.rpartition("/").last : nil
        {
          "root" => root,
          "defs" => defs.each_with_object({}) do |(name, definition), out|
            out[name] = normalize_definition(definition)
          end,
        }
      end

      def normalize_definition(definition)
        return {} unless definition.is_a?(::Hash)

        {
          "properties" => definition["properties"].is_a?(::Hash) ? definition["properties"] : {},
          "required" => Array(definition["required"]).map(&:to_s),
          "additionalProperties" => definition["additionalProperties"],
        }
      end

      def extract_tools(tools)
        defs = {}
        root = nil
        tools.each do |tool|
          next unless tool.is_a?(::Hash)

          name = tool["name"].to_s
          ROLE_FIELDS.each do |field|
            schema = tool[field]
            next unless schema.is_a?(::Hash)

            role = field == "inputSchema" ? "input" : "output"
            schema_defs = schema["$defs"].is_a?(::Hash) ? schema["$defs"] : {}
            schema_defs.each do |def_name, definition|
              defs["#{name}.#{role}.#{def_name}"] = normalize_definition(definition)
            end
          end
        end
        { "root" => root, "defs" => defs }
      end

      def odcs_document?(doc)
        doc["kind"] == "DataContract" || (doc.key?("schema") && doc.key?("apiVersion"))
      end

      def extract_odcs(doc)
        defs = {}
        Array(doc["schema"]).each do |entry|
          next unless entry.is_a?(::Hash)

          register_odcs_object(entry, entry["name"].to_s, defs)
        end
        { "root" => nil, "defs" => defs }
      end

      def register_odcs_object(entry, name, defs)
        properties = {}
        required = []
        Array(entry["properties"]).each do |prop|
          next unless prop.is_a?(::Hash)

          prop_name = prop["name"].to_s
          properties[prop_name] = odcs_property_schema(prop)
          required << prop_name if prop["required"] == true
          if prop["logicalType"] == "object" && prop["properties"].is_a?(::Array)
            register_odcs_object(prop, "#{name}.#{prop_name}", defs)
          end
          if prop["logicalType"] == "array" && prop["items"].is_a?(::Hash) &&
              prop.dig("items", "logicalType") == "object"
            register_odcs_object(prop["items"], "#{name}.#{prop_name}.item", defs)
          end
        end
        defs[name] = {
          "properties" => properties,
          "required" => required,
          "additionalProperties" => false,
        }
      end

      def odcs_property_schema(prop)
        schema = {}
        schema["type"] = case prop["logicalType"]
                         when "integer", "number" then prop["logicalType"]
                         when "boolean" then "boolean"
                         when "array" then "array"
                         when "object" then "object"
                         else "string"
                         end
        if prop["enum"].is_a?(::Array)
          schema["enum"] = prop["enum"].map { |entry| entry.is_a?(::Hash) ? entry["value"] : entry }
        end
        options = prop["logicalTypeOptions"]
        if options.is_a?(::Hash)
          schema["minimum"] = options["minimum"] if options.key?("minimum")
          schema["maximum"] = options["maximum"] if options.key?("maximum")
          schema["exclusiveMinimum"] = options["exclusiveMinimum"] if options.key?("exclusiveMinimum")
          schema["exclusiveMaximum"] = options["exclusiveMaximum"] if options.key?("exclusiveMaximum")
          schema["minLength"] = options["minLength"] if options.key?("minLength")
          schema["maxLength"] = options["maxLength"] if options.key?("maxLength")
          schema["pattern"] = options["pattern"] if options.key?("pattern")
          schema["minItems"] = options["minItems"] if options.key?("minItems")
          schema["maxItems"] = options["maxItems"] if options.key?("maxItems")
        end
        schema
      end

      def deep_stringify(value)
        case value
        when ::Hash
          value.each_with_object({}) { |(key, item), out| out[key.to_s] = deep_stringify(item) }
        when ::Array then value.map { |item| deep_stringify(item) }
        else value
        end
      end
    end
  end
end
