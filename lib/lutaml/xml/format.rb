# frozen_string_literal: true

# Lutaml::Xml - XML serialization module for LutaML
#
# This module provides XML-specific serialization functionality.
# It requires lutaml/model to be loaded first for base classes.

# Ensure base model is loaded

# XML requires moxml for parsing. The gem's lazy load keeps Config,
# Diagnostics/Precono and the adapter lane deferred on Ruby 3.4+; Ruby
# < 3.4 preloads its global content itself (moxml.rb).
require "moxml"

module Lutaml
  module Xml
    autoload :HtmlEntities, "#{__dir__}/html_entities"
    # The leptris plan fast path lives under its own namespace; its
    # autoloads and the leptris version gate live in lutaml/xml/leptris.
    autoload :Leptris, "#{__dir__}/leptris"
    # Error module for XML-specific errors
    module Error
      autoload :XmlError, "#{__dir__}/error/xml_error"
      autoload :InvalidNamespaceError,
               "#{__dir__}/error/invalid_namespace_error"
      autoload :InvalidXsdTypeError,
               "#{__dir__}/error/invalid_xsd_type_error"
      autoload :XmlConfigurationError,
               "#{__dir__}/error/xml_configuration_error"
      autoload :NamespaceMismatchError,
               "#{__dir__}/error/namespace_mismatch_error"
      autoload :SchemaValidationError,
               "#{__dir__}/error/schema_validation_error"
    end

    # XML Configuration modules
    autoload :Configurable, "#{__dir__}/configurable"
    autoload :NamespaceTypeResolver, "#{__dir__}/namespace_type_resolver"

    # XML Type modules
    module Type
      autoload :ValueXmlMapping, "#{__dir__}/type/value_xml_mapping"
      autoload :Configurable, "#{__dir__}/type/configurable"
      autoload :Serializers, "#{__dir__}/type/serializers"
    end

    # XML Serialization modules
    autoload :Serialization, "#{__dir__}/serialization"

    # XML Schema modules
    autoload :Schema, "#{__dir__}/schema"

    # Detect available XML adapter.
    # Delegates to moxml, which is the authority on XML adapter
    # availability and platform constraints.
    #
    # @return [Symbol] adapter type name
    def self.detect_xml_adapter
      Moxml::Config.runtime_default_adapter
    end

    # Get the current XML adapter
    #
    # Provides unified access to the configured XML adapter.
    # This is a convenience method for consistent adapter access across
    # Model and Type classes.
    #
    # @return [Object] the configured XML adapter instance
    #
    # @example Using the adapter
    #   adapter = Lutaml::Xml.adapter
    #   doc = adapter.parse(xml_string)
    #
    def self.adapter
      Lutaml::Model::Config.adapter_for(:xml)
    end

    # Get the current XML adapter type
    #
    # @return [Symbol] the configured XML adapter type (:nokogiri, :leptris, etc.)
    def self.adapter_type
      Lutaml::Model::Config.xml_adapter_type
    end

    # Engines known to be Ractor-safe: the leptris native engine and
    # the pure-Ruby REXML fallback. The nokogiri engine's document
    # constructor is flagged Ractor-unsafe by its gem, so a worker that
    # reaches it dies with a raw Ractor::UnsafeError from inside moxml
    # (lutaml/lutaml#1906).
    RACTOR_SAFE_ENGINES = %i[leptris rexml].freeze

    # Resolved at load time (this file loads in the main Ractor): on
    # Ruby 3.3 a worker cannot trigger an autoload require (#1866), and
    # the engine contract error must be raisable from a worker there.
    RACTOR_ENGINE_ERROR = Error::XmlConfigurationError

    # Fail fast with the contract error when a non-main Ractor would
    # drive an engine that cannot run there. Called wherever the
    # serving engine is resolved (#1906); the raw failure names neither
    # the engine nor the remedy.
    def self.ensure_ractor_engine!(engine)
      return if Lutaml::Context.main? ||
        RACTOR_SAFE_ENGINES.include?(engine)

      raise RACTOR_ENGINE_ERROR,
            "the XML engine `:#{engine}` cannot run in a non-main " \
            "Ractor (its XML objects are not Ractor-safe): install the " \
            "leptris gem (at or above its moxml floor) or run the XML " \
            "work in the main Ractor"
    end

    # The moxml ENGINE matching the current configuration.
    #
    # The configured xml adapter type names a LANE (:moxml is the
    # deferred lane); the engine Moxml deploys underneath comes from
    # Moxml::Config's own default. Schema/builder surfaces that
    # construct Moxml contexts directly must ask here, not at
    # Config.xml_adapter_type, whose lane value is not a valid Moxml
    # adapter name (#1224).
    #
    # @return [Symbol] a Moxml adapter name (:nokogiri, :leptris, ...)
    # Namespace identifier validation:
    # - URIs (http://..., urn:...) are valid namespace names per W3C XML
    #   Namespaces (RFC 3986). URNs are first-class identifiers (RFC 8141).
    # - Non-URI identifiers (e.g., FPIs like "-//OASIS//...") are also
    #   accepted for compatibility, though not spec-compliant.
    # Use lenient mode to support FPIs and non-standard identifiers.
    #
    # Deferred from require time: Moxml::Config.default probes the XML
    # engines to pick its default adapter, which loads leptris, ffi,
    # moxml's adapter lane and diagnostics — the whole XML engine stack
    # — for every consumer that merely requires lutaml/model. Every
    # Lutaml XML entry point calls this before constructing a Moxml
    # context; the setting is applied once per Ractor. Main publishes
    # the Moxml config snapshot so workers seeded after it inherit
    # :lenient; Lutaml.warm_for_ractors! applies it on the main Ractor
    # before workers spawn.
    def self.configure_moxml!
      runtime = Lutaml::Context.runtime
      return nil if runtime.read(:__lutaml_moxml_configured__)

      Moxml.configure do |config|
        config.namespace_validation_mode = :lenient
      end
      runtime.write(:__lutaml_moxml_configured__, true)
      nil
    end

    def self.moxml_engine
      configure_moxml!
      type = Lutaml::Model::Config.xml_adapter_type
      engine = if type.nil? || type == :moxml
                 Moxml::Config.default.adapter_name
               else
                 type
               end
      ensure_ractor_engine!(engine)
      engine
    end

    # Autoload core classes
    autoload :Location, "#{__dir__}/schema_location"
    autoload :SchemaLocation, "#{__dir__}/schema_location"
    autoload :Namespace, "#{__dir__}/namespace"
    autoload :Mapping, "#{__dir__}/mapping"
    autoload :MappingRule, "#{__dir__}/mapping_rule"
    autoload :Listener, "#{__dir__}/listener"
    autoload :Document, "#{__dir__}/document"
    autoload :Transformation, "#{__dir__}/transformation"
    autoload :CustomMethodWrapper,
             "#{__dir__}/transformation/custom_method_wrapper"
    autoload :Transform, "#{__dir__}/transform"
    autoload :XsdValidator, "#{__dir__}/xsd_validator"
    autoload :Adapter, "#{__dir__}/adapter"
    autoload :XmlElement, "#{__dir__}/xml_element"
    autoload :AdapterElement, "#{__dir__}/adapter_element"
    autoload :XmlAttribute, "#{__dir__}/xml_attribute"
    autoload :Decisions, "#{__dir__}/decisions"
    autoload :DeclarationPlan, "#{__dir__}/declaration_plan"
    autoload :DeclarationPlanner, "#{__dir__}/declaration_planner"
    autoload :NamespaceCollector, "#{__dir__}/namespace_collector"
    autoload :NamespaceResolver, "#{__dir__}/namespace_resolver"
    autoload :NamespaceDeclaration, "#{__dir__}/namespace_declaration"
    autoload :NamespaceClassRegistry, "#{__dir__}/namespace_class_registry"
    autoload :BlankNamespace, "#{__dir__}/blank_namespace"
    autoload :EncodingNormalizer, "#{__dir__}/encoding_normalizer"
    autoload :W3c, "#{__dir__}/w3c"

    # W3C symbol type names registered lazily at load: the W3c namespace
    # module (and its XML type DSL) loads on the first reference to any
    # W3C namespace/type, not on requiring lutaml/model.
    W3C_TYPE_CLASS_NAMES = {
      xml_lang: "Lutaml::Xml::W3c::XmlLangType",
      xml_space: "Lutaml::Xml::W3c::XmlSpaceType",
      xml_base: "Lutaml::Xml::W3c::XmlBaseType",
      xml_id: "Lutaml::Xml::W3c::XmlIdType",
      xsi_type: "Lutaml::Xml::W3c::XsiType",
      xsi_nil: "Lutaml::Xml::W3c::XsiNil",
      xsi_schema_location: "Lutaml::Xml::W3c::XsiSchemaLocationType",
      xsi_no_namespace_schema_location:
        "Lutaml::Xml::W3c::XsiNoNamespaceSchemaLocationType",
      xlink_href: "Lutaml::Xml::W3c::XlinkHrefType",
      xlink_type: "Lutaml::Xml::W3c::XlinkTypeAttrType",
      xlink_role: "Lutaml::Xml::W3c::XlinkRoleType",
      xlink_arcrole: "Lutaml::Xml::W3c::XlinkArcroleType",
      xlink_title: "Lutaml::Xml::W3c::XlinkTitleType",
      xlink_show: "Lutaml::Xml::W3c::XlinkShowType",
      xlink_actuate: "Lutaml::Xml::W3c::XlinkActuateType",
    }.freeze
    autoload :NamespaceResolutionStrategy,
             "#{__dir__}/namespace_resolution_strategy"
    autoload :NamespaceInheritanceStrategy,
             "#{__dir__}/namespace_inheritance_strategy"
    autoload :QualifiedInheritanceStrategy,
             "#{__dir__}/qualified_inheritance_strategy"
    autoload :UnqualifiedInheritanceStrategy,
             "#{__dir__}/unqualified_inheritance_strategy"
    autoload :DataModel, "#{__dir__}/data_model"
    autoload :TransformationBuilder, "#{__dir__}/transformation_builder"
    autoload :AdapterLoader, "#{__dir__}/adapter_loader"
    autoload :Element, "#{__dir__}/element"
    autoload :NestedCollectionAttribute,
             "#{__dir__}/nested_collection_attribute"
    autoload :CollectionConsolidation, "#{__dir__}/collection_consolidation"
    autoload :ModelTransform, "#{__dir__}/model_transform"
    autoload :ComplementSupport, "#{__dir__}/complement_support"
    autoload :ParseSession, "#{__dir__}/parse_session"
    autoload :TypeNamespaceResolver, "#{__dir__}/type_namespace_resolver"
    autoload :NamespaceNeeds, "#{__dir__}/namespace_needs"
    autoload :NamespaceUsage, "#{__dir__}/namespace_usage"
    autoload :NamespaceDeclarationData,
             "#{__dir__}/namespace_declaration_data"
    autoload :ParsedNamespaceDeclaration,
             "#{__dir__}/parsed_namespace_declaration"
    autoload :ParsedNamespaceSet, "#{__dir__}/parsed_namespace_set"
    autoload :DeclarationHandler, "#{__dir__}/declaration_handler"
    autoload :PolymorphicValueHandler,
             "#{__dir__}/polymorphic_value_handler"
    autoload :AttributeNamespaceResolver,
             "#{__dir__}/attribute_namespace_resolver"
    autoload :BlankNamespaceHandler, "#{__dir__}/blank_namespace_handler"
    autoload :DeclarationPlanQuery, "#{__dir__}/declaration_plan_query"
    autoload :DocTypeExtractor, "#{__dir__}/doctype_extractor"
    autoload :NamespaceDeclarationBuilder,
             "#{__dir__}/namespace_declaration_builder"
    autoload :ElementPrefixResolver, "#{__dir__}/element_prefix_resolver"
    autoload :FormatChooser, "#{__dir__}/format_chooser"
    autoload :NamespaceInheritanceResolver,
             "#{__dir__}/namespace_inheritance_resolver"
    autoload :NamespaceScopeConfig, "#{__dir__}/namespace_scope_config"
    autoload :Builder, "#{__dir__}/builder"
    autoload :TypeNamespace, "#{__dir__}/type_namespace"
    autoload :TransformationSupport, "#{__dir__}/transformation_support"
    autoload :SharedDsl, "#{__dir__}/shared_dsl"
  end
end

# Register XML format with the model's format registry
lazy = Lutaml::Model::FormatRegistry.method(:lazy_constant)
Lutaml::Model::FormatRegistry.register(
  :xml,
  mapping_class: lazy.call("Lutaml::Xml::Mapping"),
  adapter_class: nil,
  transformer: lazy.call("Lutaml::Xml::Transform"),
  adapter_loader: lazy.call("Lutaml::Xml::AdapterLoader"),
  castable_type: lazy.call("Lutaml::Xml::XmlElement"),
  key_value: false,
  error_types: %w[
    Moxml::ParseError
    Nokogiri::XML::SyntaxError
    REXML::ParseException
  ],
  adapter_options: {
    available: %i[nokogiri rexml leptris moxml],
    # #908: the metadata default is the LAST resort —
    # explicit configuration and moxml runtime detection
    # answer first. When resolution falls this far, prefer
    # leptris, consistent with moxml's runtime preference
    # (leptris whenever present); bundles without it
    # resolve through auto-detection long before here.
    # #1224: the metadata default is the DEFERRED lane -
    # resolution defers the engine to moxml at parse
    # time (the facade lane), so a consumer selecting the
    # default never hard-codes an engine name.
    default: :moxml,
  },
)

# Register XML transformation builder
Lutaml::Model::TransformationRegistry.register_builder(
  :xml, Lutaml::Xml::TransformationBuilder
)

# Extend Type::Value with XML configuration (namespace, xsd_type, xml block)
Lutaml::Model::Type::Value.include(Lutaml::Xml::Type::Configurable)

# Prepend XML-specific serialization hooks into Serialize::ClassMethods
# Uses prepend so XML's hook overrides (pre_deserialize_hook, validate_document, etc.)
# take priority over core's no-op defaults.
Lutaml::Model::Serialize::ClassMethods.prepend(
  Lutaml::Xml::Serialization::FormatConversion,
)

# Prepend XML-specific ModelImport overrides (root?, ensure_format_mapping_imports!, etc.)
Lutaml::Model::Serialize::ModelImport.prepend(
  Lutaml::Xml::Serialization::ModelImportExt,
)

# Prepend XML-specific instance methods (import_declaration_plan, validate_root_mapping!, etc.)
Lutaml::Model::Serialize.prepend(
  Lutaml::Xml::Serialization::InstanceMethods,
)

# TruffleRuby does not propagate methods prepended into an already-included
# module to classes that included it before the prepend. Serializable
# includes Serialize during model boot, so the XML instance API is made
# available on the concrete base class as well.
#
# Anonymous model classes (Class.new { include Serialize }) extend
# Serialize::ClassMethods rather than inheriting from Serializable, so the
# ModelImportExt override (root?) must land on ClassMethods too.
#
# The ClassMethods.prepend(FormatConversion) above does not reach
# Serializable's singleton chain, which extended ClassMethods before it
# ran, so it is prepended onto that singleton directly.
#
# TruffleRuby (34.0.1) has the same propagation gap, on both the include
# side and the extend/singleton side — a module prepended into an
# already-extended module does not reach prior extenders' singleton chains
# either (https://github.com/truffleruby/truffleruby/issues/4452). Without
# the include-side re-prepends below, Mml.parse et al. die with
# "undefined method 'pending_plan_root_element='". The extend side
# additionally needs FormatConversion re-prepended onto Serializable's
# singleton: otherwise `model PlainClass` runs the no-op base
# add_format_specific_model_methods and plain (non-Serialize) model classes
# never receive their XML accessors (encoding=, element_order=, ordered=,
# mixed, doctype, xml_declaration, raw_schema_location), so
# ModelTransform#apply_xml_mapping dies at `instance.encoding = ...` —
# e.g. every relaton ItemData parse via Relaton::Cli.parse_xml.
if RUBY_ENGINE == "truffleruby"
  Lutaml::Model::Serializable.singleton_class.prepend(
    Lutaml::Xml::Serialization::ModelImportExt,
  )

  Lutaml::Model::Serializable.prepend(
    Lutaml::Xml::Serialization::InstanceMethods,
  )

  Lutaml::Model::Serialize::ClassMethods.prepend(
    Lutaml::Xml::Serialization::ModelImportExt,
  )

  Lutaml::Model::Serializable.singleton_class.prepend(
    Lutaml::Xml::Serialization::FormatConversion,
  )
end

# Register XML-specific attribute override warning names
Lutaml::Model::FormatRegistry.add_attribute_warn_names(
  :element_order,
  :schema_location,
  :encoding,
  :doctype,
  :ordered?,
  :mixed?,
)

# Prepend XML-specific Collection overrides (unwrapped collection handling for XML)
require_relative "serialization/collection_ext"
Lutaml::Model::Collection.singleton_class.prepend(
  Lutaml::Xml::Serialization::CollectionExt,
)

# Register XML type serializers (loaded on the first XML lookup)
Lutaml::Model::Type::Value.register_lazy_format_type_serializers(
  :xml,
  "Lutaml::Xml::Type::Serializers",
)

# Register XML schema methods (inside Schema.class_eval so the
# defining blocks carry Schema's shareable module self for Ractor use).
Lutaml::Model::Schema.class_eval do
  register_method(:to_xsd) do |klass, options = {}|
    Lutaml::Xml::Schema::XsdSchema.generate(klass, options)
  end

  register_method(:to_relaxng) do |klass, options = {}|
    Lutaml::Xml::Schema::RelaxngSchema.generate(klass, options)
  end

  register_method(:from_xml) do |xml, options = {}|
    Lutaml::Model::Schema::XmlCompiler.to_models(xml, options)
  end

  # The target namespace URI of an XSD document — the value callers pass
  # back as the compile's `namespace:` option so generated models bind
  # their schema namespace (parse-side matching and emission both ride
  # it; see #1204). Rides Xsd.parse so the metaschema registration
  # preamble runs before the parse resolves attribute types.
  register_method(:target_namespace) do |xml|
    parsed = Lutaml::Xml::Schema::Xsd.parse(xml, validate_schema: false)
    schema = parsed.is_a?(Array) ? parsed.first : parsed
    schema&.target_namespace
  end

  register_method(:from_relaxng) do |rng, options = {}|
    Lutaml::Model::Schema::RngCompiler.to_models(rng, options)
  end

  register_method(:from_rnc) do |rnc, options = {}|
    Lutaml::Model::Schema::RncCompiler.to_models(rnc, options)
  end
end

# Register XML namespace registry with GlobalContext
Lutaml::Model::GlobalContext.register_format_registry(
  :xml, Lutaml::Xml::NamespaceClassRegistry.new
)

# Register W3C symbol types lazily: resolving one of these symbols
# loads the W3c module (whose own register_types! replaces the lazy
# entries with the real classes). The eager W3c require was the last
# load-time dependency on the XML namespace/type tree.
Lutaml::Xml::W3C_TYPE_CLASS_NAMES.each do |symbol, class_name|
  Lutaml::Model::Type.register(
    symbol,
    Lutaml::Model::TypeRegistry::LazyClass.new(class_name),
  )
end

# Auto-detection is now handled lazily by AdapterResolver on first use.
# No eager adapter selection at require time — libraries can configure
# their preferred adapter before any XML operations occur.
