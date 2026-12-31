# frozen_string_literal: true

require "lutaml/lml/model_compiler/hydration"
require "lutaml/lml/model_compiler/validation"
require "lutaml/lml/model_compiler/enums"
require "lutaml/lml/model_compiler/serialization_mappings"
require "lutaml/lml/model_compiler/string_formats"

module Lutaml
  module Lml
    # Compiles LML model definitions into anonymous
    # Lutaml::Model::Serializable subclasses, hydrates instance data
    # against them, and applies declared serialization mappings. The
    # concern modules (Hydration, Validation, Enums,
    # SerializationMappings, StringFormats) share this class's state.
    class ModelCompiler
      autoload :Hydration, "lutaml/lml/model_compiler/hydration"
      autoload :Validation, "lutaml/lml/model_compiler/validation"
      autoload :Enums, "lutaml/lml/model_compiler/enums"
      autoload :SerializationMappings, "lutaml/lml/model_compiler/serialization_mappings"
      autoload :StringFormats, "lutaml/lml/model_compiler/string_formats"

      class ValidationError < ::Lutaml::Lml::Error; end

      # The default generated namespace nests under Lutaml::Lml so
      # compiled constants never collide with top-level constants.
      DEFAULT_NAMESPACE = "Lutaml::Lml::Generated"
      DEFAULT_NAMESPACE_LOCK = Mutex.new
      private_constant :DEFAULT_NAMESPACE_LOCK

      TYPE_MAP = {
        "String" => :string,
        "string" => :string,
        "Integer" => :integer,
        "integer" => :integer,
        "Boolean" => :boolean,
        "boolean" => :boolean,
        "Float" => :float,
        "float" => :float,
        "Date" => :date,
        "date_time" => :date_time,
        "DateTime" => :date_time,
        "Time" => :time,
        "Uri" => :string,
      }.freeze

      # Tokens that denote unbounded cardinality in LML attribute
      # declarations. Anything else must parse as an Integer.
      UNBOUNDED_TOKENS = %w[* n N unbounded].freeze

      include Hydration
      include Validation
      include Enums
      include SerializationMappings
      include StringFormats

      # Warnings for attribute types still undefined after the entire model
      # set has been compiled. Such attributes retain the :string fallback.
      attr_reader :diagnostics

      # The parsed documents of the most recent compile/load, retained for
      # source generation.
      attr_reader :documents

      def initialize(namespace: nil, artifact_paths: {}, default_artifact: nil)
        @namespace = namespace
        @artifact_paths = artifact_paths
        @default_artifact = default_artifact
        @compiled = {}
        @forward_refs = {}
        @enum_names = Set.new
        @enum_classes = {}
        @declared_namespaces = []
        @serialization_mappings = []
        @namespace_classes = {}
        @class_defs = {}
        @diagnostics = []
      end

      def compile(input)
        return compile_files(input, multi_file: true) if input.is_a?(Array)

        if directory_input?(input)
          files = Dir.glob("**/*.{lml,lutaml}", base: input).map { |file| File.join(input, file) }
          return compile_files(files, multi_file: true)
        end

        doc = Lutaml::Lml.parse_document(input)
        compile_document(doc)
        @compiled
      end

      def load(path)
        files = File.directory?(path) ? Dir.glob(File.join(path, "*.{lml,lutaml}")) : [path]
        compile_files(files)
      end

      def hydrate(input)
        doc = input.is_a?(Document) ? input : Lutaml::Lml.parse_document(input)
        compile_document(doc) unless @compiled.any?
        return {} unless doc.instance

        hydrate_instance(doc.instance)
      rescue Lutaml::Lml::Error
        raise
      rescue StandardError => e
        raise ::Lutaml::Lml::HydrationError.new(
          "hydration failed: #{e.message}",
          diagnostic: Diagnostic.build(
            "hydration/LML-H01",
            message: e.message,
            file: input.is_a?(Document) ? input.source_path : nil,
          ),
        )
      end

      def compiled_classes
        @compiled
      end

      # Validate an instances document against compiled models.
      #
      # Accepts the instances input as a String, IO, StringIO, or a
      # pre-parsed Document. If +compiled:+ is supplied, that registry is
      # used; otherwise models are compiled from the same input (which
      # must therefore contain a models section).
      #
      # Returns an array of validation error strings (empty if all pass).
      def validate(input, compiled: nil)
        doc = input.is_a?(Document) ? input : Lutaml::Lml.parse_document(input)
        if compiled
          @compiled = compiled
        else
          compile_document(doc)
        end

        errors = []
        validate_instance(doc.instance, errors) if doc.instance
        errors
      end

      private

      def directory_input?(input)
        # Strings can hold source text, including bytes forbidden in paths.
        return false if input.is_a?(String) && input.include?("\0")

        (input.is_a?(String) || input.respond_to?(:to_path)) && File.directory?(input)
      end

      def compile_files(files, multi_file: false)
        extensions = %w[.lml .lutaml]
        documents = files.map do |file|
          unless extensions.include?(File.extname(file))
            raise ArgumentError, "Expected an .lml or .lutaml file: #{file}"
          end

          File.open(file) { |input| Lutaml::Lml.parse_document(input) }
        end
        if multi_file && !documents.empty? && targets_default_namespace?
          DEFAULT_NAMESPACE_LOCK.synchronize { compile_in_default_namespace(documents) }
        else
          compile_documents(documents)
        end
        @compiled
      end

      def targets_default_namespace?
        return true if !@namespace || @namespace == DEFAULT_NAMESPACE

        Lml.const_defined?(:Generated, false) &&
          namespace_module.equal?(Lml.const_get(:Generated, false))
      end

      def compile_in_default_namespace(documents)
        original_namespace = @namespace
        @namespace ||= DEFAULT_NAMESPACE
        @generated_constants = []
        compile_documents(documents)
        complete = true
      ensure
        unless complete
          @generated_constants.each { |name| namespace_module.send(:remove_const, name) }
        end
        @generated_constants = @namespace_module = nil
        @namespace = original_namespace
      end

      def compile_document(doc)
        compile_documents([doc])
      end

      def compile_documents(documents)
        @documents = documents
        @declared_namespaces = documents.flat_map { |doc| Array(doc.namespaces) }
        @serialization_mappings = documents.flat_map { |doc| Array(doc.serialization_mappings) }
        export_declared_namespace_constants
        documents.each do |doc|
          doc.classes.each { |c| compile_class(c) }
          hoist_class_serialization_mappings(doc)
          doc.enums.each { |e| compile_enum(e) }
          doc.data_types.each { |dt| compile_data_type(dt) }
        end
        resolve_forward_references
        apply_xml_mappings
        apply_key_value_mappings
        documents.each do |doc|
          register_string_formats(doc)
          bind_grammar_lenses(doc)
        end
      end

      # Rung 6: a `grammar` block compiles into a bound lens — the
      # format the document declares becomes available on every
      # compiled class (lutaml/lutaml#1437).
      def bind_grammar_lenses(doc)
        Array(doc.grammars).each do |declaration|
          source = declaration.source.to_s
          if source.empty?
            raise ::Lutaml::Lml::ValidationError.new(
              "grammar '#{declaration.name}' declares no source " \
              "(inline rules arrive with lutaml/lutaml#1440)",
            )
          end

          GrammarLens.bind(
            declaration.name.to_s.to_sym,
            grammar: resolve_grammar_source(doc, source),
            entry: declaration.root.to_s,
            put: declaration.put_templates,
          )
        end
      end

      # A grammar source is relative to the declaring document.
      def resolve_grammar_source(doc, source)
        base = doc.source_path ? File.dirname(doc.source_path) : Dir.pwd
        path = File.expand_path(source, base)
        File.exist?(path) ? path : source
      end

      def resolve_forward_references
        @diagnostics.clear
        @forward_refs.each do |class_name, deferred_attrs|
          klass = @compiled[class_name]
          next unless klass

          deferred_attrs.each do |attr_name, raw_type, _type, options|
            resolved = resolve_type(raw_type)
            if resolved == :string
              @diagnostics << "Undefined type #{raw_type.inspect} for " \
                              "#{class_name}.#{attr_name}; using :string"
            end
            klass.attribute attr_name, resolved, **options
          end
        end
      end

      # Pure-LML gems reach the generated namespace classes as constants
      # on the compile namespace (lutaml/lutaml#1616): a declaration
      #   namespace Namespace { uri "…" prefix "ali" }
      # compiled with namespace: Ali exposes Ali::Namespace.
      def export_declared_namespace_constants
        return unless @namespace

        @declared_namespaces.each do |declared|
          name = declared.name.to_s
          next unless name.match?(/\A[A-Z][A-Za-z0-9_]*\z/)
          next if namespace_module.const_defined?(name, false)

          namespace_module.const_set(
            name,
            build_namespace_class(name, declared.uri, declared.prefix.to_s),
          )
        end
      end

      def compile_class(klass_def)
        name = klass_def.name.to_s
        @class_defs[name] = klass_def
        compiled_klass = build_compiled_class(klass_def)
        apply_declared_mappings(compiled_klass, klass_def)
        declare_derived_fields(compiled_klass, klass_def)
        register(name, compiled_klass)
      end

      alias compile_data_type compile_class
      def build_compiled_class(def_obj)
        all_attrs = build_attributes(def_obj)
        immediate, deferred = all_attrs.partition do |(_, raw_type, type, _)|
          type != :string || TYPE_MAP.key?(raw_type) || raw_type.start_with?("reference:(")
        end

        compiled_klass = Class.new(Lutaml::Model::Serializable) do
          desc def_obj.definition if def_obj.definition
          immediate.each do |attr_name, _raw, type, options|
            attribute attr_name, type, options
          end
        end
        render_nil_map = Array(def_obj.attributes).to_h do |a|
          [a.name.to_sym, declared_render_nil(a)]
        end.compact
        cardinality_map = declared_cardinalities(def_obj)
        # Always defined ({} when nothing was declared) so the mapping
        # passes can read declared render_nil flags unconditionally.
        # lml_cardinality keeps the declared [min, max] bounds for schema
        # generation only; the attributes themselves stay unconstrained.
        # A Ruby subclass of a compiled class inherits its attributes, so
        # it reads the nearest compiled ancestor's bounds.
        compiled_klass.class_eval do
          @lml_render_nil = render_nil_map
          @lml_cardinality = cardinality_map

          class << self
            attr_reader :lml_render_nil

            def lml_cardinality
              @lml_cardinality || superclass.lml_cardinality
            end
          end
        end

        name = def_obj.name.to_s
        @forward_refs[name] = deferred unless deferred.empty?
        compiled_klass
      end

      def build_attributes(klass_def)
        Array(klass_def.attributes).map do |attr|
          attr_name = attr.name.to_sym
          raw_type = resolve_values_type(klass_def, attr)
          type = resolve_type(raw_type)
          options = build_options(attr)
          [attr_name, raw_type, type, options]
        end
      end

      def resolve_type(type_name)
        return TYPE_MAP[type_name] if TYPE_MAP.key?(type_name)
        return Types::Reference if type_name.start_with?("reference:(")
        return @compiled[type_name] if @compiled.key?(type_name)

        :string
      end

      def build_options(attr)
        declared = declared_attribute_options(attr)
        options = {}
        desc = attr.definition || attr.keyword_definition
        options[:desc] = desc if desc
        card = attr.cardinality
        unless card
          # LML attributes without an explicit cardinality are optional (0..1)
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
        # a declared default literal wins over the absent-marker
        options[:default] = declared[:default] if declared.key?(:default)
        options
      end

      # L7b: default <literal> and render_nil true|false ride the
      # keyword-attribute properties (bare name-value lines). Defaults
      # fire only on ABSENT input; render_nil mirrors lutaml.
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

      # render_nil is a lutaml MAPPING option, not an attribute
      # option: collect the declaration for the mapping passes
      def declared_render_nil(attr)
        prop = Array(attr.properties).find { |prop| prop.name.to_s == "render_nil" }
        prop ? prop.value.to_s == "true" : nil
      end

      # { attr_name => [min, max] } for attributes with an explicit
      # cardinality. A single bound ([n]) is n..n; a leading * ([*]) is 0..*.
      # max is Float::INFINITY when unbounded.
      def declared_cardinalities(def_obj)
        Array(def_obj.attributes).each_with_object({}) do |attr, map|
          card = attr.cardinality
          next unless card

          min = parse_cardinality_value(card.min)
          max = parse_cardinality_value(card.max) || min
          min = 0 if min == Float::INFINITY
          map[attr.name.to_sym] = [min, max]
        end
      end

      def parse_cardinality_value(val)
        return nil if val.nil?
        return Float::INFINITY if UNBOUNDED_TOKENS.include?(val.to_s)
        return val.to_i if val.to_s.match?(/\A\d+\z/)

        message = "Unrecognized cardinality token: #{val.inspect}"
        raise ::Lutaml::Lml::ValidationError.new(
          message,
          diagnostic: Diagnostic.build("contract/LML-C04", message: message),
        )
      end

      def declare_derived_fields(compiled_klass, def_obj)
        return unless def_obj.is_a?(UmlClass) || def_obj.is_a?(DataType)

        derived = Array(def_obj.derived_fields)
        return if derived.empty?

        compiled_klass.class_eval do
          @lml_derived_fields = derived.map { |f| f.name.to_sym }
          def self.derived_fields
            @lml_derived_fields
          end
        end
        derived.each do |field|
          compiled_klass.attribute field.name.to_sym, resolve_type(field.type.to_s)
        end
      end

      def artifact_path_for(reference)
        mapped = @artifact_paths && @artifact_paths[reference]
        return mapped if mapped && File.exist?(mapped.to_s)
        return reference if File.exist?(reference)

        nil
      end

      # Emit KV mappings carrying render_nil for classes without a custom
      # key_value block, keeping every sibling attribute mapped.
      def apply_render_nil_mappings(compiled_klass, render_nil_map)
        return if render_nil_map.empty?

        attr_names = compiled_klass.attributes.keys
        %i[yaml json].each do |fmt|
          compiled_klass.public_send(fmt) do |mapping|
            attr_names.each do |name|
              if render_nil_map.key?(name)
                mapping.map name.to_s, to: name, render_nil: render_nil_map[name]
              else
                mapping.map name.to_s, to: name
              end
            end
          end
        end
      end

      def register(name, klass)
        if @namespace
          register_constant(name, klass)
        else
          name_anonymous_class(klass, name)
        end
        @compiled[name] = klass
      end

      def register_constant(name, klass)
        target = namespace_module
        if @generated_constants && target.const_defined?(name, false)
          raise ArgumentError, "Cannot compile #{target}::#{name}: constant already exists"
        end

        target.const_set(name, klass)
        @generated_constants&.push(name)
      end

      # Without a target namespace the class stays anonymous, and
      # lutaml's schema generators need a class name for $defs/$ref.
      # Subclasses inherit singleton methods, so the override answers only
      # for the compiled class itself; a subclass keeps its own Module#name.
      # String-defined (no captured closure) so it stays callable from Ractors.
      def name_anonymous_class(klass, name)
        klass.singleton_class.class_eval(<<~RUBY, __FILE__, __LINE__ + 1) # rubocop:disable Style/DocumentDynamicEvalDefinition
          def name
            return super unless singleton_class.method_defined?(:name, false)

            #{name.inspect}
          end
        RUBY
      end

      def namespace_module
        return @namespace if @namespace.is_a?(Module)

        @namespace_module ||= begin
          chain = @namespace.to_s.split("::")
          chain.reduce(Object) do |parent, name|
            parent.const_get(name)
          rescue NameError
            parent.const_set(name, Module.new)
          end
        end
      end
    end
  end
end
