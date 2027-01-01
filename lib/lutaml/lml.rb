# frozen_string_literal: true

require "lutaml/model"

# Root namespace for the LutaML libraries.
module Lutaml
  class Error < StandardError; end

  # Lutaml::Formatter and Lutaml::Layout live in the Lutaml top namespace
  # (not Lutaml::Lml) but their files are part of this gem. Declare the
  # autoloads here so first reference loads them lazily.
  autoload :Formatter, "lutaml/lml/formatter"
  autoload :Layout, "lutaml/lml/layout"

  # LML — the LutaML Model Language: parses the text DSL into domain
  # documents, compiles model definitions into Serializable classes,
  # and renders diagrams. See the entry-point contract under .parse /
  # .parse_document below.
  module Lml
    # Base error for LML failures; carries an optional Diagnostic.
    class Error < Lutaml::Error
      # Structured record for the failure, when one could be built.
      attr_reader :diagnostic

      def initialize(message = nil, diagnostic: nil)
        @diagnostic = diagnostic
        super(message)
      end
    end

    class ParsingError < Error; end
    class ImportError < Error; end
    class HydrationError < Error; end

    # Compile source text, an IO, an array of .lml/.lutaml paths, or all
    # .lml/.lutaml files recursively in a directory into one class registry.
    def self.compile(input, namespace: nil)
      ModelCompiler.new(namespace: namespace).compile(input)
    end

    # Load inline LML, a single .lml/.lutaml file, the LML files in a
    # directory (not recursive), or an array of .lml/.lutaml paths.
    #
    # A path array compiles as one multi-file model: types resolve across
    # the files, classes register under Lutaml::Lml::Generated unless
    # +namespace:+ is given, and a class name defined twice raises
    # ArgumentError.
    def self.load(input, namespace: nil)
      compiler = ModelCompiler.new(namespace: namespace)
      classes = if input.is_a?(Array) ||
          (input.is_a?(String) && input.match?(/[\r\n{]/) &&
           (input.include?("\0") || !File.exist?(input)))
                  compiler.compile(input)
                else
                  compiler.load(input)
                end
      CompiledModel.new(classes, documents: compiler.documents)
    end

    # Emit Ruby model source files from an LML document, source text,
    # file, directory, path array, or loaded model.
    #
    #   Lutaml::Lml.generate_ruby(path, namespace: "MyGem::Models", out_dir: "lib")
    #
    # With +out_dir:+ returns the absolute paths of the written files;
    # without it returns a Hash of relative path => source text.
    def self.generate_ruby(input, namespace:, out_dir: nil)
      RubySourceGenerator.generate(input, namespace: namespace, out_dir: out_dir)
    end

    # Translate an XSD schema document into LML model source text.
    #
    #   lml = Lutaml::Lml.from_xsd(File.read("schema.xsd"))
    #   classes = Lutaml::Lml.compile(lml, namespace: "ImportedModels")
    #
    # Supported subset: elements with inline or named complexType,
    # sequences, cardinality, simple types, direct attributes and the
    # target namespace. Unsupported constructs are skipped (see
    # Lutaml::Lml::XsdImporter).
    def self.from_xsd(source, model_name: nil)
      XsdImporter.import(source, model_name: model_name)
    end

    # Translate a LinkML YAML schema into LML model source text.
    # Unsupported constructs are reported in the result's fidelity
    # report (see Lutaml::Lml::LinkMl.import for the Result API).
    def self.from_linkml(source, model_name: nil, strict: false)
      LinkMl.import(source, model_name: model_name, strict: strict).output
    end

    # Translate LML model declarations into a LinkML YAML schema.
    def self.to_linkml(source, name: nil, strict: false)
      LinkMl.export(source, name: name, strict: strict).output
    end

    # Translate Pydantic v2 Python model source or JSON Schema into LML
    # model source text.
    def self.from_pydantic(source, model_name: nil, strict: false)
      Pydantic.import(source, model_name: model_name, strict: strict).output
    end

    # Translate LML model declarations into Pydantic v2 Python source
    # (`format: :python`) or Pydantic-style JSON Schema
    # (`format: :json_schema`).
    def self.to_pydantic(source, name: nil, format: :python, root: nil,
                         strict: false)
      Pydantic.export(source, name: name, format: format, root: root,
                              strict: strict).output
    end

    # Entry-point contract:
    #
    #   parse           — Pipeline (preprocess, parse, transform, build)
    #                     followed by ViewResolution: view-import
    #                     expansion, show/hide filtering, and
    #                     association-label enrichment. Use for
    #                     documents consumed as diagrams or views.
    #   parse_document  — Pipeline only; the document keeps raw
    #                     collections and unresolved imports. Use for
    #                     machine processing (ModelCompiler, Validator)
    #                     where view semantics do not apply.
    #
    # Both return a Lutaml::Lml::Document.
    def self.parse(input)
      source = Source.wrap(input)
      document = Pipeline.call(source)
      ViewResolution.call(document, source.base_dir)
    end

    def self.parse_document(input, resolve_includes: true)
      Pipeline.call(input, resolve_includes: resolve_includes)
    end

    # Render an LML document or source in the canonical form (the stable,
    # deterministic style emitted by Lutaml::Formatter::Canonical).
    # Include directives are preserved verbatim rather than expanded, so
    # formatting is a source-to-source operation.
    def self.format(input)
      document = input.is_a?(Document) ? input : Pipeline.call(input, resolve_includes: false)
      ::Lutaml::Formatter::Canonical.new(document).render
    end

    # Parse, validate, and (by default) check canonical formatting of a
    # source. Returns an Array of Diagnostic records; never raises on a
    # broken document.
    def self.lint(input, path: nil, check_format: true)
      Linter.diagnostics(input, path: path, check_format: check_format)
    end

    # Resolve a document's `require` directives against a package
    # registry (a PackageRegistry or the path of a registry directory).
    # Returns a PackageResolver::Resolution with the spliced document
    # and the resolved packages.
    def self.resolve_packages(input, registry:, path: nil)
      resolved_registry = registry.is_a?(PackageRegistry) ? registry : PackageRegistry.load(registry)
      PackageResolver.new(registry: resolved_registry).resolve(input, path: path)
    end

    # The per-context profile registry, seeded with the ecosystem
    # profiles (primmel, selm, selagraph). Profiles are data: register a
    # manifest to declare a vocabulary's capability without changing the
    # LML grammar.
    def self.profile_registry
      Lutaml::Context.local(:lml_profile_registry) { ProfileRegistry.builtin }
    end

    # Rebuild the per-context profile registry from the built-in
    # manifests (testing and worker reset).
    def self.reset_profile_registry!
      Lutaml::Context.local_set(:lml_profile_registry, ProfileRegistry.builtin)
    end

    # Register a profile manifest (a Profile, a Document carrying a
    # `<prefix>::Profile` instance, LML source, or a path to one) in the
    # current profile registry.
    def self.register_profile(source, registry: nil)
      (registry || profile_registry).register(source)
    end

    # Parse a canonical LML profile manifest and validate it against the
    # profile contract. Raises Lutaml::Lml::Profile::Error carrying the
    # structured diagnostic when malformed.
    def self.load_profile_manifest(input, require_manifest: true)
      Profile.coerce(input, require_manifest: require_manifest)
    end

    # The profile requirements (`require "<profile>/<version>"`) of a
    # document, parsed into ProfileRequirement records. Other requires
    # (local files, packages) are ignored.
    def self.profile_requirements(input)
      document = input.is_a?(Document) ? input : parse_document(input)
      Array(document.requires).filter_map { |raw| ProfileRequirement.parse(raw) }
    end

    # Resolve and validate the profile requirements of a document
    # against a profile registry. Never executes profile semantics:
    # unknown/foreign profiles produce a warning capability and stay
    # preserved in the document. Returns a ProfileResolver::Resolution.
    def self.validate_profiles(input, registry: nil, path: nil)
      ProfileResolver.new(registry: registry || profile_registry)
        .resolve(input, path: path)
    end

    # Query capabilities. Without a document, every registered profile;
    # with a document, the capability declaration for each profile it
    # requires (and any manifest it declares), with `available: false`
    # for a foreign profile whose semantics are not registered.
    def self.profile_capabilities(document = nil, registry: nil)
      reg = registry || profile_registry
      if document
        ProfileResolver.new(registry: reg).resolve(document).capabilities
      else
        reg.capabilities
      end
    end

    # The machine-readable LutaML Profile 1 capability record: the
    # profiles this processor owns and the evaluator identifiers they name.
    def self.profile_capability_declaration(registry: nil)
      (registry || profile_registry).capability_declaration
    end

    # Check execution capability for a profile document (operation
    # `execute`). Refuses unknown profiles and unknown evaluators with
    # structured diagnostics; never executes foreign semantics. Explicit
    # delegation is opt-in via `delegated_evaluators`.
    def self.execute_profiles(input, registry: nil, delegated_evaluators: [])
      ProfileResolver.new(registry: registry || profile_registry)
        .check_execution(input, delegated_evaluators: delegated_evaluators)
    end

    # Top-level autoloads
    autoload :Parser, "lutaml/lml/parser"
    autoload :NativeParse, "lutaml/lml/native_parse"
    autoload :Pipeline, "lutaml/lml/pipeline"
    autoload :Preprocessor, "lutaml/lml/preprocessor"
    autoload :IncludeResolver, "lutaml/lml/include_resolver"
    autoload :Source, "lutaml/lml/source"
    autoload :Transform, "lutaml/lml/transform"
    autoload :DataProcessor, "lutaml/lml/data_processor"
    autoload :DocumentBuilder, "lutaml/lml/document_builder"
    autoload :ModelCompiler, "lutaml/lml/model_compiler"
    autoload :LoadedModel, "lutaml/lml/loaded_model"
    autoload :CompiledModel, "lutaml/lml/compiled_model"
    autoload :RubySourceGenerator, "lutaml/lml/ruby_source_generator"
    autoload :XsdImporter, "lutaml/lml/xsd_importer"
    autoload :Interop, "lutaml/lml/interop"
    autoload :LinkMl, "lutaml/lml/link_ml"
    autoload :Pydantic, "lutaml/lml/pydantic"
    autoload :ImportResolver, "lutaml/lml/import_resolver"
    autoload :ViewResolver, "lutaml/lml/view_resolver"
    autoload :Validator, "lutaml/lml/validator"
    autoload :ViewResolution, "lutaml/lml/view_resolution"
    autoload :EntityTypes, "lutaml/lml/entity_types"
    autoload :AssociationLabelResolver, "lutaml/lml/association_label_resolver"
    autoload :Executor, "lutaml/lml/executor"
    autoload :Lsp, "lutaml/lml/lsp"
    autoload :SymbolIndex, "lutaml/lml/symbol_index"
    autoload :YamlParser, "lutaml/lml/yaml_parser"
    autoload :HasAttributes, "lutaml/lml/has_attributes"
    autoload :Quoting, "lutaml/lml/quoting"
    autoload :Diagnostic, "lutaml/lml/diagnostic"
    autoload :Linter, "lutaml/lml/linter"
    autoload :ModelPackage, "lutaml/lml/model_package"
    autoload :PackageRegistry, "lutaml/lml/package_registry"
    autoload :PackageResolver, "lutaml/lml/package_resolver"
    autoload :DeclarationSplicer, "lutaml/lml/declaration_splicer"
    autoload :SourcePosition, "lutaml/lml/source_position"
    autoload :Positioned, "lutaml/lml/positioned"
    autoload :Profile, "lutaml/lml/profile"
    autoload :ProfileRequirement, "lutaml/lml/profile"
    autoload :ProfileRegistry, "lutaml/lml/profile"
    autoload :ProfileResolver, "lutaml/lml/profile"

    # Type classes (Lutaml::Model::Type::Value subclasses, not models)
    autoload :LiteralValue, "lutaml/lml/literal_value"

    # Model classes (in Lutaml::Lml namespace, files in models/ directory)
    autoload :Action, "lutaml/lml/models/action"
    autoload :Association, "lutaml/lml/models/association"
    autoload :Cardinality, "lutaml/lml/models/cardinality"
    autoload :Collection, "lutaml/lml/models/collection"
    autoload :Constraint, "lutaml/lml/models/constraint"
    autoload :DataType, "lutaml/lml/models/data_type"
    autoload :Diagram, "lutaml/lml/models/diagram"
    autoload :Document, "lutaml/lml/models/document"
    autoload :Enum, "lutaml/lml/models/enum"
    autoload :Fidelity, "lutaml/lml/models/fidelity"
    autoload :GrammarDeclaration, "lutaml/lml/models/grammar_declaration"
    autoload :Group, "lutaml/lml/models/group"
    autoload :Instance, "lutaml/lml/models/instance"
    autoload :InstanceCollection, "lutaml/lml/models/instance_collection"
    autoload :InstancesExport, "lutaml/lml/models/instances_export"
    autoload :InstancesImport, "lutaml/lml/models/instances_import"
    autoload :DerivedField, "lutaml/lml/models/derived_field"
    autoload :Mapping, "lutaml/lml/models/mapping"
    autoload :MemberField, "lutaml/lml/models/member_field"
    autoload :StringFormat, "lutaml/lml/models/string_format"
    autoload :Operation, "lutaml/lml/models/operation"
    autoload :OperationParameter, "lutaml/lml/models/operation_parameter"
    autoload :Package, "lutaml/lml/models/package"
    autoload :PrimitiveType, "lutaml/lml/models/primitive_type"
    autoload :Reference, "lutaml/lml/models/reference"
    autoload :TopElementAttribute, "lutaml/lml/models/top_element_attribute"
    autoload :UmlClass, "lutaml/lml/models/uml_class"
    autoload :Value, "lutaml/lml/models/value"
    autoload :ViewFilter, "lutaml/lml/models/view_filter"
    autoload :ViewImport, "lutaml/lml/models/view_import"
    autoload :MappingRule, "lutaml/lml/models/mapping_rule"
    autoload :Namespace, "lutaml/lml/models/namespace"
    autoload :TransferXmlNamespace, "lutaml/lml/models/namespace"
    autoload :TransferXmlText, "lutaml/lml/models/namespace"
    autoload :SerializationMapping, "lutaml/lml/models/serialization_mapping"

    # Namespaces with their own autoloads
    autoload :Grammar, "lutaml/lml/grammar"
    autoload :GrammarLens, "lutaml/lml/grammar_lens"
    autoload :Format, "lutaml/lml/format"
    autoload :Types, "lutaml/lml/types"
  end
end
