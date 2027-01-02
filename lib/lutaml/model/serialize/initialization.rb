# frozen_string_literal: true

module Lutaml
  module Model
    module Serialize
      # Handles initialization and namespace methods for Serialize::ClassMethods
      #
      # Extracted from serialize.rb to improve code organization.
      # Provides methods for class initialization and namespace handling.
      module Initialization
        RACTOR_ATTRIBUTES_SLOT = :__lutaml_model_ractor_attributes__
        RACTOR_CHOICES_SLOT = :__lutaml_model_ractor_choice_attributes__
        ENSURE_IMPORTS_DEPTH_SLOT = :__lutaml_model_ensure_imports_depth__

        # The published metadata of a model with no attributes, choices or
        # register records, and the published mappings of a model with no
        # mappings. Class definition runs inside the autoload chain of the
        # declaring file; the empty cases are the common class-header and
        # first-attribute states, so they share these frozen snapshots
        # instead of building and copy-publishing equivalent payloads.
        EMPTY_RACTOR_METADATA = {
          attributes: {}.freeze,
          choice_attributes: [].freeze,
          register_records: {}.freeze,
        }.freeze
        EMPTY_RACTOR_MAPPINGS = {}.freeze

        # Resolved at load time (this file loads in the main Ractor): on
        # Ruby 3.3 a worker cannot trigger an autoload require (#1866),
        # and the import contract error must be raisable from a worker.
        RACTOR_IMPORT_ERROR = Lutaml::Model::Error

        # Class-level namespace getter/setter.
        #
        # No-op by default. When XML format is loaded, this is overridden
        # via prepend to provide XML namespace handling.
        #
        # @param _ns_class [Class, nil] Namespace class (handled by format modules)
        # @return [Class, nil] the namespace class
        def namespace(_ns_class = nil)
          @namespace_class
        end

        # Get the namespace URI for this Model
        #
        # @return [String, nil] the namespace URI
        def namespace_uri
          nil
        end

        # Get the default namespace prefix for this Model
        #
        # @return [String, nil] the namespace prefix
        def namespace_prefix
          nil
        end

        # Set the register context for this Model class.
        #
        # This is called by Register#register_model to ensure the class
        # knows its register context for proper instance initialization.
        #
        # @param register_id [Symbol] The register ID
        # @return [void]
        def set_register_context(register_id)
          return if instance_variable_defined?(:@register)

          @register = register_id
        end

        # Get or set the default register for this Model class.
        #
        # Override in subclasses to specify a preferred default register context.
        # This allows versioned schemas (e.g., MML v2, v3) to use their own
        # register by default when instances are created without explicit register.
        #
        # @return [Symbol, nil] The default register ID or nil to use Config.default_register
        #
        # @example
        #   module Mml
        #     class V2Base < Lutaml::Model::Serializable
        #       def self.lutaml_default_register
        #         :mml_v2
        #       end
        #     end
        #   end
        #
        #   class Mml::V2::Math < V2Base
        #     # Mml::V2::Math.new uses :mml_v2 by default
        #   end
        def lutaml_default_register
          nil
        end

        # Handle inheritance by copying parent's configuration
        #
        # @param subclass [Class] The inheriting class
        def inherited(subclass)
          super
          subclass.initialize_attrs(self)
        end

        # Handle inclusion by extending with ClassMethods
        #
        # @param base [Class] The including class
        def included(base)
          base.extend(ClassMethods)
          base.initialize_attrs(self)
        end

        # Copy-on-write structure status. Two bits per structure
        # (mappings, attributes, choices, registers): 0 = inherited and
        # shared with the source class, 1 = owned and private (safe to
        # mutate in place), 2 = owned but shared with subclasses (fork
        # before mutating so they keep the pre-mutation state).
        LUTAML_COW_STRUCTURES = %i[mappings attributes choices registers].freeze

        # Initialize class attributes from a source class
        #
        # @param source_class [Class] The source class to copy from
        def initialize_attrs(source_class)
          if source_class.equal?(self)
            # A subclass that says `include Lutaml::Model::Serialize`
            # again re-enters this hook with itself as the source. It
            # already carries the state `inherited` installed, and the
            # eager implementation re-copied that state; here it must
            # survive untouched, so only a brand-new class initializes.
            initialize_empty_attrs if @attributes.nil?
          else
            @mappings = source_class.mappings
            parent_mappings_snapshot = source_class.instance_variable_get(
              :@__lutaml_ractor_mappings__,
            )
            if parent_mappings_snapshot && Lutaml::Context.main?
              @__lutaml_ractor_mappings__ = parent_mappings_snapshot
            end
            @__lutaml_ractor_mappings_dirty__ = false
            @attributes = source_class.class_attributes
            @choice_attributes = source_class.class_choice_attributes
            @register_records = source_class.register_records
            @lutaml_cow_status = 0
            # The structures this class inherited are about to gain a
            # second referencer (the new subclass). Every ancestor whose
            # current object for a structure is the object being shared
            # must flip from owned-private to owned-shared, or its next
            # in-place mutation would leak into the new subclass. The
            # loops are inline: this runs at every class header,
            # including the innermost frame of a deep autoload chain.
            structure_index = 0
            while structure_index < LUTAML_COW_STRUCTURES.length
              structure = LUTAML_COW_STRUCTURES[structure_index]
              shared = lutaml_cow_structure(structure)
              klass = source_class
              while klass
                if klass.lutaml_cow_structure(structure).equal?(shared) &&
                    klass.lutaml_cow_status(structure) == 1
                  klass.lutaml_cow_set_status!(structure, 2)
                end
                break unless klass.is_a?(Class)

                klass = klass.superclass
                break unless klass.include?(Lutaml::Model::Serialize)
              end
              structure_index += 1
            end
            # A choice binds its owning class and stamps itself onto
            # the attribute options, so a subclass must rebind its
            # choices to itself. Models without choices — the vast
            # majority — keep sharing the empty array.
            lutaml_cow_fork!(:choices) if @choice_attributes&.any?
          end
          model(self)
          publish_ractor_metadata!
        end

        def initialize_empty_attrs
          # `Liquefiable` may already have created the mapping store
          # before this class included `Serialize`; that state is the
          # class's own and must survive initialization.
          @mappings ||= {}
          @attributes ||= {}
          @choice_attributes ||= []
          @register_records ||= ::Hash.new do |hash, key|
            hash[key] = { attributes: {}, choice_attributes: [] }
          end
          @lutaml_cow_status = Lutaml::Model::Serialize::Initialization
            .lutaml_cow_status_for(1)
          publish_ractor_metadata!
        end

        # Status value for every structure, encoded per structure
        def self.lutaml_cow_status_for(state)
          LUTAML_COW_STRUCTURES.each_index.sum do |i|
            state << (i * 2)
          end
        end

        def lutaml_cow_status(structure)
          shift = LUTAML_COW_STRUCTURES.index(structure) * 2
          ((@lutaml_cow_status || 0) >> shift) & 3
        end

        # Pack one structure's state back into the status word
        def lutaml_cow_set_status!(structure, state)
          shift = LUTAML_COW_STRUCTURES.index(structure) * 2
          @lutaml_cow_status = ((@lutaml_cow_status || 0) & ~(3 << shift)) |
            (state << shift)
        end

        def lutaml_cow_structure(structure)
          case structure
          when :mappings then @mappings
          when :attributes then @attributes
          when :choices then @choice_attributes
          when :registers then @register_records
          end
        end

        # Replace a shared structure with a class-owned copy. The copy
        # becomes the snapshot for every existing subclass, which is what
        # keeps post-fork mutations invisible to them (the eager-copy
        # semantics).
        #
        # Public on purpose: code that mutates `mappings`, `attributes`,
        # `choices` or `registers` outside the DSL — sibling classes pruning
        # inherited elements (relaton's Item-header prunes) or importing
        # models — must fork the structure first, or the mutation lands on
        # the object shared with the superclass and every sibling class.
        def lutaml_cow_fork!(structure)
          return if lutaml_cow_status(structure) == 1

          # The merged attribute view is built from the structures
          # below; a replacement makes any cached merge stale.
          @merged_attributes_cache = nil
          @delta_arming_read_plans = nil
          @collection_consolidation_attributes = nil
          @__lutaml_ractor_mappings_dirty__ = true if structure == :mappings
          case structure
          when :mappings
            # Entries are shared with the source class as well as the
            # hash itself: a sibling inheriting the same object must
            # not see this class's DSL. Copying every entry here is
            # the lazy equivalent of the eager snapshot the previous
            # implementation took in `inherited`.
            @mappings = Utils.deep_dup(@mappings) || {}
          when :attributes
            @attributes = Utils.deep_dup(@attributes) || {}
          when :choices
            # Choice duplication rebinds Attribute objects through
            # `attributes`, so the attributes fork must land first.
            lutaml_cow_fork!(:attributes)
            @choice_attributes = deep_duplicate_choice_attributes(self)
          when :registers
            @register_records = Utils.deep_dup(@register_records) ||
              ::Hash.new do |hash, key|
                hash[key] = { attributes: {}, choice_attributes: [] }
              end
          end
          lutaml_cow_set_status!(structure, 1)
        end

        # Return the mapping object a format DSL may mutate. Forking
        # the mappings structure copies every entry, so the object
        # returned here is this class's own.
        def lutaml_cow_mapping_for_dsl!(format)
          lutaml_cow_fork!(:mappings)
          @mappings[format]
        end

        # Return the register record a format DSL may mutate. The
        # register store is copy-on-write, so write access forks it
        # away from the parent class before handing out the record.
        def register_record_for_dsl!(register_id)
          lutaml_cow_fork!(:registers)
          @register_records[register_id] ||= { attributes: {},
                                               choice_attributes: [] }
        end

        # Deep duplicate choice attributes from a source class
        #
        # @param source_class [Class] The source class
        # @return [Array] The duplicated choice attributes
        def deep_duplicate_choice_attributes(source_class, register = nil)
          choice_attrs = Array(source_class.choice_attributes)
          choice_attrs.map do |choice_attr|
            choice_attr.deep_duplicate(self, register)
          end
        end

        # Get all attributes for this model
        #
        # Merges class-level attributes with register-specific attributes.
        # Memoized per register: this is on the per-element deserialization
        # hot path, and the merged hash is stable until an attribute, import
        # or register record mutates (those clear @merged_attributes_cache).
        #
        # @param register [Symbol, nil] The register context
        # @return [Hash] The attributes hash
        def attributes(register = nil)
          return ractor_attributes(register) unless Lutaml::Context.main?

          # Cache hit first: a filled entry can only exist after imports
          # were ensured for that register (the fill path below runs
          # ensure_imports! first), and mutations that invalidate the
          # merge clear @merged_attributes_cache. The lookup was walked
          # per rule application (751k per ISO-13849 parse).
          if @register_records&.any?
            register_id = extract_register_id(register)
            cached = (@merged_attributes_cache ||= {})[register_id]
            return cached if cached

            ensure_imports!(register) if @finalized
            # ensure_imports! may re-entrantly run clear_cache (restrict /
            # import resolution), which nils @merged_attributes_cache —
            # compute the merge first and re-materialize the memo store
            # at write time (#815: standalone to_xml on register-bound
            # models crashed with nil[] here).
            merged = @attributes.merge(@register_records[register_id][:attributes])
            (@merged_attributes_cache ||= {})[register_id] = merged
          else
            ensure_imports!(register) if @finalized
            @attributes
          end
        end

        # Publish a shareable snapshot of attribute metadata for non-main
        # Ractors. Main-only; a model with unserializable options simply
        # leaves its previous snapshot in place.
        def publish_ractor_metadata!
          return unless Lutaml::Context.main?

          empty = (@attributes.nil? || @attributes.empty?) &&
            (@choice_attributes.nil? || @choice_attributes.empty?) &&
            (@register_records.nil? || @register_records.empty?)
          @__lutaml_ractor_metadata__ = if empty
                                          EMPTY_RACTOR_METADATA
                                        else
                                          Lutaml::Context.publish(
                                            ractor_metadata_payload,
                                          )
                                        end
          publish_ractor_mappings!
        rescue StandardError
          nil
        end

        def publish_ractor_mappings!
          return unless Lutaml::Context.main?
          return unless @__lutaml_ractor_mappings_dirty__ ||
            !instance_variable_defined?(:@__lutaml_ractor_mappings__)

          @__lutaml_ractor_mappings__ = if @mappings.nil? || @mappings.empty?
                                          EMPTY_RACTOR_MAPPINGS
                                        else
                                          ractor_mappings_snapshot
                                        end
          @__lutaml_ractor_mappings_dirty__ = false
        rescue StandardError
          nil
        end

        # Mark the published mapping snapshot stale after a mutation
        # outside the mapping DSL (deferred imports resolve later than
        # the DSL block that declared them).
        def mark_ractor_mappings_dirty!
          @__lutaml_ractor_mappings_dirty__ = true
        end

        def ractor_mappings_snapshot
          snapshot = {}
          @mappings.each do |format, mapping|
            snapshot[format] = Marshal.dump(mapping).freeze
          rescue StandardError
            next
          end
          return EMPTY_RACTOR_MAPPINGS if snapshot.empty?

          Lutaml::Context.publish(snapshot)
        end

        RACTOR_MAPPINGS_SLOT = :__lutaml_model_ractor_mappings__

        def mappings
          return @mappings if Lutaml::Context.main?

          cache = Lutaml::Context.local(RACTOR_MAPPINGS_SLOT, {})
          return cache[self] if cache.key?(self)

          snapshot = @__lutaml_ractor_mappings__
          cache[self] = if snapshot
                          snapshot.each_with_object({}) do |(format, blob), hash|
                            # rubocop:disable-next Security/MarshalLoad
                            hash[format] = Marshal.load(blob)
                          end
                        else
                          {}
                        end
        end

        def ractor_metadata_payload
          records = @register_records || {}
          register_records = {}
          records.each do |rid, record|
            register_records[rid] = {
              attributes: ractor_attribute_descriptors(record[:attributes] || {}),
              choice_attributes: ractor_choice_descriptor_list(record[:choice_attributes]),
            }
          end
          {
            attributes: ractor_attribute_descriptors(@attributes || {}),
            choice_attributes: ractor_choice_descriptor_list(@choice_attributes),
            register_records: register_records,
          }
        end

        def ractor_choice_descriptor_list(choices)
          Array(choices).map { |choice| ractor_choice_descriptor(choice) }
        end

        def ractor_attribute_descriptors(attrs)
          descriptors = {}
          attrs.each do |name, attr|
            descriptors[name] = ractor_attribute_descriptor(attr)
          end
          descriptors
        end

        # The shareable descriptor for one attribute. Every attribute
        # definition republishes the class metadata (a generated model
        # declares hundreds of attributes), so the descriptor is memoized
        # on the attribute for the options content it was built from and
        # published once.
        def ractor_attribute_descriptor(attr)
          cached = attr.cached_ractor_descriptor
          return cached if cached

          options = attr.options
          # The implicit collection default is a lambda closing over the
          # attribute object, which is not shareable. Drop it from the
          # snapshot; reconstructing the Attribute re-installs an
          # equivalent Ractor-local lambda.
          options = options.except(:default) if attr.implicit_collection_default?
          choice = options[:choice]
          if choice.is_a?(Lutaml::Model::Choice)
            options = options.except(:choice)
            choice_payload = ractor_choice_descriptor(choice)
          end
          descriptor = Lutaml::Context.publish(
            {
              type: ractor_attribute_type(attr),
              options: options,
              choice: choice_payload,
            },
          )
          attr.store_ractor_descriptor(descriptor)
        end

        def ractor_attribute_type(attr)
          unresolved = attr.unresolved_type
          return unresolved if unresolved.is_a?(Symbol) || unresolved.is_a?(String)

          # A named type is kept as its name here, so only a class (or
          # other) type needs resolving. loaded_type resolves without
          # touching the resolver cache: attr.type would cache a failed
          # resolution for a type name declared later in the file
          # (forward reference) and keep raising it after the type
          # exists.
          resolved = begin
            attr.loaded_type(nil)
          rescue StandardError
            nil
          end
          resolved.is_a?(Class) ? resolved : unresolved
        end

        def ractor_choice_descriptor(choice)
          {
            id: choice.object_id,
            min: choice.min,
            max: choice.max,
            format: choice.format,
            model: choice.model.is_a?(Class) ? choice.model : nil,
            attributes: choice.attributes.map do |attr|
              if attr.is_a?(Lutaml::Model::Choice)
                ractor_choice_descriptor(attr)
              else
                attr.name
              end
            end,
          }
        end

        def ractor_attributes(register = nil)
          register_id = extract_register_id(register)
          cache = Lutaml::Context.local(RACTOR_ATTRIBUTES_SLOT, {})
          key = [self, register_id]
          return cache[key] if cache.key?(key)

          snapshot = @__lutaml_ractor_metadata__
          unless snapshot
            return cache[key] = {}
          end

          descriptors = snapshot[:attributes] || {}
          record = snapshot[:register_records][register_id]
          reg_descriptors = record ? (record[:attributes] || {}) : {}
          attrs = reconstruct_ractor_attributes(descriptors)
          attrs.merge!(reconstruct_ractor_attributes(reg_descriptors))
          choices = {}
          apply_ractor_choices(descriptors, attrs, choices)
          apply_ractor_choices(reg_descriptors, attrs, choices)
          cache[key] = attrs
        end

        def reconstruct_ractor_attributes(descriptors)
          descriptors.each_with_object({}) do |(name, descriptor), hash|
            attr = Lutaml::Model::Attribute.new(
              name, descriptor[:type], descriptor[:options].dup
            )
            attr.declared_in = self
            hash[name] = attr
          end
        end

        def apply_ractor_choices(descriptors, attrs, choices)
          descriptors.each do |name, descriptor|
            next unless descriptor[:choice]

            attr = attrs[name] or next
            attr.options[:choice] =
              reconstruct_ractor_choice(descriptor[:choice], attrs, choices)
          end
        end

        def reconstruct_ractor_choice(descriptor, attrs, choices)
          existing = choices[descriptor[:id]]
          return existing if existing

          choice = Lutaml::Model::Choice.new(
            descriptor[:model], descriptor[:min], descriptor[:max],
            format: descriptor[:format]
          )
          choices[descriptor[:id]] = choice
          descriptor[:attributes].each do |entry|
            if entry.is_a?(Hash)
              choice.attributes << reconstruct_ractor_choice(entry, attrs, choices)
            elsif (attr = attrs[entry])
              choice.attributes << attr
            end
          end
          choice
        end

        # Raw class-level attributes without register merging.
        # Used by initialize_attrs during class inheritance.
        # @return [Hash] The raw attributes hash
        def class_attributes
          return ractor_attributes(nil) unless Lutaml::Context.main?

          @attributes
        end

        # Raw class-level choice attributes without register merging.
        # Used by initialize_attrs during class inheritance.
        # @return [Array] The raw choice attributes array
        def class_choice_attributes
          @choice_attributes
        end

        # Get all choice attributes for this model
        #
        # Merges class-level choice attributes with register-specific choice attributes.
        #
        # @param register [Symbol, nil] The register context
        # @return [Array] The choice attributes array
        def choice_attributes(register = nil)
          return ractor_choice_attributes(register) unless Lutaml::Context.main?

          ensure_imports!(register) if finalized?
          if @register_records&.any?
            @choice_attributes + @register_records[extract_register_id(register)][:choice_attributes]
          else
            @choice_attributes
          end
        end

        # Worker-side reconstruction of the class-level choice groups from
        # the published metadata snapshot: Choice objects over the same
        # reconstructed Attribute instances `attributes` answers (#1854).
        def ractor_choice_attributes(register = nil)
          register_id = extract_register_id(register)
          cache = Lutaml::Context.local(RACTOR_CHOICES_SLOT, {})
          key = [self, register_id]
          return cache[key] if cache.key?(key)

          snapshot = @__lutaml_ractor_metadata__
          return cache[key] = [] unless snapshot

          attrs = ractor_attributes(register_id)
          choices = {}
          list = []
          reconstruct_ractor_choice_attributes(
            snapshot[:choice_attributes], attrs, choices, list
          )
          record = snapshot[:register_records] &&
            snapshot[:register_records][register_id]
          if record
            reconstruct_ractor_choice_attributes(
              record[:choice_attributes], attrs, choices, list
            )
          end
          cache[key] = list
        end

        def reconstruct_ractor_choice_attributes(descriptors, attrs, choices, list)
          Array(descriptors).each do |descriptor|
            list << reconstruct_ractor_choice(descriptor, attrs, choices)
          end
        end

        # Ensure all imports are resolved
        #
        # @param register [Symbol, nil] The register context
        def ensure_imports!(register = nil)
          # Import resolution is main-only model state: it merges
          # attributes, choices and mappings into the class. A worker
          # reads the published snapshots, which the main Ractor
          # republishes as imports resolve; a worker that still meets a
          # mapping with pending imports (main never used the model)
          # gets the contract error instead of a raw
          # Ractor::IsolationError from the first class ivar it touches
          # (lutaml/lutaml#1927).
          unless Lutaml::Context.main?
            raise RACTOR_IMPORT_ERROR,
                  "deferred import resolution for #{self} is main-only " \
                  "model state: resolve the imports in the main Ractor — " \
                  "instantiate or serialize the model once there, or call " \
                  "publish_ractor_state! — before spawning workers"
          end

          # Bounded re-entry for the resolution chain. Each leg's
          # record_import_attempt tail calls attributes(), which calls
          # back into ensure_imports!; nested passes converge imports
          # whose targets only become resolvable after an earlier leg
          # (so they must not be dropped), but with a permanently
          # pending import the tail re-entered unboundedly and crashed
          # with SystemStackError (#938). Two levels allow one nested
          # convergence pass; deeper re-entry is suppressed per
          # register and the counter unwinds on error.
          #
          # The counter is per-Ractor Context state, never a class
          # instance variable: a worker reaching the XML mapping import
          # path (TransformationRegistry -> ensure_mappings_imported! ->
          # the imported model's ensure_imports!) reads it, and a class
          # ivar written by main is unshareable there
          # (lutaml/lutaml#1927). Keyed per model class because the
          # bound is per class and register.
          register_id = extract_register_id(register)
          depths = (Lutaml::Context.local(ENSURE_IMPORTS_DEPTH_SLOT) { {} }[self] ||= {})
          depths[register_id] ||= 0
          return if depths[register_id] >= 2

          depths[register_id] += 1
          begin
            ensure_model_imports!(register)
            ensure_choice_imports!(register)
            ensure_restrict_attributes!(register)
            # Hook for format-specific mapping import resolution.
            # XML overrides this to call mappings[:xml]&.ensure_mappings_imported!(register)
            ensure_format_mapping_imports!(register)
          ensure
            depths[register_id] -= 1
          end
        end

        # Hook for format-specific mapping import resolution.
        # Override in format modules (e.g., XML prepends to resolve XML mapping imports).
        #
        # @param _register [Symbol, nil] The register context
        def ensure_format_mapping_imports!(_register = nil)
          # No-op by default; XML overrides via prepend
        end

        # Clear all cached data for this model class
        #
        # Centralized caching (Phase 11.5):
        # - Type caches: GlobalContext.resolver
        # - Mapping caches: TransformationRegistry
        # - Transformation caches: TransformationRegistry
        #
        # @param register_id [Symbol, nil] If provided, only clear cache for this specific context
        def clear_cache(register_id = nil)
          # Clear centralized type cache in GlobalContext.resolver
          if defined?(Lutaml::Model::GlobalContext)
            GlobalContext.resolver.clear_cache(register_id)
          end

          # Clear memoized attribute merge (see .attributes)
          @merged_attributes_cache = nil
          @delta_arming_read_plans = nil
          @instantiate_writers = nil
          @instantiate_attr_pairs = nil
          @absent_passthrough_attributes = nil
          @collection_consolidation_attributes = nil

          # Clear per-Attribute type caches (stale entries from GC'd TypeContext objects)
          class_attributes.each_value(&:clear_type_cache)
          @register_records&.each_value do |record|
            record[:attributes]&.each_value(&:clear_type_cache)
          end

          # Clear centralized mapping and transformation caches
          # (Single Source of Truth - no longer uses instance variables)
          TransformationRegistry.instance.clear
          Lutaml::Xml::Leptris::PlanCompiler.invalidate!(self) if
            defined?(Lutaml::Xml::Leptris::PlanCompiler)

          # Clear Transform cache (uses class identity as key)
          Transform.invalidate_for(self, register_id)

          # Retire delta baselines compiled against the retired mappings.
          Lutaml::Model::Delta.invalidate!

          # Clear import resolution guard flags so imports can be re-resolved
          instance_variables.each do |ivar|
            ivar_s = ivar.to_s
            remove_instance_variable(ivar) if ivar_s.start_with?("@_imports_resolved_") ||
              ivar_s == "@_register_methods_defined"
          end
        end

        # Get or set the model class
        #
        # @param klass [Class, nil] The model class to set
        # @return [Class] The model class
        def model(klass = nil)
          if klass
            @model = klass
            add_custom_handling_methods_to_model(klass)
          else
            @model
          end
        end

        # Add custom handling methods to a model class
        #
        # @param klass [Class] The model class
        def add_custom_handling_methods_to_model(klass)
          Utils.add_method_if_not_defined(klass,
                                          :using_default_for) do |attribute_name|
            @using_default ||= {}
            @using_default[attribute_name] = true
          end

          Utils.add_method_if_not_defined(klass,
                                          :value_set_for) do |attribute_name|
            @using_default ||= {}
            @using_default[attribute_name] = false
          end

          Utils.add_method_if_not_defined(klass,
                                          :values_set_for) do |attribute_names|
            @using_default ||= {}
            attribute_names.each { |name| @using_default[name] = false }
          end

          Utils.add_method_if_not_defined(klass,
                                          :using_default?) do |attribute_name|
            @using_default ||= {}
            !!@using_default[attribute_name]
          end

          # The register accessors are declared here, in the Ractor that
          # declares the model: a worker that instantiates the data class
          # only writes the per-instance value, never a method on the class
          # (Ruby 4.1 forbids defining one on a class another Ractor
          # created, lutaml#1969). Same for the root/parent accessors a
          # parse writes through.
          Utils.add_method_if_not_defined(klass, :lutaml_register) do
            @lutaml_register
          end

          Utils.add_method_if_not_defined(klass, :lutaml_register=) do |value|
            @lutaml_register = value
          end

          Utils.add_accessor_if_not_defined(klass, :lutaml_parent)
          Utils.add_accessor_if_not_defined(klass, :lutaml_root)

          # Hook for format-specific model methods (e.g., XML adds ordered, mixed, element_order)
          add_format_specific_model_methods(klass)
        end

        # Hook for format-specific model methods.
        # XML overrides via FormatConversion prepend to add XML accessors.
        #
        # @param _klass [Class] The model class
        def add_format_specific_model_methods(_klass)
          # No-op by default
        end

        # Cast a value (pass-through implementation)
        #
        # @param value [Object] The value to cast
        # @return [Object] The same value
        def cast(value)
          value
        end

        # Whether instances of this class should be registered in the
        # global Store for reference resolution. Defaults to true for
        # backward compatibility. Use `skip_reference_registration` to
        # opt out for classes that never participate in cross-referencing.
        def reference_resolvable?
          return true unless instance_variable_defined?(:@skip_reference_registration)

          !@skip_reference_registration
        end

        # Opt out of Store registration for this class.
        # Instances will not be tracked in the global Store, saving
        # memory and registration overhead for classes that are never
        # resolved by reference (no xml_id or similar attributes).
        def skip_reference_registration
          @skip_reference_registration = true
        end

        # Define a choice constraint
        #
        # @param min [Integer] Minimum number of choices
        # @param max [Integer] Maximum number of choices
        # @param block [Proc] The choice definition block
        def choice(min: 1, max: 1, format: nil, &block)
          lutaml_cow_fork!(:choices)
          choice = Choice.new(self, min, max, format: format).tap do |c|
            c.instance_eval(&block)
          end
          @choice_attributes << choice
          publish_ractor_metadata!
          @choice_attributes
        end

        # Get the register record for a specific register ID
        #
        # @param register_id [Symbol, nil] The register context
        # @return [Hash, nil] The register record hash or nil
        def register_record(register_id = nil)
          register_records[extract_register_id(register_id)]
        end

        # Convert register parameter to symbol
        #
        # @param name [Symbol, String, nil] The register name
        # @return [Symbol, nil] The register name as a symbol
        def register(name)
          name&.to_sym
        end

        # Allocate an instance for deserialization without calling initialize.
        #
        # Skips the expensive initialize_attributes pass (which iterates all
        # attributes to set defaults). The XML mapping pipeline sets values
        # directly via rule.deserialize instead. Uses Hash.new(true) as the
        # default for @using_default so that using_default? returns true for
        # all attributes until value_set_for is called.
        #
        # @param register [Symbol, nil] The register context
        # @return [Object] The allocated instance
        # Walk-side allocation (#1003): the KV walk's instantiation —
        # constructor-equivalent state via the compiled walk seed
        # (defaults resolved, non-defaulted attributes nil) without the
        # per-attribute determine_value walk.
        def allocate_for_walk(register = nil)
          register_id = extract_register_id(register)
          if Lutaml::Context.main? && finalized? && deferred_imports_pending?(register_id)
            ensure_imports!(register_id)
          end
          instance = allocate
          instance.init_walk_state(register_id)
          return instance unless constructs_through_initialize?

          # Classes with their own initialize set up internal state the
          # compiled seed cannot know about (SchemaRepository's
          # @parsed_schemas/@namespace_registry/@type_index): their
          # constructor body still has to run. Run it against the
          # compiled walk seed with the generic attribute walk stood
          # down — the #1059 contract allocate_for_deserialization has
          # used since the deserialization constructor landed: the walk
          # only re-materializes state the seed already wrote, and on
          # expression-model trees (75 classes, every node overriding
          # initialize for parent wiring) that walk was half of the
          # whole hydration cost (#1311). The register rides the call
          # exactly as `new(lutaml_register:)` passed it: a constructor
          # that tells a blank construction from a caller's by the
          # keyword sees the same call either way.
          instance.lutaml_constructor_seeded = true
          instance.send(:initialize, lutaml_register: register_id)
          instance.lutaml_constructor_seeded = nil
          instance
        end

        # Fast walk allocation for host bindings that have already verified
        # the class takes the standard allocate + walk-state path.
        def allocate_for_walk_fast(register_id)
          instance = allocate
          instance.walk_init_fast(register_id)
          instance
        end

        # True when the class does not use Serializable's standard
        # initializer — its initialize is constructor contract, not
        # optional setup, and the compiled walk seed would skip it.
        # (The standard initializer's owner is Serialize::Builder; a
        # class- or parent-defined initialize makes the owner the class.)
        def constructs_through_initialize?
          if Lutaml::Context.main?
            return @constructs_through_initialize if defined?(@constructs_through_initialize)

            @constructs_through_initialize =
              instance_method(:initialize).owner != Lutaml::Model::Serialize::Builder
          else
            cache = Lutaml::Context.local(:__lutaml_constructs_through_initialize__, {})
            cache.fetch(self) do
              cache[self] =
                instance_method(:initialize).owner != Lutaml::Model::Serialize::Builder
            end
          end
        end

        # True when the class overrides self.new itself (a singleton new
        # is consumer construction contract — projection, sealing,
        # canonicalization — and the compiled walk's allocate bypasses
        # it). Class#new's owner is Class; a class-defined self.new has
        # the class as its owner. Custom-initialize classes are excluded
        # here: constructs_through_initialize? already routes them
        # through the seeded constructor.
        def constructs_through_custom_new?
          if Lutaml::Context.main?
            return @constructs_through_custom_new if defined?(@constructs_through_custom_new)

            @constructs_through_custom_new =
              !constructs_through_initialize? && method(:new).owner != Class
          else
            cache = Lutaml::Context.local(:__lutaml_constructs_through_custom_new__, {})
            cache.fetch(self) do
              cache[self] =
                !constructs_through_initialize? && method(:new).owner != Class
            end
          end
        end

        def allocate_for_deserialization(register = nil)
          register_id = extract_register_id(register)
          # Deferred imports (symbol-form import_model_attributes) must
          # resolve before state defaults compile: the compiled seeding
          # and the raw readers cover the post-import attribute set, and
          # the transform's records already carry the mapping's rules
          # for imported names — CTR's <m:br> parsed before resolution
          # had no reader (#933). The constructor path ensures the same
          # way (initialize_attributes). Guarded: deep object graphs
          # (XSD schema trees) allocate recursively, and the ensure
          # chain's frames per level pushed that recursion past the
          # stack limit — models without pending deferred imports skip
          # it entirely.
          if Lutaml::Context.main? && finalized? && deferred_imports_pending?(register_id)
            ensure_imports!(register_id)
          end
          # Custom-initialize classes (#1032's twin): their initialize is
          # constructor contract — internal state the compiled seeding
          # cannot know about — so they construct through the real
          # constructor, then carry the parse's register context.
          # Attribute state then goes back to the deserialization
          # markers: the parse reads them to tell an absent element from
          # a value a writer assigned (#922), so constructor-seeded
          # defaults would otherwise count as set and a render_default:
          # false element would be written back out.
          if constructs_through_initialize?
            # (#1059) Run the custom initialize against COMPILED
            # constructor-equivalent state — the walk seed (defaults
            # resolved, non-defaulted attributes nil), not the
            # deserialization seed: constructor bodies branch on
            # truthiness and is_a? checks of plain state, and an
            # UninitializedClass sentinel is truthy, so seeding
            # sentinels here would misfire every convenience-conversion
            # branch (uniword's convert_flat_attributes! constructed
            # wrapper objects per node). The generic attribute walk is
            # still stood down for the run — it would only re-materialize
            # the same defaults the seed already wrote — and #922's
            # finalize then resets attribute state to the deserialization
            # markers, so constructor-seeded defaults do not count as
            # set, exactly as before.
            instance = allocate
            instance.init_walk_state(register_id)
            instance.lutaml_constructor_seeded = true
            instance.send(:initialize)
            instance.lutaml_constructor_seeded = nil
            # The constructor's own seeding has to go back to the
            # deserialization markers (#922), so this path resets
            # densely: the reset writes the marker over every attribute
            # the constructor body may have left behind.
            instance.finalize_deserialization(register_id, reset: true)
            return instance
          end
          instance = allocate
          instance.finalize_deserialization(register_id)
          instance
        end

        # Fast bulk constructor for deserialization-heavy callers
        # (native extensions building object trees bottom-up).
        #
        # Allocates without running #initialize and applies each present
        # attribute through its compiled writer, which casts the value
        # and marks it as explicitly set — so defaults, to_hash output,
        # and using_default? behave exactly as if the instance had been
        # produced by from_hash. Values may be primitives or already
        # built instances (instances pass through casting unchanged);
        # absent keys keep their defaults. Unknown keys raise.
        #
        # @param attrs [Hash] attribute names (String or Symbol) to
        #   pre-cast values
        # @param register [Symbol, nil] The register context
        # @return [Object] The hydrated instance
        def instantiate(attrs = {}, register = nil)
          instance = allocate_for_deserialization(register)
          register_id = instance.lutaml_register
          attrs_by = attributes(register_id)
          writers = instantiate_writers(register_id)
          raw_readers = instantiate_raw_readers(register_id)
          plan = instantiate_plan(register_id)
          pairs = instantiate_attr_pairs(register_id)
          given = 0
          if plan.seed
            # A class of plain attributes: the caller's keys through their
            # writers, the absent rest in one compiled seed below. The
            # DSL's setters each touch their own attribute, so the order
            # of the keys is free, and nothing is built per instance —
            # the walk this replaces cost a raw read, a default lookup
            # and a writer call per declared attribute (#1333).
            attrs.each do |key, value|
              index = plan.index[key]
              next unless index

              name = pairs[index][0]
              # Both spellings of one key: the symbol is the key, as in
              # the walk.
              next if key.is_a?(String) && attrs.key?(name)

              given += 1
              instance.public_send(writers[name], value)
            end
            instance.public_send(plan.seed, attrs)
          else
            pairs.each do |name, attr, str_name|
              next if attr.derived?

              # Symbol keys hit directly (native-extension callers);
              # string keys fall back with one allocated name.
              key = if attrs.key?(name)
                      name
                    elsif attrs.key?(str_name)
                      str_name
                    end
              if key
                # The seed path counted its keys above, off the indexes.
                given += 1 unless plan.seed
                instance.public_send(writers[name], attrs[key])
              elsif plan.seed
                # A plain attribute, absent: ended by the seed below.
                next
              else
                # Absent keys seed their default explicitly, mirroring
                # initialize_attributes: every mapped attribute ends up
                # set (nil when no default), never left as the
                # uninitialized sentinel — readers and formatters touch
                # absent attributes freely. lutaml#922: a value a
                # writer assigned meanwhile stays. One entry with the
                # interpretive XML walk (seed_absent_attribute).
                instance.seed_absent_attribute(name, attr, register_id,
                                               writers[name], raw_readers[name])
              end
            end
          end
          reserved = (attrs.key?(:lutaml_register) ? 1 : 0) +
            (attrs.key?("lutaml_register") ? 1 : 0)
          if given + reserved < attrs.size
            known = attrs_by.keys
            unknown = attrs.keys.find { |k| !known.include?(k.to_sym) }
            raise Error, "unknown attribute '#{unknown}' for #{self}"
          end
          instance.clear_mutated_after_parse!
          instance
        end

        # What `instantiate` needs per (class, register): where a
        # caller's key lands among the attribute pairs, and — when every
        # attribute is plain — the compiled seed that ends the absent
        # ones after the pass (see compile_instantiate_seed). A class
        # with any other attribute keeps the per-pair walk, so the seed
        # is nil for it. Memoized beside the pairs and cleared with the
        # writers.
        InstantiatePlan = Struct.new(:index, :seed)

        def instantiate_plan(register_id = nil)
          cache = if Lutaml::Context.main?
                    @instantiate_plans ||= {}
                  else
                    worker = Lutaml::Context.local(:__lutaml_instantiate_plans__, {})
                    worker[self] ||= {}
                  end
          cache[register_id] ||= compile_instantiate_plan(register_id)
        end

        def compile_instantiate_plan(register_id)
          pairs = instantiate_attr_pairs(register_id)
          index = {}
          plain = true
          pairs.each_with_index do |(name, attr, str_name), position|
            next if attr.derived?

            index[name] = position
            index[str_name] = position
            plain &&= instantiate_plain_attribute?(attr, name, register_id)
          end
          seed = plain ? compile_instantiate_seed(register_id, pairs) : nil
          InstantiatePlan.new(index.freeze, seed)
        end

        # The plain shape the compiled seed covers: a plain ivar name,
        # no default and no enum values (both are method calls), not a
        # reference (its setter casts a key), the setter in effect is the
        # one the DSL compiled — defined together with the parsed writer,
        # on the class or on a module it includes; a class's own setter
        # may do anything — and the type's own cast of nil is nil, since
        # that cast is what the absent pass wrote through the setter (a
        # custom type may answer otherwise: an absent OnOff flag is
        # false).
        def instantiate_plain_attribute?(attr, name, register_id)
          return false unless name.to_s.match?(AttributeDefinition::PLAIN_NAME) &&
            attr.default_kind == :none && attr.options[:values].nil? &&
            !attr.reference_type? &&
            dsl_compiled_setter?(attr)

          casted = attr.cast_value(nil, register_id)
          if attr.collection?
            # A collection keeps the sentinel for nil or the marker.
            casted.nil? || Lutaml::Model::Utils.uninitialized?(casted)
          else
            casted.nil?
          end
        end

        # Whether the setter in effect for an attribute is the one the
        # DSL compiled: the DSL defines a setter and its parsed writer
        # together, so the two share an owner and a source file — and a
        # class's own setter, which may do anything, shares neither.
        def dsl_compiled_setter?(attr)
          name = attr.name
          parsed = :"__assign_parsed_#{name}="
          setter = :"#{name}="
          return false unless method_defined?(parsed) && method_defined?(setter)

          setter_method = instance_method(setter)
          parsed_method = instance_method(parsed)
          return false unless setter_method.owner.equal?(parsed_method.owner)

          setter_source = setter_method.source_location
          setter_source && setter_source[0].equal?(parsed_method.source_location[0])
        end

        # The compiled absent-key seed of a class whose attributes are
        # all plain. Nothing in such a pass reads another attribute, so
        # the absent ones can be ended after it: a scalar at nil, where
        # its pass through the setter would have written it; a
        # collection keeps the shared sentinel, as its pass would have
        # left it. The using-default mark needs no write: it is what an
        # untouched attribute reads as.
        def compile_instantiate_seed(register_id, pairs)
          register_name = (register_id || :default).to_s.gsub(/[^a-zA-Z0-9_]/, "_")
          method_name = :"__lutaml_instantiate_absent_#{register_name}"
          lines = pairs.filter_map do |name, attr, str_name|
            next if attr.derived? || attr.collection?

            # The marker guard is the old pass's own: a value written
            # since the allocation stays.
            "@#{name} = nil if @#{name}.equal?(Lutaml::Model::UninitializedClass.instance) " \
              "&& !attrs.key?(#{name.inspect}) && !attrs.key?(#{str_name.inspect})"
          end
          # A class of collections has nothing to write; its seed is
          # still the pass that leaves every absent one alone.

          # The magic comment freezes the seed's literals: code compiled
          # from a string has none of the file's own.
          class_eval(<<~RUBY, __FILE__, __LINE__ + 1) # rubocop:disable Style/DocumentDynamicEvalDefinition
            # frozen_string_literal: true
            def #{method_name}(attrs)
              #{lines.join("\n")}
              nil
            end
          RUBY
          method_name
        end

        # The attributes whose absent pass leaves nothing worth writing:
        # a plain ivar name, no default, no enum values, not a
        # reference, the DSL's own compiled setter, and a type whose
        # cast of nil is nil. For those the absent pass ends at `nil`,
        # which is exactly what the sparse deserialization seed's
        # undefined ivar already reads as (#1358) — so
        # seed_absent_attribute can leave the ivar alone. Everything
        # else — an enum's materializing setter, a custom type whose
        # absent cast is not nil, a class-defined setter — must still
        # go through its writer. Memoized per (class, register) beside
        # the instantiate tables; the membership test is what keeps
        # the hot path from re-asking the method-introspection
        # questions per instance.
        def absent_passthrough_attributes(register_id = nil)
          cache = if Lutaml::Context.main?
                    @absent_passthrough_attributes ||= {}
                  else
                    worker = Lutaml::Context.local(:__lutaml_absent_passthrough__, {})
                    worker[self] ||= {}
                  end
          cache[register_id] ||=
            attributes(register_id).each_with_object({}) do |(name, attr), memo|
              next if attr.derived?

              memo[name] = true if instantiate_plain_attribute?(attr, name,
                                                                 register_id)
            end.freeze
        end

        # Attributes that can take part in XML collection consolidation
        # (custom collection classes). CollectionConsolidation runs after
        # every element on both parse lanes, and most classes declare no
        # custom collection at all: walking every attribute of the class
        # per parsed instance was ~4.5% of a GB presentation parse.
        # Memoized per register beside the instantiate tables (cleared
        # with them).
        def collection_consolidation_attributes(register_id = nil)
          cache = if Lutaml::Context.main?
                    @collection_consolidation_attributes ||= {}
                  else
                    worker = Lutaml::Context.local(
                      :__lutaml_collection_consolidation__,
                      {},
                    )
                    worker[self] ||= {}
                  end
          cache[register_id] ||=
            attributes(register_id).each_value.select do |attr|
              attr.collection? && attr.custom_collection?
            end.freeze
        end

        # Writer method symbols for instantiate, memoized per register
        # alongside the attribute merge (cleared with it).
        def instantiate_writers(register_id = nil)
          unless Lutaml::Context.main?
            return attributes(register_id).each_with_object({}) do |(name, _attr), memo|
              memo[name] = :"#{name}="
            end
          end

          (@instantiate_writers ||= {})[register_id] ||= attributes(register_id)
            .each_with_object({}) do |(name, _attr), memo|
              memo[name] = :"#{name}="
            end
        end

        # [name, attr] pairs in attributes order — instantiate's loop
        # iterates this instead of the attributes Hash so the per-call
        # pair array disappears (see the instantiate comment).
        def instantiate_attr_pairs(register_id = nil)
          cache = if Lutaml::Context.main?
                    @instantiate_attr_pairs ||= {}
                  else
                    worker = Lutaml::Context.local(:__lutaml_instantiate_attr_pairs__, {})
                    worker[self] ||= {}
                  end
          cache[register_id] ||=
            attributes(register_id).map do |name, attr|
              # The string name is precomputed beside the symbol: the
              # absent-key fallback (string-keyed callers, from_hash)
              # would otherwise mint `name.to_s` per attribute per
              # instance — one fresh string per absent attribute.
              [name, attr, name.to_s]
            end.freeze
        end

        # Raw-state reader names, precomputed once per (class, register):
        # instantiating interpolates the reader symbol per absent
        # attribute per instance otherwise — a fresh string + symbol
        # lookup for state that is identical for every instance.
        def instantiate_raw_readers(register_id = nil)
          cache = if Lutaml::Context.main?
                    @instantiate_raw_readers ||= {}
                  else
                    worker = Lutaml::Context.local(:__lutaml_instantiate_raw_readers__, {})
                    worker[self] ||= {}
                  end
          cache[register_id] ||=
            attributes(register_id).to_h do |name, _|
              [name, :"__lutaml_raw_#{name}"]
            end.freeze
        end

        # Stored-attribute read plan for delta arming: a map of
        # non-derived plain-named attribute name to its generated raw
        # reader, plus the exotic attribute names that read through the
        # public reader. Precomputed per (class, register): arming reads
        # every attribute of every node, and resolving the reader name
        # per attribute per armed instance allocated a fresh string
        # and symbol.
        def delta_arming_read_plan(register_id = nil)
          cache = if Lutaml::Context.main?
                    @delta_arming_read_plans ||= {}
                  else
                    worker = Lutaml::Context.local(
                      :__lutaml_delta_arming_read_plans__, {}
                    )
                    worker[self] ||= {}
                  end
          cache[register_id] ||= begin
            attrs = attributes(register_id)
            if attrs
              readers = {}
              exotic = []
              attrs.each do |name, attr|
                next if attr.derived?

                if name.to_s.match?(AttributeDefinition::PLAIN_NAME)
                  readers[name] = :"__lutaml_raw_#{name}"
                else
                  exotic << name
                end
              end
              [readers.freeze, exotic.freeze].freeze
            end
          end
        end

        # The per-Ractor home of the register accessors a worker could not
        # define on the class (lutaml/lutaml#1909), keyed per class and
        # register. Never shared between Ractors and never published onto
        # the class.
        RACTOR_REGISTER_ACCESSORS_SLOT = :__lutaml_register_accessors__

        # Define register-specific attribute methods on the class itself.
        #
        # Called once per (class, register) combination. Replaces per-instance
        # singleton class allocation with class-level method definitions,
        # preserving Ruby's inline method cache optimization.
        #
        # Only the main Ractor defines the methods: Ruby 4.1 forbids
        # defining a method on a class the main Ractor created
        # (lutaml/lutaml#1853, lutaml/lutaml#1909). A worker reuses the
        # accessors a main-Ractor prewarm (publish_ractor_state!) already
        # put on the class; without them it keeps the same accessor bodies
        # in its own context, where Serialize#method_missing dispatches
        # them, so instantiating never requires a class write.
        #
        # @param register_id [Symbol] The register ID
        def ensure_register_methods_defined(register_id)
          return if register_id == :default

          main = Lutaml::Context.main?
          cache = if main
                    @_register_methods_defined ||= {}
                  else
                    worker = Lutaml::Context.local(:__lutaml_register_methods_defined__, {})
                    worker[self] ||= {}
                  end
          return if cache[register_id]

          default_attrs = class_attributes || {}
          if main
            reg_record = register_records[register_id]
            return unless reg_record

            reg_record_attrs = reg_record[:attributes] || {}
          else
            reg_record_attrs = attributes(register_id).reject do |name, _|
              default_attrs.key?(name)
            end
          end

          reg_record_attrs.each do |name, attr|
            next if default_attrs.key?(name)
            # An accessor the main Ractor published is every Ractor's to
            # call: the worker takes it and defines nothing.
            next if method_defined?(name, false)

            if main
              Lutaml::Context.compile_global_state!(
                self, "register accessor #{name} (#{register_id.inspect})"
              ) do
                define_register_methods(name, attr)
              end
            else
              reader, writer = register_accessor_procs(name, attr)
              accessors = ractor_register_accessors(register_id)
              accessors[name.to_sym] = reader
              accessors[:"#{name}="] = writer
            end
          end

          cache[register_id] = true
        end

        # This Ractor's own accessor table for `register_id`, created on
        # first use. Writable only in a worker: the main Ractor defines
        # the accessors on the class instead.
        def ractor_register_accessors(register_id)
          table = Lutaml::Context.local(RACTOR_REGISTER_ACCESSORS_SLOT, {})
          per_class = table[self] ||= {}
          per_class[register_id] ||= {}
        end

        # The accessor this Ractor keeps for `method_name` under
        # `register_id`, or nil when it has none. A reader probe: it
        # allocates nothing.
        def ractor_register_accessor(register_id, method_name)
          table = Lutaml::Context.local_read(RACTOR_REGISTER_ACCESSORS_SLOT)
          return unless table

          per_class = table[self]
          return unless per_class

          accessors = per_class[register_id]
          accessors && accessors[method_name]
        end

        private

        # Define the reader/writer pair of a register-specific attribute on
        # the class. Main Ractor only — a worker keeps the same pair in its
        # own accessor table (see ensure_register_methods_defined).
        def define_register_methods(name, attr)
          reader, writer = register_accessor_procs(name, attr)
          Lutaml::Context.define_shareable_method(self, name, &reader)
          Lutaml::Context.define_shareable_method(self, :"#{name}=", &writer)
        end

        # The reader and writer of a register-specific attribute as Procs
        # whose self is the model instance. One source for both contexts:
        # the main Ractor defines them as the class's methods, a worker
        # dispatches the very same bodies through method_missing, so the
        # two answer identically.
        def register_accessor_procs(name, attr)
          attr_name = register_attr_name(name)
          if attr.collection?
            [collection_register_reader(attr_name), collection_register_writer(attr_name)]
          else
            [scalar_register_reader(attr_name), scalar_register_writer(attr_name)]
          end
        end

        # Define getter/setter for a scalar register-specific attribute.
        def define_scalar_register_methods(name)
          attr_name = register_attr_name(name)
          reader = scalar_register_reader(attr_name)
          writer = scalar_register_writer(attr_name)
          Lutaml::Context.define_shareable_method(self, name, &reader)
          Lutaml::Context.define_shareable_method(self, :"#{name}=", &writer)
        end

        # The getter body of a scalar register-specific attribute.
        def scalar_register_reader(attr_name)
          proc do |*args|
            if args.empty?
              instance_variable_get(:"@#{attr_name}")
            else
              public_send(:"#{attr_name}=", args.first)
              args.first
            end
          end
        end

        # The setter body of a scalar register-specific attribute.
        def scalar_register_writer(attr_name)
          proc do |value|
            value_set_for(attr_name)
            reg_attr = resolve_register_attr(attr_name)
            value = reg_attr.cast_value(value, lutaml_register)
            instance_variable_set(:"@#{attr_name}", value)
            record_mutation(attr_name, value)
          end
        end

        # Define getter/setter for a collection register-specific attribute.
        def define_collection_register_methods(name)
          attr_name = register_attr_name(name)
          reader = collection_register_reader(attr_name)
          writer = collection_register_writer(attr_name)
          Lutaml::Context.define_shareable_method(self, name, &reader)
          Lutaml::Context.define_shareable_method(self, :"#{name}=", &writer)
        end

        # The getter body of a collection register-specific attribute.
        def collection_register_reader(attr_name)
          proc do |*args|
            if args.empty?
              # Store the materialized Array instead of discarding it, so
              # `model.items << x` on a register-scoped model reaches the model
              # rather than a throwaway copy.
              materialize_lazy_collection(attr_name)
            else
              value = args.first
              current = instance_variable_get(:"@#{attr_name}")
              # Untouched on the sparse seed: no ivar, which reads as the
              # shared sentinel's empty state.
              current = [] if current.equal?(LAZY_EMPTY_COLLECTION) ||
                (lutaml_sparse_state? &&
                 current.nil? && !instance_variable_defined?(:"@#{attr_name}"))
              new_value = current.is_a?(Array) ? current + [value] : value
              instance_variable_set(:"@#{attr_name}", new_value)
              record_mutation(attr_name, value)
              value
            end
          end
        end

        # The setter body of a collection register-specific attribute.
        def collection_register_writer(attr_name)
          proc do |value|
            value_set_for(attr_name)
            reg_attr = resolve_register_attr(attr_name)
            value = reg_attr.cast_value(value, lutaml_register)
            current = instance_variable_get(:"@#{attr_name}")
            if (current.equal?(LAZY_EMPTY_COLLECTION) ||
                (lutaml_sparse_state? &&
                 current.nil? && !instance_variable_defined?(:"@#{attr_name}"))) &&
                (value.nil? || Lutaml::Model::Utils.uninitialized?(value))
              # Sentinel stays — no allocation for empty collections
            else
              instance_variable_set(:"@#{attr_name}", value)
            end
            record_mutation_collection(attr_name, value)
          end
        end

        # The frozen name a register accessor closes over.
        def register_attr_name(name)
          name.is_a?(String) ? name.dup.freeze : name
        end

        # Extract and normalize register ID with default fallback
        #
        # Resolution order:
        # 1. Explicit register parameter
        # 2. Class's lutaml_default_register (for versioned schemas)
        # 3. Global Config.default_register
        #
        # @param register [Symbol, String, nil] The register identifier
        # @return [Symbol] The normalized register ID
        def extract_register_id(register)
          register&.to_sym || lutaml_default_register || Lutaml::Model::Config.default_register
        end
      end
    end
  end
end
