# frozen_string_literal: true

require "fileutils"
require "pathname"
require "set"
require "lutaml/model"

module Lutaml
  module Lml
    # Emits standalone Ruby model source files from an LML document (or
    # any input Lutaml::Lml.compile / Lutaml::Lml.load accepts). The
    # generated source re-creates the declaration surface the compiler
    # builds at runtime: the module namespace, declared xmlns classes,
    # class and enum definitions with their typed attributes and
    # options, derived fields, wire/XML/key-value mappings, and the
    # grammar block lenses.
    #
    # Layout (namespace "MyGem::Models", out_dir = "lib"):
    #
    #   lib/my_gem/models.rb             entry point (requires everything)
    #   lib/my_gem/models/_lutaml_base.rb        shells + xmlns classes
    #   lib/my_gem/models/_lutaml_grammars.rb    grammar lens bindings
    #   lib/my_gem/models/<model_name>.rb        one file per model
    #
    # Every model file requires the base first, so each file can be
    # required on its own; the base defines empty shells for every
    # model, which keeps forward and cyclic type references resolvable.
    class RubySourceGenerator
      TYPE_MAP = ModelCompiler::TYPE_MAP
      UNBOUNDED_TOKENS = ModelCompiler::UNBOUNDED_TOKENS
      CONSTANT_NAME = /\A[A-Z][A-Za-z0-9_]*\z/
      MODEL_NAME = /\A[A-Z]\w*(?:::[A-Z]\w*)*\z/
      NAMESPACE_PATH = /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/
      MEMBER_DESCRIPTION_NAMES = %w[description definition].freeze

      # A compiled attribute projection.
      AttributeSpec = Struct.new(:name, :raw_type, :type, :options, :xml_role,
                                 :render_nil, :immediate, keyword_init: true)
      EnumValueSpec = Struct.new(:name, :description, :payload, keyword_init: true)
      EnumSpec = Struct.new(:name, :value_defs, :payload_fields, keyword_init: true)
      ClassSpec = Struct.new(:name, :definition, :attributes, :derived_fields,
                             :render_nil_map, :def_obj, :xml_roles,
                             :xml_ops, :kv_blocks, :wire_blocks, keyword_init: true)
      NamespaceSpec = Struct.new(:constant, :uri, :prefix, keyword_init: true)
      GrammarSpec = Struct.new(:name, :source, :root, :put, keyword_init: true)

      # @param input [String, IO, Document, LoadedModel, Array, Pathname]
      # @param namespace [String, Module] target Ruby namespace
      # @return [Array<String>] absolute paths when out_dir is given,
      #   otherwise a Hash of relative path => source text
      def self.generate(input, namespace:, out_dir: nil)
        generator = new(input, namespace: namespace)
        generator.generate(out_dir: out_dir)
      end

      def initialize(input, namespace:)
        @input = input
        @namespace_path = normalize_namespace(namespace)
        @documents = extract_documents(input)
        @classes = {}
        @enums = {}
        @available = {}
        @forward = {}
        @class_defs = {}
        @serialization_entries = []
        @declared_namespaces = []
        @declared_namespace_constants = {}
        @inline_namespace_constants = {}
        @namespace_specs = {}
        @used_constants = Set.new
        @grammars = []
        plan!
      end

      # @param out_dir [String, nil] directory to write into; nil
      #   returns the source map without touching the filesystem
      # @return [Array<String>, Hash{String=>String}]
      def generate(out_dir: nil)
        sources = build_sources
        return sources if out_dir.nil?

        write_sources(sources, out_dir)
      end

      # The relative path => source text map without writing anything.
      def sources
        build_sources
      end

      private

      # ---- input normalization ----------------------------------------

      def extract_documents(input)
        case input
        when ::Lutaml::Lml::Document
          [input]
        when ::Lutaml::Lml::LoadedModel
          docs = input.documents
          raise ArgumentError, "the loaded model carries no source documents" if docs.nil? || docs.empty?

          docs
        else
          parse_input(input)
        end
      end

      def normalize_namespace(namespace)
        return [] if namespace.nil?

        name = namespace.is_a?(Module) ? namespace.name : namespace.to_s
        if name.nil? || name.empty? || !NAMESPACE_PATH.match?(name)
          raise ArgumentError, "namespace must be a named Module or constant path"
        end

        name.delete_prefix("::").split("::")
      end

      def parse_input(input)
        case input
        when Array
          input.map { |path| parse_file(path.to_s) }
        when ::Pathname
          parse_path(input.to_s)
        when ::String
          parse_string(input)
        else
          if input.respond_to?(:to_path)
            parse_path(input.to_path)
          else
            [Lutaml::Lml.parse_document(input)]
          end
        end
      end

      def parse_path(path)
        if File.directory?(path)
          files = Dir.glob("**/*.{lml,lutaml}", base: path)
            .map { |file| File.join(path, file) }
          files.map { |file| parse_file(file) }
        else
          [parse_file(path)]
        end
      end

      def parse_string(string)
        return [Lutaml::Lml.parse_document(string)] if string.include?("\0")

        single_line = !string.match?(/[\r\n]/)
        if single_line && File.directory?(string)
          parse_path(string)
        elsif single_line && File.file?(string)
          [parse_file(string)]
        elsif string.match?(/[\r\n{]/)
          [Lutaml::Lml.parse_document(string)]
        elsif string.end_with?(".lml", ".lutaml")
          [parse_file(string)]
        else
          [Lutaml::Lml.parse_document(string)]
        end
      end

      def parse_file(path)
        unless %w[.lml .lutaml].include?(File.extname(path))
          raise ArgumentError, "Expected an .lml or .lutaml file: #{path}"
        end

        File.open(path) { |io| Lutaml::Lml.parse_document(io) }
      end

      # ---- planning: mirror ModelCompiler -----------------------------

      def plan!
        @declared_namespaces = @documents.flat_map { |doc| Array(doc.namespaces) }
        collect_standalone_mappings
        compile_definitions
        resolve_forward_references
        assign_namespace_constants
        build_mappings
        plan_grammars
      end

      def collect_standalone_mappings
        @documents.each do |doc|
          Array(doc.serialization_mappings).each do |mapping|
            @serialization_entries << [mapping, mapping.target]
          end
        end
      end

      def compile_definitions
        @documents.each do |doc|
          Array(doc.classes).each { |klass_def| compile_class_spec(klass_def) }
          hoist_serialization_mappings(doc)
          Array(doc.enums).each { |enum_def| compile_enum_spec(enum_def) }
          Array(doc.data_types).each { |data_type| compile_class_spec(data_type) }
        end
      end

      def hoist_serialization_mappings(doc)
        (Array(doc.classes) + Array(doc.data_types)).each do |klass_def|
          Array(klass_def.serialization_mappings).each do |mapping|
            @serialization_entries << [mapping, klass_def.name.to_s]
          end
        end
      end

      def compile_enum_spec(enum_def)
        name = enum_def.name.to_s
        expand_from_table(enum_def)
        values = extract_enum_values(enum_def)
        payload_fields = Array(enum_def.member_fields).map { |f| f.name.to_s }
        @enums[name] = EnumSpec.new(name: name, value_defs: values,
                                    payload_fields: payload_fields)
        @available[name] = [:enum, name]
      end

      def expand_from_table(enum_def)
        return unless enum_def.from_table_name

        rows = artifact_table_rows(enum_def)
        known = Array(enum_def.member_fields).map { |f| f.name.to_s }
        rows.each do |row|
          row = row.transform_keys(&:to_s)
          member_name = row.fetch("name")
          unknown = row.keys - known - ["name"]
          if unknown.any?
            raise ArgumentError,
                  "enum #{enum_def.name}: table row #{member_name.inspect} has " \
                  "undeclared fields #{unknown.inspect} (declared: #{known.inspect})"
          end
          payload = row.slice(*known).compact
          enum_def.attributes << ::Lutaml::Lml::TopElementAttribute.new(
            name: member_name,
            properties: payload.map do |field, value|
              ::Lutaml::Lml::TopElementAttribute.new(name: field, value: value)
            end,
          )
        end
      end

      def artifact_table_rows(enum_def)
        reference = enum_def.from_table_artifact.to_s
        path = File.exist?(reference) ? reference : nil
        unless path
          raise ArgumentError,
                "enum #{enum_def.name}: from_table artifact #{enum_def.from_table_artifact.inspect} not found"
        end

        envelope = Lutaml::Model::Config.adapter_for(:json).parse(File.read(path))
        table = envelope["tables"].to_h[enum_def.from_table_name]
        unless table
          raise ArgumentError,
                "enum #{enum_def.name}: table #{enum_def.from_table_name.inspect} " \
                "not found in artifact #{enum_def.from_table_artifact.inspect}"
        end

        table["rows"].to_a
      end

      def extract_enum_values(enum_def)
        member_fields = Array(enum_def.member_fields).map { |f| f.name.to_s }
        enum_def.attributes.map do |attr|
          description = member_description(attr)
          payload = extract_member_payload(attr)
          validate_member_payload(enum_def, attr, payload, member_fields)
          EnumValueSpec.new(name: attr.name.to_s, description: description,
                            payload: payload)
        end
      end

      def member_description(attr)
        nested = Array(attr.attributes).find do |entry|
          MEMBER_DESCRIPTION_NAMES.include?(entry.name.to_s)
        end
        text = nested&.type || nested&.definition || nested&.value
        text = text.value if text.respond_to?(:value) && !text.is_a?(String)
        text.is_a?(Hash) && text.key?(:string) ? text[:string] : text
      end

      def extract_member_payload(attr)
        Array(attr.properties).to_h { |prop| [prop.name.to_s, prop.value&.to_s] }
      end

      def validate_member_payload(enum_def, attr, payload, known)
        unknown = payload.keys - known
        return unless unknown.any?

        raise ArgumentError,
              "enum #{enum_def.name}: member #{attr.name} has undeclared " \
              "payload fields #{unknown.inspect} (declared: #{known.inspect})"
      end

      def compile_class_spec(def_obj)
        name = def_obj.name.to_s
        @class_defs[name] = def_obj
        built = Array(def_obj.attributes).map { |attr| build_attribute_spec(def_obj, attr) }
        immediate, deferred = built.partition(&:immediate)
        derived = Array(def_obj.derived_fields).map { |field| build_derived_attribute(field) }
        render_nil_map = Array(def_obj.attributes).to_h do |attr|
          [attr.name.to_sym, declared_render_nil(attr)]
        end.compact
        spec = ClassSpec.new(
          name: name,
          definition: def_obj.definition,
          attributes: immediate + derived,
          derived_fields: Array(def_obj.derived_fields).map { |f| f.name.to_sym },
          render_nil_map: render_nil_map,
          def_obj: def_obj,
          xml_roles: xml_roles_of(def_obj),
        )
        @classes[name] = spec
        @available[name] = [:model, name]
        @forward[name] = deferred unless deferred.empty?
      end

      def build_derived_attribute(field)
        type = resolve_derived_type(field.type.to_s)
        AttributeSpec.new(name: field.name.to_sym, raw_type: field.type.to_s,
                          type: type, options: {}, immediate: true)
      end

      def resolve_derived_type(raw_type)
        meta = resolve_type_meta(raw_type)
        return meta unless [:unknown, %i[primitive string]].include?(meta)

        ["string", "String"].include?(raw_type) ? %i[primitive string] : unknown_type_meta
      end

      def unknown_type_meta
        %i[primitive string]
      end

      def build_attribute_spec(klass_def, attr)
        raw_type = resolve_values_type(klass_def, attr)
        type = resolve_type_meta(raw_type)
        immediate = TYPE_MAP.key?(raw_type) ||
          raw_type.start_with?("reference:(") ||
          @available.key?(raw_type)
        AttributeSpec.new(
          name: attr.name.to_sym,
          raw_type: raw_type,
          type: type,
          options: build_options(attr),
          xml_role: attr.xml_role,
          render_nil: declared_render_nil(attr),
          immediate: immediate,
        )
      end

      def resolve_values_type(klass_def, attr)
        return attr.type.to_s unless attr.value_set&.any?

        enum_name = anonymous_enum_name(klass_def.name, attr.name)
        members = attr.value_set.map do |value|
          ::Lutaml::Lml::TopElementAttribute.new(name: value.to_s)
        end
        compile_enum_spec(::Lutaml::Lml::Enum.new(name: enum_name, attributes: members))
        enum_name
      end

      def anonymous_enum_name(class_name, attr_name)
        base = class_name.to_s.split("::").last
        attr_part = attr_name.to_s.split("_").map(&:capitalize).join
        "#{base}#{attr_part}Values"
      end

      def resolve_type_meta(raw_type)
        return [:primitive, TYPE_MAP[raw_type]] if TYPE_MAP.key?(raw_type)
        return [:reference] if raw_type.start_with?("reference:(")
        return [:model, raw_type] if @available.key?(raw_type)

        :unknown
      end

      def build_options(attr)
        declared = declared_attribute_options(attr)
        options = {}
        desc = attr.definition || attr.keyword_definition
        options[:desc] = desc if desc
        card = attr.cardinality
        unless card
          options[:default] = declared[:default]
          return options
        end

        min = parse_cardinality_value(card.min)
        max = parse_cardinality_value(card.max)
        collection = (max && (max > 1 || max == Float::INFINITY)) ||
          (max.nil? && min && min > 1)
        if collection
          options[:collection] = true
        elsif min.zero?
          options[:default] = nil
        end
        options[:default] = declared[:default] if declared.key?(:default)
        options
      end

      def declared_attribute_options(attr)
        options = {}
        Array(attr.properties).each do |prop|
          next unless prop.name.to_s == "default"

          value = prop.value
          value = value[:string] if value.is_a?(Hash) && value.key?(:string)
          options[:default] = value&.to_s
        end
        options
      end

      def declared_render_nil(attr)
        prop = Array(attr.properties).find { |entry| entry.name.to_s == "render_nil" }
        prop ? prop.value.to_s == "true" : nil
      end

      def parse_cardinality_value(val)
        return nil if val.nil?
        return Float::INFINITY if UNBOUNDED_TOKENS.include?(val.to_s)
        return val.to_i if val.to_s.match?(/\A\d+\z/)

        message = "Unrecognized cardinality token: #{val.inspect}"
        raise ::Lutaml::Lml::ValidationError.new(
          message,
          diagnostic: ::Lutaml::Lml::Diagnostic.build("contract/LML-C04",
                                                     message: message),
        )
      end

      def xml_roles_of(def_obj)
        Array(def_obj&.attributes).each_with_object({}) do |attr, roles|
          roles[attr.name.to_sym] = attr.xml_role if attr.xml_role
        end
      end

      def resolve_forward_references
        @forward.each do |class_name, deferred|
          spec = @classes.fetch(class_name)
          deferred.each do |attr|
            meta = resolve_type_meta(attr.raw_type)
            meta = unknown_type_meta if meta == :unknown
            attr.type = meta
            spec.attributes << attr
          end
        end
      end

      # ---- mapping planning -------------------------------------------

      def serialization_format(format)
        %w[yaml json toml].include?(format.to_s) ? "key_value" : format.to_s
      end

      def mapping_entry_for(target, format)
        @serialization_entries.find do |(mapping, mapping_target)|
          mapping_target.to_s == target && serialization_format(mapping.format) == format
        end&.first
      end

      def assign_namespace_constants
        model_names = @classes.keys + @enums.keys
        model_names.each { |name| @used_constants.add(name.split("::").first) }
        @declared_namespaces.each_with_index do |decl, index|
          name = decl.name.to_s
          const = if CONSTANT_NAME.match?(name) && !@used_constants.include?(name)
                    @used_constants.add(name)
                    name
                  else
                    unique_constant("DeclaredNamespace#{index}")
                  end
          @declared_namespace_constants[name] = const
          @namespace_specs[const] = NamespaceSpec.new(
            constant: const, uri: decl.uri, prefix: decl.prefix.to_s,
          )
        end
      end

      def unique_constant(base)
        candidate = base
        index = 1
        while @used_constants.include?(candidate)
          index += 1
          candidate = "#{base}#{index}"
        end
        @used_constants.add(candidate)
        candidate
      end

      def namespace_constant_for(ref)
        return nil if ref.nil?

        declared = @declared_namespaces.find { |ns| ns.name.to_s == ref.to_s }
        raise ArgumentError, "unknown namespace '#{ref}'" unless declared

        @declared_namespace_constants.fetch(declared.name.to_s)
      end

      def inline_namespace_constant(def_obj)
        return nil unless def_obj.is_a?(UmlClass)

        decl = def_obj.xml_namespace
        return nil unless decl&.uri

        key = "#{decl.uri}|#{decl.prefix}"
        @inline_namespace_constants[key] ||= begin
          base = "#{def_obj.name.to_s.split('::').last}XmlNamespace"
          const = unique_constant(base)
          @namespace_specs[const] = NamespaceSpec.new(
            constant: const, uri: decl.uri, prefix: decl.prefix.to_s,
          )
          const
        end
      end

      def build_mappings
        @classes.each_value do |spec|
          spec.wire_blocks = build_wire_blocks(spec)
          spec.xml_ops = build_xml_ops(spec)
          spec.kv_blocks = build_kv_blocks(spec)
        end
      end

      def build_wire_blocks(spec)
        Array(spec.def_obj.wire_mappings).group_by(&:format).filter_map do |format, entries|
          next unless format && Lutaml::Model::FormatRegistry.registered?(format.to_sym)

          [format.to_sym, entries.map { |entry| [entry.wire, entry.to.to_sym] }]
        end
      end

      def build_xml_ops(spec)
        custom = mapping_entry_for(spec.name, "xml")
        return build_default_xml_ops(spec) unless custom

        check_namespace_ambiguity(custom)
        ops = []
        ops << [:element, custom.element_name] if custom.element_name
        if custom.namespace_ref
          ops << [:namespace, namespace_constant_for(custom.namespace_ref)]
        end
        ops << [:mixed_content] if custom.mixed_content
        rule_namespaces = custom.rules.select { |rule| rule.kind == "namespace" }
          .to_h { |rule| [rule.field, namespace_constant_for(rule.field)] }
        custom.rules.each do |rule|
          case rule.kind
          when "element"
            ops << [:map_element, rule.wire, rule.field.to_sym,
                    render_nil_flag?(spec, rule.field)]
          when "attribute"
            ops << [:map_attribute, rule.wire, rule.field.to_sym]
          when "content"
            ops << [:map_content, rule.field.to_sym,
                    render_nil_flag?(spec, rule.field)]
          when "namespace"
            ops << [:namespace, rule_namespaces[rule.field]]
          end
        end
        ops
      end

      def build_default_xml_ops(spec)
        ops = [[:element, spec.name]]
        inline = inline_namespace_constant(spec.def_obj)
        ops << [:namespace, inline] if inline
        spec.attributes.each do |attr|
          wire = attr.name.to_s
          ops << if spec.xml_roles[attr.name] == "attribute"
                   [:map_attribute, wire, attr.name]
                 elsif spec.render_nil_map[attr.name]
                   [:map_element, wire, attr.name, true]
                 else
                   [:map_element, wire, attr.name, false]
                 end
        end
        ops
      end

      def render_nil_flag?(spec, field)
        spec.render_nil_map[field.to_sym] ? true : false
      end

      def check_namespace_ambiguity(mapping)
        return unless mapping.format.to_s == "xml"
        return if mapping.namespace_ref || @declared_namespaces.length < 2

        raise ArgumentError,
              "mapping #{mapping.format} #{mapping.target}: ambiguous default " \
              "namespace — #{@declared_namespaces.length} namespaces in scope " \
              "(#{@declared_namespaces.map(&:name).join(', ')}); declare one with " \
              "'namespace <name>'"
      end

      def build_kv_blocks(spec)
        custom = mapping_entry_for(spec.name, "key_value")
        return build_custom_kv_blocks(custom) if custom
        return [] if spec.render_nil_map.empty?

        build_render_nil_kv_blocks(spec)
      end

      def build_custom_kv_blocks(mapping)
        ops = mapping.rules.filter_map do |rule|
          case rule.kind
          when "map" then [:map, rule.wire, rule.field.to_sym]
          when "key" then [:map_key, rule.field.to_sym]
          when "value"
            if rule.mode == "as_attribute"
              [:map_value, :as_attribute, rule.field.to_sym]
            else
              [:map_value, :to_instance, rule.field.to_sym]
            end
          end
        end
        format = mapping.format.to_s
        target = format == "key_value" ? :key_value : format.to_sym
        [[target, ops]]
      end

      def build_render_nil_kv_blocks(spec)
        attr_names = spec.attributes.map(&:name)
        %i[yaml json].map do |format|
          ops = attr_names.map do |name|
            if spec.render_nil_map.key?(name)
              [:map, name.to_s, name, spec.render_nil_map[name]]
            else
              [:map, name.to_s, name, nil]
            end
          end
          [format, ops]
        end
      end

      def plan_grammars
        @grammars = []
        @documents.each do |doc|
          Array(doc.grammars).each do |declaration|
            source = declaration.source.to_s
            if source.empty?
              raise ::Lutaml::Lml::ValidationError.new(
                "grammar '#{declaration.name}' declares no source " \
                "(inline rules arrive with lutaml/lutaml#1440)",
              )
            end

            base = doc.source_path ? File.dirname(doc.source_path) : Dir.pwd
            path = File.expand_path(source, base)
            resolved = File.exist?(path) ? path : source
            @grammars << GrammarSpec.new(
              name: declaration.name.to_s,
              source: resolved,
              root: declaration.root.to_s,
              put: declaration.put_templates,
            )
          end
        end
      end

      # ---- source rendering -------------------------------------------

      def snake_path(segments)
        segments.map { |segment| Lutaml::Model::Utils.snake_case(segment) }
      end

      def support_dir
        @support_dir ||= snake_path(@namespace_path)
      end

      def entry_rel
        @entry_rel ||= if support_dir.empty?
                         "models.rb"
                       else
                         "#{support_dir.join('/')}.rb"
                       end
      end

      def base_rel
        @base_rel ||= File.join(*(support_dir + ["_lutaml_base.rb"]))
      end

      def grammars_rel
        @grammars_rel ||= File.join(*(support_dir + ["_lutaml_grammars.rb"]))
      end

      def model_rel(name)
        parts = snake_path(name.split("::"))
        "#{File.join(*(support_dir + parts))}.rb"
      end

      def all_model_names
        (@classes.keys + @enums.keys).uniq.sort
      end

      def build_sources
        files = {}
        files[entry_rel] = render_entry
        files[base_rel] = render_base
        all_model_names.each do |name|
          files[model_rel(name)] = if @enums.key?(name)
                                     render_enum_body(name)
                                   else
                                     render_class_body(name)
                                   end
        end
        files[grammars_rel] = render_grammars unless @grammars.empty?
        files
      end

      def write_sources(sources, out_dir)
        FileUtils.mkdir_p(out_dir)
        sources.sort.map do |relative, content|
          path = File.join(out_dir, relative)
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, content)
          File.expand_path(path)
        end
      end

      def relative_require(from_rel, target_rel)
        from_dir = Pathname.new(File.dirname(from_rel))
        relative = Pathname.new(target_rel).relative_path_from(from_dir).to_s
        relative.delete_suffix(".rb")
      end

      def render_entry
        required = [base_rel]
        required.concat(all_model_names.map { |name| model_rel(name) })
        required << grammars_rel unless @grammars.empty?
        lines = ["# frozen_string_literal: true", ""]
        required.each do |target|
          lines << %(require_relative "#{relative_require(entry_rel, target)}")
        end
        "#{lines.join("\n")}\n"
      end

      def render_base
        lines = ["# frozen_string_literal: true", ""]
        lines << 'require "lutaml/model"'
        lines << 'require "lutaml/xml"'
        lines << 'require "lutaml/lml"' if uses_reference_types?
        lines << ""
        body = []
        @namespace_specs.values.sort_by(&:constant).each do |ns|
          body << "class #{ns.constant} < Lutaml::Xml::Namespace"
          body << %(  uri #{ruby_literal(ns.uri)})
          body << %(  prefix_default #{ruby_literal(ns.prefix)})
          body << "end"
        end
        body << "" unless body.empty?
        all_model_names.each do |name|
          body.concat(render_shell(name))
        end
        lines.concat(wrap_namespace(body))
        "#{lines.join("\n")}\n"
      end

      def render_shell(name)
        parts = name.split("::")
        leaf = parts.pop
        decl = ["class #{leaf} < Lutaml::Model::Serializable", "end"]
        parts.reverse_each { |part| decl = ["module #{part}", *indent(decl), "end"] }
        decl << ""
      end

      def render_class_body(name)
        spec = @classes.fetch(name)
        lines = ["# frozen_string_literal: true", ""]
        lines << %(require_relative "#{relative_require(model_rel(name), base_rel)}")
        lines << ""
        body = []
        body << %(desc #{ruby_literal(spec.definition)}) if spec.definition
        spec.attributes.each { |attr| body << render_attribute(attr) }
        unless spec.derived_fields.empty?
          body << ""
          body << "def self.derived_fields"
          body << "  #{ruby_literal(spec.derived_fields)}"
          body << "end"
        end
        spec.wire_blocks.each do |format, entries|
          body << ""
          body.concat(render_wire_block(format, entries))
        end
        body << ""
        body.concat(render_xml_block(spec.xml_ops))
        spec.kv_blocks.each do |format, ops|
          body << ""
          body.concat(render_kv_block(format, ops))
        end
        lines.concat(wrap_model(name, body))
        "#{lines.join("\n")}\n"
      end

      def render_attribute(attr)
        parts = ["attribute #{ruby_literal(attr.name)}, #{render_type(attr.type)}"]
        attr.options.each do |key, value|
          parts << "#{key}: #{ruby_literal(value)}"
        end
        parts.join(", ")
      end

      def render_type(type)
        case type
        when Array
          case type[0]
          when :primitive then type[1].inspect
          when :model then type[1]
          when :reference then "Lutaml::Lml::Types::Reference"
          else "Lutaml::Lml::Types::Unknown"
          end
        else
          type.inspect
        end
      end

      def render_enum_body(name)
        spec = @enums.fetch(name)
        lines = ["# frozen_string_literal: true", ""]
        lines << %(require_relative "#{relative_require(model_rel(name), base_rel)}")
        lines << ""
        body = []
        body << "EnumMember = Struct.new(:name, :description, :payload)"
        value_names = spec.value_defs.map(&:name)
        default = value_names.first
        value_options = ["attribute :value, :string",
                         "values: #{ruby_literal(value_names)}"]
        value_options << "default: #{ruby_literal(default)}" unless default.nil?
        body << value_options.join(", ")
        body << "attribute :description, :string"
        spec.payload_fields.each do |field|
          body << "attribute #{ruby_literal(field.to_sym)}, :string"
        end
        body << ""
        body << "def to_s"
        body << "  value"
        body << "end"
        body << ""
        body << "def self.values"
        body << "  @values ||= ["
        spec.value_defs.each do |value|
          body << "    EnumMember.new(#{ruby_literal(value.name)}, " \
                  "#{ruby_literal(value.description)}, #{ruby_literal(value.payload)}),"
        end
        body << "  ]"
        body << "end"
        spec.value_defs.each do |value|
          accessor = value.name.gsub(/[^a-zA-Z0-9_]/, "_")
          args = { value: value.name, description: value.description }.merge(value.payload)
          body << ""
          body << "Lutaml::Context.define_shareable_singleton_method("
          body << "  self, #{ruby_literal(accessor)}"
          body << ") do"
          body << "  new(#{ruby_literal(args)})"
          body << "end"
        end
        lines.concat(wrap_model(name, body))
        "#{lines.join("\n")}\n"
      end

      def render_wire_block(format, entries)
        method = format.to_s == "key_value" ? "key_value" : format.to_s
        lines = ["#{method} do |m|"]
        entries.each do |wire, to|
          lines << "  m.map #{ruby_literal(wire)}, to: #{ruby_literal(to)}"
        end
        lines << "end"
        lines
      end

      def render_xml_block(ops)
        lines = ["xml do |m|"]
        ops.each do |op|
          case op[0]
          when :element
            lines << "  m.element #{ruby_literal(op[1])}"
          when :namespace
            lines << "  m.namespace #{op[1]}"
          when :mixed_content
            lines << "  m.mixed_content"
          when :map_element
            args = "#{ruby_literal(op[1])}, to: #{ruby_literal(op[2])}"
            args += ", render_nil: true" if op[3]
            lines << "  m.map_element #{args}"
          when :map_attribute
            lines << "  m.map_attribute #{ruby_literal(op[1])}, to: #{ruby_literal(op[2])}"
          when :map_content
            args = "to: #{ruby_literal(op[1])}"
            args += ", render_nil: true" if op[2]
            lines << "  m.map_content #{args}"
          end
        end
        lines << "end"
        lines
      end

      def render_kv_block(format, ops)
        lines = ["#{format} do |m|"]
        ops.each do |op|
          case op[0]
          when :map
            args = "#{ruby_literal(op[1])}, to: #{ruby_literal(op[2])}"
            args += ", render_nil: #{ruby_literal(op[3])}" unless op[3].nil?
            lines << "  m.map #{args}"
          when :map_key
            lines << "  m.map_key(to_instance: #{ruby_literal(op[1])})"
          when :map_value
            lines << "  m.map_value(#{op[1]}: #{ruby_literal(op[2])})"
          end
        end
        lines << "end"
        lines
      end

      def render_grammars
        lines = ["# frozen_string_literal: true", "", 'require "lutaml/lml"', ""]
        @grammars.each do |grammar|
          lines << "Lutaml::Lml::GrammarLens.bind("
          lines << "  #{ruby_literal(grammar.name.to_sym)},"
          lines << "  grammar: #{ruby_literal(grammar.source)},"
          lines << "  entry: #{ruby_literal(grammar.root)},"
          lines << "  put: #{ruby_literal(grammar.put)},"
          lines << ")"
        end
        "#{lines.join("\n")}\n"
      end

      def uses_reference_types?
        @classes.each_value.any? do |spec|
          spec.attributes.any? { |attr| attr.type == [:reference] }
        end
      end

      def wrap_model(name, body)
        parts = name.split("::")
        leaf = parts.pop
        lines = ["class #{leaf} < Lutaml::Model::Serializable", *indent(body), "end"]
        parts.reverse_each { |part| lines = ["module #{part}", *indent(lines), "end"] }
        wrap_namespace(lines)
      end

      def wrap_namespace(lines)
        @namespace_path.reverse_each do |segment|
          lines = ["module #{segment}", *indent(lines), "end"]
        end
        lines
      end

      def indent(lines, levels = 1)
        prefix = "  " * levels
        lines.map { |line| line.empty? ? "" : "#{prefix}#{line}" }
      end

      def ruby_literal(value)
        case value
        when nil then "nil"
        when true then "true"
        when false then "false"
        when String then value.inspect
        when Symbol then value.inspect
        when Array
          "[#{value.map { |item| ruby_literal(item) }.join(', ')}]"
        when Hash
          pairs = value.map do |key, item|
            "#{ruby_literal(key)} => #{ruby_literal(item)}"
          end
          "{#{pairs.join(', ')}}"
        else
          value.inspect
        end
      end
    end
  end
end
