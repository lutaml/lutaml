# frozen_string_literal: true

require "bigdecimal"

module Lutaml
  module Contract
    # JSON Schema 2020-12 export over LutaML declarations.
    #
    # The definition graph comes from the library's existing schema
    # generator (Lutaml::Model::Schema::Generator), so the wire shape of
    # every primitive and reference stays identical to
    # Lutaml::Model::Schema.to_json. The contract projection adds what the
    # serializer-shaped generator leaves to the runtime:
    #
    # * required attributes (declared +required: true+, LML cardinality
    #   lower bounds >= 1, and non-empty constraints matching the runtime's
    #   required check),
    # * nullability for optional attributes (the runtime accepts null for
    #   every non-required attribute),
    # * enum membership that accepts null for optional enums,
    # * choice lower/upper bounds (flat groups; nested groups are refused),
    # * profile closure (strict: additionalProperties false; permissive:
    #   true) and portable exact numeric encodings.
    module JsonSchema
      DIALECT = "https://json-schema.org/draft/2020-12/schema"
      INTEGER_PATTERN = "^-?(?:0|[1-9][0-9]*)$"
      NUMBER_PATTERN = "^-?\\d+\\.\\d+(?:e-?\\d+)?$"
      NATIVE_DECIMAL_PATTERN = "^-?\\d+\\.\\d+(?:e[+-]?\\d+)?$"
      PORTABLE_DECIMAL_PATTERN = "^-?\\d+\\.\\d+$"
      MAX_CHOICE_SUBSETS = 256
      ANNOTATION_KEYS = %w[description title].freeze
      POLYMORPHIC_SIBLING_KEYS = %w[oneOf type].freeze

      module_function

      # @return [Hash] JSON Schema 2020-12 document with string keys
      def export(roots, profile: :permissive, encoding: :ruby_native,
                 id: nil, title: nil, description: nil, root: nil,
                 register: nil)
        classes = Source.roots(roots, root: root)
        prof = Profile.fetch(profile, encoding)
        identity = Identity.build(classes, profile: prof, register: register)
        build(classes, profile: prof, identity: identity, id: id, title: title,
                       description: description, register: register)
      end

      # Build the schema Hash for already-resolved root classes.
      def build(classes, profile:, identity: nil, id: nil, title: nil,
                description: nil, register: nil)
        classes = Array(classes)
        definitions = definitions_for(classes, profile: profile, register: register)
        schema = {
          "$schema" => DIALECT,
          "$id" => id,
          "title" => title,
          "description" => description,
        }.compact
        if classes.size == 1
          schema["$ref"] = "#/$defs/#{def_name(classes.first)}"
        end
        schema["$defs"] = definitions
        schema["x-lutaml-contract"] = identity.to_annotation if identity
        schema
      end

      # The transformed $defs graph for +classes+ at one profile. This is
      # the single declaration projection: the schema documents and the
      # model checksum both come from it.
      def definitions_for(classes, profile:, register: nil)
        classes = Array(classes)
        validate_roots!(classes)
        collection = Lutaml::Model::Schema::Generator::DefinitionsCollection
          .from_classes(classes)
        reject_procedural_defaults!(collection, register)
        definitions = Lutaml::Model::Schema::BaseSchema.generate_definitions(classes)
        class_by_name = collection.definitions.to_h do |definition|
          [definition.name, definition.type]
        end
        definitions.each_with_object({}) do |(name, definition), out|
          klass = class_by_name[name]
          out[name] = klass ? transform_definition(definition, klass, profile, register) : definition
        end
      end

      # The deterministic model checksum: SHA-256 over the RFC 8785
      # canonical declaration projection at the reference profile
      # (permissive, ruby-native-v1) with descriptions removed (LML v2
      # bundles carry no prose metadata, so a bundle-side recomputation
      # must produce the same value).
      def fingerprint(classes, register: nil)
        classes = Array(classes)
        definitions = definitions_for(
          classes, profile: Profile.fetch(:permissive, :ruby_native),
                   register: register
        )
        Canonical.digest(
          "format" => "lutaml-model-fingerprint-1",
          "roots" => classes.map(&:name).sort,
          "defs" => without_descriptions(definitions),
        )
      end

      def without_descriptions(node)
        case node
        when ::Hash
          node.each_with_object({}) do |(key, value), out|
            next if ANNOTATION_KEYS.include?(key)

            out[key] = without_descriptions(value)
          end
        when ::Array then node.map { |item| without_descriptions(item) }
        else node
        end
      end

      # Contract export never evaluates model code: a Proc default is
      # refused rather than called by the schema generator.
      def reject_procedural_defaults!(collection, register)
        collection.definitions.each do |definition|
          klass = definition.type
          ModelMeta.new(klass, register).attributes.each_value do |attr|
            next unless attr.default_kind == :proc
            next if attr.implicit_collection_default?

            raise UnsupportedError.new(
              :lambda_default,
              "attribute #{attr.name} on #{klass.name} has a Proc default; " \
              "contract export never evaluates model code",
            )
          end
        end
      end

      def validate_roots!(classes)
        if classes.empty?
          raise ArgumentError, "at least one model class is required"
        end

        nameless = classes.find { |klass| !klass.is_a?(::Class) || klass.name.nil? || klass.name.empty? }
        return unless nameless

        raise ArgumentError, "model roots must be named classes; got #{nameless.inspect}"
      end

      def def_name(klass)
        klass.name.gsub("::", "_")
      end

      def transform_definition(definition, klass, profile, register)
        entry = deep_copy(definition)
        meta = Lutaml::Contract::ModelMeta.new(klass, register)
        replace_choices!(entry, klass, meta)
        if entry["properties"].is_a?(::Hash)
          entry["properties"] = entry["properties"].each_with_object({}) do |(name, property), out|
            attr = meta.attribute_for(name)
            out[name] = attr ? transform_property(property, attr, meta, profile) : deep_copy(property)
          end
        end
        entry["required"] = meta.required_names if meta.required_names.any?
        entry["additionalProperties"] = !profile.strict?
        entry
      end

      def replace_choices!(entry, klass, meta)
        groups = klass.choice_attributes
        return if groups.empty?

        entry.delete("oneOf")
        entry.delete("allOf")
        constraints = groups.flat_map { |choice| choice_constraints(choice, meta) }
        entry["allOf"] = constraints unless constraints.empty?
      end

      def transform_property(property, attr, meta, profile)
        prop = deep_copy(property)
        normalize_collection_bounds!(prop)
        required = meta.required?(attr)
        if required
          make_required!(prop)
          apply_required_nonempty!(prop)
        else
          make_nullable!(prop)
        end
        apply_collection_bounds!(prop, meta.collection_bounds(attr))
        prop.delete("default") if meta.procedural_default?(attr)
        decimal_attr = decimal_attribute?(attr, meta.register)
        rewrite_decimal!(prop, profile) if decimal_attr
        kinds = numeric_kinds(attr, meta.register)
        portable_schema!(prop, kinds) if profile.portable? && kinds.any? && !decimal_attr
        prop
      end

      # A Decimal attribute is a BigDecimal on the wire: LutaML's native
      # JSON writes BigDecimal#to_s (an exponent string such as "0.25e1")
      # and the portable profile writes to_s("F") (a plain decimal
      # string). Neither is a JSON number, so both profiles describe a
      # string; only Float attributes stay JSON numbers in ruby-native-v1.
      def decimal_attribute?(attr, register)
        return false if attr.union?

        type = attr.type(register)
        type.is_a?(::Class) && type <= Lutaml::Model::Type::Decimal
      end

      def rewrite_decimal!(prop, profile)
        pattern = profile.portable? ? PORTABLE_DECIMAL_PATTERN : NATIVE_DECIMAL_PATTERN
        prop.replace(decimal_node(prop, pattern, profile))
      end

      def decimal_node(node, pattern, profile)
        return node unless node.is_a?(::Hash)

        original = node["type"]
        tokens = original.is_a?(::Array) ? original : [original]
        numeric = tokens.include?("number")
        out = {}
        node.each do |key, value|
          out[key] = case key
                     when "type" then decimal_type(value)
                     when "default"
                       numeric ? decimal_value(value, profile) : value
                     when "enum"
                       numeric && value.is_a?(::Array) ? value.map { |v| decimal_value(v, profile) } : value
                     when "items", "not", "additionalProperties"
                       value.is_a?(::Hash) ? decimal_node(value, pattern, profile) : value
                     when "anyOf", "oneOf", "allOf"
                       value.is_a?(::Array) ? value.map { |item| decimal_node(item, pattern, profile) } : value
                     else value
                     end
        end
        out["pattern"] = pattern if numeric && !out.key?("pattern")
        out
      end

      def decimal_type(type)
        case type
        when "number" then "string"
        when ::Array
          mapped = type.map { |token| token == "number" ? "string" : token }.uniq
          mapped.size == 1 ? mapped.first : mapped
        else type
        end
      end

      def decimal_value(value, profile)
        return value.map { |item| decimal_value(item, profile) } if value.is_a?(::Array)

        case value
        when ::BigDecimal then profile.portable? ? value.to_s("F") : value.to_s
        when ::Integer then value.to_s
        when ::Float
          profile.portable? ? ::Kernel::BigDecimal(value.to_s).to_s("F") : value.to_s
        else value
        end
      end

      # --- requiredness and nullability ---------------------------------

      def make_required!(prop)
        type = prop["type"]
        if type.is_a?(::Array)
          filtered = type.reject { |token| token == "null" }
          prop["type"] = filtered.size == 1 ? filtered.first : filtered
        end
        return unless prop["anyOf"].is_a?(::Array)

        prop["anyOf"] = prop["anyOf"].reject { |branch| branch == { "type" => "null" } }
      end

      # The runtime's required check treats nil and empty string, array
      # and hash as missing; the schema mirrors that for required
      # properties.
      def apply_required_nonempty!(prop)
        return if prop.key?("oneOf") || prop.key?("anyOf") || prop.key?("$ref")

        type = prop["type"]
        case type
        when "string"
          prop["minLength"] = [prop["minLength"].to_i, 1].max
        when "array"
          prop["minItems"] = [prop["minItems"].to_i, 1].max
        when "object"
          prop["minProperties"] = [prop["minProperties"].to_i, 1].max
        end
      end

      def make_nullable!(prop)
        if prop.key?("oneOf") && prop["type"].is_a?(::Array) &&
            prop["type"].include?("null")
          make_polymorphic_nullable!(prop)
        elsif prop.key?("$ref")
          make_ref_nullable!(prop)
        else
          widen_type_with_null!(prop)
          add_enum_null!(prop)
        end
      end

      def make_polymorphic_nullable!(prop)
        siblings = prop.except(*POLYMORPHIC_SIBLING_KEYS)
        base = prop["type"].reject { |token| token == "null" }
        inner = {
          "type" => base.size == 1 ? base.first : base,
          "oneOf" => prop["oneOf"],
        }
        prop.replace(siblings.merge("anyOf" => [{ "type" => "null" }, inner]))
      end

      def make_ref_nullable!(prop)
        ref = prop["$ref"]
        siblings = prop.except("$ref")
        prop.replace(siblings.merge("anyOf" => [{ "type" => "null" }, { "$ref" => ref }]))
      end

      def widen_type_with_null!(prop)
        type = prop["type"]
        if type.is_a?(::String)
          prop["type"] = [type, "null"]
        elsif type.is_a?(::Array) && !type.include?("null")
          prop["type"] = type + ["null"]
        end
      end

      def add_enum_null!(prop)
        return unless prop["enum"].is_a?(::Array) && !prop["enum"].include?(nil)

        prop["enum"] = prop["enum"] + [nil]
      end

      # The base generator expresses a Ruby Range collection as
      # minItems/maxItems; a materialized bundle restores the same Range
      # (0..Float::INFINITY for an unbounded collection) while a source
      # class using collection: true carries no Range. Normalizing default
      # zeros and non-finite maxima makes both forms produce the same
      # declaration projection (and keeps the schema JSON-serializable).
      def normalize_collection_bounds!(prop)
        prop.delete("minItems") if prop["minItems"].is_a?(::Integer) && prop["minItems"].zero?
        if prop.key?("maxItems")
          value = prop["maxItems"]
          prop.delete("maxItems") unless value.is_a?(::Numeric) && value.finite?
        end
        prop.delete("minItems") if prop["minItems"].is_a?(::Float) && !prop["minItems"].finite?
      end

      def apply_collection_bounds!(prop, bounds)
        return unless bounds

        min, max = bounds
        types = prop["type"].is_a?(::Array) ? prop["type"] : [prop["type"]]
        return unless types.include?("array")

        if min && min >= 1
          prop["minItems"] = [prop["minItems"].to_i, min].max
        end
        if max.is_a?(::Numeric) && max.finite?
          prop["maxItems"] = max.to_i
        end
      end

      # --- choice bounds -------------------------------------------------

      def choice_constraints(choice, meta)
        leaves = choice.attributes
        if leaves.any?(Lutaml::Model::Choice)
          raise UnsupportedError.new(
            :nested_choice_schema,
            "choice group on #{meta.klass.name} contains a nested choice; " \
            "flatten it to declare its bounds in JSON Schema",
          )
        end

        names = leaves.map { |leaf| meta.schema_name(leaf) }
        min = choice.min.to_i
        min = 0 if choice_empty_waived?(leaves)
        max = choice.max
        constraints = []
        at_most_constraints(constraints, names, max)
        at_least_constraints(constraints, names, min, meta)
        constraints
      end

      def choice_empty_waived?(leaves)
        leaves.any? do |leaf|
          leaf.collection? && leaf.resolved_collection.is_a?(::Range) &&
            leaf.resolved_collection.begin.zero?
        end
      end

      def at_most_constraints(constraints, names, max)
        return unless max.is_a?(::Numeric) && max < names.size

        names.combination(max.to_i + 1).each do |subset|
          constraints << {
            "not" => { "allOf" => subset.map { |name| present_schema(name) } },
          }
        end
      end

      def at_least_constraints(constraints, names, min, meta)
        if min > names.size
          constraints << { "not" => {} }
        elsif min >= 2
          subsets = names.combination(min).to_a
          if subsets.size > MAX_CHOICE_SUBSETS
            raise UnsupportedError.new(
              :choice_arity,
              "choice group on #{meta.klass.name} has #{names.size} members; " \
              "lower bound #{min} exceeds the expressible subset count",
            )
          end
          constraints << {
            "anyOf" => subsets.map do |subset|
              { "allOf" => subset.map { |name| present_schema(name) } }
            end,
          }
        elsif min == 1
          constraints << { "anyOf" => names.map { |name| present_schema(name) } }
        end
      end

      # A member counts toward a choice when the runtime sees it as
      # present: the key exists and the value is neither null nor empty.
      def present_schema(name)
        {
          "required" => [name],
          "properties" => {
            name => {
              "not" => {
                "anyOf" => [
                  { "type" => "null" },
                  { "type" => "string", "maxLength" => 0 },
                  { "type" => "array", "maxItems" => 0 },
                  { "type" => "object", "maxProperties" => 0 },
                ],
              },
            },
          },
        }
      end

      # --- portable exact numeric encodings -----------------------------

      def numeric_kinds(attr, register)
        if attr.union?
          attr.union_member_types.flat_map { |member| type_kinds(member) }.uniq
        else
          type_kinds(attr.type(register))
        end
      end

      def type_kinds(type)
        return [] unless type.is_a?(::Class)

        if type <= Lutaml::Model::Type::Integer
          ["integer"]
        elsif type <= Lutaml::Model::Type::Float ||
            type <= Lutaml::Model::Type::Decimal
          ["number"]
        else
          []
        end
      end

      def portable_schema!(prop, kinds)
        prop.replace(portable_node(prop, kinds))
      end

      def portable_node(node, kinds)
        return node unless node.is_a?(::Hash)

        original_type = node["type"]
        tokens = original_type.is_a?(::Array) ? original_type : [original_type]
        convertible = convertible_tokens(original_type, kinds)
        # A collection's default is an array of the element type; its
        # values follow the element kind even though the schema type is
        # "array".
        value_kinds = convertible.empty? && tokens.include?("array") ? kinds : convertible
        out = {}
        node.each do |key, value|
          out[key] = portable_entry(key, value, kinds, value_kinds)
        end
        pattern = portable_pattern(convertible)
        if pattern && !out.key?("pattern") &&
            !(original_type.is_a?(::Array) ? original_type : [original_type]).include?("string")
          out["pattern"] = pattern
        end
        out
      end

      def portable_entry(key, value, kinds, value_kinds)
        case key
        when "type" then portable_type(value, kinds)
        when "properties", "patternProperties"
          value.is_a?(::Hash) ? value.transform_values { |item| portable_node(item, kinds) } : value
        when "items", "not", "additionalProperties"
          value.is_a?(::Hash) ? portable_node(value, kinds) : value
        when "anyOf", "oneOf", "allOf"
          value.is_a?(::Array) ? value.map { |item| portable_node(item, kinds) } : value
        when "default"
          value_kinds.empty? ? value : portable_value(value, value_kinds)
        when "enum"
          if value_kinds.empty? || !value.is_a?(::Array)
            value
          else
            value.map { |item| portable_value(item, value_kinds) }
          end
        else
          value
        end
      end

      def convertible_tokens(type, kinds)
        tokens = type.is_a?(::Array) ? type : [type]
        tokens & kinds
      end

      def portable_type(type, kinds)
        case type
        when ::String
          kinds.include?(type) ? "string" : type
        when ::Array
          mapped = type.map { |token| kinds.include?(token) ? "string" : token }.uniq
          mapped.size == 1 ? mapped.first : mapped
        else
          type
        end
      end

      def portable_pattern(convertible)
        return nil if convertible.empty?

        integer = convertible.include?("integer")
        number = convertible.include?("number")
        return INTEGER_PATTERN if integer && !number
        return NUMBER_PATTERN if number && !integer

        nil
      end

      def portable_value(value, convertible)
        return value.map { |item| portable_value(item, convertible) } if value.is_a?(::Array)

        case value
        when ::Integer
          integer_spelling(value, convertible)
        when ::Float
          convertible.include?("number") ? float_spelling(value) : value
        when ::BigDecimal
          convertible.include?("number") ? value.to_s("F") : value
        else
          value
        end
      end

      def integer_spelling(value, convertible)
        return value unless convertible.include?("integer") || convertible.include?("number")

        value.to_s
      end

      def float_spelling(value)
        Lutaml::Model::Lml::DocumentValidator.float_wire(value)
      rescue ArgumentError
        raise UnsupportedError.new(:non_finite_default,
                                   "float default #{value} has no portable JSON spelling")
      end

      # --- helpers -------------------------------------------------------

      def deep_copy(node)
        case node
        when ::Hash then node.each_with_object({}) { |(k, v), out| out[k] = deep_copy(v) }
        when ::Array then node.map { |item| deep_copy(item) }
        when ::String then node.dup
        else node
        end
      end
    end
  end
end
