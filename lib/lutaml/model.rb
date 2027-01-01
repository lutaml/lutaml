# frozen_string_literal: true

module Lutaml
  # Autoload top-level modules (outside Model namespace)
  autoload :Context, "#{__dir__}/context"
  autoload :KeyValue, "#{__dir__}/key_value/format"
  autoload :Native, "#{__dir__}/native"
  # Bootstrapping constant: touching it loads the Ruby-side seam even when
  # the native extension pre-defined `Lutaml::Native` before the gem loaded.
  autoload :NativeSeam, "#{__dir__}/native"
  autoload :Json, "#{__dir__}/json/format"
  autoload :Yaml, "#{__dir__}/yaml/format"
  autoload :Toml, "#{__dir__}/toml/format"
  autoload :HashFormat, "#{__dir__}/hash_format/format"
  autoload :Jsonl, "#{__dir__}/jsonl/format"
  autoload :Yamls, "#{__dir__}/yamls/format"
  autoload :Xml, "#{__dir__}/xml/format"
  autoload :JsonLd, "#{__dir__}/jsonld"
  autoload :YamlLd, "#{__dir__}/yamlld"
  autoload :Turtle, "#{__dir__}/turtle"
  autoload :Store, "#{__dir__}/store"
  autoload :Contract, "#{__dir__}/contract"

  module Model
    # Autoloads for lazy loading - set up BEFORE any requires
    # These must be declared before files that reference these constants
    autoload :Delta, "#{__dir__}/model/delta"
    autoload :Complement, "#{__dir__}/model/complement"
    autoload :Complementable, "#{__dir__}/model/complementable"
    autoload :RuntimeCompatibility, "#{__dir__}/model/runtime_compatibility"
    autoload :UninitializedClass, "#{__dir__}/model/uninitialized_class"
    autoload :Errors, "#{__dir__}/model/errors"
    autoload :Services, "#{__dir__}/model/services"
    autoload :VERSION, "#{__dir__}/model/version"
    autoload :Type, "#{__dir__}/model/type"
    autoload :TypeRegistry, "#{__dir__}/model/type_registry"
    autoload :RegistrationEpoch, "#{__dir__}/model/registration_epoch"
    autoload :TypeSubstitution, "#{__dir__}/model/type_substitution"
    autoload :TypeContext, "#{__dir__}/model/type_context"
    autoload :TypeResolver, "#{__dir__}/model/type_resolver"
    autoload :CachedTypeResolver, "#{__dir__}/model/cached_type_resolver"
    autoload :ContextRegistry, "#{__dir__}/model/context_registry"
    autoload :ImportRegistry, "#{__dir__}/model/import_registry"
    autoload :GlobalContext, "#{__dir__}/model/global_context"
    autoload :AdapterResolver, "#{__dir__}/model/adapter_resolver"
    autoload :AdapterScope, "#{__dir__}/model/adapter_scope"
    autoload :Utils, "#{__dir__}/model/utils"
    autoload :DeepDupable, "#{__dir__}/model/deep_dupable"
    autoload :Serializable, "#{__dir__}/model/serializable"
    autoload :Error, "#{__dir__}/model/error"
    autoload :Constants, "#{__dir__}/model/constants"
    autoload :Config, "#{__dir__}/model/config"
    autoload :Configuration, "#{__dir__}/model/configuration"
    autoload :Instrumentation, "#{__dir__}/model/instrumentation"
    autoload :GlobalRegister, "#{__dir__}/model/global_register"
    autoload :Register, "#{__dir__}/model/register"
    autoload :NamespaceBinding, "#{__dir__}/model/register/namespace_binding"
    autoload :ModelTreeImporter, "#{__dir__}/model/register/model_tree_importer"
    autoload :Transformation, "#{__dir__}/model/transformation"
    autoload :EvolutionSteps, "#{__dir__}/model/evolution_steps"
    autoload :CompiledRule, "#{__dir__}/model/compiled_rule"
    autoload :FormatRegistry, "#{__dir__}/model/format_registry"
    autoload :OneEntryCache, "#{__dir__}/model/one_entry_cache"
    autoload :FinalizationCache, "#{__dir__}/model/finalization_cache"
    autoload :Collection, "#{__dir__}/model/collection"
    autoload :Store, "#{__dir__}/model/store"
    autoload :Schema, "#{__dir__}/model/schema"
    autoload :RenderPolicy, "#{__dir__}/model/render_policy"
    autoload :Liquid, "#{__dir__}/model/liquid"
    autoload :Liquefiable, "#{__dir__}/model/liquefiable"
    autoload :Mapping, "#{__dir__}/model/mapping/mapping"
    autoload :MappingRule, "#{__dir__}/model/mapping/mapping_rule"
    autoload :Listener, "#{__dir__}/model/mapping/listener"
    autoload :ModelMapping, "#{__dir__}/model/mapping/model_mapping"
    autoload :ModelMappingRule, "#{__dir__}/model/mapping/model_mapping_rule"
    autoload :TransformationBuilder, "#{__dir__}/model/transformation_builder"
    autoload :TransformationRegistry, "#{__dir__}/model/transformation_registry"
    autoload :ModelTransformer, "#{__dir__}/model/model_transformer"
    autoload :MappingHash, "#{__dir__}/model/mapping_hash"
    autoload :Transform, "#{__dir__}/model/transform"
    autoload :Serialize, "#{__dir__}/model/serialize"
    autoload :ComparableNil, "#{__dir__}/model/comparable_nil"
    autoload :ComparableModel, "#{__dir__}/model/comparable_model"
    autoload :CollectionHandler, "#{__dir__}/model/collection_handler"
    autoload :RestrictionValidation, "#{__dir__}/model/restriction_validation"
    autoload :AttributeValidator, "#{__dir__}/model/attribute_validator"
    autoload :Attribute, "#{__dir__}/model/attribute"
    autoload :ValuePolicy, "#{__dir__}/model/value_policy"
    autoload :JsonAdapter, "#{__dir__}/model/json_adapter"
    autoload :SchemaLocation, "#{__dir__}/model/schema_location"
    autoload :Validation, "#{__dir__}/model/validation"
    autoload :Lml, "#{__dir__}/model/lml"
    autoload :Choice, "#{__dir__}/model/choice"
    autoload :Sequence, "#{__dir__}/model/sequence"
    autoload :Organization, "#{__dir__}/model/organization"
    autoload :ConsolidationRule, "#{__dir__}/model/consolidation_rule"
    autoload :ConsolidationMap, "#{__dir__}/model/consolidation_map"
    autoload :GatherRule, "#{__dir__}/model/consolidation_rule/gather_rule"
    autoload :DispatchBlock,
             "#{__dir__}/model/consolidation_rule/dispatch_block"
    autoload :DispatchBuilder,
             "#{__dir__}/model/consolidation_rule/dispatch_block"
    autoload :PatternElementRule,
             "#{__dir__}/model/consolidation_rule/pattern_element_rule"
    autoload :PatternContentRule,
             "#{__dir__}/model/consolidation_rule/pattern_content_rule"
    autoload :Consolidation, "#{__dir__}/model/consolidation/engine"
    autoload :ValueTransformer, "#{__dir__}/model/value_transformer"
    autoload :Registrable, "#{__dir__}/model/registrable"

    # Backward compatibility namespace aliases (simple aliases, no registration logic)
    autoload :Json, "#{__dir__}/model/json"
    autoload :Yaml, "#{__dir__}/model/yaml"
    autoload :Toml, "#{__dir__}/model/toml"
    autoload :Hash, "#{__dir__}/model/hash"
    autoload :Jsonl, "#{__dir__}/model/jsonl"
    autoload :Yamls, "#{__dir__}/model/yamls"

    # Services classes (defined in services/ but under Lutaml::Model namespace)
    autoload :Logger, "#{__dir__}/model/services/logger"
    autoload :Diagnostics, "#{__dir__}/model/diagnostics"
    autoload :RuleValueExtractor,
             "#{__dir__}/model/services/rule_value_extractor"
    autoload :Transformer, "#{__dir__}/model/services/transformer"
    autoload :ImportTransformer, "#{__dir__}/model/services/transformer"
    autoload :ExportTransformer, "#{__dir__}/model/services/transformer"
    autoload :Validator, "#{__dir__}/model/services/validator"

    # Error classes (defined in error/ but under Lutaml::Model namespace)
    autoload :InvalidFormatError, "#{__dir__}/model/error/invalid_format_error"
    autoload :InvalidValueError, "#{__dir__}/model/error/invalid_value_error"
    autoload :CyclicModelError, "#{__dir__}/model/error/cyclic_model_error"
    autoload :InvalidAttributeTypeError,
             "#{__dir__}/model/error/invalid_attribute_type_error"
    autoload :LiquidNotEnabledError,
             "#{__dir__}/model/error/liquid_not_enabled_error"
    autoload :LiquidClassNotFoundError,
             "#{__dir__}/model/error/liquid_class_not_found_error"
    autoload :LiquidDropAlreadyRegisteredError,
             "#{__dir__}/model/error/liquid_drop_already_registered_error"
    autoload :NoAttributesDefinedLiquidError,
             "#{__dir__}/model/error/no_attributes_defined_liquid_error"
    autoload :IncorrectMappingArgumentsError,
             "#{__dir__}/model/error/incorrect_mapping_argument_error"
    autoload :PatternNotMatchedError,
             "#{__dir__}/model/error/pattern_not_matched_error"
    autoload :UnknownAdapterTypeError,
             "#{__dir__}/model/error/unknown_adapter_type_error"
    autoload :FormatAdapterNotSpecifiedError,
             "#{__dir__}/model/error/format_adapter_not_specified_error"
    autoload :CollectionCountOutOfRangeError,
             "#{__dir__}/model/error/collection_count_out_of_range_error"
    autoload :ElementCountOutOfRangeError,
             "#{__dir__}/model/error/element_count_out_of_range_error"
    autoload :ValidationError, "#{__dir__}/model/error/validation_error"
    autoload :UnknownDiscriminatorError,
             "#{__dir__}/model/error/unknown_discriminator_error"
    autoload :TypeNotEnabledError,
             "#{__dir__}/model/error/type_not_enabled_error"
    autoload :TypeError, "#{__dir__}/model/error/type_error"
    autoload :UnknownTypeError, "#{__dir__}/model/error/unknown_type_error"
    autoload :RequiredAttributeMissingError,
             "#{__dir__}/model/error/required_attribute_missing_error"
    autoload :UnionSchemaUnsupportedError,
             "#{__dir__}/model/error/union_schema_unsupported_error"
    autoload :MultipleMappingsError,
             "#{__dir__}/model/error/multiple_mappings_error"
    autoload :CollectionTrueMissingError,
             "#{__dir__}/model/error/collection_true_missing_error"
    autoload :IncorrectSequenceError,
             "#{__dir__}/model/error/incorrect_sequence_error"
    autoload :ChoiceUpperBoundError,
             "#{__dir__}/model/error/choice_upper_bound_error"
    autoload :TypeOnlyMappingError,
             "#{__dir__}/model/error/type_only_mapping_error"
    autoload :NoRootMappingError, "#{__dir__}/model/error/no_root_mapping_error"
    autoload :ImportModelWithRootError,
             "#{__dir__}/model/error/import_model_with_root_error"
    autoload :UnsupportedVersionError,
             "#{__dir__}/model/error/unsupported_version_error"
    autoload :UnknownMappingError,
             "#{__dir__}/model/error/unknown_mapping_error"
    autoload :DeltaUnsupportedError,
             "#{__dir__}/model/error/delta_unsupported_error"
    autoload :InvalidChoiceRangeError,
             "#{__dir__}/model/error/invalid_choice_range_error"
    autoload :UnknownSequenceMappingError,
             "#{__dir__}/model/error/unknown_sequence_mapping_error"
    autoload :ChoiceLowerBoundError,
             "#{__dir__}/model/error/choice_lower_bound_error"
    autoload :NoMappingFoundError,
             "#{__dir__}/model/error/no_mapping_found_error"
    autoload :TypeOnlyNamespaceError,
             "#{__dir__}/model/error/type_only_namespace_error"
    autoload :NoRootNamespaceError,
             "#{__dir__}/model/error/no_root_namespace_error"
    autoload :PolymorphicError, "#{__dir__}/model/error/polymorphic_error"
    autoload :ValidationFailedError,
             "#{__dir__}/model/error/validation_failed_error"
    autoload :InvalidAttributeNameError,
             "#{__dir__}/model/error/invalid_attribute_name_error"
    autoload :InvalidAttributeOptionsError,
             "#{__dir__}/model/error/invalid_attribute_options_error"
    autoload :UndefinedAttributeError,
             "#{__dir__}/model/error/undefined_attribute_error"
    autoload :SortingConfigurationConflictError,
             "#{__dir__}/model/error/sorting_configuration_conflict_error"
    autoload :TransformBlockNotDefinedError,
             "#{__dir__}/model/error/transform_block_not_defined_error"
    autoload :ReverseTransformBlockNotDefinedError,
             "#{__dir__}/model/error/reverse_transform_block_not_defined_error"
    autoload :MappingAttributeMissingError,
             "#{__dir__}/model/error/mapping_attribute_missing_error"
    autoload :MappingAttributeTypeError,
             "#{__dir__}/model/error/mapping_attribute_type_error"
    autoload :MappingAlreadyExistsError,
             "#{__dir__}/model/error/mapping_already_exists_error"
    autoload :ReverseTransformationDeclarationError,
             "#{__dir__}/model/error/reverse_transformation_declaration_error"
    autoload :UnresolvableTypeError,
             "#{__dir__}/model/error/unresolvable_type_error"
    autoload :MixedContentCollectionError,
             "#{__dir__}/model/error/mixed_content_collection_error"
    autoload :OrderedContentMappingError,
             "#{__dir__}/model/error/ordered_content_mapping_error"
    autoload :RestrictionError, "#{__dir__}/model/error/restriction_error"
    autoload :MinInclusiveError,
             "#{__dir__}/model/error/min_inclusive_error"
    autoload :MaxInclusiveError,
             "#{__dir__}/model/error/max_inclusive_error"
    autoload :MinExclusiveError,
             "#{__dir__}/model/error/min_exclusive_error"
    autoload :MaxExclusiveError,
             "#{__dir__}/model/error/max_exclusive_error"
    autoload :MinLengthError, "#{__dir__}/model/error/min_length_error"
    autoload :MaxLengthError, "#{__dir__}/model/error/max_length_error"
    autoload :LengthError, "#{__dir__}/model/error/length_error"
    autoload :TotalDigitsError, "#{__dir__}/model/error/total_digits_error"
    autoload :FractionDigitsError,
             "#{__dir__}/model/error/fraction_digits_error"

    # Error for passing incorrect model type
    #
    # @api private
    class IncorrectModelError < StandardError
    end

    class BaseModel < Serializable
    end

    # Module-level configuration
    #
    # Delegates to `Config`, the Ractor-aware entry point: the
    # Configuration yielded here is the current Ractor's own instance
    # (a worker's is seeded from the snapshot the main Ractor
    # published), never a module ivar — `Lutaml::Model` holds no
    # configuration state of its own (lutaml/lutaml#1913).
    #
    # @example
    #   Lutaml::Model.configure do |config|
    #     config.xml_adapter = :nokogiri
    #     config.json_adapter = :oj
    #   end
    #
    # @yield [Configuration] the configuration object
    # @return [Configuration] the configuration object
    def self.configure
      configuration = Config.instance
      yield configuration if block_given?
      # Whatever the block changed is published here as shareable global
      # read-only content, so the workers spawned next seed from it.
      Config.refresh_shared_state!(configuration)
      configuration
    end

    # Get the current configuration
    #
    # @return [Configuration] the current configuration
    def self.configuration
      Config.instance
    end

    # Reset configuration to defaults
    #
    # Resets the CURRENT Ractor's configuration. The main Ractor also
    # republishes the defaults as global read-only content, so workers
    # spawned afterwards seed from them; a worker's reset stays
    # Context-local, because only the main Ractor publishes.
    #
    # @return [void]
    def self.reset_configuration!
      Config.reset!
    end

    # Platform detection, delegated to RuntimeCompatibility so call sites
    # can write `Lutaml::Model.windows?` (or `Model.windows?` inside the
    # namespace).
    def self.windows?
      RuntimeCompatibility.windows?
    end

    # Precono provider API: the frozen lutaml profile fragment and its
    # declared channels. A host aggregates them into a Precono::Registry.
    def self.precono_profile
      Diagnostics.profile
    end

    def self.precono_channels
      Diagnostics.channels
    end
  end

  # Resolve every lazy autoload under the serialization namespaces in the
  # main context, so a worker Ractor never triggers an autoload: Ruby 3.3
  # refuses `require` by an autoload in a non-main Ractor
  # (`Ractor::UnsafeError`, lutaml/lutaml#1866).
  #
  # Also republishes the configuration as global read-only content: a
  # worker seeds its own Configuration from that snapshot, so the
  # workers spawned after this call inherit what main configured
  # (lutaml/lutaml#1913).
  #
  # Call once in the main Ractor before spawning workers. Walks the
  # autoload tables of the serialization namespaces — the model core
  # and every loaded format lane — recursing into the namespaces and
  # classes nested in them, and resolves every entry; optional or
  # missing entries are skipped. No-op outside the main Ractor; safe to
  # repeat.
  #
  # @return [nil]
  def self.warm_for_ractors!
    return nil unless Context.main?

    # Apply the lenient XML namespace-validation setting on this
    # (main) Ractor before workers spawn: the Moxml config snapshot
    # workers seed from then carries :lenient, and no worker has to
    # probe the XML engine stack itself.
    Xml.configure_moxml! if defined?(Lutaml::Xml)

    seen = {}.compare_by_identity
    ractor_warm_namespaces.each do |namespace|
      warm_autoloads(namespace, seen, 3)
    end
    warm_adapters
    # Register every lazy format type-serializer module on main: their
    # constants and procs are main-Ractor objects a worker must not
    # load itself.
    Lutaml::Model::Type::Value.load_all_lazy_format_type_serializers!
    # Resolve each format's adapter on main: a worker must not load an
    # adapter file (Ruby 3.3 refuses require in a worker), and the
    # detected adapter published here is the one workers reuse.
    warm_format_adapters!
    Lutaml::Model::Config.refresh_shared_state!
    nil
  end

  # Resolve each format's adapter in the main Ractor. Adapter detection
  # lazily requires the adapter file (`load_adapter_file`), and Ruby 3.3
  # refuses `require` from a non-main Ractor; the resolved class rides
  # the published resolver snapshot, so a worker answers its adapter
  # lookup without loading files.
  def self.warm_adapters
    Lutaml::Model::Config.available_formats.each do |format|
      warm_adapter(format)
    end
  end
  private_class_method :warm_adapters

  def self.warm_adapter(format)
    Lutaml::Model::Config.adapter_for(format)
  rescue StandardError, LoadError
    nil
  end
  private_class_method :warm_adapter

  # The namespaces a worker reads: the model core plus every format
  # lane loaded in this process. The format lanes are part of the set
  # because a worker that round-trips JSON/YAML/TOML/Hash reaches their
  # autoloads exactly as it reaches the XML ones (lutaml/lutaml#1866).
  def self.ractor_warm_namespaces
    %i[Model Xml KeyValue Json Yaml Toml HashFormat Jsonl Yamls Vformat Lml]
      .filter_map do |name|
      Lutaml.const_get(name) if Lutaml.const_defined?(name, false)
    end
  end
  private_class_method :ractor_warm_namespaces

  # Load and cache every registered format's adapter on the main
  # Ractor. An unavailable optional engine is skipped: warm must not
  # fail for formats a process does not use.
  def self.warm_format_adapters!
    Lutaml::Model::FormatRegistry.formats.each do |format|
      warm_format_adapter(format)
    end
    nil
  end
  private_class_method :warm_format_adapters!

  def self.warm_format_adapter(format)
    Lutaml::Model::AdapterResolver.adapter_for(format)
  rescue StandardError, LoadError
    nil
  end
  private_class_method :warm_format_adapter

  # Resolve the autoload entries of `namespace` and of the namespaces
  # nested in it (classes included: `DeclarationPlan::ElementNode` sits
  # behind a class), to `depth` levels.
  def self.warm_autoloads(namespace, seen, depth)
    return if depth.negative? || seen[namespace]

    seen[namespace] = true
    namespace.constants(false).each do |name|
      next unless namespace.autoload?(name)

      begin
        namespace.const_get(name)
      rescue StandardError, LoadError
        next
      end
    end
    return if depth.zero?

    namespace.constants(false).each do |name|
      child = begin
        namespace.const_get(name)
      rescue StandardError, LoadError
        next
      end
      next unless child.is_a?(Module) &&
        child.name&.start_with?("Lutaml::")

      warm_autoloads(child, seen, depth - 1)
    end
  end
  private_class_method :warm_autoloads
end

# Format files register DSL methods - use require to ensure proper loading order
# These files set up FormatRegistry and detect/configure adapters
require "#{__dir__}/key_value/format"
require "#{__dir__}/json/format"
require "#{__dir__}/yaml/format"
require "#{__dir__}/toml/format"
require "#{__dir__}/hash_format/format"
require "#{__dir__}/jsonl/format"
require "#{__dir__}/yamls/format"
require "#{__dir__}/xml/format"
require "#{__dir__}/vformat"

# Ensure the Ruby-side native seam is loaded on the main entrypoint even
# if the extension defined `Lutaml::Native` first.
Lutaml::NativeSeam

# Optional formats: require "lutaml/jsonld" or "lutaml/turtle" to enable.
# These are not eagerly loaded because they depend on optional gems
# (e.g., rdf-turtle) that most users don't need.

# Prepend builder interface into Serialize
# Builder must be prepended AFTER XML so its initialize runs first
# (Builder -> XML InstanceMethods -> Serialize)
Lutaml::Model::Serialize.prepend(Lutaml::Model::Serialize::Builder)
