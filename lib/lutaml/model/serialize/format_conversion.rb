# frozen_string_literal: true

module Lutaml
  module Model
    module Serialize
      # Handles format conversion methods for Serialize::ClassMethods
      #
      # Extracted from serialize.rb to improve code organization.
      # Provides methods for serializing/deserializing between formats.
      module FormatConversion
        # Static format entry points: interpolating :"as_#{format}" /
        # :"to_#{format}" allocated a String on every conversion.
        AS_METHODS = {
          hash: :as_hash,
          json: :as_json,
          toml: :as_toml,
          xml: :as_xml,
          yaml: :as_yaml,
        }.freeze
        DOCUMENT_METHODS = {
          hash: :to_hash,
          json: :to_json,
          toml: :to_toml,
          xml: :to_xml,
          yaml: :to_yaml,
        }.freeze
        # Options handed to the native XML emission seam when every
        # caller-supplied option has been resolved for the call.
        NATIVE_XML_EMPTY_OPTIONS = {}.freeze

        # Process mapping DSL for a format
        #
        # @param format [Symbol] The format (:xml, :json, etc.)
        # @param args [Array] Optional profile name (Symbol/String) naming a
        #   serialization mapping (#176); other arguments keep their
        #   historical no-op behavior
        # @param block [Proc] The DSL block to evaluate
        def process_mapping(format, *args, &block)
          name = args.first
          if name.is_a?(::Symbol) || name.is_a?(::String)
            return declare_serialization_mapping(format, name.to_sym, &block)
          end

          klass = ::Lutaml::Model::Config.mappings_class_for(format)
          existing = lutaml_cow_mapping_for_dsl!(format)
          mappings[format] = if existing.nil? || !existing.is_a?(klass)
                               klass.new
                             else
                               existing
                             end
          mappings[format].instance_eval(&block)

          if mappings[format].is_a?(Lutaml::Xml::Mapping)
            mappings[format].finalize(self)
          end

          @__lutaml_ractor_mappings_dirty__ = true
          post_process_mapping(format)
          # The block may have imported attributes into the class
          # (import_model_mappings), so the metadata snapshot follows
          # the block too, not only the mapping snapshot
          # (lutaml/lutaml#1927).
          publish_ractor_metadata!
        end

        # Declare a named serialization mapping (#176): a complete mapping
        # for one format, selectable per call via `mapping:`. Re-declaring
        # the same name replaces.
        def declare_serialization_mapping(format, name, &block)
          klass = ::Lutaml::Model::Config.mappings_class_for(format)
          mapping = klass.new
          mapping.instance_eval(&block)
          mapping.finalize(self) if mapping.is_a?(Lutaml::Xml::Mapping)
          post_process_mapping(format)
          lutaml_named_mappings[format][name] = mapping
          publish_ractor_mappings!
        end

        # Wire a runtime-constructed serialization mapping object under a
        # name (#176). The format is inferred from the mapping's class;
        # pass `format:` when the class does not identify one. `nil`
        # mapping removes the name (requires `format:`).
        def mapping(name, mapping_object, format: nil)
          if mapping_object.nil?
            raise ::ArgumentError, "removal requires format:" unless format

            lutaml_named_mappings[format].delete(name)
            return
          end

          format ||= format_of_mapping_object(mapping_object)
          klass = ::Lutaml::Model::Config.mappings_class_for(format)
          unless mapping_object.is_a?(klass)
            raise ::ArgumentError,
                  "mapping is a #{mapping_object.class} but the #{format} " \
                  "mapping class is #{klass}"
          end

          lutaml_named_mappings[format][name] = mapping_object
        end

        # Named serialization mappings declared for a format (#176).
        #
        # @param format [Symbol] The format
        # @return [Hash] name -> mapping (a shallow copy)
        def serialization_mappings(format)
          named = lutaml_named_mappings[format]
          named ? named.dup : {}
        end

        def lutaml_named_mappings
          @lutaml_named_mappings ||= ::Hash.new { |h, k| h[k] = {} }
        end

        # Resolve the `mapping:` selection option (#176) into the
        # transform seam option the transforms already read. A user-level
        # `mappings:` takes precedence; a nil `mapping:` selects the base
        # mapping. Mutates and returns options.
        def resolve_serialization_mapping_option(format, options)
          return options unless options.is_a?(::Hash) && options.key?(:mapping)

          selected = options.delete(:mapping)
          return options if selected.nil? || options.key?(:mappings)

          options[:mappings] = serialization_mapping_for(format, selected)
          options
        end

        # Hook for format-specific post-processing after mapping DSL evaluation.
        # XML overrides this to call check_sort_configs!.
        #
        # @param _format [Symbol] The format
        def post_process_mapping(_format)
          # No-op by default; XML overrides via prepend
        end

        # Deserialize from a format
        #
        # @param format [Symbol] The format to deserialize from
        # @param data [String, Object] The data to deserialize
        # @param options [Hash] Additional options
        # @return [Object] The deserialized model instance
        def from(format, data, options = {})
          resolve_serialization_mapping_option(format, options)

          # The rescue sits on the parse block, not the method, so cache
          # store failures propagate instead of becoming InvalidFormatError.
          #
          # The XML plan fast path runs INSIDE the cache block and leaves it
          # with `next`: ahead of the block it skipped the lookup, and a
          # method-level `return` skips the store write after the yield —
          # on the production leptris lane the conversion cache was never
          # consulted in either direction.
          result = with_conversion_cache(:from, format, data, options) do
            Instrumentation.instrument(:from, model: name, format: format) do
              if format == :xml && Lutaml::Model::Config.instance.xml_plan_fast_path
                fast = xml_plan_fast_path(data, options)
                next fast if fast
              end

              adapter_override = options[:adapter]
              adapter = resolve_adapter(format, options.delete(:adapter))

              raise Lutaml::Model::FormatAdapterNotSpecifiedError.new(format) if adapter.nil?

              # Resolve imports at the entry point of deserialization
              register = extract_register_id(options[:register])

              # Hook for format-specific pre-deserialization (e.g., XML mapping import resolution)
              pre_deserialize_hook(format, register)

              # Recursively resolve child model imports
              # This ensures the entire model tree is finalized before parsing
              ensure_child_imports_resolved!(register)

              if %i[jsonl yamls].include?(format) &&
                  self < ::Lutaml::Model::Collection &&
                  data.is_a?(::String) && adapter_override.nil?
                native = Lutaml::Native.stream_hydrate_collection(
                  self, format, data, options
                )
                next native unless native.equal?(Lutaml::Native::NOT_HANDLED)
              end

              if format == :json && adapter_override.nil? && data.is_a?(::String)
                native = Lutaml::Native.hydrate_json_source(
                  self, register, data, options
                )
                next native unless native.equal?(Lutaml::Native::NOT_HANDLED)
              end

              doc = adapter.parse(data, options)
              send("of_#{format}", doc, options)
            end
          rescue *format_error_types => e
            raise Lutaml::Model::InvalidFormatError.new(format, e.message)
          end
          log_transform(:from, format)
          result
        end

        # Hook for format-specific pre-deserialization logic.
        # XML overrides to resolve XML mapping imports.
        #
        # @param _format [Symbol] The format
        # @param _register [Symbol] The register
        def pre_deserialize_hook(_format, _register)
          # No-op by default; XML overrides via prepend
        end

        # Serialize-side plan fast path: same compiled plan, direct
        # leptris construction. Serialize-shaped plans only — custom
        # methods, polymorphism, unions, and spellings keep the
        # interpretive serializer.
        def xml_plan_fast_serialize(instance, options)
          return nil if options.key?(:only) || options.key?(:except) ||
            options.key?(:mappings) || options.key?(:adapter) ||
            options.key?(:_adapter_override) || options.key?(:xml_declaration) ||
            options.key?(:doctype) || options.key?(:omit_doctype) ||
            # prefix requests ride the interpretive writer's use_prefix
            # option (planner Tier-1) — the plan emission has no
            # option-aware spelling. The instance-level option prep
            # rewrites :prefix to :use_prefix before this gate.
            options.key?(:prefix) || options.key?(:use_prefix) ||
            options.key?(:namespaces) || options.key?(:mapper_class) ||
            !plan_serialization_options_supported?(options)

          # Editing rung 1: a complement requiring merge (residue or
          # namespace additions) cannot ride the compiled emission — it
          # records the exact complement capability clause and falls to
          # the interpretive serializer, which merges.
          if options.key?(:complement)
            complement = options[:complement]
            if complement.is_a?(Lutaml::Model::Complement) &&
                complement.merge_required?
              record_complement_serialize_clauses(complement)
              return nil
            end
          end
          if instance.respond_to?(:complement) && instance.complement&.merge_required?
            record_complement_serialize_clauses(instance.complement)
            return nil
          end

          # The deferred (:moxml) lane resolves its engine at call
          # time; a pinned lane answers its own engine (#1224).
          adapter = Lutaml::Model::Config.adapter_for(:xml)
          return nil unless adapter&.engine_name == :leptris
          # Adapter resolution loads the serving engine lazily; probe the
          # document constant only after the engine is resolved.
          return nil unless defined?(::Leptris::XML::Document)

          register = extract_register_id(options[:register])
          plan = Lutaml::Xml::Leptris::PlanCompiler.compile(self, register)
          return nil unless plan &&
            Lutaml::Xml::Leptris::PlanSerializer.serializable?(plan)

          # Namespaced plans ride the plan serializer too: the DOM
          # emission spells prefixed names and hoists declarations
          # (the #847 xmlns drop is fixed in PlanSerializer); any
          # unspellable shape answers nil there and falls back
          # interpretively.
          native = Lutaml::Native.emit_xml_source(
            self, register, instance, native_xml_emit_options(options)
          )
          return native unless native.equal?(Lutaml::Native::NOT_HANDLED)

          Lutaml::Xml::Leptris::PlanSerializer.call(
            instance, plan, register,
            pretty: options[:pretty] ? true : false,
            options: options
          )
        end

        # The native XML emission seam emits the compiled plan with no
        # option-dependent framing; its gate accepts only an empty option
        # hash (or an explicit non-pretty `:pretty`). `:register` and a
        # UTF-8 `:parse_encoding` are already resolved for this call — the
        # register travels as its own argument and the plan lane's default
        # encoding is UTF-8 — so they are stripped from a copy of the
        # options. Every other option stays in place for the gate to
        # reject. The caller's hash is never mutated: a nil return from
        # this lane falls back to the interpretive writer with its options
        # intact (#2161).
        def native_xml_emit_options(options)
          return options if options.empty?

          strip_register = options.key?(:register)
          parse_encoding = options[:parse_encoding]
          strip_parse_encoding = !options.key?(:encoding) &&
            options.key?(:parse_encoding) &&
            (parse_encoding.nil? ||
             (parse_encoding.is_a?(::String) &&
              parse_encoding.casecmp?("UTF-8")))
          return options unless strip_register || strip_parse_encoding

          cleaned = options.dup
          cleaned.delete(:register) if strip_register
          cleaned.delete(:parse_encoding) if strip_parse_encoding
          cleaned.empty? ? NATIVE_XML_EMPTY_OPTIONS : cleaned
        end

        def record_complement_serialize_clauses(complement)
          return unless defined?(Lutaml::Xml::Leptris::ComplementScanner)

          Lutaml::Xml::Leptris::ComplementScanner.record_complement(complement)
        end

        # Whether every serialization option the plan lane accepts has
        # implemented semantics in DocumentOutput::Options — anything
        # else keeps the interpretive writer so no option is silently
        # ignored.
        def plan_serialization_options_supported?(options)
          if options.key?(:encoding) && !options[:encoding].nil? &&
              !options[:encoding].is_a?(::String)
            return false
          end
          if options.key?(:parse_encoding) && !options[:parse_encoding].nil? &&
              !options[:parse_encoding].is_a?(::String)
            return false
          end
          if options.key?(:indent) &&
              !(options[:indent].is_a?(::Integer) && options[:indent] >= 0)
            return false
          end
          if options.key?(:line_ending) &&
              !["\n", "\r\n"].include?(options[:line_ending])
            return false
          end

          if options.key?(:declaration)
            value = options[:declaration]
            return false unless value.nil? || value == true || value == false ||
              value == :preserve ||
              (value.is_a?(::String) && ["1.0", "1.1"].include?(value))
          end
          if options.key?(:standalone) &&
              ![true, false, "yes", "no", :preserve].include?(
                options[:standalone],
              )
            return false
          end

          true
        end

        # Whole-document native materialization (Phase 5): compile the
        # mapping into a Leptris descriptor plan and hydrate from one
        # plan walk. Only when the resolved XML adapter is leptris-
        # backed, the model fully compiles, and no path-affecting
        # options are present; anything else falls back to the
        # interpretive pipeline.
        def xml_plan_fast_path(data, options)
          return nil if options.key?(:adapter) || options.key?(:only) ||
            options.key?(:except) || options.key?(:mappings) ||
            options.key?(:register)
          # A declared model class (the `model` macro) is hydrated by the
          # interpretive transformer, which instantiates the declared
          # class and writes through its accessors; the plan hydrator's
          # construction machinery is Serializable-bound and would build
          # the declaring class instead (#1208).
          return nil if model && model != self

          adapter = Lutaml::Model::Config.adapter_for(:xml)
          return nil unless adapter&.engine_name == :leptris
          # Adapter resolution loads the serving engine lazily; the
          # descriptor constant exists only after that load, so probe it
          # here rather than before adapter resolution.
          return nil unless defined?(::Leptris::XML::Descriptor)

          register = extract_register_id(nil)
          # Deferred XML mapping imports resolve before a plan compiles
          # from the mapping: in the main Ractor that is the resolution
          # itself; a worker reads the published snapshot and refuses one
          # that still has pending imports instead of compiling a plan
          # that silently drops them (lutaml/lutaml#1927). Resolved
          # mappings answer from the imported flag.
          mappings[:xml]&.ensure_mappings_imported!(register)
          # A type-only model's own error (validate_document) precedes
          # parsing on the interpretive path; the strict parse below
          # would answer a format error first.
          return nil unless root?(register)

          plan = Lutaml::Xml::Leptris::PlanCompiler.compile(self, register)
          return nil unless plan

          # strict: the from_xml contract raises on malformed input —
          # the FFI lane parses leniently by default and would answer a
          # best-effort tree where every other adapter raises. The
          # kwarg spellings vary by engine vintage (strict: landed
          # after 1.9.353, recover: on 1.9.344+), so probe the resolved
          # parse method and pass the strictest spelling it accepts.
          document = ::Leptris::XML.parse(data.to_s, **leptris_strict_kwargs)
          root = document.root
          return nil if root.nil?
          return nil unless root.name == plan[:tree][:name]
          return nil if Lutaml::Xml::Leptris::PlanHydrator.xsi_nil_below_root?(root)

          report = Lutaml::Xml::Leptris::ComplementScanner.scan(document, plan)
          if report.residue?
            Lutaml::Xml::Leptris::ComplementScanner.record_clauses(
              report.clauses,
            )
            return nil
          end

          # Native XML plan lane: a clean document on a compiled plan is
          # the native lane's input when the lane selects it. Child
          # complements (residue below a modeled child) attach only
          # through the Ruby hydrator, so their presence keeps this
          # document on the Ruby lane. Ineligible shapes fall back to the
          # Ruby hydrator below by name.
          if report.child_complements.empty?
            native = Lutaml::Native.hydrate_xml_source(
              self, register, data.to_s, options
            )
            unless native.equal?(Lutaml::Native::NOT_HANDLED)
              assign_native_plan_order(native, plan, root)
              Lutaml::Xml::Leptris::PlanHydrator.record_root_metadata(
                native, root, self, register,
                declaration_plan_mode: options.fetch(
                  :import_declaration_plan, :eager
                )
              )
              Lutaml::Xml::Leptris::ComplementScanner.attach_clean(
                native, report.complement
              )
              record_document_metadata(native, data, options, adapter)
              return native
            end
          end

          instance = Lutaml::Xml::Leptris::PlanHydrator.call(self, plan,
                                                             plan[:descriptor].walk(root),
                                                             node: root,
                                                             register: register,
                                                             child_complements:
                                                               report.child_complements,
                                                             declaration_plan_mode:
                                                               options.fetch(
                                                                 :import_declaration_plan, :eager
                                                               ))
          # Residue the scan recorded for an element whose instance did
          # not claim it: the interpretive lane parses the document
          # instead, so nothing is dropped silently.
          unless report.child_complements.empty?
            report.child_complements.each_value do |complement|
              Lutaml::Xml::Leptris::ComplementScanner.record_complement(
                complement,
              )
            end
            return nil
          end
          Lutaml::Xml::Leptris::ComplementScanner.attach_clean(
            instance, report.complement
          )
          record_document_metadata(instance, data, options, adapter)
          instance
        rescue ::Leptris::XML::ParseError => e
          raise Lutaml::Model::InvalidFormatError.new(:xml, e.message)
        end

        # The parser's per-instance order summaries and pristine-mutation
        # state for a native-hydrated root. The extension constructs the
        # model instances; the document-order record is rebuilt here from
        # the parsed engine nodes (the PlanHydrator contract: every
        # instance carries element_order when tracking is on).
        def assign_native_plan_order(instance, plan, root)
          tracking = Lutaml::Model::Config.instance.element_order_tracking

          intern = {}
          stack = [[plan, root, instance]]
          until stack.empty?
            compiled_plan, node, model = stack.pop
            next unless node && model.is_a?(::Lutaml::Model::Serialize)

            model.clear_mutated_after_parse!
            if tracking
              model.element_order =
                Lutaml::Xml::Leptris::PlanOrder.build(node, intern)
            end
            children = node.children
            next unless children

            rows = nested_rows_for(compiled_plan)
            next if rows.empty?

            by_name = {}
            children.each do |child|
              next unless child.is_a?(::Leptris::XML::Element)

              (by_name[child.name.to_s] ||= []) << child
            end
            rows.each do |row|
              matched = by_name[row[:wire]]
              next unless matched

              value = model.public_send(row[:attribute])
              items = row[:collection] ? Array(value) : [value]
              items.each_with_index do |child_model, index|
                child_node = matched[index]
                break unless child_node && child_model

                stack << [row[:plan], child_node, child_model]
              end
            end
          end
        end

        def nested_rows_for(compiled_plan)
          compiled_plan[:native_order_rows] ||= begin
            rows = []
            children = compiled_plan[:tree][:children] || []
            (compiled_plan[:rows] || []).each_with_index do |entry, index|
              _rule, attr, kind = entry
              next unless kind == :nested

              tree_row = children[index]
              child_tree = tree_row && tree_row[:plan]
              next unless child_tree

              child_class = child_tree[:mapping]&.mapper_class
              child_register = child_tree[:mapping_register]
              child_plan = child_class && Lutaml::Xml::Leptris::PlanCompiler.compile(
                child_class, child_register
              )
              rows << {
                wire: tree_row[:name].to_s,
                attribute: attr.name,
                collection: attr.collection?,
                plan: child_plan,
              }
            end
            rows.freeze
          end
        end

        # The document metadata a round trip replays: the interpretive
        # parse records the encoding and the doctype in validate_document
        # and the XML declaration in apply_xml_mapping. The plan lane
        # parses ahead of both, so a plan-hydrated root re-emitted without
        # the prolog the interpretive writer replays — the declaration and
        # doctype rows of the lane-divergence audit (#1360). Public on the
        # class: the direct consumer surface (PlanWalk) records the same
        # metadata as from_xml's fast path.
        #
        # A declaration is recorded only when the input had one: the
        # declaration-absent marker is a walk-side bookkeeping record with
        # no writer behavior (no declaration means no prolog either way),
        # and the writer's declaration state participates in the stored
        # plan's root re-declaration — carrying the marker would change
        # the output of declaration-absent documents.
        def record_document_metadata(instance, data, options = {}, adapter = nil)
          source = data.to_s
          declaration = Lutaml::Xml::DeclarationHandler.extract_xml_declaration(source)
          instance.xml_declaration = declaration if declaration[:had_declaration]
          adapter ||= Lutaml::Model::Config.adapter_for(:xml)
          doctype = adapter&.extract_doctype_from_xml(source)
          instance.doctype = doctype if doctype
          instance.encoding = Lutaml::Xml::Document.encoding(source, options)
        end

        def leptris_strict_kwargs
          params = ::Leptris::XML.method(:parse).parameters
            .map { |_, key| key }
          kwargs = {}
          kwargs[:recover] = false if params.include?(:recover)
          kwargs[:strict] = true if params.include?(:strict)
          kwargs
        end

        # Get list of error types that can be raised during format parsing.
        # Core errors are always included; format-specific errors come from
        # FormatRegistry registrations.
        #
        # Performance: Cached base types + lazy TOML lookup. Tomlib::ParseError
        # is lazily loaded, so we check for it on each call rather than caching
        # a stale nil reference.
        #
        # @return [Array<Class>] List of error classes
        def format_error_types
          # Resolved per call, not memoized: adapter engines load lazily,
          # and a cache built before an engine loads permanently drops
          # that engine's parse errors from the rescue list (an
          # REXML::ParseException leaked un-wrapped when any earlier
          # parse ran before rexml was required). The constantize pass
          # is a handful of lookups — negligible against a parse.
          compatibility = Lutaml::Model::RuntimeCompatibility
          errors = [
            compatibility.safe_constantize("Psych::SyntaxError"),
            compatibility.safe_constantize("JSON::ParserError"),
            NoMethodError,
            TypeError,
            ArgumentError,
          ]

          FormatRegistry.all.each_value do |info|
            next unless info[:error_types]

            info[:error_types].each do |error_class|
              errors << if error_class.is_a?(String)
                          compatibility.safe_constantize(error_class)
                        else
                          error_class
                        end
            end
          end

          # Legacy TOML error types are lazy, so check them on each call.
          toml_errors = Array(compatibility.safe_constantize("TomlRB::ParseError"))
          tomllib_err = compatibility.safe_constantize("Tomlib::ParseError")
          toml_errors << tomllib_err if tomllib_err
          teptris_err = compatibility.safe_constantize("Teptris::ParseError")
          toml_errors << teptris_err if teptris_err

          (errors + toml_errors).compact
        end

        # Create a model instance from a parsed document
        #
        # @param format [Symbol] The format
        # @param doc [Object] The parsed document
        # @param options [Hash] Additional options
        # @return [Object] The model instance
        def of(format, doc, options = {})
          resolve_serialization_mapping_option(format, options)

          if doc.is_a?(Array) && !array_passthrough_format?(format) &&
              !vobject_component_list?(format, doc)
            return doc.map { |item| send(:"of_#{format}", item) }
          end

          register = extract_register_id(options[:register])

          # Hook for format-specific document validation (e.g., XML root/encoding/doctype)
          validate_document(format, doc, options, register)

          options[:register] = register

          transformer = Lutaml::Model::Config.transformer_for(format)
          transformer.data_to_model(self, doc, format, options)
        end

        # Hook for format-specific document validation.
        # XML overrides to validate root mapping and extract encoding/doctype.
        #
        # @param _format [Symbol] The format
        # @param _doc [Object] The parsed document
        # @param _options [Hash] Options hash (may be modified)
        # @param _register [Symbol] The register
        def validate_document(_format, _doc, _options, _register)
          # No-op by default; XML overrides via prepend
        end

        # A flat vObject component list is one document. A nested array
        # (such as as_vobject applied to an array of models) is a batch.
        def vobject_component_list?(format, doc)
          format == :vobject && doc.all? do |entry|
            entry.is_a?(::Hash) && entry.key?(:entries)
          end
        end

        # Whether this format+model combination requires the parsed array
        # to pass through to the transformer as a whole (not split per element).
        # YAMLS with sequence definitions needs the full document array.
        #
        # @param format [Symbol] The format
        # @return [Boolean]
        def array_passthrough_format?(format)
          return true if format == :jsonl

          if format == :yamls
            mapping = mappings[format]
            return true if mapping.is_a?(Lutaml::Yamls::Adapter::Mapping) && mapping.yamls_sequence
          end

          false
        end

        # Serialize a model instance to a format
        #
        # @param format [Symbol] The format to serialize to
        # @param instance [Object] The model instance
        # @param options [Hash] Additional options
        # @option options [Symbol, String, Boolean] :prefix XML namespace prefix control
        #   - nil (default): Preserve input format during round-trip
        #   - true: Force prefix format using namespace's prefix_default
        #   - :default: Force default namespace format (no prefix on element)
        #   - String: Use custom prefix string (e.g., 'custom')
        #   For round-trip fidelity, the original namespace URI (alias or canonical)
        #   is always preserved when available, regardless of this option.
        # @return [String] The serialized output
        def to(format, instance, options = {})
          resolve_serialization_mapping_option(format, options)

          # Editing rung 3: a full render of a key-value compiled lane is
          # the delta baseline — arm dirty tracking and retire stale
          # dirty entries before the conversion-cache key is computed so
          # the cached digest is stable across the render.
          if instance.is_a?(Lutaml::Model::Serialize) &&
              Lutaml::Model::Delta.supported_format?(format)
            Lutaml::Model::Delta.prepare_full_render(instance)
          end

          # The rescue sits on the parse block, not the method, so cache
          # store failures propagate instead of becoming InvalidFormatError.
          result = with_conversion_cache(:to, format, instance, options) do
            # Ruby's JSON generator hands #to_json its own JSON::State rather
            # than an options hash. It carries no LutaML options, but it does
            # carry the surrounding indent context, so it is forwarded to the
            # adapter unchanged instead of being read like a Hash -- json 3.0
            # removed JSON::State#[].
            options = Serialize.wrap_generator_state(options)
            generator_state = options.delete(Serialize::GENERATOR_STATE_KEY)

            if Lutaml::Context.main? && Instrumentation.enabled?
              Instrumentation.instrument(:to, model: name, format: format) do
                serialize_to_value(format, instance, options, generator_state)
              end
            else
              serialize_to_value(format, instance, options, generator_state)
            end
          end

          if instance.is_a?(Lutaml::Model::Serialize)
            Lutaml::Model::Delta.finish_full_render(instance)
          end
          log_transform(:to, format)
          result
        end

        # Main's behaviour differs per ADAPTER, not per option, so this follows
        # the adapter rather than trying to translate option names:
        #   stdlib  honours script_safe / ascii_only / pretty -> give it the state
        #   Oj      ignores them all and uses its own escape_mode -> give it none
        #   others  reach the stdlib generator underneath -> give them the options
        def forward_options(document, generator_state, options)
          return options if generator_state.nil?

          if declares?(document, :accepts_generator_state?)
            generator_state
          elsif declares?(document, :ignores_generator_options?)
            options
          elsif generator_state.respond_to?(:to_h)
            options.merge(generator_state.to_h)
          else
            options
          end
        end

        def declares?(document, predicate)
          document.respond_to?(predicate) && document.public_send(predicate)
        end

        # Hook for format-specific options preparation before serialization.
        # XML overrides to handle prefix, namespace overrides, declaration plan.
        #
        # @param _format [Symbol] The format
        # @param _instance [Object] The model instance
        # @param options [Hash] The options hash
        # @return [Hash] The modified options hash
        def prepare_to_options(_format, _instance, options)
          options
        end

        # Convert a model instance to format-specific data structure
        #
        # @param format [Symbol] The format
        # @param instance [Object] The model instance
        # @param options [Hash] Additional options
        # @return [Object] The format-specific data structure
        def as(format, instance, options = {})
          resolve_serialization_mapping_option(format, options)

          if instance.is_a?(Array)
            # Collection subclasses that declare scalar key-value mappings
            # serialize hash-shaped (#1086): their rules include
            # non-instance keys, so the per-item map would silently drop
            # them. Plain Arrays and legacy collections (instances-only
            # mappings) keep the per-item map.
            if instance.is_a?(Lutaml::Model::Collection) &&
                !collection_structured_format?(format) &&
                collection_has_scalar_mappings?(format)
              # fall through to the rule walk below
            else
              return instance.map { |item| public_send(:"as_#{format}", item) }
            end
          end

          unless instance.is_a?(model)
            msg = "argument is a '#{instance.class}' but should be a '#{model}'"
            raise Lutaml::Model::IncorrectModelError, msg
          end

          # Resolve imports at the start of serialization
          register = extract_register_id(options[:register])

          # Hook for format-specific pre-serialization (e.g., XML mapping import resolution)
          pre_serialize_hook(format, register)

          # Recursively resolve child model imports
          ensure_child_imports_resolved!(register)

          options[:register] = register

          if instance.is_a?(Lutaml::Model::Serialize) &&
              Lutaml::Model::Delta.supported_format?(format)
            Lutaml::Model::Delta.prepare_full_render(instance)
          end

          transformer = Lutaml::Model::Config.transformer_for(format)
          result = transformer.model_to_data(self, instance, format, options)

          if instance.is_a?(Lutaml::Model::Serialize)
            Lutaml::Model::Delta.finish_full_render(instance)
          end

          result
        end

        # Whether the bound Collection class declares key-value mappings
        # beyond its instance collection rule (#1086). Such mappings make
        # the document hash-shaped (instance key plus scalar keys) instead
        # of the legacy bare items array.
        def collection_has_scalar_mappings?(format)
          return false unless model < Lutaml::Model::Collection

          mappings = model.mappings_for(format)
          instance_name = model.instance_name
          mappings.mappings.any? { |rule| rule.to != instance_name }
        rescue StandardError
          false
        end

        # Hook for format-specific pre-serialization logic.
        # XML overrides to resolve XML mapping imports.
        #
        # @param _format [Symbol] The format
        # @param _register [Symbol] The register
        def pre_serialize_hook(_format, _register)
          # No-op by default; XML overrides via prepend
        end

        # Define key-value mappings for multiple formats.
        # Uses FormatRegistry to discover key-value formats dynamically,
        # falling back to Config::KEY_VALUE_FORMATS for bootstrap.
        #
        # @param block [Proc] The DSL block
        def key_value(&block)
          formats = if FormatRegistry.formats.any?
                      FormatRegistry.key_value_formats
                    else
                      Lutaml::Model::Config::KEY_VALUE_FORMATS
                    end

          formats.each do |format|
            # The helper may replace @mappings mid-flight (CoW
            # fork); bind it to a local before indexing, or the
            # element assignment lands on the abandoned hash.
            mapping = lutaml_cow_mapping_for_dsl!(format) ||
              Lutaml::KeyValue::Mapping.new(format)
            mappings[format] = mapping
            mapping.instance_eval(&block)
            mapping.finalize(self)
          end
          @__lutaml_ractor_mappings_dirty__ = true
          publish_ractor_metadata!
        end

        # Define RDF mappings for multiple formats (Turtle, JSON-LD, etc.).
        # Discovers RDF formats dynamically from FormatRegistry.
        #
        # @param block [Proc] The DSL block
        def rdf(&block)
          Lutaml::Model::FormatRegistry.rdf_formats.each do |format|
            lutaml_cow_fork!(:mappings)
            mappings[format] = Lutaml::Rdf::Mapping.new
            mappings[format].instance_eval(&block)
            @__lutaml_ractor_mappings_dirty__ = true
          end
        end

        # Get resolved mapping for a format
        #
        # Delegates to TransformationRegistry for centralized caching
        # (Single Source of Truth - Phase 11.5).
        #
        # Register resolution: If the caller passes a parent register (e.g., :default)
        # but this class declares its own `lutaml_default_register`, the child's
        # register takes precedence. This ensures mappings are resolved in the
        # correct context for cross-register embedding.
        #
        # @param format [Symbol] The format (:xml, :json, :yaml, :toml, :hash)
        # @param register [Symbol, Register, nil] The register for import resolution
        # @return [Mapping, nil] The resolved mapping or nil
        def mappings_for(format, register = nil)
          resolved_register = Lutaml::Model::Register.resolve_for_child(self,
                                                                        register)
          TransformationRegistry.instance.get_or_build_mapping(self, format,
                                                               resolved_register)
        end

        # Generate default mappings for a format
        #
        # @param format [Symbol] The format
        # @return [Mapping] The default mapping
        def default_mappings(format)
          klass = ::Lutaml::Model::Config.mappings_class_for(format)
          mappings = klass.new

          mappings.tap do |mapping|
            attributes&.each_key do |name|
              mapping.map_element(
                name.to_s,
                to: name,
              )
            end

            # DO NOT auto-generate root element for XML
            # Models without an explicit xml block should be type-only models
            # If a root element is needed, declare it explicitly in xml block
          end
        end

        # Resolve a mapping selection (#176): a registered profile name
        # or a mapping instance of the format, validated. Schema
        # generation and other mapping consumers share this resolution.
        #
        # @param format [Symbol] The format
        # @param selected [Symbol, String, Mapping] The selection
        # @return [Mapping] The resolved mapping
        def serialization_mapping_for(format, selected)
          if selected.is_a?(::Symbol) || selected.is_a?(::String)
            name = selected.to_sym
            named = lutaml_named_mappings[format]
            return named[name] if named.key?(name)

            raise Lutaml::Model::UnknownMappingError.new(name, format)
          end

          klass = ::Lutaml::Model::Config.mappings_class_for(format)
          return selected if selected.is_a?(klass)

          raise ::ArgumentError,
                "mapping must be a #{klass} or a registered profile " \
                "name, got #{selected.class}"
        end

        private

        # The serialization body shared by the instrumented and the
        # instrumentation-off paths of #to.
        def serialize_to_value(format, instance, options, generator_state)
          adapter_override = options.delete(:adapter)
          options[:_adapter_override] = true if adapter_override
          if %i[jsonl yamls].include?(format) &&
              adapter_override.nil? &&
              instance.is_a?(::Lutaml::Model::Collection)
            fast = Lutaml::Native.stream_emit_collection(instance, format, options)
            return fast unless fast.equal?(Lutaml::Native::NOT_HANDLED)
          end
          if format == :json && generator_state.nil? &&
              adapter_override.nil? &&
              instance.is_a?(Lutaml::Model::Serialize)
            native_register = instance.lutaml_register ||
              Lutaml::Model::Config.default_register
            fast = Lutaml::Native.emit_json_source(
              self, native_register, instance, options
            )
            return fast unless fast.equal?(Lutaml::Native::NOT_HANDLED)
          end
          if format == :xml && Lutaml::Model::Config.instance.xml_plan_fast_path
            fast = xml_plan_fast_serialize(instance, options)
            return fast if fast
          end
          value = public_send(AS_METHODS[format] || :"as_#{format}",
                              instance, options)
          adapter = resolve_adapter(format, adapter_override)

          # Hook for format-specific options preparation (e.g., XML prefix/namespace/declaration)
          options = prepare_to_options(format, instance, options)

          # The standard Hash adapter's to_hash is the identity on the
          # hash as_hash returned; skip the document wrapper.
          if format == :hash &&
              adapter.equal?(::Lutaml::KeyValue::Adapter::Hash::StandardAdapter)
            return value
          end

          document = adapter.new(value, register: options[:register])

          document.public_send(
            DOCUMENT_METHODS[format] || :"to_#{format}",
            forward_options(document, generator_state, options),
          )
        end

        def format_of_mapping_object(mapping_object)
          format = ::Lutaml::Model::FormatRegistry.formats.find do |f|
            ::Lutaml::Model::FormatRegistry.mappings_class_for(f) ==
              mapping_object.class
          end
          return format if format

          raise ::ArgumentError,
                "cannot infer the format of a #{mapping_object.class}; " \
                "pass format:"
        end

        # Resolve adapter class for a format operation.
        #
        # @param format [Symbol] the format name
        # @param adapter_override [Symbol, Class, nil] per-operation adapter override
        # @return [Class, nil] the adapter class
        def resolve_adapter(format, adapter_override)
          if adapter_override.is_a?(Class)
            adapter_override
          elsif adapter_override
            AdapterResolver.resolved_adapter_class(format, adapter_override)
          else
            AdapterResolver.adapter_for(format)
          end
        end

        # Emit a Precono::LogEvent on the declared lutaml.transform channel.
        # The default channel handler is NullHandler, so telemetry is opt-in.
        def log_transform(direction, format)
          return unless Diagnostics.channel_logging_enabled?

          Diagnostics.log(
            "lutaml.transform",
            level: "debug",
            message: "Transformed #{direction}",
            attributes: { "direction" => direction.to_s,
                          "format" => format.to_s },
          )
        end
      end
    end
  end
end
